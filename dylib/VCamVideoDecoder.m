#import "VCamVideoDecoder.h"
#import <VideoToolbox/VideoToolbox.h>
#import <os/lock.h>
#import <os/log.h>
#import <string.h>

static void VCamDecompressionCallback(void *decompressionOutputRefCon,
                                      void *sourceFrameRefCon,
                                      OSStatus status,
                                      VTDecodeInfoFlags infoFlags,
                                      CVImageBufferRef imageBuffer,
                                      CMTime presentationTimeStamp,
                                      CMTime presentationDuration);

@interface VCamVideoDecoder ()
- (void)_didDecodePixelBuffer:(CVPixelBufferRef)pixelBuffer;
@end

@interface VCamVideoDecoder ()
@property (atomic, readwrite) int32_t videoWidth;
@property (atomic, readwrite) int32_t videoHeight;
@end

@implementation VCamVideoDecoder {
    os_unfair_lock _frameLock;
    CVPixelBufferRef _latestFrame;
    CFAbsoluteTime _latestFrameTime;

    // Decoder state (accessed on receiver thread)
    NSData *_sps;
    NSData *_pps;
    CMVideoFormatDescriptionRef _formatDesc;
    VTDecompressionSessionRef _decodeSession;

    // Transfer / rotation / pool state (accessed on camera delegate thread)
    os_unfair_lock _transferLock;
    VTPixelTransferSessionRef _transferSession;
    VTPixelRotationSessionRef _rotationSession;
    int _currentRotation;

    CVPixelBufferPoolRef _rotPool;
    size_t _rotPoolWidth;
    size_t _rotPoolHeight;
    OSType _rotPoolFormat;

    uint32_t _testCardFrameCounter;
}

+ (instancetype)sharedDecoder {
    static VCamVideoDecoder *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCamVideoDecoder alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _frameLock = OS_UNFAIR_LOCK_INIT;
        _transferLock = OS_UNFAIR_LOCK_INIT;
        _currentRotation = 0;

        VTPixelTransferSessionCreate(kCFAllocatorDefault, &_transferSession);
        if (_transferSession) {
            VTSessionSetProperty(_transferSession,
                                 kVTPixelTransferPropertyKey_ScalingMode,
                                 kVTScalingMode_CropSourceToCleanAperture);
        }
        VTPixelRotationSessionCreate(kCFAllocatorDefault, &_rotationSession);
    }
    return self;
}

- (void)dealloc {
    [self reset];
    if (_transferSession) CFRelease(_transferSession);
    if (_rotationSession) CFRelease(_rotationSession);
    if (_rotPool) CVPixelBufferPoolRelease(_rotPool);
}

- (void)reset {
    if (_decodeSession) {
        VTDecompressionSessionInvalidate(_decodeSession);
        CFRelease(_decodeSession);
        _decodeSession = NULL;
    }
    if (_formatDesc) {
        CFRelease(_formatDesc);
        _formatDesc = NULL;
    }
    _sps = nil;
    _pps = nil;

    os_unfair_lock_lock(&_frameLock);
    if (_latestFrame) {
        CVPixelBufferRelease(_latestFrame);
        _latestFrame = NULL;
    }
    _latestFrameTime = 0;
    os_unfair_lock_unlock(&_frameLock);
}

- (BOOL)hasFreshFrame {
    os_unfair_lock_lock(&_frameLock);
    BOOL ok = (_latestFrame != NULL) && ((CFAbsoluteTimeGetCurrent() - _latestFrameTime) < 3.0);
    os_unfair_lock_unlock(&_frameLock);
    return ok;
}

- (void)_didDecodePixelBuffer:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer) return;
    CVPixelBufferRetain(pixelBuffer);
    os_unfair_lock_lock(&_frameLock);
    if (_latestFrame) {
        CVPixelBufferRelease(_latestFrame);
    }
    _latestFrame = pixelBuffer;
    _latestFrameTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&_frameLock);
}

- (BOOL)_ensureDecompressionSession {
    if (_decodeSession && _formatDesc) return YES;
    if (!_sps || !_pps) return NO;

    const uint8_t *paramSets[2] = { (const uint8_t *)_sps.bytes, (const uint8_t *)_pps.bytes };
    const size_t paramSizes[2] = { _sps.length, _pps.length };

    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault, 2, paramSets, paramSizes, 4, &fmt);
    if (status != noErr || !fmt) {
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Failed to create H264 format desc: %d", (int)status);
        return NO;
    }

    NSDictionary *destAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = VCamDecompressionCallback,
        .decompressionOutputRefCon = (__bridge void *)self
    };

    VTDecompressionSessionRef session = NULL;
    status = VTDecompressionSessionCreate(
        kCFAllocatorDefault,
        fmt,
        NULL,
        (__bridge CFDictionaryRef)destAttrs,
        &cb,
        &session);
    if (status != noErr || !session) {
        CFRelease(fmt);
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Failed to create VTDecompressionSession: %d", (int)status);
        return NO;
    }

    VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);

    if (_decodeSession) {
        VTDecompressionSessionInvalidate(_decodeSession);
        CFRelease(_decodeSession);
    }
    if (_formatDesc) {
        CFRelease(_formatDesc);
    }
    _formatDesc = fmt;
    _decodeSession = session;
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fmt);
    if (dims.width > 0 && dims.height > 0) {
        self.videoWidth = dims.width;
        self.videoHeight = dims.height;
    }
    return YES;
}

static size_t findStartCode(const uint8_t *buf, size_t len, size_t start, size_t *scLenOut) {
    for (size_t i = start; i + 3 <= len; i++) {
        if (buf[i] == 0 && buf[i+1] == 0) {
            if (buf[i+2] == 1) {
                if (scLenOut) *scLenOut = 3;
                return i;
            }
            if (i + 3 < len && buf[i+2] == 0 && buf[i+3] == 1) {
                if (scLenOut) *scLenOut = 4;
                return i;
            }
        }
    }
    return SIZE_MAX;
}

- (void)decodeAnnexB:(const uint8_t *)data length:(size_t)length ptsMs:(uint32_t)ptsMs {
    if (!data || length < 4) return;

    NSMutableData *avccPayload = [NSMutableData dataWithCapacity:length + 16];
    BOOL paramsChanged = NO;

    size_t scLen = 0;
    size_t pos = findStartCode(data, length, 0, &scLen);
    while (pos != SIZE_MAX) {
        size_t naluStart = pos + scLen;
        size_t nextScLen = 0;
        size_t nextPos = findStartCode(data, length, naluStart, &nextScLen);
        size_t naluEnd = (nextPos == SIZE_MAX) ? length : nextPos;

        if (naluEnd > naluStart) {
            const uint8_t *nalu = data + naluStart;
            size_t naluLen = naluEnd - naluStart;
            uint8_t naluType = nalu[0] & 0x1F;

            if (naluType == 7) { // SPS
                NSData *newSps = [NSData dataWithBytes:nalu length:naluLen];
                if (!_sps || ![_sps isEqualToData:newSps]) {
                    _sps = newSps;
                    paramsChanged = YES;
                }
            } else if (naluType == 8) { // PPS
                NSData *newPps = [NSData dataWithBytes:nalu length:naluLen];
                if (!_pps || ![_pps isEqualToData:newPps]) {
                    _pps = newPps;
                    paramsChanged = YES;
                }
            } else if (naluType == 1 || naluType == 5) { // Non-IDR or IDR slice
                uint32_t beLen = CFSwapInt32HostToBig((uint32_t)naluLen);
                [avccPayload appendBytes:&beLen length:4];
                [avccPayload appendBytes:nalu length:naluLen];
            }
        }

        pos = nextPos;
        scLen = nextScLen;
    }

    if (paramsChanged) {
        if (_decodeSession) {
            VTDecompressionSessionInvalidate(_decodeSession);
            CFRelease(_decodeSession);
            _decodeSession = NULL;
        }
        if (_formatDesc) {
            CFRelease(_formatDesc);
            _formatDesc = NULL;
        }
    }

    if (avccPayload.length == 0) return;
    if (![self _ensureDecompressionSession]) return;

    CMBlockBufferRef blockBuf = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        NULL,
        avccPayload.length,
        kCFAllocatorDefault,
        NULL,
        0,
        avccPayload.length,
        0,
        &blockBuf);
    if (status != kCMBlockBufferNoErr || !blockBuf) return;

    status = CMBlockBufferReplaceDataBytes(avccPayload.bytes, blockBuf, 0, avccPayload.length);
    if (status != kCMBlockBufferNoErr) {
        CFRelease(blockBuf);
        return;
    }

    CMSampleTimingInfo timing = {
        .duration = CMTimeMake(1, 30),
        .presentationTimeStamp = CMTimeMake(ptsMs, 1000),
        .decodeTimeStamp = kCMTimeInvalid
    };
    size_t sampleSize = avccPayload.length;
    CMSampleBufferRef sampleBuf = NULL;
    status = CMSampleBufferCreateReady(
        kCFAllocatorDefault,
        blockBuf,
        _formatDesc,
        1,
        1,
        &timing,
        1,
        &sampleSize,
        &sampleBuf);
    CFRelease(blockBuf);

    if (status != noErr || !sampleBuf) return;

    VTDecodeInfoFlags outFlags = 0;
    status = VTDecompressionSessionDecodeFrame(_decodeSession, sampleBuf, 0, NULL, &outFlags);
    CFRelease(sampleBuf);

    if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr) {
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Decode session invalidated (%d), recreating", (int)status);
        if (_decodeSession) {
            VTDecompressionSessionInvalidate(_decodeSession);
            CFRelease(_decodeSession);
            _decodeSession = NULL;
        }
    }
}

- (CVPixelBufferPoolRef)_rotPoolForWidth:(size_t)w height:(size_t)h format:(OSType)fmt {
    if (_rotPool && _rotPoolWidth == w && _rotPoolHeight == h && _rotPoolFormat == fmt) {
        return _rotPool;
    }
    if (_rotPool) {
        CVPixelBufferPoolRelease(_rotPool);
        _rotPool = NULL;
    }
    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(fmt),
        (id)kCVPixelBufferWidthKey : @(w),
        (id)kCVPixelBufferHeightKey : @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    CVReturn ret = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &_rotPool);
    if (ret != kCVReturnSuccess) {
        _rotPool = NULL;
        return NULL;
    }
    _rotPoolWidth = w;
    _rotPoolHeight = h;
    _rotPoolFormat = fmt;
    return _rotPool;
}

- (BOOL)renderLatestFrameIntoPixelBuffer:(CVPixelBufferRef)dstBuf
                         rotationDegrees:(int)rotationDegrees {
    if (!dstBuf) return NO;

    os_unfair_lock_lock(&_frameLock);
    CVPixelBufferRef src = _latestFrame ? CVPixelBufferRetain(_latestFrame) : NULL;
    os_unfair_lock_unlock(&_frameLock);
    if (!src) return NO;

    BOOL ok = NO;
    os_unfair_lock_lock(&_transferLock);

    CVPixelBufferRef transferSrc = src;
    CVPixelBufferRef rotatedBuf = NULL;

    if (rotationDegrees != 0 && _rotationSession) {
        if (rotationDegrees != _currentRotation) {
            CFStringRef rotProp = kVTRotation_0;
            if (rotationDegrees == 90) rotProp = kVTRotation_CW90;
            else if (rotationDegrees == 180) rotProp = kVTRotation_180;
            else if (rotationDegrees == 270) rotProp = kVTRotation_CCW90;
            VTSessionSetProperty(_rotationSession, kVTPixelRotationPropertyKey_Rotation, rotProp);
            _currentRotation = rotationDegrees;
        }
        size_t srcW = CVPixelBufferGetWidth(src);
        size_t srcH = CVPixelBufferGetHeight(src);
        size_t rotW = (rotationDegrees == 90 || rotationDegrees == 270) ? srcH : srcW;
        size_t rotH = (rotationDegrees == 90 || rotationDegrees == 270) ? srcW : srcH;
        OSType srcFmt = CVPixelBufferGetPixelFormatType(src);

        CVPixelBufferPoolRef rPool = [self _rotPoolForWidth:rotW height:rotH format:srcFmt];
        if (rPool && CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, rPool, &rotatedBuf) == kCVReturnSuccess) {
            if (VTPixelRotationSessionRotateImage(_rotationSession, src, rotatedBuf) == noErr) {
                transferSrc = rotatedBuf;
            } else {
                CVPixelBufferRelease(rotatedBuf);
                rotatedBuf = NULL;
            }
        }
    }

    if (_transferSession) {
        OSStatus st = VTPixelTransferSessionTransferImage(_transferSession, transferSrc, dstBuf);
        ok = (st == noErr);
    }

    os_unfair_lock_unlock(&_transferLock);
    if (rotatedBuf) CVPixelBufferRelease(rotatedBuf);
    CVPixelBufferRelease(src);
    return ok;
}

- (BOOL)renderTestCardIntoPixelBuffer:(CVPixelBufferRef)dstBuf {
    if (!dstBuf) return NO;

    size_t width = CVPixelBufferGetWidth(dstBuf);
    size_t height = CVPixelBufferGetHeight(dstBuf);
    if (width < 16 || height < 16) return NO;

    os_unfair_lock_lock(&_transferLock);
    uint32_t frame = _testCardFrameCounter++;
    os_unfair_lock_unlock(&_transferLock);

    if (CVPixelBufferLockBaseAddress(dstBuf, 0) != kCVReturnSuccess) {
        return NO;
    }

    BOOL rendered = NO;
    OSType fmt = CVPixelBufferGetPixelFormatType(dstBuf);
    if (CVPixelBufferIsPlanar(dstBuf) &&
        CVPixelBufferGetPlaneCount(dstBuf) >= 2 &&
        (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
         fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)) {
        uint8_t *yPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dstBuf, 0);
        size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(dstBuf, 0);
        size_t yH = CVPixelBufferGetHeightOfPlane(dstBuf, 0);
        size_t yW = CVPixelBufferGetWidthOfPlane(dstBuf, 0);

        uint8_t *uvPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dstBuf, 1);
        size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(dstBuf, 1);
        size_t uvH = CVPixelBufferGetHeightOfPlane(dstBuf, 1);
        size_t uvW = CVPixelBufferGetWidthOfPlane(dstBuf, 1);

        if (yPlane && uvPlane && yStride >= yW && uvStride >= uvW * 2) {
            static const uint8_t barY[8] = { 235, 210, 170, 145, 106,  81,  41,  16 };
            static const uint8_t barU[8] = { 128,  16, 166,  54, 202,  90, 240, 128 };
            static const uint8_t barV[8] = { 128, 146,  16,  34, 222, 240, 110, 128 };

            size_t moveY = (frame * 6) % yH;
            for (size_t y = 0; y < yH; y++) {
                uint8_t *row = yPlane + y * yStride;
                BOOL isMovingBar = (y >= moveY && y < moveY + 24);
                for (size_t x = 0; x < yW; x++) {
                    if (isMovingBar) {
                        row[x] = 240;
                    } else {
                        size_t bar = (x * 8) / yW;
                        if (bar > 7) bar = 7;
                        row[x] = barY[bar];
                    }
                }
            }
            for (size_t y = 0; y < uvH; y++) {
                uint8_t *row = uvPlane + y * uvStride;
                for (size_t x = 0; x < uvW; x++) {
                    size_t bar = (x * 8) / uvW;
                    if (bar > 7) bar = 7;
                    row[x * 2]     = barU[bar];
                    row[x * 2 + 1] = barV[bar];
                }
            }
            rendered = YES;
        }
    } else if (fmt == kCVPixelFormatType_32BGRA) {
        uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(dstBuf);
        size_t stride = CVPixelBufferGetBytesPerRow(dstBuf);
        if (base && stride >= width * 4) {
            static const uint32_t colors[8] = {
                0xFFFFFFFF, 0xFFFFFF00, 0xFF00FFFF, 0xFF00FF00,
                0xFFFF00FF, 0xFFFF0000, 0xFF0000FF, 0xFF101010
            };
            size_t moveY = (frame * 6) % height;
            for (size_t y = 0; y < height; y++) {
                uint32_t *row = (uint32_t *)(base + y * stride);
                BOOL isMovingBar = (y >= moveY && y < moveY + 24);
                for (size_t x = 0; x < width; x++) {
                    size_t bar = (x * 8) / width;
                    if (bar > 7) bar = 7;
                    row[x] = isMovingBar ? 0xFFFFFFFF : colors[bar];
                }
            }
            rendered = YES;
        }
    }

    CVPixelBufferUnlockBaseAddress(dstBuf, 0);
    return rendered;
}

@end

static void VCamDecompressionCallback(void *decompressionOutputRefCon,
                                      void *sourceFrameRefCon,
                                      OSStatus status,
                                      VTDecodeInfoFlags infoFlags,
                                      CVImageBufferRef imageBuffer,
                                      CMTime presentationTimeStamp,
                                      CMTime presentationDuration) {
    if (status != noErr || !imageBuffer) return;
    VCamVideoDecoder *decoder = (__bridge VCamVideoDecoder *)decompressionOutputRefCon;
    [decoder _didDecodePixelBuffer:imageBuffer];
}
