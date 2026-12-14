#import "VCamHooks.h"
#import "VCamServer.h"
#import "VCamVideoDecoder.h"
#import "VCamRingBuffer.h"
#import "fishhook.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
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

    VCamRingBuffer *ring = [VCamRingBuffer sharedBuffer];
    if (!srv.audioEnabled || srv.mode == VCamModePassthrough || ![ring isActive]) {
        return st;
    }

    if (asbd.mFormatID != kAudioFormatLinearPCM) {
        return st;
    }

    if (ioData->mNumberBuffers == 1) {
        AudioBuffer *buf = &ioData->mBuffers[0];
        if (!buf->mData) return st;
        UInt32 ch = buf->mNumberChannels > 0 ? buf->mNumberChannels : 1;
        if (!isFloat && asbd.mBitsPerChannel == 16 &&
            buf->mDataByteSize >= inNumberFrames * ch * sizeof(int16_t)) {
            [ring readInt16:(int16_t *)buf->mData
                 frameCount:inNumberFrames
           targetSampleRate:asbd.mSampleRate
                   channels:ch
                interleaved:YES];
        } else if (isFloat && asbd.mBitsPerChannel == 32 &&
                   buf->mDataByteSize >= inNumberFrames * ch * sizeof(float)) {
            [ring readFloat32:(float *)buf->mData
                   frameCount:inNumberFrames
             targetSampleRate:asbd.mSampleRate
                     channels:ch
                  interleaved:YES];
        }
    } else if (ioData->mNumberBuffers > 1) {
        // Non-interleaved: read mono into buffer 0, mirror to remaining buffers
        AudioBuffer *b0 = &ioData->mBuffers[0];
        if (!b0->mData) return st;
        if (!isFloat && asbd.mBitsPerChannel == 16 &&
            b0->mDataByteSize >= inNumberFrames * sizeof(int16_t)) {
            [ring readInt16:(int16_t *)b0->mData
                 frameCount:inNumberFrames
           targetSampleRate:asbd.mSampleRate
                   channels:1
                interleaved:NO];
            for (UInt32 i = 1; i < ioData->mNumberBuffers; i++) {
                if (ioData->mBuffers[i].mData &&
                    ioData->mBuffers[i].mDataByteSize >= inNumberFrames * sizeof(int16_t)) {
                    memcpy(ioData->mBuffers[i].mData, b0->mData, inNumberFrames * sizeof(int16_t));
                }
            }
        } else if (isFloat && asbd.mBitsPerChannel == 32 &&
                   b0->mDataByteSize >= inNumberFrames * sizeof(float)) {
            [ring readFloat32:(float *)b0->mData
                   frameCount:inNumberFrames
             targetSampleRate:asbd.mSampleRate
                     channels:1
                  interleaved:NO];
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

static NSString *const kVCamSpoofDeviceType = @"iPhone15,2";
static NSString *const kVCamSpoofDeviceTypeEncoded = @"iPhone15%2C2";

static BOOL vcamIsPreScheduleStreamURL(id urlObj) {
    if (![urlObj isKindOfClass:[NSString class]]) return NO;
    return [(NSString *)urlObj containsString:@"pre_schedule_stream"];
}

static NSDictionary *vcamSpoofCommonParams(NSDictionary *params) {
    if (![params isKindOfClass:[NSDictionary class]]) {
        return @{ @"device_type": kVCamSpoofDeviceType };
    }
    NSMutableDictionary *mut = [params mutableCopy];
    mut[@"device_type"] = kVCamSpoofDeviceType;
    if (mut[@"device_model"]) {
        mut[@"device_model"] = kVCamSpoofDeviceType;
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

// 1. IESLiveHTTPClientWrapper -URLString:appendCommonParams:
static NSString *(*orig_iesAppendCommonParams)(id, SEL, NSString *, NSDictionary *);
static NSString *hooked_iesAppendCommonParams(id self, SEL _cmd, NSString *urlString, NSDictionary *commonParams) {
    if (vcamIsPreScheduleStreamURL(urlString)) {
        NSDictionary *spoofedParams = vcamSpoofCommonParams(commonParams);
        NSString *res = orig_iesAppendCommonParams(self, _cmd, vcamSpoofDeviceTypeInURL(urlString), spoofedParams);
        res = vcamSpoofDeviceTypeInURL(res);
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam][1080p] Rewrote pre_schedule_stream via IESLiveHTTPClientWrapper");
        return res;
    }
    return orig_iesAppendCommonParams(self, _cmd, urlString, commonParams);
}

// 2. TTHTTPRequestSerializerBaseChromium & TTDefaultHTTPRequestSerializer
typedef id (*TTSerializerURLReqIMP)(id, SEL, NSString *, NSDictionary *, id, NSString *, id, NSDictionary *);
static TTSerializerURLReqIMP orig_ttChromiumURLReq = NULL;
static TTSerializerURLReqIMP orig_ttDefaultURLReq = NULL;

static id hooked_ttChromiumURLReq(id self, SEL _cmd, NSString *url, NSDictionary *headers, id params, NSString *method, id bodyBlock, NSDictionary *commonParams) {
    if (vcamIsPreScheduleStreamURL(url)) {
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam][1080p] Rewrote pre_schedule_stream via TTHTTPRequestSerializerBaseChromium");
        return orig_ttChromiumURLReq(self, _cmd, vcamSpoofDeviceTypeInURL(url), headers, params, method, bodyBlock, vcamSpoofCommonParams(commonParams));
    }
    return orig_ttChromiumURLReq(self, _cmd, url, headers, params, method, bodyBlock, commonParams);
}

static id hooked_ttDefaultURLReq(id self, SEL _cmd, NSString *url, NSDictionary *headers, id params, NSString *method, id bodyBlock, NSDictionary *commonParams) {
    if (vcamIsPreScheduleStreamURL(url)) {
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam][1080p] Rewrote pre_schedule_stream via TTDefaultHTTPRequestSerializer");
        return orig_ttDefaultURLReq(self, _cmd, vcamSpoofDeviceTypeInURL(url), headers, params, method, bodyBlock, vcamSpoofCommonParams(commonParams));
    }
    return orig_ttDefaultURLReq(self, _cmd, url, headers, params, method, bodyBlock, commonParams);
}

// 3. Force canGoLive1080p = YES on TTLHScheduleStreamData & LyraxGearScheduleData
static BOOL hooked_canGoLive1080p_YES(id self, SEL _cmd) {
    return YES;
}

// 4. Diagnostic log on TTLHScheduleStreamData -setResolutionListAll:
static void (*orig_setResolutionListAll)(id, SEL, NSArray *);
static void hooked_setResolutionListAll(id self, SEL _cmd, NSArray *list) {
    os_log_error(OS_LOG_DEFAULT, "[VirtualCam][1080p] setResolutionListAll count=%lu", (unsigned long)list.count);
    orig_setResolutionListAll(self, _cmd, list);
}

static BOOL gLive1080HooksInstalled = NO;

static void installLive1080Hooks(void) {
    if (gLive1080HooksInstalled) return;

    int hookedCount = 0;

    Class iesClientCls = NSClassFromString(@"IESLiveHTTPClientWrapper");
    if (iesClientCls) {
        Method m = class_getInstanceMethod(iesClientCls, NSSelectorFromString(@"URLString:appendCommonParams:"));
        if (m && method_getImplementation(m) != (IMP)hooked_iesAppendCommonParams) {
            orig_iesAppendCommonParams = (NSString *(*)(id, SEL, NSString *, NSDictionary *))method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_iesAppendCommonParams);
            hookedCount++;
        }
    }

    SEL serSel = NSSelectorFromString(@"URLRequestWithURL:headerField:params:method:constructingBodyBlock:commonParams:");
    Class chromiumSerCls = NSClassFromString(@"TTHTTPRequestSerializerBaseChromium");
    if (chromiumSerCls) {
        Method m = class_getInstanceMethod(chromiumSerCls, serSel);
        if (m && method_getImplementation(m) != (IMP)hooked_ttChromiumURLReq) {
            orig_ttChromiumURLReq = (TTSerializerURLReqIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_ttChromiumURLReq);
            hookedCount++;
        }
    }

    Class defaultSerCls = NSClassFromString(@"TTDefaultHTTPRequestSerializer");
    if (defaultSerCls) {
        Method m = class_getInstanceMethod(defaultSerCls, serSel);
        if (m && method_getImplementation(m) != (IMP)hooked_ttDefaultURLReq &&
            method_getImplementation(m) != (IMP)hooked_ttChromiumURLReq) {
            orig_ttDefaultURLReq = (TTSerializerURLReqIMP)method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_ttDefaultURLReq);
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

    if (hookedCount > 0) {
        gLive1080HooksInstalled = YES;
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam][1080p] Installed %d LIVE 1080p hooks", hookedCount);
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
    });
}

@end
