#import "VCamHooks.h"
#import "VCamServer.h"
#import "VCamVideoDecoder.h"
#import "VCamRingBuffer.h"
#import "fishhook.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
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
    CVPixelBufferRef replacement = NULL;

    if (mode == VCamModeTestCard) {
        replacement = [[VCamVideoDecoder sharedDecoder] copyTestCardWithWidth:w height:h pixelFormat:fmt];
    } else if (mode == VCamModeStream) {
        VCamVideoDecoder *dec = [VCamVideoDecoder sharedDecoder];
        if ([dec hasFreshFrame]) {
            replacement = [dec copyLatestFrameWithWidth:w
                                                 height:h
                                            pixelFormat:fmt
                                        rotationDegrees:srv.rotationDegrees];
        }
    }

    if (!replacement) {
        [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
        return;
    }

    CMVideoFormatDescriptionRef fmtDesc = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, replacement, &fmtDesc);
    if (st != noErr || !fmtDesc) {
        CVPixelBufferRelease(replacement);
        [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
        return;
    }

    CMSampleTimingInfo timing;
    if (CMSampleBufferGetSampleTimingInfo(sampleBuffer, 0, &timing) != noErr) {
        timing.duration = CMSampleBufferGetDuration(sampleBuffer);
        timing.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        timing.decodeTimeStamp = kCMTimeInvalid;
    }

    CMSampleBufferRef newSample = NULL;
    st = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,
                                                  replacement,
                                                  fmtDesc,
                                                  &timing,
                                                  &newSample);
    CFRelease(fmtDesc);
    CVPixelBufferRelease(replacement);

    if (st == noErr && newSample) {
        [target captureOutput:output didOutputSampleBuffer:newSample fromConnection:connection];
        CFRelease(newSample);
    } else {
        [target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
    }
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
    });
}

@end
