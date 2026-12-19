#import "VCamServer.h"
#import "VCamVideoDecoder.h"
#import "VCamRingBuffer.h"
#import "VCamGameBridge.h"

#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>
#import <math.h>
#import <os/lock.h>
#import <os/log.h>

@implementation VCamServer {
    int _listenFd;
    int _clientFd;
    os_unfair_lock _clientLock;
    os_unfair_lock _statsLock;
    BOOL _started;

    // Telemetry
    size_t _camWidth;
    size_t _camHeight;
    OSType _camFormat;
    uint64_t _videoHits;
    uint64_t _audioCaptureHits;
    uint64_t _audioUnitHits;
    double _audioUnitSampleRate;
    UInt32 _audioUnitChannels;
    BOOL _audioUnitIsFloat;
    uint64_t _lastVideoHitsForFps;
    CFAbsoluteTime _lastTelemetryTime;
}

+ (instancetype)sharedServer {
    static VCamServer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCamServer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFd = -1;
        _clientFd = -1;
        _clientLock = OS_UNFAIR_LOCK_INIT;
        _statsLock = OS_UNFAIR_LOCK_INIT;
        _mode = VCamModeStream;
        _rotationDegrees = 0;
        _audioEnabled = YES;
        _micVolume = 1.0f;
        _listenPort = [self _detectPortFromBundleId];
        _micListenPort = (uint16_t)(_listenPort + 100);
    }
    return self;
}

- (uint16_t)_detectPortFromBundleId {
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    NSArray<NSString *> *parts = [bid componentsSeparatedByString:@"."];
    NSString *last = parts.lastObject;
    if (last.length > 0) {
        NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
        if ([last rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
            NSInteger idx = [last integerValue];
            if (idx >= 1 && idx <= 99) {
                return (uint16_t)(9000 + idx);
            }
        }
    }
    return 9000;
}

- (BOOL)clientConnected {
    os_unfair_lock_lock(&_clientLock);
    BOOL connected = (_clientFd >= 0);
    os_unfair_lock_unlock(&_clientLock);
    return connected;
}

- (void)recordVideoFrameWithWidth:(size_t)w height:(size_t)h format:(OSType)fmt {
    os_unfair_lock_lock(&_statsLock);
    _camWidth = w;
    _camHeight = h;
    _camFormat = fmt;
    _videoHits++;
    os_unfair_lock_unlock(&_statsLock);
}

- (void)recordAudioCaptureHit {
    os_unfair_lock_lock(&_statsLock);
    _audioCaptureHits++;
    os_unfair_lock_unlock(&_statsLock);
}

- (void)recordAudioUnitHit:(double)sampleRate channels:(UInt32)channels isFloat:(BOOL)isFloat {
    os_unfair_lock_lock(&_statsLock);
    _audioUnitHits++;
    _audioUnitSampleRate = sampleRate;
    _audioUnitChannels = channels;
    _audioUnitIsFloat = isFloat;
    os_unfair_lock_unlock(&_statsLock);
}

- (void)start {
    if (_started) return;
    _started = YES;

    dispatch_queue_t srvQueue = dispatch_queue_create("com.virtualcam.server", DISPATCH_QUEUE_SERIAL);
    dispatch_async(srvQueue, ^{
        [self _runAcceptLoop];
    });

    dispatch_queue_t micQueue = dispatch_queue_create("com.virtualcam.micserver", DISPATCH_QUEUE_SERIAL);
    dispatch_async(micQueue, ^{
        [self _runMicAcceptLoop];
    });

    dispatch_queue_t telQueue = dispatch_queue_create("com.virtualcam.telemetry", DISPATCH_QUEUE_SERIAL);
    dispatch_async(telQueue, ^{
        while (YES) {
            [NSThread sleepForTimeInterval:1.0];
            [self _sendTelemetryIfConnected];
        }
    });
}

static BOOL readExact(int fd, uint8_t *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, buf + got, len - got, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        got += (size_t)n;
    }
    return YES;
}

static BOOL writeExact(int fd, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        sent += (size_t)n;
    }
    return YES;
}

- (void)_runAcceptLoop {
    while (YES) {
        int fd = socket(AF_INET6, SOCK_STREAM, 0);
        BOOL isV6 = (fd >= 0);
        if (!isV6) {
            fd = socket(AF_INET, SOCK_STREAM, 0);
        }
        if (fd < 0) {
            os_log_error(OS_LOG_DEFAULT, "[VirtualCam] socket() failed: %{public}s", strerror(errno));
            [NSThread sleepForTimeInterval:1.0];
            continue;
        }

        int yes = 1;
        int no = 0;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif

        int bindRes = -1;
        if (isV6) {
            // Dual-stack: accepts both IPv6 (::1) and IPv4 (127.0.0.1 / LAN)
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof(no));
            struct sockaddr_in6 addr6;
            memset(&addr6, 0, sizeof(addr6));
            addr6.sin6_family = AF_INET6;
            addr6.sin6_addr = in6addr_any;
            addr6.sin6_port = htons(_listenPort);
            bindRes = bind(fd, (struct sockaddr *)&addr6, sizeof(addr6));
        } else {
            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_addr.s_addr = htonl(INADDR_ANY);
            addr.sin_port = htons(_listenPort);
            bindRes = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
        }

        if (bindRes < 0) {
            os_log_error(OS_LOG_DEFAULT, "[VirtualCam] bind port %u failed: %{public}s", _listenPort, strerror(errno));
            close(fd);
            [NSThread sleepForTimeInterval:2.0];
            continue;
        }

        if (listen(fd, 4) < 0) {
            os_log_error(OS_LOG_DEFAULT, "[VirtualCam] listen failed: %{public}s", strerror(errno));
            close(fd);
            [NSThread sleepForTimeInterval:2.0];
            continue;
        }

        _listenFd = fd;
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] TCP server listening on port %u (v6=%d bundle=%{public}@)",
                     _listenPort, (int)isV6, [[NSBundle mainBundle] bundleIdentifier]);

        while (YES) {
            struct sockaddr_storage cliAddr;
            socklen_t cliLen = sizeof(cliAddr);
            int cfd = accept(fd, (struct sockaddr *)&cliAddr, &cliLen);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }

            int nodelay = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
#ifdef SO_NOSIGPIPE
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nodelay, sizeof(nodelay));
#endif
            int rcvbuf = 512 * 1024;
            setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

            os_unfair_lock_lock(&_clientLock);
            if (_clientFd >= 0) {
                shutdown(_clientFd, SHUT_RDWR);
                close(_clientFd);
            }
            _clientFd = cfd;
            os_unfair_lock_unlock(&_clientLock);

            NSLog(@"[VirtualCam] PC client connected on port %u", _listenPort);
            [self _handleClient:cfd];
            NSLog(@"[VirtualCam] PC client disconnected");

            os_unfair_lock_lock(&_clientLock);
            if (_clientFd == cfd) {
                _clientFd = -1;
            }
            os_unfair_lock_unlock(&_clientLock);
            close(cfd);

            [[VCamVideoDecoder sharedDecoder] reset];
            [[VCamRingBuffer sharedBuffer] reset];
            [[VCamRingBuffer micBuffer] reset];
        }

        close(fd);
        _listenFd = -1;
        [NSThread sleepForTimeInterval:1.0];
    }
}

- (void)_runMicAcceptLoop {
    while (YES) {
        int fd = socket(AF_INET6, SOCK_STREAM, 0);
        BOOL isV6 = (fd >= 0);
        if (!isV6) fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            [NSThread sleepForTimeInterval:2.0];
            continue;
        }
        int yes = 1;
        int no = 0;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
        int bindRes = -1;
        if (isV6) {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof(no));
            struct sockaddr_in6 addr6;
            memset(&addr6, 0, sizeof(addr6));
            addr6.sin6_family = AF_INET6;
            addr6.sin6_addr = in6addr_any;
            addr6.sin6_port = htons(_micListenPort);
            bindRes = bind(fd, (struct sockaddr *)&addr6, sizeof(addr6));
        } else {
            struct sockaddr_in addr;
            memset(&addr, 0, sizeof(addr));
            addr.sin_family = AF_INET;
            addr.sin_addr.s_addr = htonl(INADDR_ANY);
            addr.sin_port = htons(_micListenPort);
            bindRes = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
        }
        if (bindRes < 0 || listen(fd, 2) < 0) {
            close(fd);
            [NSThread sleepForTimeInterval:2.0];
            continue;
        }
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Sidecar Mic TCP server listening on port %u", _micListenPort);

        while (YES) {
            struct sockaddr_storage cliAddr;
            socklen_t cliLen = sizeof(cliAddr);
            int cfd = accept(fd, (struct sockaddr *)&cliAddr, &cliLen);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }
            int nodelay = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
#ifdef SO_NOSIGPIPE
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nodelay, sizeof(nodelay));
#endif
            os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Sidecar Mic client connected on port %u", _micListenPort);
            [self _handleMicClient:cfd];
            os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Sidecar Mic client disconnected");
            close(cfd);
            [[VCamRingBuffer micBuffer] reset];
        }
        close(fd);
        [NSThread sleepForTimeInterval:1.0];
    }
}

- (void)_handleMicClient:(int)cfd {
    uint8_t hdr[VCAM_PKT_HEADER_SIZE];
    uint8_t *payloadBuf = NULL;
    size_t payloadCap = 0;

    while (readExact(cfd, hdr, VCAM_PKT_HEADER_SIZE)) {
        uint8_t pktType = hdr[0];
        uint32_t length = ((uint32_t)hdr[4] << 24) |
                          ((uint32_t)hdr[5] << 16) |
                          ((uint32_t)hdr[6] << 8)  |
                          ((uint32_t)hdr[7]);
        if (length > VCAM_MAX_PAYLOAD_SIZE) break;
        if (length > payloadCap) {
            uint8_t *newBuf = (uint8_t *)realloc(payloadBuf, length);
            if (!newBuf) break;
            payloadBuf = newBuf;
            payloadCap = length;
        }
        if (length > 0 && !readExact(cfd, payloadBuf, length)) break;

        @autoreleasepool {
            if (pktType == VCAM_PKT_MIC_PCM || pktType == VCAM_PKT_AUDIO_PCM) {
                if (length >= 2) {
                    [[VCamRingBuffer micBuffer] writeSamples:(const int16_t *)payloadBuf count:(length / 2)];
                }
            } else if (pktType == VCAM_PKT_CONTROL && length > 0) {
                [self _handleControlJSON:[NSData dataWithBytes:payloadBuf length:length]];
            }
        }
    }
    if (payloadBuf) free(payloadBuf);
}

- (void)_handleClient:(int)cfd {
    uint8_t hdr[VCAM_PKT_HEADER_SIZE];
    uint8_t *payloadBuf = NULL;
    size_t payloadCap = 0;

    while (readExact(cfd, hdr, VCAM_PKT_HEADER_SIZE)) {
        uint8_t pktType = hdr[0];
        uint32_t length = ((uint32_t)hdr[4] << 24) |
                          ((uint32_t)hdr[5] << 16) |
                          ((uint32_t)hdr[6] << 8)  |
                          ((uint32_t)hdr[7]);
        uint32_t ptsMs  = ((uint32_t)hdr[8] << 24) |
                          ((uint32_t)hdr[9] << 16) |
                          ((uint32_t)hdr[10] << 8) |
                          ((uint32_t)hdr[11]);

        if (length > VCAM_MAX_PAYLOAD_SIZE) {
            NSLog(@"[VirtualCam] Oversized packet: %u bytes, closing", length);
            break;
        }

        if (length > payloadCap) {
            uint8_t *newBuf = (uint8_t *)realloc(payloadBuf, length);
            if (!newBuf) break;
            payloadBuf = newBuf;
            payloadCap = length;
        }

        if (length > 0 && !readExact(cfd, payloadBuf, length)) {
            break;
        }

        @autoreleasepool {
            if (pktType == VCAM_PKT_VIDEO_H264) {
                VCamGameBridge *gameBridge = [VCamGameBridge sharedBridge];
                VCamVideoDecoder *dec = [VCamVideoDecoder sharedDecoder];
                if (!gameBridge.gameLiveActive || dec.videoWidth == 0) {
                    [dec decodeAnnexB:payloadBuf length:length ptsMs:ptsMs];
                }
                [gameBridge onH264AnnexB:payloadBuf length:length flags:hdr[1] ptsMs:ptsMs];
            } else if (pktType == VCAM_PKT_AUDIO_PCM) {
                if (length >= 2) {
                    VCamGameBridge *gameBridge = [VCamGameBridge sharedBridge];
                    if (gameBridge.gameLiveActive) {
                        [gameBridge onAudioPCM:(const int16_t *)payloadBuf count:(length / 2) ptsMs:ptsMs];
                    } else {
                        [[VCamRingBuffer sharedBuffer] writeSamples:(const int16_t *)payloadBuf count:(length / 2)];
                    }
                }
            } else if (pktType == VCAM_PKT_MIC_PCM) {
                if (length >= 2) {
                    [[VCamRingBuffer micBuffer] writeSamples:(const int16_t *)payloadBuf count:(length / 2)];
                }
            } else if (pktType == VCAM_PKT_CONTROL && length > 0) {
                [self _handleControlJSON:[NSData dataWithBytes:payloadBuf length:length]];
            }
        }
    }

    if (payloadBuf) free(payloadBuf);
}

- (void)_handleControlJSON:(NSData *)data {
    NSError *err = nil;
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![dict isKindOfClass:[NSDictionary class]]) return;

    NSString *modeStr = dict[@"mode"];
    if ([modeStr isKindOfClass:[NSString class]]) {
        if ([modeStr isEqualToString:@"stream"]) {
            self.mode = VCamModeStream;
        } else if ([modeStr isEqualToString:@"testcard"]) {
            self.mode = VCamModeTestCard;
        } else if ([modeStr isEqualToString:@"passthrough"]) {
            self.mode = VCamModePassthrough;
        }
    }

    NSNumber *rot = dict[@"rotation"];
    if ([rot isKindOfClass:[NSNumber class]]) {
        int r = rot.intValue % 360;
        if (r < 0) r += 360;
        if (r == 0 || r == 90 || r == 180 || r == 270) {
            self.rotationDegrees = r;
        }
    }

    NSNumber *aud = dict[@"audioEnabled"];
    if ([aud isKindOfClass:[NSNumber class]]) {
        self.audioEnabled = aud.boolValue;
    }

    NSNumber *micVol = dict[@"micVolume"];
    if ([micVol isKindOfClass:[NSNumber class]]) {
        float v = micVol.floatValue;
        if (v < 0.0f) v = 0.0f;
        if (v > 2.0f) v = 2.0f;
        self.micVolume = v;
    }

    NSLog(@"[VirtualCam] Control updated: mode=%d rot=%d audio=%d micVol=%.2f",
          (int)self.mode, self.rotationDegrees, (int)self.audioEnabled, self.micVolume);
}

static NSString *fourCCString(OSType code) {
    char s[5] = {
        (char)((code >> 24) & 0xFF),
        (char)((code >> 16) & 0xFF),
        (char)((code >> 8)  & 0xFF),
        (char)(code & 0xFF),
        0
    };
    return [NSString stringWithUTF8String:s] ?: @"";
}

- (void)_sendTelemetryIfConnected {
    os_unfair_lock_lock(&_clientLock);
    int cfd = _clientFd;
    os_unfair_lock_unlock(&_clientLock);
    if (cfd < 0) return;

    os_unfair_lock_lock(&_statsLock);
    size_t w = _camWidth;
    size_t h = _camHeight;
    OSType fmt = _camFormat;
    uint64_t vHits = _videoHits;
    uint64_t acHits = _audioCaptureHits;
    uint64_t auHits = _audioUnitHits;
    double auRate = _audioUnitSampleRate;
    UInt32 auCh = _audioUnitChannels;
    BOOL auFloat = _audioUnitIsFloat;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double dt = (_lastTelemetryTime > 0) ? (now - _lastTelemetryTime) : 1.0;
    double fps = (dt > 0.05) ? ((double)(vHits - _lastVideoHitsForFps) / dt) : 0.0;
    _lastVideoHitsForFps = vHits;
    _lastTelemetryTime = now;
    os_unfair_lock_unlock(&_statsLock);

    if (!isfinite(fps)) fps = 0.0;
    if (!isfinite(auRate)) auRate = 0.0;

    NSString *modeStr = (self.mode == VCamModeStream) ? @"stream" :
                        (self.mode == VCamModeTestCard) ? @"testcard" : @"passthrough";

    NSData *json = nil;
    @try {
        NSDictionary *tel = @{
            @"bundleId": [[NSBundle mainBundle] bundleIdentifier] ?: @"",
            @"port": @(_listenPort),
            @"mode": modeStr,
            @"rotation": @(self.rotationDegrees),
            @"camWidth": @(w),
            @"camHeight": @(h),
            @"camFormat": fourCCString(fmt),
            @"camFps": @(round(fps * 10.0) / 10.0),
            @"videoHits": @(vHits),
            @"audioCaptureHits": @(acHits),
            @"audioUnitHits": @(auHits),
            @"audioUnitRate": @(auRate),
            @"audioUnitChannels": @(auCh),
            @"audioUnitFloat": @(auFloat),
            @"hasFrame": @([[VCamVideoDecoder sharedDecoder] hasFreshFrame]),
            @"audioActive": @([[VCamRingBuffer sharedBuffer] isActive]),
            @"micActive": @([[VCamRingBuffer micBuffer] isActive]),
            @"micVolume": @(self.micVolume),
            @"gameLiveActive": @([[VCamGameBridge sharedBridge] gameLiveActive]),
            @"gameVideoSent": @([[VCamGameBridge sharedBridge] gameVideoSentCount]),
            @"gameAudioSent": @([[VCamGameBridge sharedBridge] gameAudioSentCount])
        };
        json = [NSJSONSerialization dataWithJSONObject:tel options:0 error:nil];
    } @catch (NSException *ex) {
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Telemetry serialize exception: %{public}@", ex);
        return;
    }
    if (!json) return;

    uint8_t hdr[VCAM_PKT_HEADER_SIZE];
    memset(hdr, 0, sizeof(hdr));
    hdr[0] = VCAM_PKT_TELEMETRY;
    uint32_t len = (uint32_t)json.length;
    hdr[4] = (len >> 24) & 0xFF;
    hdr[5] = (len >> 16) & 0xFF;
    hdr[6] = (len >> 8)  & 0xFF;
    hdr[7] = len & 0xFF;

    os_unfair_lock_lock(&_clientLock);
    if (_clientFd == cfd) {
        writeExact(cfd, hdr, sizeof(hdr));
        writeExact(cfd, (const uint8_t *)json.bytes, json.length);
    }
    os_unfair_lock_unlock(&_clientLock);
}

@end
