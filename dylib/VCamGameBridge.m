#import "VCamGameBridge.h"
#import "VCamServer.h"
#import "VCamVideoDecoder.h"
#import "VCamRingBuffer.h"
#import "VCamProtocol.h"

#import <AudioToolbox/AudioToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <libkern/OSByteOrder.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach/mach_time.h>
#import <os/log.h>
#import <string.h>

// MARK: - Exact TikTok Binary Wire Structs (verified from MusicallyCore & AwemeBroadcastExtension)

// Matches ObjC encoding {?=QCCCC} (16 bytes, passed in x4/x5 on arm64)
typedef struct {
    uint64_t length;
    uint8_t  type;   // 0 = JSON control message, 1 = Encoded video, 2 = App audio PCM
    uint8_t  pad1;
    uint8_t  pad2;
    uint8_t  pad3;
} VCamLocalSocketHead;

// Matches ObjC encoding {?=iiqqiiiiiiqi} (64 bytes)
typedef struct {
    int32_t dataLength;       // +0x00
    int32_t videoFrameType;   // +0x04: 1 = IDR/I-frame, 2 = SPS/PPS, 3 = P-frame, 4 = B-frame
    int64_t timestamp;        // +0x08: PTS in microseconds
    int64_t dts;              // +0x10: DTS in milliseconds
    int32_t reserved0;        // +0x18
    int32_t reserved1;        // +0x1C
    int32_t reserved2;        // +0x20
    int32_t reserved3;        // +0x24
    int32_t width;            // +0x28
    int32_t height;           // +0x2C
    int64_t sendTimeMs;       // +0x30: epoch time in ms
    int32_t codecType;        // +0x38: 1 = H.264 (AVC), 2 = HEVC
    int32_t pad;              // +0x3C
} VCamGameVideoHead;

// Matches ObjC encoding {?=iiiiiqi{AudioStreamBasicDescription=dIIIIIIII}} (80 bytes)
typedef struct {
    int32_t dataLength;       // +0x00
    int32_t sampleRate;       // +0x04
    int32_t channels;         // +0x08
    int32_t bitsPerChannel;   // +0x0C
    int32_t bytesPerSample;   // +0x10
    int32_t pad0;             // +0x14
    int64_t timestamp;        // +0x18: PTS in microseconds
    int32_t audioType;        // +0x20: 1 = App Audio
    int32_t pad1;             // +0x24
    AudioStreamBasicDescription asbd; // +0x28..+0x4F (40 bytes)
} VCamGameAudioHead;

_Static_assert(sizeof(VCamLocalSocketHead) == 16, "VCamLocalSocketHead must be 16 bytes");
_Static_assert(sizeof(VCamGameVideoHead) == 64, "VCamGameVideoHead must be 64 bytes");
_Static_assert(sizeof(VCamGameAudioHead) == 80, "VCamGameAudioHead must be 80 bytes");

// MARK: - Diagnostic File Logger (/tmp/vcam_game.log)

static void vcamGameLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    os_log_error(OS_LOG_DEFAULT, "[VCamGame] %{public}@", msg);

    static dispatch_queue_t logQ = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQ = dispatch_queue_create("com.virtualcam.gamelog", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(logQ, ^{
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"vcam_game.log"];
        NSString *line = [NSString stringWithFormat:@"%.3f %@\n", CFAbsoluteTimeGetCurrent(), msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            @try {
                [fh seekToEndOfFile];
                [fh writeData:data];
                [fh closeFile];
            } @catch (__unused NSException *ex) {}
        } else {
            [data writeToFile:path atomically:NO];
        }
    });
}

// MARK: - Monotonic Microsecond Clock

static uint64_t vcamNowUs(void) {
    static mach_timebase_info_data_t tb = {0, 0};
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&tb);
    });
    uint64_t t = mach_absolute_time();
    return (t * tb.numer) / (tb.denom * 1000ULL);
}

static int64_t vcamEpochMs(void) {
    return (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0 + 978307200000.0);
}

// MARK: - Annex-B NALU Helper

static size_t vcamFindStartCode(const uint8_t *buf, size_t len, size_t start, size_t *scLenOut) {
    for (size_t i = start; i + 3 <= len; i++) {
        if (buf[i] == 0 && buf[i + 1] == 0) {
            if (buf[i + 2] == 1) {
                if (scLenOut) *scLenOut = 3;
                return i;
            }
            if (i + 3 < len && buf[i + 2] == 0 && buf[i + 3] == 1) {
                if (scLenOut) *scLenOut = 4;
                return i;
            }
        }
    }
    return SIZE_MAX;
}

// MARK: - Bridge State

@interface VCamGameBridge ()
@property (atomic, readwrite) BOOL gameLiveActive;
@property (atomic, readwrite) uint64_t gameVideoSentCount;
@property (atomic, readwrite) uint64_t gameAudioSentCount;
@end

@implementation VCamGameBridge {
    dispatch_queue_t _pumpQueue;
    dispatch_source_t _audioTimer;

    __weak id _communicator;   // IESLiveMTRoomExtensionCommunicatorImpl
    __weak id _screenshotHub;  // IESLiveScreenshotHubImpl
    __weak id _pushStreamer;   // IESLiveScreencastPushStreamerImpl_Tiktok

    BOOL _streamReady;
    BOOL _paused;
    BOOL _sentFirstKeyframe;
    uint64_t _sessionStartUs;
    int64_t _lastVideoPtsUs;
    int64_t _lastAudioPtsUs;

    NSData *_cachedSPS;        // with 4-byte 00 00 00 01 start code
    NSData *_cachedPPS;        // with 4-byte 00 00 00 01 start code

    // Staging buffer for exact 960-sample (20ms @ 48kHz) mono->stereo PCM chunks
    int16_t _audioStage[960];
    NSUInteger _audioStageCount;
    uint64_t _lastRealAudioUs;
}

+ (instancetype)sharedBridge {
    static VCamGameBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCamGameBridge alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pumpQueue = dispatch_queue_create("com.virtualcam.gamebridge", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)_registerCommunicator:(id)comm {
    if (!comm) return;
    dispatch_async(_pumpQueue, ^{
        self->_communicator = comm;
    });
}

- (void)_registerScreenshotHub:(id)hub {
    if (!hub) return;
    dispatch_async(_pumpQueue, ^{
        self->_screenshotHub = hub;
    });
}

- (void)_registerPushStreamer:(id)streamer {
    if (!streamer) return;
    dispatch_async(_pumpQueue, ^{
        self->_pushStreamer = streamer;
    });
}

- (void)_logLiveCoreStatsLocked {
    id ps = _pushStreamer;
    if (!ps) return;
    @try {
        SEL sendCntSel = NSSelectorFromString(@"videoDataSendCount");
        SEL dropCntSel = NSSelectorFromString(@"videoDataDropCount");
        SEL audCntSel  = NSSelectorFromString(@"appAudioBufferCount");
        SEL audDropSel = NSSelectorFromString(@"appAudioBufferDropCount");
        SEL brSel      = NSSelectorFromString(@"bitrate");
        SEL fpsSel     = NSSelectorFromString(@"pushFPS");
        SEL protoSel   = NSSelectorFromString(@"pushProtocol");
        SEL extraSel   = NSSelectorFromString(@"livecoreExtraInfo");

        NSInteger vSend = [ps respondsToSelector:sendCntSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(ps, sendCntSel) : -1;
        NSInteger vDrop = [ps respondsToSelector:dropCntSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(ps, dropCntSel) : -1;
        NSInteger aSend = [ps respondsToSelector:audCntSel]  ? ((NSInteger (*)(id, SEL))objc_msgSend)(ps, audCntSel)  : -1;
        NSInteger aDrop = [ps respondsToSelector:audDropSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(ps, audDropSel) : -1;
        NSInteger br    = [ps respondsToSelector:brSel]      ? ((NSInteger (*)(id, SEL))objc_msgSend)(ps, brSel)      : -1;
        NSInteger fps   = [ps respondsToSelector:fpsSel]     ? ((NSInteger (*)(id, SEL))objc_msgSend)(ps, fpsSel)     : -1;
        id proto        = [ps respondsToSelector:protoSel]   ? ((id (*)(id, SEL))objc_msgSend)(ps, protoSel)          : @"";
        id extra        = [ps respondsToSelector:extraSel]   ? ((id (*)(id, SEL))objc_msgSend)(ps, extraSel)          : nil;

        vcamGameLog(@"[RTMP-STATS] vSend=%ld vDrop=%ld aSend=%ld aDrop=%ld br=%ld pushFPS=%ld proto=%@ extra=%@",
                    (long)vSend, (long)vDrop, (long)aSend, (long)aDrop, (long)br, (long)fps, proto ?: @"", extra ?: @"{}");
    } @catch (NSException *ex) {
        vcamGameLog(@"[RTMP-STATS] exception: %@", ex);
    }
}

- (void)_triggerSyntheticExtensionLaunchFromFragment:(id)startFragment {
    VCamServer *srv = [VCamServer sharedServer];
    if (srv.mode == VCamModePassthrough) {
        vcamGameLog(@"Skip synthetic launch: VCamModePassthrough");
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __block id comm = nil;
        dispatch_sync(self->_pumpQueue, ^{
            comm = self->_communicator;
        });
        if (!comm) {
            vcamGameLog(@"Synthetic launch aborted: communicator is nil");
            return;
        }

        SEL handleSel = NSSelectorFromString(@"handleListenMessageWithKey:messageInfo:");
        if ([comm respondsToSelector:handleSel]) {
            vcamGameLog(@"Injecting synthetic Extension Launched (key=1) into %@", NSStringFromClass([comm class]));
            ((void (*)(id, SEL, id, id))objc_msgSend)(comm, handleSel, @(1), nil);
        } else {
            vcamGameLog(@"Communicator does not respond to handleListenMessageWithKey:messageInfo:");
        }
    });
}

- (void)_startSessionWithReason:(NSString *)reason {
    dispatch_async(_pumpQueue, ^{
        self->_streamReady = YES;
        self->_paused = NO;
        self->_sentFirstKeyframe = NO;
        self->_sessionStartUs = vcamNowUs();
        self->_lastVideoPtsUs = 0;
        self->_lastAudioPtsUs = 0;
        self->_audioStageCount = 0;
        self->_lastRealAudioUs = 0;
        self.gameLiveActive = YES;
        self.gameVideoSentCount = 0;
        self.gameAudioSentCount = 0;
        vcamGameLog(@"Game LIVE pump STARTED (%@) comm=%@ hub=%@",
                    reason, self->_communicator ? @"YES" : @"NO", self->_screenshotHub ? @"YES" : @"NO");
        [self _startAudioTimerLocked];
    });
}

- (void)_stopSessionWithReason:(NSString *)reason {
    dispatch_async(_pumpQueue, ^{
        BOOL wasActive = self.gameLiveActive;
        self->_streamReady = NO;
        self->_paused = NO;
        self->_sentFirstKeyframe = NO;
        self.gameLiveActive = NO;
        [self _stopAudioTimerLocked];
        if (wasActive) {
            vcamGameLog(@"Game LIVE pump STOPPED (%@) videoSent=%llu audioSent=%llu",
                        reason, self.gameVideoSentCount, self.gameAudioSentCount);
        }
    });
}

- (void)_setPaused:(BOOL)paused {
    dispatch_async(_pumpQueue, ^{
        self->_paused = paused;
        if (!paused) {
            self->_sentFirstKeyframe = NO;
        }
        vcamGameLog(@"Game LIVE paused=%d", (int)paused);
    });
}

// MARK: - Deliver Packet to IESLiveMTRoomExtensionCommunicatorImpl

- (void)_deliverPacketDataLocked:(NSData *)pktData headType:(uint8_t)headType {
    id comm = _communicator;
    if (!comm || !pktData || pktData.length == 0) return;

    SEL recvSel = NSSelectorFromString(@"localSocket:didReceiveData:head:");
    if (![comm respondsToSelector:recvSel]) return;

    id sock = nil;
    SEL srvSockSel = NSSelectorFromString(@"serverSocket");
    if ([comm respondsToSelector:srvSockSel]) {
        sock = ((id (*)(id, SEL))objc_msgSend)(comm, srvSockSel);
    }
    if (!sock) {
        SEL srvSock2Sel = NSSelectorFromString(@"serverSocket2");
        if ([comm respondsToSelector:srvSock2Sel]) {
            sock = ((id (*)(id, SEL))objc_msgSend)(comm, srvSock2Sel);
        }
    }
    if (!sock) {
        sock = comm; // non-nil sentinel
    }

    VCamLocalSocketHead sh;
    sh.length = (uint64_t)pktData.length;
    sh.type   = headType;
    sh.pad1   = 0;
    sh.pad2   = 0;
    sh.pad3   = 0;

    ((void (*)(id, SEL, id, id, VCamLocalSocketHead))objc_msgSend)(comm, recvSel, sock, pktData, sh);
}

// MARK: - Video Pump (H.264 Annex-B -> 64B Header + Annex-B)

- (void)onH264AnnexB:(const uint8_t *)data
              length:(size_t)length
               flags:(uint8_t)flags
               ptsMs:(uint32_t)ptsMs {
    if (!data || length < 4) return;

    // Copy payload so we can inspect/forward asynchronously on _pumpQueue
    NSData *rawCopy = [NSData dataWithBytes:data length:length];

    dispatch_async(_pumpQueue, ^{
        const uint8_t *bytes = (const uint8_t *)rawCopy.bytes;
        size_t len = rawCopy.length;

        BOOL hasSPS = NO;
        BOOL hasPPS = NO;
        BOOL hasIDR = ((flags & VCAM_FLAG_KEYFRAME) != 0);
        BOOL hasSlice = NO;

        size_t pos = 0;
        while (pos < len) {
            size_t scLen = 0;
            size_t scPos = vcamFindStartCode(bytes, len, pos, &scLen);
            if (scPos == SIZE_MAX) break;
            size_t naluStart = scPos + scLen;
            size_t nextScLen = 0;
            size_t nextSc = vcamFindStartCode(bytes, len, naluStart, &nextScLen);
            size_t naluEnd = (nextSc == SIZE_MAX) ? len : nextSc;

            if (naluEnd > naluStart) {
                uint8_t nalType = bytes[naluStart] & 0x1F;
                if (nalType == 7) {
                    hasSPS = YES;
                    NSMutableData *d = [NSMutableData dataWithCapacity:4 + (naluEnd - naluStart)];
                    static const uint8_t sc4[4] = {0, 0, 0, 1};
                    [d appendBytes:sc4 length:4];
                    [d appendBytes:bytes + naluStart length:(naluEnd - naluStart)];
                    self->_cachedSPS = d;
                } else if (nalType == 8) {
                    hasPPS = YES;
                    NSMutableData *d = [NSMutableData dataWithCapacity:4 + (naluEnd - naluStart)];
                    static const uint8_t sc4[4] = {0, 0, 0, 1};
                    [d appendBytes:sc4 length:4];
                    [d appendBytes:bytes + naluStart length:(naluEnd - naluStart)];
                    self->_cachedPPS = d;
                } else if (nalType == 5) {
                    hasIDR = YES;
                    hasSlice = YES;
                } else if (nalType == 1) {
                    hasSlice = YES;
                }
            }
            pos = naluEnd;
        }

        if (!self->_streamReady || self->_paused || !self->_communicator) {
            return;
        }
        if ([VCamServer sharedServer].mode != VCamModeStream) {
            return;
        }
        if (!hasSlice) {
            return;
        }

        if (!self->_sentFirstKeyframe) {
            if (!hasIDR) {
                return; // Wait for first IDR keyframe
            }
            self->_sentFirstKeyframe = YES;
            vcamGameLog(@"Pushing FIRST IDR keyframe to Game LIVE (len=%zu hasSPS=%d hasPPS=%d)",
                        len, (int)hasSPS, (int)hasPPS);
        }

        // Build final H.264 payload (prepend cached SPS/PPS on IDR if missing)
        NSMutableData *h264Payload = nil;
        if (hasIDR && (!hasSPS || !hasPPS) && self->_cachedSPS && self->_cachedPPS) {
            h264Payload = [NSMutableData dataWithCapacity:self->_cachedSPS.length + self->_cachedPPS.length + len];
            if (!hasSPS) [h264Payload appendData:self->_cachedSPS];
            if (!hasPPS) [h264Payload appendData:self->_cachedPPS];
            [h264Payload appendData:rawCopy];
        }

        const void *vBytes = h264Payload ? h264Payload.bytes : rawCopy.bytes;
        size_t vLen = h264Payload ? h264Payload.length : rawCopy.length;

        int64_t nowUs = (int64_t)(vcamNowUs() - self->_sessionStartUs);
        if (nowUs <= self->_lastVideoPtsUs) {
            nowUs = self->_lastVideoPtsUs + 1000;
        }
        self->_lastVideoPtsUs = nowUs;

        VCamVideoDecoder *dec = [VCamVideoDecoder sharedDecoder];
        int32_t w = (dec.videoWidth > 0) ? (int32_t)dec.videoWidth : 1280;
        int32_t h = (dec.videoHeight > 0) ? (int32_t)dec.videoHeight : 720;

        VCamGameVideoHead vh;
        memset(&vh, 0, sizeof(vh));
        vh.dataLength     = (int32_t)vLen;
        vh.videoFrameType = hasIDR ? 1 : 3;  // 1 = IDR/I-frame, 3 = P-frame (verified from TTLSLiveStreamSessionNative)
        vh.timestamp      = nowUs;           // microseconds
        vh.dts            = nowUs / 1000;    // milliseconds (multiplied by 1000 inside LiveCore)
        vh.width          = w;
        vh.height         = h;
        vh.sendTimeMs     = vcamEpochMs();
        vh.codecType      = 1;               // 1 = H.264 (AVC)

        NSMutableData *pkt = [NSMutableData dataWithCapacity:sizeof(vh) + vLen];
        [pkt appendBytes:&vh length:sizeof(vh)];
        [pkt appendBytes:vBytes length:vLen];

        [self _deliverPacketDataLocked:pkt headType:1];

        uint64_t cnt = ++self.gameVideoSentCount;
        if (cnt == 1 || cnt % 150 == 0) {
            vcamGameLog(@"Game Video sent #%llu (%dx%d idr=%d bytes=%zu ptsUs=%lld)",
                        cnt, w, h, (int)hasIDR, vLen, nowUs);
            if (cnt % 150 == 0) {
                [self _logLiveCoreStatsLocked];
            }
        }
    });
}

// MARK: - Audio Pump (Direct PC PCM -> 20ms Stereo 48kHz -> 80B Header + PCM)

- (void)_sendStereoPCMChunkLocked:(const int16_t *)stereoBuf frameCount:(NSUInteger)frameCount isRealAudio:(BOOL)isRealAudio {
    if (!_streamReady || _paused || !_communicator) return;

    const int32_t channels = 2;
    const size_t pcmBytes = frameCount * (size_t)channels * sizeof(int16_t);
    const int64_t chunkDurUs = (int64_t)((frameCount * 1000000ULL) / 48000ULL); // 20000 us for 960 frames

    int64_t nowUs = (int64_t)(vcamNowUs() - _sessionStartUs);
    int64_t ptsUs;
    if (_lastAudioPtsUs == 0 || llabs(nowUs - (_lastAudioPtsUs + chunkDurUs)) > 200000) {
        ptsUs = nowUs;
    } else {
        ptsUs = _lastAudioPtsUs + chunkDurUs;
    }
    if (ptsUs <= _lastAudioPtsUs) {
        ptsUs = _lastAudioPtsUs + chunkDurUs;
    }
    _lastAudioPtsUs = ptsUs;

    VCamGameAudioHead ah;
    memset(&ah, 0, sizeof(ah));
    ah.dataLength     = (int32_t)pcmBytes;
    ah.sampleRate     = 48000;
    ah.channels       = channels;
    ah.bitsPerChannel = 16;
    ah.bytesPerSample = 2;
    ah.timestamp      = ptsUs;
    ah.audioType      = 1; // App Audio

    ah.asbd.mSampleRate       = 48000.0;
    ah.asbd.mFormatID         = kAudioFormatLinearPCM;
    ah.asbd.mFormatFlags      = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsPacked;
    ah.asbd.mBytesPerPacket   = (UInt32)(channels * 2);
    ah.asbd.mFramesPerPacket  = 1;
    ah.asbd.mBytesPerFrame    = (UInt32)(channels * 2);
    ah.asbd.mChannelsPerFrame = (UInt32)channels;
    ah.asbd.mBitsPerChannel   = 16;

    NSMutableData *pkt = [NSMutableData dataWithCapacity:sizeof(ah) + pcmBytes];
    [pkt appendBytes:&ah length:sizeof(ah)];
    [pkt appendBytes:stereoBuf length:pcmBytes];

    [self _deliverPacketDataLocked:pkt headType:2];

    uint64_t cnt = ++self.gameAudioSentCount;
    if (cnt == 1 || cnt % 250 == 0) {
        vcamGameLog(@"Game Audio sent #%llu (bytes=%zu real=%d ptsUs=%lld)",
                    cnt, pcmBytes, (int)isRealAudio, ptsUs);
    }
}

- (void)onAudioPCM:(const int16_t *)monoSamples
             count:(NSUInteger)sampleCount
             ptsMs:(uint32_t)ptsMs {
    if (!monoSamples || sampleCount == 0) return;
    if (!self.gameLiveActive) return;

    NSData *pcmCopy = [NSData dataWithBytes:monoSamples length:sampleCount * sizeof(int16_t)];

    dispatch_async(_pumpQueue, ^{
        if (!self->_streamReady || self->_paused || !self->_communicator) return;
        VCamServer *srv = [VCamServer sharedServer];
        if (!srv.audioEnabled || srv.mode == VCamModePassthrough) return;

        self->_lastRealAudioUs = vcamNowUs();

        const int16_t *src = (const int16_t *)pcmCopy.bytes;
        NSUInteger remaining = pcmCopy.length / sizeof(int16_t);
        NSUInteger offset = 0;

        enum { kChunkFrames = 960 };
        int16_t stereoBuf[kChunkFrames * 2];

        while (remaining > 0) {
            NSUInteger need = kChunkFrames - self->_audioStageCount;
            NSUInteger take = (remaining < need) ? remaining : need;
            memcpy(self->_audioStage + self->_audioStageCount, src + offset, take * sizeof(int16_t));
            self->_audioStageCount += take;
            offset += take;
            remaining -= take;

            if (self->_audioStageCount == kChunkFrames) {
                // TikTok pushAudioDataWithOpt:head: unconditionally byte-swaps every 16-bit sample
                // (ReplayKit RPSampleBufferTypeAudioApp delivers Big-Endian s16be PCM).
                for (NSUInteger i = 0; i < kChunkFrames; i++) {
                    int16_t s = (int16_t)OSSwapHostToBigInt16((uint16_t)self->_audioStage[i]);
                    stereoBuf[i * 2]     = s;
                    stereoBuf[i * 2 + 1] = s;
                }
                self->_audioStageCount = 0;
                [self _sendStereoPCMChunkLocked:stereoBuf frameCount:kChunkFrames isRealAudio:YES];
            }
        }
    });
}

// Lightweight silence keepalive ONLY when PC audio is idle (> 250ms without real PCM)
- (void)_startAudioTimerLocked {
    [self _stopAudioTimerLocked];

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _pumpQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)),
                              (uint64_t)(20 * NSEC_PER_MSEC),
                              (uint64_t)(2 * NSEC_PER_MSEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf _pumpSilenceIfIdleLocked];
    });
    _audioTimer = timer;
    dispatch_resume(timer);
}

- (void)_stopAudioTimerLocked {
    if (_audioTimer) {
        dispatch_source_cancel(_audioTimer);
        _audioTimer = nil;
    }
}

- (void)_pumpSilenceIfIdleLocked {
    if (!_streamReady || _paused || !_communicator) return;

    VCamServer *srv = [VCamServer sharedServer];
    if (srv.mode == VCamModePassthrough) return;

    // If real PC PCM arrived within the last 250ms, do NOT inject silence!
    uint64_t now = vcamNowUs();
    if (_lastRealAudioUs > 0 && (now - _lastRealAudioUs) < 250000ULL) {
        return;
    }

    enum { kChunkFrames = 960 };
    int16_t silence[kChunkFrames * 2];
    memset(silence, 0, sizeof(silence));
    [self _sendStereoPCMChunkLocked:silence frameCount:kChunkFrames isRealAudio:NO];
}

// MARK: - ObjC Swizzles

static BOOL (*orig_commSetup)(id, SEL) = NULL;
static void (*orig_commListenClient)(id, SEL) = NULL;
static void (*orig_commCloseConnect)(id, SEL) = NULL;
static void (*orig_commPassMessage)(id, SEL, id, NSInteger) = NULL;

static void (*orig_startFragPresent)(id, SEL, id, id) = NULL;

static void (*orig_hubListenStreamData)(id, SEL) = NULL;
static void (*orig_hubStartLiveSession)(id, SEL) = NULL;
static void (*orig_hubStopLive)(id, SEL) = NULL;
static void (*orig_hubPauseLive)(id, SEL) = NULL;
static void (*orig_hubResumeLive)(id, SEL) = NULL;

static BOOL hooked_commSetup(id self, SEL _cmd) {
    BOOL res = orig_commSetup ? orig_commSetup(self, _cmd) : YES;
    vcamGameLog(@"IESLiveMTRoomExtensionCommunicatorImpl.setup -> %d (%p)", (int)res, (__bridge void *)self);
    [[VCamGameBridge sharedBridge] _registerCommunicator:self];
    return res;
}

static void hooked_commListenClient(id self, SEL _cmd) {
    vcamGameLog(@"IESLiveMTRoomExtensionCommunicatorImpl.listenClientConnection (%p)", (__bridge void *)self);
    [[VCamGameBridge sharedBridge] _registerCommunicator:self];
    if (orig_commListenClient) orig_commListenClient(self, _cmd);
}

static void hooked_commCloseConnect(id self, SEL _cmd) {
    vcamGameLog(@"IESLiveMTRoomExtensionCommunicatorImpl.closeConnect (%p)", (__bridge void *)self);
    [[VCamGameBridge sharedBridge] _stopSessionWithReason:@"comm.closeConnect"];
    if (orig_commCloseConnect) orig_commCloseConnect(self, _cmd);
}

static void hooked_commPassMessage(id self, SEL _cmd, id msg, NSInteger key) {
    if (key != 18) { // Skip 1Hz heartbeat spam (key=18)
        vcamGameLog(@"IESLiveMTRoomExtensionCommunicatorImpl.passMessage key=%ld msg=%@", (long)key, msg);
    }
    if (orig_commPassMessage) orig_commPassMessage(self, _cmd, msg, key);
}

static void hooked_startFragPresent(id self, SEL _cmd, id room, id handler) {
    vcamGameLog(@"IESLiveMTScreenshotStartFragment.presentScreenshotStartWithRoom: (%p)", (__bridge void *)self);
    if (orig_startFragPresent) orig_startFragPresent(self, _cmd, room, handler);
    [[VCamGameBridge sharedBridge] _triggerSyntheticExtensionLaunchFromFragment:self];
}

static void hooked_hubListenStreamData(id self, SEL _cmd) {
    vcamGameLog(@"IESLiveScreenshotHubImpl.listenStreamData (%p)", (__bridge void *)self);
    [[VCamGameBridge sharedBridge] _registerScreenshotHub:self];
    if (orig_hubListenStreamData) orig_hubListenStreamData(self, _cmd);
    // Also grab communicator from hub in case setup happened earlier
    SEL commSel = NSSelectorFromString(@"extensionCommunicator");
    if ([self respondsToSelector:commSel]) {
        id comm = ((id (*)(id, SEL))objc_msgSend)(self, commSel);
        if (comm) [[VCamGameBridge sharedBridge] _registerCommunicator:comm];
    }
    [[VCamGameBridge sharedBridge] _startSessionWithReason:@"hub.listenStreamData"];
}

static void hooked_hubStartLiveSession(id self, SEL _cmd) {
    vcamGameLog(@"IESLiveScreenshotHubImpl.startLiveSession (%p)", (__bridge void *)self);
    [[VCamGameBridge sharedBridge] _registerScreenshotHub:self];
    if (orig_hubStartLiveSession) orig_hubStartLiveSession(self, _cmd);
    SEL commSel = NSSelectorFromString(@"extensionCommunicator");
    if ([self respondsToSelector:commSel]) {
        id comm = ((id (*)(id, SEL))objc_msgSend)(self, commSel);
        if (comm) [[VCamGameBridge sharedBridge] _registerCommunicator:comm];
    }
    [[VCamGameBridge sharedBridge] _startSessionWithReason:@"hub.startLiveSession"];
}

static void hooked_hubStopLive(id self, SEL _cmd) {
    vcamGameLog(@"IESLiveScreenshotHubImpl.stopLive (%p)", (__bridge void *)self);
    [[VCamGameBridge sharedBridge] _stopSessionWithReason:@"hub.stopLive"];
    if (orig_hubStopLive) orig_hubStopLive(self, _cmd);
}

static void hooked_hubPauseLive(id self, SEL _cmd) {
    [[VCamGameBridge sharedBridge] _setPaused:YES];
    if (orig_hubPauseLive) orig_hubPauseLive(self, _cmd);
}

static void hooked_hubResumeLive(id self, SEL _cmd) {
    [[VCamGameBridge sharedBridge] _setPaused:NO];
    if (orig_hubResumeLive) orig_hubResumeLive(self, _cmd);
}

// MARK: - Mobile Gaming 1080p Unlock Hooks

static BOOL gGameSelected1080p = NO;

static id vcamCreateGame1080DefinitionModel(void) {
    Class cls = NSClassFromString(@"GBLDefinitionModel");
    if (!cls) return nil;
    id m = [[cls alloc] init];
    SEL setName = NSSelectorFromString(@"setName:");
    SEL setKey = NSSelectorFromString(@"setKey:");
    SEL setFakeName = NSSelectorFromString(@"setFakeName:");
    SEL setFakeKey = NSSelectorFromString(@"setFakeKey:");
    SEL setDesc = NSSelectorFromString(@"setDesc:");
    if ([m respondsToSelector:setName]) ((void (*)(id, SEL, id))objc_msgSend)(m, setName, @"1080p");
    if ([m respondsToSelector:setKey]) ((void (*)(id, SEL, id))objc_msgSend)(m, setKey, @"uhd");
    if ([m respondsToSelector:setFakeName]) ((void (*)(id, SEL, id))objc_msgSend)(m, setFakeName, @"1080p");
    if ([m respondsToSelector:setFakeKey]) ((void (*)(id, SEL, id))objc_msgSend)(m, setFakeKey, @"uhd");
    if ([m respondsToSelector:setDesc]) ((void (*)(id, SEL, id))objc_msgSend)(m, setDesc, @"Ultra HD quality. Requires 6.0mbps upload speed.");
    return m;
}

static BOOL gLoggedHas1080Once = NO;

static NSArray *vcamEnsureGame1080InDefinitions(NSArray *list, const char *tag) {
    if (![list isKindOfClass:[NSArray class]]) return list;
    SEL nameSel = NSSelectorFromString(@"name");
    SEL keySel = NSSelectorFromString(@"key");
    BOOL has1080 = NO;
    NSMutableArray *desc = [NSMutableArray array];
    for (id item in list) {
        NSString *n = [item respondsToSelector:nameSel] ? ((id (*)(id, SEL))objc_msgSend)(item, nameSel) : @"";
        NSString *k = [item respondsToSelector:keySel] ? ((id (*)(id, SEL))objc_msgSend)(item, keySel) : @"";
        [desc addObject:[NSString stringWithFormat:@"%@(%@)", n ?: @"", k ?: @""]];
        if ([n isKindOfClass:[NSString class]] && [n containsString:@"1080"]) {
            has1080 = YES;
        }
    }
    if (has1080) {
        if (!gLoggedHas1080Once) {
            gLoggedHas1080Once = YES;
            vcamGameLog(@"%s already has 1080p: [%@]", tag, [desc componentsJoinedByString:@", "]);
        }
        return list;
    }
    id m1080 = vcamCreateGame1080DefinitionModel();
    if (!m1080) return list;
    NSMutableArray *mut = [list mutableCopy];
    [mut insertObject:m1080 atIndex:0];
    vcamGameLog(@"%s injected 1080p (orig=[%@]) -> count=%lu", tag, [desc componentsJoinedByString:@", "], (unsigned long)mut.count);
    return mut;
}

static NSArray *(*orig_prepSupportedDefinitions)(id, SEL) = NULL;
static NSArray *hooked_prepSupportedDefinitions(id self, SEL _cmd) {
    NSArray *list = orig_prepSupportedDefinitions ? orig_prepSupportedDefinitions(self, _cmd) : nil;
    return vcamEnsureGame1080InDefinitions(list, "GBLPreparationDefinitionPanelViewModel.supportedDefinitions");
}

static NSArray *(*orig_speedMgrRequestDefData)(id, SEL) = NULL;
static NSArray *hooked_speedMgrRequestDefData(id self, SEL _cmd) {
    NSArray *list = orig_speedMgrRequestDefData ? orig_speedMgrRequestDefData(self, _cmd) : nil;
    return vcamEnsureGame1080InDefinitions(list, "GBLGameSpeedTestManager.requestStreamDefinitionData");
}

static BOOL gLoggedQualitiesOnce = NO;

static id vcamCloneQualityAs1080(id templateObj) {
    if (!templateObj) return nil;
    id q = nil;
    if ([templateObj conformsToProtocol:@protocol(NSCopying)]) {
        @try {
            q = [templateObj copy];
        } @catch (__unused NSException *ex) {
            q = nil;
        }
    }
    if (!q) {
        q = [[[templateObj class] alloc] init];
    }
    if (!q) return nil;

    @try {
        SEL setName = NSSelectorFromString(@"setName:");
        SEL setSdkKey = NSSelectorFromString(@"setSdkKey:");
        SEL setKey = NSSelectorFromString(@"setKey:");
        SEL setFakeName = NSSelectorFromString(@"setFakeName:");
        SEL setFakeKey = NSSelectorFromString(@"setFakeKey:");
        SEL setDesc = NSSelectorFromString(@"setDesc:");

        if ([q respondsToSelector:setName]) ((void (*)(id, SEL, id))objc_msgSend)(q, setName, @"1080p");
        if ([q respondsToSelector:setSdkKey]) ((void (*)(id, SEL, id))objc_msgSend)(q, setSdkKey, @"uhd");
        if ([q respondsToSelector:setKey]) ((void (*)(id, SEL, id))objc_msgSend)(q, setKey, @"uhd");
        if ([q respondsToSelector:setFakeName]) ((void (*)(id, SEL, id))objc_msgSend)(q, setFakeName, @"1080p");
        if ([q respondsToSelector:setFakeKey]) ((void (*)(id, SEL, id))objc_msgSend)(q, setFakeKey, @"uhd");
        if ([q respondsToSelector:setDesc]) {
            ((void (*)(id, SEL, id))objc_msgSend)(q, setDesc, @"Ultra HD quality. Requires 6.0mbps upload speed.");
        }

        // Also upgrade GPBMessage width/height/bitrate properties if present
        SEL getW = NSSelectorFromString(@"width");
        SEL getH = NSSelectorFromString(@"height");
        SEL setW = NSSelectorFromString(@"setWidth:");
        SEL setH = NSSelectorFromString(@"setHeight:");
        if ([q respondsToSelector:getW] && [q respondsToSelector:getH] &&
            [q respondsToSelector:setW] && [q respondsToSelector:setH]) {
            int64_t cw = ((int64_t (*)(id, SEL))objc_msgSend)(q, getW);
            int64_t ch = ((int64_t (*)(id, SEL))objc_msgSend)(q, getH);
            BOOL landscape = (cw > ch);
            ((void (*)(id, SEL, int64_t))objc_msgSend)(q, setW, landscape ? 1920 : 1080);
            ((void (*)(id, SEL, int64_t))objc_msgSend)(q, setH, landscape ? 1080 : 1920);
        }
        SEL getDefBr = NSSelectorFromString(@"defaultBitrate");
        SEL setDefBr = NSSelectorFromString(@"setDefaultBitrate:");
        SEL setMaxBr = NSSelectorFromString(@"setMaxBitrate:");
        SEL setMinBr = NSSelectorFromString(@"setMinBitrate:");
        if ([q respondsToSelector:getDefBr] && [q respondsToSelector:setDefBr]) {
            int64_t curBr = ((int64_t (*)(id, SEL))objc_msgSend)(q, getDefBr);
            BOOL isBps = (curBr >= 50000);
            ((void (*)(id, SEL, int64_t))objc_msgSend)(q, setDefBr, isBps ? 6000000 : 6000);
            if ([q respondsToSelector:setMaxBr]) ((void (*)(id, SEL, int64_t))objc_msgSend)(q, setMaxBr, isBps ? 8000000 : 8000);
            if ([q respondsToSelector:setMinBr]) ((void (*)(id, SEL, int64_t))objc_msgSend)(q, setMinBr, isBps ? 3000000 : 3000);
        }
    } @catch (NSException *ex) {
        vcamGameLog(@"vcamCloneQualityAs1080 exception: %@", ex);
    }
    return q;
}

static NSArray *(*orig_speedMgrQualitiesInStream)(id, SEL, id) = NULL;
static NSArray *hooked_speedMgrQualitiesInStream(id self, SEL _cmd, id stream) {
    NSArray *list = orig_speedMgrQualitiesInStream ? orig_speedMgrQualitiesInStream(self, _cmd, stream) : nil;
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) return list;

    SEL nameSel = NSSelectorFromString(@"name");
    SEL sdkKeySel = NSSelectorFromString(@"sdkKey");
    BOOL has1080 = NO;
    NSMutableArray *desc = [NSMutableArray array];
    for (id item in list) {
        NSString *n = [item respondsToSelector:nameSel] ? ((id (*)(id, SEL))objc_msgSend)(item, nameSel) : @"";
        NSString *sk = [item respondsToSelector:sdkKeySel] ? ((id (*)(id, SEL))objc_msgSend)(item, sdkKeySel) : @"";
        [desc addObject:[NSString stringWithFormat:@"%@(%@)", n ?: @"", sk ?: @""]];
        if ([n isKindOfClass:[NSString class]] && [n containsString:@"1080"]) {
            has1080 = YES;
        }
    }
    if (has1080) return list;

    id q1080 = vcamCloneQualityAs1080(list.firstObject);
    if (!q1080) return list;

    NSMutableArray *mut = [list mutableCopy];
    [mut insertObject:q1080 atIndex:0];
    if (!gLoggedQualitiesOnce) {
        gLoggedQualitiesOnce = YES;
        vcamGameLog(@"qualitiesInStream cloned %@ as 1080p(uhd) (orig=[%@]) -> count=%lu",
                    NSStringFromClass([list.firstObject class]),
                    [desc componentsJoinedByString:@", "],
                    (unsigned long)mut.count);
    }
    return mut;
}

static NSArray *(*orig_prepStageRequestDefData)(id, SEL) = NULL;
static NSArray *hooked_prepStageRequestDefData(id self, SEL _cmd) {
    NSArray *list = orig_prepStageRequestDefData ? orig_prepStageRequestDefData(self, _cmd) : nil;
    return vcamEnsureGame1080InDefinitions(list, "GBLPreparationStageDefinitionManagerServiceImp.requestStreamDefinitionData");
}

static void (*orig_defPanelSetDatas)(id, SEL, NSArray *) = NULL;
static void hooked_defPanelSetDatas(id self, SEL _cmd, NSArray *datas) {
    if ([datas isKindOfClass:[NSArray class]] && datas.count > 0) {
        SEL defModelSel = NSSelectorFromString(@"definitionModel");
        SEL nameSel = NSSelectorFromString(@"name");
        BOOL has1080 = NO;
        BOOL blackTheme = NO;
        NSMutableArray *desc = [NSMutableArray array];
        for (id cell in datas) {
            id dm = [cell respondsToSelector:defModelSel] ? ((id (*)(id, SEL))objc_msgSend)(cell, defModelSel) : cell;
            NSString *n = (dm && [dm respondsToSelector:nameSel]) ? ((id (*)(id, SEL))objc_msgSend)(dm, nameSel) : @"";
            [desc addObject:[NSString stringWithFormat:@"%@(%@)", NSStringFromClass([cell class]), n ?: @""]];
            if ([n isKindOfClass:[NSString class]] && [n containsString:@"1080"]) {
                has1080 = YES;
            }
        }
        SEL btSel = NSSelectorFromString(@"blackTheme");
        if ([datas.firstObject respondsToSelector:btSel]) {
            blackTheme = ((BOOL (*)(id, SEL))objc_msgSend)(datas.firstObject, btSel);
        }
        if (!has1080) {
            Class cellCls = NSClassFromString(@"GBLDefinitionListCellModel");
            id m1080 = vcamCreateGame1080DefinitionModel();
            if (cellCls && m1080 && [datas.firstObject isKindOfClass:cellCls]) {
                id cell1080 = [[cellCls alloc] init];
                SEL setDm = NSSelectorFromString(@"setDefinitionModel:");
                SEL setBt = NSSelectorFromString(@"setBlackTheme:");
                if ([cell1080 respondsToSelector:setDm]) ((void (*)(id, SEL, id))objc_msgSend)(cell1080, setDm, m1080);
                if ([cell1080 respondsToSelector:setBt]) ((void (*)(id, SEL, BOOL))objc_msgSend)(cell1080, setBt, blackTheme);
                NSMutableArray *mut = [datas mutableCopy];
                [mut insertObject:cell1080 atIndex:0];
                vcamGameLog(@"GBLDefinitionPanelViewModel.setDatas injected 1080p cell (orig=[%@]) -> count=%lu",
                            [desc componentsJoinedByString:@", "], (unsigned long)mut.count);
                if (orig_defPanelSetDatas) orig_defPanelSetDatas(self, _cmd, mut);
                return;
            }
        } else {
            vcamGameLog(@"GBLDefinitionPanelViewModel.setDatas already has 1080p: [%@]", [desc componentsJoinedByString:@", "]);
        }
    }
    if (orig_defPanelSetDatas) orig_defPanelSetDatas(self, _cmd, datas);
}

static void (*orig_defPanelOnSelectedModel)(id, SEL, id) = NULL;
static void hooked_defPanelOnSelectedModel(id self, SEL _cmd, id model) {
    SEL nameSel = NSSelectorFromString(@"name");
    SEL keySel = NSSelectorFromString(@"key");
    NSString *n = (model && [model respondsToSelector:nameSel]) ? ((id (*)(id, SEL))objc_msgSend)(model, nameSel) : @"";
    NSString *k = (model && [model respondsToSelector:keySel]) ? ((id (*)(id, SEL))objc_msgSend)(model, keySel) : @"";
    BOOL is1080 = ([n isKindOfClass:[NSString class]] && [n containsString:@"1080"]) ||
                  ([k isKindOfClass:[NSString class]] && [k containsString:@"uhd"]);
    gGameSelected1080p = is1080;
    [[NSUserDefaults standardUserDefaults] setBool:is1080 forKey:@"vcam_game_1080p_selected"];
    vcamGameLog(@"GBLDefinitionPanelViewModel.onSelectedModel: name=%@ key=%@ -> is1080=%d", n, k, (int)is1080);
    if (orig_defPanelOnSelectedModel) orig_defPanelOnSelectedModel(self, _cmd, model);
}

static void (*orig_prepOnSelectedModel)(id, SEL, id) = NULL;
static void hooked_prepOnSelectedModel(id self, SEL _cmd, id model) {
    SEL nameSel = NSSelectorFromString(@"name");
    SEL keySel = NSSelectorFromString(@"key");
    NSString *n = (model && [model respondsToSelector:nameSel]) ? ((id (*)(id, SEL))objc_msgSend)(model, nameSel) : @"";
    NSString *k = (model && [model respondsToSelector:keySel]) ? ((id (*)(id, SEL))objc_msgSend)(model, keySel) : @"";
    BOOL is1080 = ([n isKindOfClass:[NSString class]] && [n containsString:@"1080"]) ||
                  ([k isKindOfClass:[NSString class]] && [k containsString:@"uhd"]);
    gGameSelected1080p = is1080;
    [[NSUserDefaults standardUserDefaults] setBool:is1080 forKey:@"vcam_game_1080p_selected"];
    vcamGameLog(@"GBLPreparationDefinitionPanelViewModel.onSelectedModel: name=%@ key=%@ -> is1080=%d", n, k, (int)is1080);
    if (orig_prepOnSelectedModel) orig_prepOnSelectedModel(self, _cmd, model);
}

static void vcamPatchSdkParamsDict(NSMutableDictionary *dict, int targetW, int targetH) {
    if (![dict isKindOfClass:[NSMutableDictionary class]]) return;

    if (dict[@"width"] && dict[@"height"]) {
        dict[@"width"] = @(targetW);
        dict[@"height"] = @(targetH);
    }
    if (dict[@"cap_width"] && dict[@"cap_height"]) {
        dict[@"cap_width"] = @(targetW);
        dict[@"cap_height"] = @(targetH);
    }
    if (dict[@"defaultBitrate"]) {
        long long cur = [dict[@"defaultBitrate"] longLongValue];
        BOOL isBps = (cur >= 50000);
        dict[@"defaultBitrate"] = isBps ? @(6000000) : @(6000);
    }
    if (dict[@"maxBitrate"]) {
        long long cur = [dict[@"maxBitrate"] longLongValue];
        BOOL isBps = (cur >= 50000);
        dict[@"maxBitrate"] = isBps ? @(8000000) : @(8000);
    }
    if (dict[@"minBitrate"]) {
        long long cur = [dict[@"minBitrate"] longLongValue];
        BOOL isBps = (cur >= 50000);
        dict[@"minBitrate"] = isBps ? @(3000000) : @(3000);
    }
    if (dict[@"PushBase"] && [dict[@"PushBase"] isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *pb = [dict[@"PushBase"] mutableCopy];
        vcamPatchSdkParamsDict(pb, targetW, targetH);
        dict[@"PushBase"] = pb;
    }
}

static void vcamUpgradeScreenshotStreamConfigIfNeeded(id cfg, const char *tag) {
    if (!cfg) return;

    VCamVideoDecoder *dec = [VCamVideoDecoder sharedDecoder];
    BOOL want1080 = gGameSelected1080p ||
                    [[NSUserDefaults standardUserDefaults] boolForKey:@"vcam_game_1080p_selected"] ||
                    (dec.videoWidth >= 1080 || dec.videoHeight >= 1080);

    SEL getSizeSel = NSSelectorFromString(@"standardOutputSize");
    SEL setSizeSel = NSSelectorFromString(@"setStandardOutputSize:");
    SEL getDefBrSel = NSSelectorFromString(@"defaultBitrate");
    SEL setDefBrSel = NSSelectorFromString(@"setDefaultBitrate:");
    SEL setMaxBrSel = NSSelectorFromString(@"setMaxBitrate:");
    SEL setMinBrSel = NSSelectorFromString(@"setMinBitrate:");
    SEL getSdkSel = NSSelectorFromString(@"rtmpPushSdkParams");
    SEL setSdkSel = NSSelectorFromString(@"setRtmpPushSdkParams:");

    CGSize curSize = CGSizeZero;
    if ([cfg respondsToSelector:getSizeSel]) {
        curSize = ((CGSize (*)(id, SEL))objc_msgSend)(cfg, getSizeSel);
    }
    NSUInteger curDefBr = [cfg respondsToSelector:getDefBrSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(cfg, getDefBrSel) : 0;

    if (!want1080) {
        vcamGameLog(@"%s kept original: %.0fx%.0f defBr=%lu", tag, curSize.width, curSize.height, (unsigned long)curDefBr);
        return;
    }

    // Preserve landscape vs portrait orientation (prefer incoming stream aspect if known)
    BOOL isLandscape = (curSize.width > curSize.height);
    if (dec.videoWidth > 0 && dec.videoHeight > 0) {
        isLandscape = (dec.videoWidth > dec.videoHeight);
    }
    int targetW = isLandscape ? 1920 : 1080;
    int targetH = isLandscape ? 1080 : 1920;

    if ([cfg respondsToSelector:setSizeSel]) {
        ((void (*)(id, SEL, CGSize))objc_msgSend)(cfg, setSizeSel, CGSizeMake(targetW, targetH));
    }

    BOOL isBps = (curDefBr >= 50000 || curDefBr == 0);
    NSUInteger newDef = isBps ? 6000000 : 6000;
    NSUInteger newMax = isBps ? 8000000 : 8000;
    NSUInteger newMin = isBps ? 3000000 : 3000;
    if ([cfg respondsToSelector:setDefBrSel]) ((void (*)(id, SEL, NSUInteger))objc_msgSend)(cfg, setDefBrSel, newDef);
    if ([cfg respondsToSelector:setMaxBrSel]) ((void (*)(id, SEL, NSUInteger))objc_msgSend)(cfg, setMaxBrSel, newMax);
    if ([cfg respondsToSelector:setMinBrSel]) ((void (*)(id, SEL, NSUInteger))objc_msgSend)(cfg, setMinBrSel, newMin);

    if ([cfg respondsToSelector:getSdkSel] && [cfg respondsToSelector:setSdkSel]) {
        id sdkParams = ((id (*)(id, SEL))objc_msgSend)(cfg, getSdkSel);
        vcamGameLog(@"%s RAW rtmpPushSdkParams (class=%@): %@", tag, sdkParams ? NSStringFromClass([sdkParams class]) : @"nil", sdkParams);
        if ([sdkParams isKindOfClass:[NSString class]]) {
            NSData *d = [(NSString *)sdkParams dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = d ? [NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:nil] : nil;
            if ([parsed isKindOfClass:[NSMutableDictionary class]]) {
                vcamPatchSdkParamsDict(parsed, targetW, targetH);
                NSData *outData = [NSJSONSerialization dataWithJSONObject:parsed options:0 error:nil];
                NSString *outStr = outData ? [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] : nil;
                if (outStr) {
                    ((void (*)(id, SEL, id))objc_msgSend)(cfg, setSdkSel, outStr);
                    vcamGameLog(@"%s PATCHED rtmpPushSdkParams: %@", tag, outStr);
                }
            }
        } else if ([sdkParams isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *mut = [(NSDictionary *)sdkParams mutableCopy];
            vcamPatchSdkParamsDict(mut, targetW, targetH);
            ((void (*)(id, SEL, id))objc_msgSend)(cfg, setSdkSel, mut);
            vcamGameLog(@"%s PATCHED rtmpPushSdkParams(dict): %@", tag, mut);
        }
    }

    vcamGameLog(@"%s UPGRADED to 1080p: %.0fx%.0f -> %dx%d | defBr %lu -> %lu",
                tag, curSize.width, curSize.height, targetW, targetH, (unsigned long)curDefBr, (unsigned long)newDef);
}

static id (*orig_constructStreamConfig)(id, SEL, id, id, BOOL) = NULL;
static id hooked_constructStreamConfig(id self, SEL _cmd, id room, id clarityConfig, BOOL isDualDevice) {
    id cfg = orig_constructStreamConfig ? orig_constructStreamConfig(self, _cmd, room, clarityConfig, isDualDevice) : nil;
    vcamUpgradeScreenshotStreamConfigIfNeeded(cfg, "constructStreamConfig");
    return cfg;
}

static id (*orig_buildStreamConfigWithScreenshot)(id, SEL, id) = NULL;
static id hooked_buildStreamConfigWithScreenshot(id self, SEL _cmd, id screenshotCfg) {
    [[VCamGameBridge sharedBridge] _registerPushStreamer:self];
    vcamUpgradeScreenshotStreamConfigIfNeeded(screenshotCfg, "buildStreamConfigurationWithScreenshotStreamConfig");
    id outCfg = orig_buildStreamConfigWithScreenshot ? orig_buildStreamConfigWithScreenshot(self, _cmd, screenshotCfg) : nil;
    if (outCfg) {
        @try {
            SEL outSizeSel = NSSelectorFromString(@"outputSize");
            SEL brSel = NSSelectorFromString(@"bitrate");
            SEL maxBrSel = NSSelectorFromString(@"maxBitrate");
            SEL minBrSel = NSSelectorFromString(@"minBitrate");
            SEL fpsSel = NSSelectorFromString(@"videoFPS");
            CGSize osz = [outCfg respondsToSelector:outSizeSel] ? ((CGSize (*)(id, SEL))objc_msgSend)(outCfg, outSizeSel) : CGSizeZero;
            NSUInteger obr = [outCfg respondsToSelector:brSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(outCfg, brSel) : 0;
            NSUInteger omax = [outCfg respondsToSelector:maxBrSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(outCfg, maxBrSel) : 0;
            NSUInteger omin = [outCfg respondsToSelector:minBrSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(outCfg, minBrSel) : 0;
            NSUInteger ofps = [outCfg respondsToSelector:fpsSel] ? ((NSUInteger (*)(id, SEL))objc_msgSend)(outCfg, fpsSel) : 0;
            vcamGameLog(@"[LiveStreamConfig] class=%@ outputSize=%.0fx%.0f br=%lu max=%lu min=%lu fps=%lu",
                        NSStringFromClass([outCfg class]), osz.width, osz.height,
                        (unsigned long)obr, (unsigned long)omax, (unsigned long)omin, (unsigned long)ofps);
        } @catch (NSException *ex) {
            vcamGameLog(@"[LiveStreamConfig] inspect exception: %@", ex);
        }
    }
    return outCfg;
}

static BOOL gGameHooksInstalled = NO;

static int swizzleMethod(Class cls, NSString *selName, IMP newImp, IMP *origOut) {
    if (!cls) return 0;
    Method m = class_getInstanceMethod(cls, NSSelectorFromString(selName));
    if (!m || method_getImplementation(m) == newImp) return 0;
    *origOut = method_getImplementation(m);
    method_setImplementation(m, newImp);
    return 1;
}

static void installGameHooksInternal(void) {
    if (gGameHooksInstalled) return;
    int hooked = 0;

    Class commCls = NSClassFromString(@"IESLiveMTRoomExtensionCommunicatorImpl");
    hooked += swizzleMethod(commCls, @"setup", (IMP)hooked_commSetup, (IMP *)&orig_commSetup);
    hooked += swizzleMethod(commCls, @"listenClientConnection", (IMP)hooked_commListenClient, (IMP *)&orig_commListenClient);
    hooked += swizzleMethod(commCls, @"closeConnect", (IMP)hooked_commCloseConnect, (IMP *)&orig_commCloseConnect);
    hooked += swizzleMethod(commCls, @"passMessage:forKey:", (IMP)hooked_commPassMessage, (IMP *)&orig_commPassMessage);

    Class fragCls = NSClassFromString(@"IESLiveMTScreenshotStartFragment");
    hooked += swizzleMethod(fragCls, @"presentScreenshotStartWithRoom:startExtensionSuccessfulHandler:",
                            (IMP)hooked_startFragPresent, (IMP *)&orig_startFragPresent);

    Class hubCls = NSClassFromString(@"IESLiveScreenshotHubImpl");
    hooked += swizzleMethod(hubCls, @"listenStreamData", (IMP)hooked_hubListenStreamData, (IMP *)&orig_hubListenStreamData);
    hooked += swizzleMethod(hubCls, @"startLiveSession", (IMP)hooked_hubStartLiveSession, (IMP *)&orig_hubStartLiveSession);
    hooked += swizzleMethod(hubCls, @"stopLive", (IMP)hooked_hubStopLive, (IMP *)&orig_hubStopLive);
    hooked += swizzleMethod(hubCls, @"pauseLive", (IMP)hooked_hubPauseLive, (IMP *)&orig_hubPauseLive);
    hooked += swizzleMethod(hubCls, @"resumeLive", (IMP)hooked_hubResumeLive, (IMP *)&orig_hubResumeLive);

    // Mobile Gaming 1080p unlock hooks
    Class prepDefCls = NSClassFromString(@"GBLPreparationDefinitionPanelViewModel");
    hooked += swizzleMethod(prepDefCls, @"supportedDefinitions", (IMP)hooked_prepSupportedDefinitions, (IMP *)&orig_prepSupportedDefinitions);
    hooked += swizzleMethod(prepDefCls, @"onSelectedModel:", (IMP)hooked_prepOnSelectedModel, (IMP *)&orig_prepOnSelectedModel);

    Class defPanelCls = NSClassFromString(@"GBLDefinitionPanelViewModel");
    hooked += swizzleMethod(defPanelCls, @"setDatas:", (IMP)hooked_defPanelSetDatas, (IMP *)&orig_defPanelSetDatas);
    hooked += swizzleMethod(defPanelCls, @"onSelectedModel:", (IMP)hooked_defPanelOnSelectedModel, (IMP *)&orig_defPanelOnSelectedModel);

    Class speedMgrCls = NSClassFromString(@"GBLGameSpeedTestManager");
    hooked += swizzleMethod(speedMgrCls, @"requestStreamDefinitionData", (IMP)hooked_speedMgrRequestDefData, (IMP *)&orig_speedMgrRequestDefData);
    hooked += swizzleMethod(speedMgrCls, @"qualitiesInStream:", (IMP)hooked_speedMgrQualitiesInStream, (IMP *)&orig_speedMgrQualitiesInStream);

    Class prepStageCls = NSClassFromString(@"GBLPreparationStageDefinitionManagerServiceImp");
    hooked += swizzleMethod(prepStageCls, @"requestStreamDefinitionData", (IMP)hooked_prepStageRequestDefData, (IMP *)&orig_prepStageRequestDefData);

    Class cfgCtorCls = NSClassFromString(@"IESLiveScreenshotStreamConfigConstructor");
    hooked += swizzleMethod(cfgCtorCls, @"constructStreamConfigWithRoom:clarityConfig:isDualDevice:",
                            (IMP)hooked_constructStreamConfig, (IMP *)&orig_constructStreamConfig);

    Class pushStreamerCls = NSClassFromString(@"IESLiveScreencastPushStreamerImpl_Tiktok");
    hooked += swizzleMethod(pushStreamerCls, @"buildStreamConfigurationWithScreenshotStreamConfig:",
                            (IMP)hooked_buildStreamConfigWithScreenshot, (IMP *)&orig_buildStreamConfigWithScreenshot);

    if (hooked > 0) {
        gGameHooksInstalled = YES;
        vcamGameLog(@"Installed %d Mobile Gaming LIVE hooks (comm=%d frag=%d hub=%d defPanel=%d speedMgr=%d streamer=%d)",
                    hooked, commCls != nil, fragCls != nil, hubCls != nil,
                    defPanelCls != nil, speedMgrCls != nil, pushStreamerCls != nil);
    } else {
        vcamGameLog(@"Waiting for MusicallyCore classes (comm=%d frag=%d hub=%d)",
                    commCls != nil, fragCls != nil, hubCls != nil);
    }
}

+ (void)install {
    installGameHooksInternal();
    if (!gGameHooksInstalled) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            installGameHooksInternal();
        });
    }
}

@end
