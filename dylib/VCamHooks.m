#import "VCamHooks.h"
#import "VCamServer.h"
#import "VCamVideoDecoder.h"
#import "VCamRingBuffer.h"
#import "VCamGameBridge.h"
#import "fishhook.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/log.h>
#import <string.h>

// MARK: - Video Delegate Proxy

@interface VCamVideoDelegateProxy : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, weak) id<AVCaptureVideoDataOutputSampleBufferDelegate> target;
@end

@implementation VCamVideoDelegateProxy

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> target = self.target;
    if (!target) return;

    CVImageBufferRef origBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!origBuf) {
        [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
        return;
    }

    size_t w = CVPixelBufferGetWidth(origBuf);
    size_t h = CVPixelBufferGetHeight(origBuf);
    OSType fmt = CVPixelBufferGetPixelFormatType(origBuf);

    VCamServer *srv = [VCamServer sharedServer];
    [srv recordVideoFrameWithWidth:w height:h format:fmt];

    VCamMode mode = srv.mode;
    if (mode == VCamModeTestCard) {
        [[VCamVideoDecoder sharedDecoder] renderTestCardIntoPixelBuffer:origBuf];
    } else if (mode == VCamModeStream) {
        VCamVideoDecoder *dec = [VCamVideoDecoder sharedDecoder];
        if ([dec hasFreshFrame]) {
            [dec renderLatestFrameIntoPixelBuffer:origBuf rotationDegrees:srv.rotationDegrees];
        }
    }

    // Pass TikTok's original sampleBuffer untouched (preserves all attachments, timing, EXIF, intrinsic matrix)
    [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
}

- (void)captureOutput:(AVCaptureOutput *)output
  didDropSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> target = self.target;
    if ([target respondsToSelector:@selector(captureOutput:didDropSampleBuffer:fromConnection:)]) {
        [target captureOutput:output didDropSampleBuffer:sampleBuffer fromConnection:connection];
    }
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if ([super respondsToSelector:aSelector]) return YES;
    return [self.target respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    return self.target;
}

@end

// MARK: - Audio Capture Delegate Proxy

@interface VCamAudioDelegateProxy : NSObject <AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, weak) id<AVCaptureAudioDataOutputSampleBufferDelegate> target;
@end

@implementation VCamAudioDelegateProxy

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    id<AVCaptureAudioDataOutputSampleBufferDelegate> target = self.target;
    if (!target) return;

    VCamServer *srv = [VCamServer sharedServer];
    [srv recordAudioCaptureHit];

    VCamRingBuffer *ring = [VCamRingBuffer sharedBuffer];
    if (!srv.audioEnabled || srv.mode == VCamModePassthrough || ![ring isActive]) {
        [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
        return;
    }

    CMFormatDescriptionRef fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer);
    const AudioStreamBasicDescription *asbd = fmtDesc ? CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) : NULL;
    CMBlockBufferRef blockBuf = CMSampleBufferGetDataBuffer(sampleBuffer);
    CMItemCount numFrames = CMSampleBufferGetNumSamples(sampleBuffer);

    if (asbd && blockBuf && numFrames > 0 && asbd->mFormatID == kAudioFormatLinearPCM) {
        char *dataPtr = NULL;
        size_t totalLen = 0;
        if (CMBlockBufferGetDataPointer(blockBuf, 0, NULL, &totalLen, &dataPtr) == kCMBlockBufferNoErr && dataPtr) {
            BOOL isFloat = (asbd->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            BOOL isNonInterleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            UInt32 channels = asbd->mChannelsPerFrame > 0 ? asbd->mChannelsPerFrame : 1;

            if (!isFloat && asbd->mBitsPerChannel == 16) {
                if (!isNonInterleaved && totalLen >= (size_t)numFrames * channels * sizeof(int16_t)) {
                    [ring readInt16:(int16_t *)dataPtr
                         frameCount:(NSUInteger)numFrames
                   targetSampleRate:asbd->mSampleRate
                           channels:channels
                        interleaved:YES];
                } else if (isNonInterleaved && totalLen >= (size_t)numFrames * sizeof(int16_t)) {
                    [ring readInt16:(int16_t *)dataPtr
                         frameCount:(NSUInteger)numFrames
                   targetSampleRate:asbd->mSampleRate
                           channels:1
                        interleaved:NO];
                    for (UInt32 c = 1; c < channels; c++) {
                        if ((c + 1) * (size_t)numFrames * sizeof(int16_t) <= totalLen) {
                            memcpy(dataPtr + c * numFrames * sizeof(int16_t), dataPtr, numFrames * sizeof(int16_t));
                        }
                    }
                }
            } else if (isFloat && asbd->mBitsPerChannel == 32) {
                if (!isNonInterleaved && totalLen >= (size_t)numFrames * channels * sizeof(float)) {
                    [ring readFloat32:(float *)dataPtr
                           frameCount:(NSUInteger)numFrames
                     targetSampleRate:asbd->mSampleRate
                             channels:channels
                          interleaved:YES];
                } else if (isNonInterleaved && totalLen >= (size_t)numFrames * sizeof(float)) {
                    [ring readFloat32:(float *)dataPtr
                           frameCount:(NSUInteger)numFrames
                     targetSampleRate:asbd->mSampleRate
                             channels:1
                          interleaved:NO];
                    for (UInt32 c = 1; c < channels; c++) {
                        if ((c + 1) * (size_t)numFrames * sizeof(float) <= totalLen) {
                            memcpy(dataPtr + c * numFrames * sizeof(float), dataPtr, numFrames * sizeof(float));
                        }
                    }
                }
            }
        }
    }

    [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if ([super respondsToSelector:aSelector]) return YES;
    return [self.target respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    return self.target;
}

@end

// MARK: - Swizzled Methods

static const void *kVideoProxyKey = &kVideoProxyKey;
static const void *kAudioProxyKey = &kAudioProxyKey;

static void (*orig_videoSetDelegate)(id, SEL, id, dispatch_queue_t);
static void (*orig_audioSetDelegate)(id, SEL, id, dispatch_queue_t);

static void hooked_videoSetDelegate(AVCaptureVideoDataOutput *self,
                                    SEL _cmd,
                                    id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate,
                                    dispatch_queue_t queue) {
    if (!delegate) {
        objc_setAssociatedObject(self, kVideoProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        orig_videoSetDelegate(self, _cmd, nil, queue);
        return;
    }
    VCamVideoDelegateProxy *proxy = [[VCamVideoDelegateProxy alloc] init];
    proxy.target = delegate;
    objc_setAssociatedObject(self, kVideoProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    orig_videoSetDelegate(self, _cmd, proxy, queue);
}

static void hooked_audioSetDelegate(AVCaptureAudioDataOutput *self,
                                    SEL _cmd,
                                    id<AVCaptureAudioDataOutputSampleBufferDelegate> delegate,
                                    dispatch_queue_t queue) {
    if (!delegate) {
        objc_setAssociatedObject(self, kAudioProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        orig_audioSetDelegate(self, _cmd, nil, queue);
        return;
    }
    VCamAudioDelegateProxy *proxy = [[VCamAudioDelegateProxy alloc] init];
    proxy.target = delegate;
    objc_setAssociatedObject(self, kAudioProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    orig_audioSetDelegate(self, _cmd, proxy, queue);
}

// MARK: - AudioUnitRender Hook (for LiveCore / RemoteIO microphone capture)

static OSStatus (*orig_AudioUnitRender)(AudioUnit inUnit,
                                        AudioUnitRenderActionFlags *ioActionFlags,
                                        const AudioTimeStamp *inTimeStamp,
                                        UInt32 inBusNumber,
                                        UInt32 inNumberFrames,
                                        AudioBufferList *ioData);

static OSStatus hooked_AudioUnitRender(AudioUnit inUnit,
                                       AudioUnitRenderActionFlags *ioActionFlags,
                                       const AudioTimeStamp *inTimeStamp,
                                       UInt32 inBusNumber,
                                       UInt32 inNumberFrames,
                                       AudioBufferList *ioData) {
    OSStatus st = orig_AudioUnitRender(inUnit, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, ioData);
    if (st != noErr || inBusNumber != 1 || !ioData || inNumberFrames == 0) {
        return st;
    }

    AudioStreamBasicDescription asbd;
    UInt32 propSize = sizeof(asbd);
    if (AudioUnitGetProperty(inUnit,
                             kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Output,
                             1,
                             &asbd,
                             &propSize) != noErr) {
        return st;
    }

    BOOL isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    VCamServer *srv = [VCamServer sharedServer];
    [srv recordAudioUnitHit:asbd.mSampleRate channels:asbd.mChannelsPerFrame isFloat:isFloat];

    if (!srv.audioEnabled || srv.mode == VCamModePassthrough) {
        return st;
    }

    if (asbd.mFormatID != kAudioFormatLinearPCM) {
        return st;
    }

    VCamRingBuffer *ring = [VCamRingBuffer sharedBuffer];
    VCamRingBuffer *micRing = [VCamRingBuffer micBuffer];
    BOOL gameLive = [[VCamGameBridge sharedBridge] gameLiveActive];
    BOOL hasGameAudio = (!gameLive) && [ring isActive];
    BOOL hasMicAudio = [micRing isActive];
    float micGain = srv.micVolume;

    // During Mobile Gaming LIVE, VCamGameBridge injects clean PC game audio on the App Audio channel.
    // On the Mic AudioUnit: inject micRing (e.g. quiet MP3 voice) if active, else silence to avoid room noise.
    if (!gameLive && !hasGameAudio && !hasMicAudio) {
        return st;
    }

    if (ioData->mNumberBuffers == 1) {
        AudioBuffer *buf = &ioData->mBuffers[0];
        if (!buf->mData) return st;
        UInt32 ch = buf->mNumberChannels > 0 ? buf->mNumberChannels : 1;
        if (!isFloat && asbd.mBitsPerChannel == 16 &&
            buf->mDataByteSize >= inNumberFrames * ch * sizeof(int16_t)) {
            if (hasGameAudio) {
                [ring readInt16:(int16_t *)buf->mData
                     frameCount:inNumberFrames
               targetSampleRate:asbd.mSampleRate
                       channels:ch
                    interleaved:YES];
            } else {
                memset(buf->mData, 0, inNumberFrames * ch * sizeof(int16_t));
            }
            if (hasMicAudio && micGain > 0.001f) {
                [micRing mixInt16:(int16_t *)buf->mData
                       frameCount:inNumberFrames
                 targetSampleRate:asbd.mSampleRate
                         channels:ch
                      interleaved:YES
                             gain:micGain];
            }
        } else if (isFloat && asbd.mBitsPerChannel == 32 &&
                   buf->mDataByteSize >= inNumberFrames * ch * sizeof(float)) {
            if (hasGameAudio) {
                [ring readFloat32:(float *)buf->mData
                       frameCount:inNumberFrames
                 targetSampleRate:asbd.mSampleRate
                         channels:ch
                      interleaved:YES];
            } else {
                memset(buf->mData, 0, inNumberFrames * ch * sizeof(float));
            }
            if (hasMicAudio && micGain > 0.001f) {
                [micRing mixFloat32:(float *)buf->mData
                         frameCount:inNumberFrames
                   targetSampleRate:asbd.mSampleRate
                           channels:ch
                        interleaved:YES
                               gain:micGain];
            }
        }
    } else if (ioData->mNumberBuffers > 1) {
        AudioBuffer *b0 = &ioData->mBuffers[0];
        if (!b0->mData) return st;
        if (!isFloat && asbd.mBitsPerChannel == 16 &&
            b0->mDataByteSize >= inNumberFrames * sizeof(int16_t)) {
            if (hasGameAudio) {
                [ring readInt16:(int16_t *)b0->mData
                     frameCount:inNumberFrames
               targetSampleRate:asbd.mSampleRate
                       channels:1
                    interleaved:NO];
            } else {
                memset(b0->mData, 0, inNumberFrames * sizeof(int16_t));
            }
            if (hasMicAudio && micGain > 0.001f) {
                [micRing mixInt16:(int16_t *)b0->mData
                       frameCount:inNumberFrames
                 targetSampleRate:asbd.mSampleRate
                         channels:1
                      interleaved:NO
                             gain:micGain];
            }
            for (UInt32 i = 1; i < ioData->mNumberBuffers; i++) {
                if (ioData->mBuffers[i].mData &&
                    ioData->mBuffers[i].mDataByteSize >= inNumberFrames * sizeof(int16_t)) {
                    memcpy(ioData->mBuffers[i].mData, b0->mData, inNumberFrames * sizeof(int16_t));
                }
            }
        } else if (isFloat && asbd.mBitsPerChannel == 32 &&
                   b0->mDataByteSize >= inNumberFrames * sizeof(float)) {
            if (hasGameAudio) {
                [ring readFloat32:(float *)b0->mData
                       frameCount:inNumberFrames
                 targetSampleRate:asbd.mSampleRate
                         channels:1
                      interleaved:NO];
            } else {
                memset(b0->mData, 0, inNumberFrames * sizeof(float));
            }
            if (hasMicAudio && micGain > 0.001f) {
                [micRing mixFloat32:(float *)b0->mData
                         frameCount:inNumberFrames
                   targetSampleRate:asbd.mSampleRate
                           channels:1
                        interleaved:NO
                               gain:micGain];
            }
            for (UInt32 i = 1; i < ioData->mNumberBuffers; i++) {
                if (ioData->mBuffers[i].mData &&
                    ioData->mBuffers[i].mDataByteSize >= inNumberFrames * sizeof(float)) {
                    memcpy(ioData->mBuffers[i].mData, b0->mData, inNumberFrames * sizeof(float));
                }
            }
        }
    }

    return st;
}

// MARK: - TikTok LIVE 1080p Unlock Hooks (scoped strictly to /room/pre_schedule_stream/)

static NSString *const kVCamSpoofDeviceType = @"iPhone16,2";        // iPhone 15 Pro Max
static NSString *const kVCamSpoofDeviceTypeEncoded = @"iPhone16%2C2";
static NSString *const kVCamSpoofResolution = @"1290*2796";

static __thread BOOL tVCamSpoofPreSchedule = NO;

static void vcamLog1080(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void vcamLog1080(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    os_log_error(OS_LOG_DEFAULT, "[VirtualCam][1080p] %{public}@", msg);

    static dispatch_queue_t logQ = nil;
    static NSString *logPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQ = dispatch_queue_create("com.vcam.1080log", DISPATCH_QUEUE_SERIAL);
        logPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"vcam_1080p.log"];
    });
    NSString *line = [NSString stringWithFormat:@"%.3f %@\n", [[NSDate date] timeIntervalSince1970], msg];
    dispatch_async(logQ, ^{
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (![[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
            [data writeToFile:logPath atomically:YES];
        } else {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
            if (fh) {
                [fh seekToEndOfFile];
                [fh writeData:data];
                [fh closeFile];
            }
        }
    });
}

static BOOL vcamIsPreScheduleStreamURL(id urlObj) {
    if ([urlObj isKindOfClass:[NSString class]]) {
        return [(NSString *)urlObj containsString:@"pre_schedule_stream"];
    }
    if ([urlObj isKindOfClass:[NSURL class]]) {
        return [[(NSURL *)urlObj absoluteString] containsString:@"pre_schedule_stream"];
    }
    return NO;
}

static NSDictionary *vcamSpoofCommonParams(NSDictionary *params) {
    if (![params isKindOfClass:[NSDictionary class]]) {
        return @{
            @"device_type": kVCamSpoofDeviceType,
            @"resolution": kVCamSpoofResolution
        };
    }
    NSMutableDictionary *mut = [params mutableCopy];
    mut[@"device_type"] = kVCamSpoofDeviceType;
    if (mut[@"device_model"]) {
        mut[@"device_model"] = kVCamSpoofDeviceType;
    }
    if (mut[@"resolution"]) {
        mut[@"resolution"] = kVCamSpoofResolution;
    }
    return mut;
}

static NSString *vcamSpoofDeviceTypeInURL(NSString *urlStr) {
    if (![urlStr isKindOfClass:[NSString class]]) return urlStr;
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"([?&]device_type=)[^&]+"
                                                          options:0
                                                            error:nil];
    });
    if (!regex) return urlStr;
    NSString *replacement = [NSString stringWithFormat:@"$1%@", kVCamSpoofDeviceTypeEncoded];
    return [regex stringByReplacingMatchesInString:urlStr
                                           options:0
                                             range:NSMakeRange(0, urlStr.length)
                                      withTemplate:replacement];
}

// 1. IESLiveHTTPClientWrapper -requestWithParamsModel: & -commonParameters
static id (*orig_iesRequestWithParamsModel)(id, SEL, id);
static id hooked_iesRequestWithParamsModel(id self, SEL _cmd, id model) {
    SEL urlSel = NSSelectorFromString(@"url");
    id urlObj = (model && [model respondsToSelector:urlSel]) ? ((id (*)(id, SEL))objc_msgSend)(model, urlSel) : nil;
    if (vcamIsPreScheduleStreamURL(urlObj)) {
        BOOL prev = tVCamSpoofPreSchedule;
        tVCamSpoofPreSchedule = YES;
        id ret = orig_iesRequestWithParamsModel(self, _cmd, model);
        tVCamSpoofPreSchedule = prev;
        id finalUrl = [model respondsToSelector:urlSel] ? ((id (*)(id, SEL))objc_msgSend)(model, urlSel) : nil;
        vcamLog1080(@"IESLiveHTTPClientWrapper requestWithParamsModel rewritten -> %@", finalUrl);
        return ret;
    }
    return orig_iesRequestWithParamsModel(self, _cmd, model);
}

static NSDictionary *(*orig_iesCommonParameters)(id, SEL);
static NSDictionary *hooked_iesCommonParameters(id self, SEL _cmd) {
    NSDictionary *params = orig_iesCommonParameters(self, _cmd);
    if (tVCamSpoofPreSchedule) {
        return vcamSpoofCommonParams(params);
    }
    return params;
}

// 2. TTHTTPRequestSerializerBaseChromium & TTDefaultHTTPRequestSerializer
//    -URLRequestWithRequestModel:commonParams:
typedef id (*TTSerializerReqModelIMP)(id, SEL, id, NSDictionary *);
static TTSerializerReqModelIMP orig_ttChromiumReqModel = NULL;
static TTSerializerReqModelIMP orig_ttDefaultReqModel = NULL;

static void vcamSpoofRequestModelIfNeeded(id reqModel, NSDictionary *__autoreleasing *ioCommonParams, const char *tag) {
    SEL urlSel = NSSelectorFromString(@"url");
    SEL setUrlSel = NSSelectorFromString(@"setUrl:");
    id urlObj = (reqModel && [reqModel respondsToSelector:urlSel]) ? ((id (*)(id, SEL))objc_msgSend)(reqModel, urlSel) : nil;
    if (tVCamSpoofPreSchedule || vcamIsPreScheduleStreamURL(urlObj)) {
        if ([urlObj isKindOfClass:[NSString class]] && [reqModel respondsToSelector:setUrlSel]) {
            NSString *patched = vcamSpoofDeviceTypeInURL((NSString *)urlObj);
            ((void (*)(id, SEL, id))objc_msgSend)(reqModel, setUrlSel, patched);
        }
        if (ioCommonParams) {
            *ioCommonParams = vcamSpoofCommonParams(*ioCommonParams);
        }
        vcamLog1080(@"Rewrote pre_schedule_stream via %s (RequestModel)", tag);
    }
}

static id hooked_ttChromiumReqModel(id self, SEL _cmd, id reqModel, NSDictionary *commonParams) {
    vcamSpoofRequestModelIfNeeded(reqModel, &commonParams, "TTHTTPRequestSerializerBaseChromium");
    return orig_ttChromiumReqModel(self, _cmd, reqModel, commonParams);
}

static id hooked_ttDefaultReqModel(id self, SEL _cmd, id reqModel, NSDictionary *commonParams) {
    vcamSpoofRequestModelIfNeeded(reqModel, &commonParams, "TTDefaultHTTPRequestSerializer");
    return orig_ttDefaultReqModel(self, _cmd, reqModel, commonParams);
}

// 3. 7-arg bypassXWwwFormUrlencoded serializer variant
typedef id (*TTSerializerURLReq7IMP)(id, SEL, NSString *, NSDictionary *, id, NSString *, id, NSDictionary *, BOOL);
static TTSerializerURLReq7IMP orig_ttChromiumURLReq7 = NULL;
static TTSerializerURLReq7IMP orig_ttDefaultURLReq7 = NULL;

static id hooked_ttChromiumURLReq7(id self, SEL _cmd, NSString *url, NSDictionary *headers, id params, NSString *method, id bodyBlock, NSDictionary *commonParams, BOOL bypass) {
    if (tVCamSpoofPreSchedule || vcamIsPreScheduleStreamURL(url)) {
        vcamLog1080(@"Rewrote pre_schedule_stream via TTHTTPRequestSerializerBaseChromium (7-arg)");
        return orig_ttChromiumURLReq7(self, _cmd, vcamSpoofDeviceTypeInURL(url), headers, params, method, bodyBlock, vcamSpoofCommonParams(commonParams), bypass);
    }
    return orig_ttChromiumURLReq7(self, _cmd, url, headers, params, method, bodyBlock, commonParams, bypass);
}

static id hooked_ttDefaultURLReq7(id self, SEL _cmd, NSString *url, NSDictionary *headers, id params, NSString *method, id bodyBlock, NSDictionary *commonParams, BOOL bypass) {
    if (tVCamSpoofPreSchedule || vcamIsPreScheduleStreamURL(url)) {
        vcamLog1080(@"Rewrote pre_schedule_stream via TTDefaultHTTPRequestSerializer (7-arg)");
        return orig_ttDefaultURLReq7(self, _cmd, vcamSpoofDeviceTypeInURL(url), headers, params, method, bodyBlock, vcamSpoofCommonParams(commonParams), bypass);
    }
    return orig_ttDefaultURLReq7(self, _cmd, url, headers, params, method, bodyBlock, commonParams, bypass);
}

// 4. Force canGoLive1080p = YES on TTLHScheduleStreamData & LyraxGearScheduleData
static BOOL hooked_canGoLive1080p_YES(id self, SEL _cmd) {
    return YES;
}

// 5. Capture 1080p TTLHVideoQualityOption from setResolutionListAll: & inject into resolutionList / setOptionList:
static id gSaved1080Option = nil;

static id vcamCreate1080QualityOption(void) {
    if (gSaved1080Option) return gSaved1080Option;
    Class cls = NSClassFromString(@"TTLHVideoQualityOption");
    if (!cls) return nil;
    id opt = [[cls alloc] init];
    SEL setRes = NSSelectorFromString(@"setResolution:");
    SEL setTitle = NSSelectorFromString(@"setTitle:");
    SEL setDetail = NSSelectorFromString(@"setDetail:");
    SEL setMinBr = NSSelectorFromString(@"setMinBitrate:");
    if ([opt respondsToSelector:setRes]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(opt, setRes, 4);
    if ([opt respondsToSelector:setTitle]) ((void (*)(id, SEL, id))objc_msgSend)(opt, setTitle, @"1080p");
    if ([opt respondsToSelector:setDetail]) ((void (*)(id, SEL, id))objc_msgSend)(opt, setDetail, @"");
    if ([opt respondsToSelector:setMinBr]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(opt, setMinBr, 2500);
    return opt;
}

static NSArray *vcamEnsure1080InQualityOptions(NSArray *list, const char *tag) {
    SEL resSel = NSSelectorFromString(@"resolution");
    BOOL has1080 = NO;
    NSMutableArray *desc = [NSMutableArray array];
    for (id item in list) {
        NSInteger res = [item respondsToSelector:resSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(item, resSel) : -1;
        [desc addObject:[NSString stringWithFormat:@"%ld", (long)res]];
        if (res == 4) has1080 = YES;
    }
    if (has1080) {
        vcamLog1080(@"%s already has 1080p: [%@]", tag, [desc componentsJoinedByString:@","]);
        return list;
    }
    id opt1080 = vcamCreate1080QualityOption();
    if (!opt1080) return list;
    NSMutableArray *mut = list ? [list mutableCopy] : [NSMutableArray array];
    [mut insertObject:opt1080 atIndex:0];
    vcamLog1080(@"%s injected 1080p (orig=[%@]) -> count=%lu", tag, [desc componentsJoinedByString:@","], (unsigned long)mut.count);
    return mut;
}

static void (*orig_setResolutionListAll)(id, SEL, NSArray *);
static void hooked_setResolutionListAll(id self, SEL _cmd, NSArray *list) {
    NSMutableArray *desc = [NSMutableArray array];
    SEL resSel = NSSelectorFromString(@"resolution");
    SEL titleSel = NSSelectorFromString(@"title");
    for (id item in list) {
        NSInteger res = [item respondsToSelector:resSel] ? ((NSInteger (*)(id, SEL))objc_msgSend)(item, resSel) : -1;
        id title = [item respondsToSelector:titleSel] ? ((id (*)(id, SEL))objc_msgSend)(item, titleSel) : @"";
        if (res == 4) {
            gSaved1080Option = item;
        }
        [desc addObject:[NSString stringWithFormat:@"%ld(%@)", (long)res, title ?: @""]];
    }
    vcamLog1080(@"setResolutionListAll count=%lu items=[%@]", (unsigned long)list.count, [desc componentsJoinedByString:@", "]);
    orig_setResolutionListAll(self, _cmd, list);
}

static NSArray *(*orig_configCenterResolutionList)(id, SEL);
static NSArray *hooked_configCenterResolutionList(id self, SEL _cmd) {
    NSArray *list = orig_configCenterResolutionList(self, _cmd);
    return vcamEnsure1080InQualityOptions(list, "TTLHVideoQualityConfigCenter.resolutionList");
}

static NSArray *(*orig_strategyMgrGetResList)(id, SEL);
static NSArray *hooked_strategyMgrGetResList(id self, SEL _cmd) {
    NSArray *list = orig_strategyMgrGetResList(self, _cmd);
    return vcamEnsure1080InQualityOptions(list, "TTLHVideoQualityStrategyManager.getResolutionList");
}

static NSArray *(*orig_strategyMgrV2GetResList)(id, SEL);
static NSArray *hooked_strategyMgrV2GetResList(id self, SEL _cmd) {
    NSArray *list = orig_strategyMgrV2GetResList(self, _cmd);
    return vcamEnsure1080InQualityOptions(list, "TTLHVideoQualityStrategyManagerV2.getResolutionList");
}

static void (*orig_panelModelSetOptionList)(id, SEL, NSArray *);
static void hooked_panelModelSetOptionList(id self, SEL _cmd, NSArray *optionList) {
    SEL resSel = NSSelectorFromString(@"streamResolution");
    BOOL has1080 = NO;
    NSMutableArray *desc = [NSMutableArray array];
    for (id item in optionList) {
        int32_t res = [item respondsToSelector:resSel] ? ((int32_t (*)(id, SEL))objc_msgSend)(item, resSel) : -1;
        [desc addObject:[NSString stringWithFormat:@"%d", res]];
        if (res == 4) has1080 = YES;
    }
    if (!has1080) {
        Class itemCls = NSClassFromString(@"GBLBandwidthOptionItem");
        if (itemCls) {
            id item1080 = [[itemCls alloc] init];
            SEL setRes = NSSelectorFromString(@"setStreamResolution:");
            SEL setTitle = NSSelectorFromString(@"setTitle:");
            SEL setDetail = NSSelectorFromString(@"setDetail:");
            SEL setBitrate = NSSelectorFromString(@"setBitrate:");

            NSString *title = @"1080p";
            NSString *detail = @"";
            NSInteger bitrate = 2500;
            if (gSaved1080Option) {
                SEL tSel = NSSelectorFromString(@"title");
                SEL dSel = NSSelectorFromString(@"detail");
                SEL bSel = NSSelectorFromString(@"minBitrate");
                if ([gSaved1080Option respondsToSelector:tSel]) {
                    id t = ((id (*)(id, SEL))objc_msgSend)(gSaved1080Option, tSel);
                    if ([t isKindOfClass:[NSString class]] && [(NSString *)t length] > 0) title = t;
                }
                if ([gSaved1080Option respondsToSelector:dSel]) {
                    id d = ((id (*)(id, SEL))objc_msgSend)(gSaved1080Option, dSel);
                    if ([d isKindOfClass:[NSString class]]) detail = d;
                }
                if ([gSaved1080Option respondsToSelector:bSel]) {
                    NSInteger b = ((NSInteger (*)(id, SEL))objc_msgSend)(gSaved1080Option, bSel);
                    if (b > 0) bitrate = b;
                }
            }
            if ([item1080 respondsToSelector:setRes]) ((void (*)(id, SEL, int32_t))objc_msgSend)(item1080, setRes, 4);
            if ([item1080 respondsToSelector:setTitle]) ((void (*)(id, SEL, id))objc_msgSend)(item1080, setTitle, title);
            if ([item1080 respondsToSelector:setDetail]) ((void (*)(id, SEL, id))objc_msgSend)(item1080, setDetail, detail);
            if ([item1080 respondsToSelector:setBitrate]) ((void (*)(id, SEL, NSInteger))objc_msgSend)(item1080, setBitrate, bitrate);

            NSMutableArray *mut = optionList ? [optionList mutableCopy] : [NSMutableArray array];
            [mut insertObject:item1080 atIndex:0];
            vcamLog1080(@"GBLBandwidthOptionPanelModel.setOptionList injected 1080p (orig=[%@]) -> count=%lu",
                        [desc componentsJoinedByString:@","], (unsigned long)mut.count);
            orig_panelModelSetOptionList(self, _cmd, mut);
            return;
        }
    } else {
        vcamLog1080(@"GBLBandwidthOptionPanelModel.setOptionList already has 1080p: [%@]", [desc componentsJoinedByString:@","]);
    }
    orig_panelModelSetOptionList(self, _cmd, optionList);
}

static BOOL gLive1080HooksInstalled = NO;

static void installLive1080Hooks(void) {
    if (gLive1080HooksInstalled) return;

    int hookedCount = 0;

    Class iesClientCls = NSClassFromString(@"IESLiveHTTPClientWrapper");
    if (iesClientCls) {
        Method mReq = class_getInstanceMethod(iesClientCls, NSSelectorFromString(@"requestWithParamsModel:"));
        if (mReq && method_getImplementation(mReq) != (IMP)hooked_iesRequestWithParamsModel) {
            orig_iesRequestWithParamsModel = (id (*)(id, SEL, id))method_getImplementation(mReq);
            method_setImplementation(mReq, (IMP)hooked_iesRequestWithParamsModel);
            hookedCount++;
        }
        Method mCom = class_getInstanceMethod(iesClientCls, NSSelectorFromString(@"commonParameters"));
        if (mCom && method_getImplementation(mCom) != (IMP)hooked_iesCommonParameters) {
            orig_iesCommonParameters = (NSDictionary *(*)(id, SEL))method_getImplementation(mCom);
            method_setImplementation(mCom, (IMP)hooked_iesCommonParameters);
            hookedCount++;
        }
    }

    SEL reqModelSel = NSSelectorFromString(@"URLRequestWithRequestModel:commonParams:");
    SEL urlReq7Sel = NSSelectorFromString(@"URLRequestWithURL:headerField:params:method:constructingBodyBlock:commonParams:bypassXWwwFormUrlencoded:");

    Class chromiumSerCls = NSClassFromString(@"TTHTTPRequestSerializerBaseChromium");
    if (chromiumSerCls) {
        Method m = class_getInstanceMethod(chromiumSerCls, reqModelSel);
        if (m && method_getImplementation(m) != (IMP)hooked_ttChromiumReqModel) {
            orig_ttChromiumReqModel = (TTSerializerReqModelIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_ttChromiumReqModel);
            hookedCount++;
        }
        Method m7 = class_getInstanceMethod(chromiumSerCls, urlReq7Sel);
        if (m7 && method_getImplementation(m7) != (IMP)hooked_ttChromiumURLReq7) {
            orig_ttChromiumURLReq7 = (TTSerializerURLReq7IMP)method_getImplementation(m7);
            method_setImplementation(m7, (IMP)hooked_ttChromiumURLReq7);
            hookedCount++;
        }
    }

    Class defaultSerCls = NSClassFromString(@"TTDefaultHTTPRequestSerializer");
    if (defaultSerCls) {
        Method m = class_getInstanceMethod(defaultSerCls, reqModelSel);
        if (m && method_getImplementation(m) != (IMP)hooked_ttDefaultReqModel &&
            method_getImplementation(m) != (IMP)hooked_ttChromiumReqModel) {
            orig_ttDefaultReqModel = (TTSerializerReqModelIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_ttDefaultReqModel);
            hookedCount++;
        }
        Method m7 = class_getInstanceMethod(defaultSerCls, urlReq7Sel);
        if (m7 && method_getImplementation(m7) != (IMP)hooked_ttDefaultURLReq7 &&
            method_getImplementation(m7) != (IMP)hooked_ttChromiumURLReq7) {
            orig_ttDefaultURLReq7 = (TTSerializerURLReq7IMP)method_getImplementation(m7);
            method_setImplementation(m7, (IMP)hooked_ttDefaultURLReq7);
            hookedCount++;
        }
    }

    Class ttlhSchedCls = NSClassFromString(@"TTLHScheduleStreamData");
    if (ttlhSchedCls) {
        Method m = class_getInstanceMethod(ttlhSchedCls, NSSelectorFromString(@"canGoLive1080p"));
        if (m) {
            method_setImplementation(m, (IMP)hooked_canGoLive1080p_YES);
            hookedCount++;
        }
        Method mList = class_getInstanceMethod(ttlhSchedCls, NSSelectorFromString(@"setResolutionListAll:"));
        if (mList && method_getImplementation(mList) != (IMP)hooked_setResolutionListAll) {
            orig_setResolutionListAll = (void (*)(id, SEL, NSArray *))method_getImplementation(mList);
            method_setImplementation(mList, (IMP)hooked_setResolutionListAll);
            hookedCount++;
        }
    }

    Class lyraxSchedCls = NSClassFromString(@"LyraxGearScheduleData");
    if (lyraxSchedCls) {
        Method m = class_getInstanceMethod(lyraxSchedCls, NSSelectorFromString(@"canGoLive1080p"));
        if (m) {
            method_setImplementation(m, (IMP)hooked_canGoLive1080p_YES);
            hookedCount++;
        }
    }

    Class cfgCenterCls = NSClassFromString(@"TTLHVideoQualityConfigCenter");
    if (cfgCenterCls) {
        Method m = class_getInstanceMethod(cfgCenterCls, NSSelectorFromString(@"resolutionList"));
        if (m && method_getImplementation(m) != (IMP)hooked_configCenterResolutionList) {
            orig_configCenterResolutionList = (NSArray *(*)(id, SEL))method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_configCenterResolutionList);
            hookedCount++;
        }
    }

    Class stratMgrCls = NSClassFromString(@"TTLHVideoQualityStrategyManager");
    if (stratMgrCls) {
        Method m = class_getInstanceMethod(stratMgrCls, NSSelectorFromString(@"getResolutionList"));
        if (m && method_getImplementation(m) != (IMP)hooked_strategyMgrGetResList) {
            orig_strategyMgrGetResList = (NSArray *(*)(id, SEL))method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_strategyMgrGetResList);
            hookedCount++;
        }
    }

    Class stratMgrV2Cls = NSClassFromString(@"TTLHVideoQualityStrategyManagerV2");
    if (stratMgrV2Cls) {
        Method m = class_getInstanceMethod(stratMgrV2Cls, NSSelectorFromString(@"getResolutionList"));
        if (m && method_getImplementation(m) != (IMP)hooked_strategyMgrV2GetResList) {
            orig_strategyMgrV2GetResList = (NSArray *(*)(id, SEL))method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_strategyMgrV2GetResList);
            hookedCount++;
        }
    }

    Class panelModelCls = NSClassFromString(@"GBLBandwidthOptionPanelModel");
    if (panelModelCls) {
        Method m = class_getInstanceMethod(panelModelCls, NSSelectorFromString(@"setOptionList:"));
        if (m && method_getImplementation(m) != (IMP)hooked_panelModelSetOptionList) {
            orig_panelModelSetOptionList = (void (*)(id, SEL, NSArray *))method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_panelModelSetOptionList);
            hookedCount++;
        }
    }

    if (hookedCount > 0) {
        gLive1080HooksInstalled = YES;
        vcamLog1080(@"Installed %d LIVE 1080p hooks (target=%@)", hookedCount, kVCamSpoofDeviceType);
    }
}

// MARK: - Installer

@implementation VCamHooks

+ (void)install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 1. Hook AVCaptureVideoDataOutput
        Method vMethod = class_getInstanceMethod([AVCaptureVideoDataOutput class],
                                                 @selector(setSampleBufferDelegate:queue:));
        if (vMethod) {
            orig_videoSetDelegate = (void *)method_getImplementation(vMethod);
            method_setImplementation(vMethod, (IMP)hooked_videoSetDelegate);
            NSLog(@"[VirtualCam] Hooked AVCaptureVideoDataOutput");
        }

        // 2. Hook AVCaptureAudioDataOutput
        Method aMethod = class_getInstanceMethod([AVCaptureAudioDataOutput class],
                                                 @selector(setSampleBufferDelegate:queue:));
        if (aMethod) {
            orig_audioSetDelegate = (void *)method_getImplementation(aMethod);
            method_setImplementation(aMethod, (IMP)hooked_audioSetDelegate);
            NSLog(@"[VirtualCam] Hooked AVCaptureAudioDataOutput");
        }

        // 3. Hook AudioUnitRender via fishhook
        struct rebinding rebs[1] = {
            { "AudioUnitRender", (void *)hooked_AudioUnitRender, (void **)&orig_AudioUnitRender }
        };
        rebind_symbols(rebs, 1);
        NSLog(@"[VirtualCam] Rebound AudioUnitRender");

        // 4. Hook TikTok LIVE 1080p pre_schedule_stream & scheduleData
        installLive1080Hooks();
        if (!gLive1080HooksInstalled) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                installLive1080Hooks();
            });
        }

        // 5. Hook TikTok Mobile Gaming LIVE (synthetic extension bridge)
        [VCamGameBridge install];
    });
}

@end
