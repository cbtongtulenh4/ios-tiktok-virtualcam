#import "VCamVideoDecoder.h"
#import <VideoToolbox/VideoToolbox.h>
#import <os/lock.h>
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
    CVPixelBufferPoolRef _dstPool;
    size_t _poolWidth;
    size_t _poolHeight;
    OSType _poolFormat;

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
    if (_dstPool) CVPixelBufferPoolRelease(_dstPool);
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
        NSLog(@"[VirtualCam] Failed to create H264 format desc: %d", (int)status);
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
        NSLog(@"[VirtualCam] Failed to create VTDecompressionSession: %d", (int)status);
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
        NSLog(@"[VirtualCam] Decode session invalidated (%d), recreating", (int)status);
        if (_decodeSession) {
            VTDecompressionSessionInvalidate(_decodeSession);
            CFRelease(_decodeSession);
            _decodeSession = NULL;
        }
    }
}

- (CVPixelBufferPoolRef)_poolForWidth:(size_t)w height:(size_t)h format:(OSType)fmt isRot:(BOOL)isRot {
    CVPixelBufferPoolRef *poolPtr = isRot ? &_rotPool : &_dstPool;
    size_t *wPtr = isRot ? &_rotPoolWidth : &_poolWidth;
    size_t *hPtr = isRot ? &_rotPoolHeight : &_poolHeight;
    OSType *fPtr = isRot ? &_rotPoolFormat : &_poolFormat;

    if (*poolPtr && *wPtr == w && *hPtr == h && *fPtr == fmt) {
        return *poolPtr;
    }
    if (*poolPtr) {
        CVPixelBufferPoolRelease(*poolPtr);
        *poolPtr = NULL;
    }

    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(fmt),
        (id)kCVPixelBufferWidthKey : @(w),
        (id)kCVPixelBufferHeightKey : @(h),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    CVReturn ret = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, poolPtr);
    if (ret != kCVReturnSuccess) {
        *poolPtr = NULL;
        return NULL;
    }
    *wPtr = w;
    *hPtr = h;
    *fPtr = fmt;
    return *poolPtr;
}

- (nullable CVPixelBufferRef)copyLatestFrameWithWidth:(size_t)width
                                               height:(size_t)height
                                          pixelFormat:(OSType)pixelFormat
                                      rotationDegrees:(int)rotationDegrees {
    os_unfair_lock_lock(&_frameLock);
    CVPixelBufferRef src = _latestFrame ? CVPixelBufferRetain(_latestFrame) : NULL;
    os_unfair_lock_unlock(&_frameLock);
    if (!src) return NULL;

    // Fast path: exact match and no rotation
    if (rotationDegrees == 0 &&
        CVPixelBufferGetWidth(src) == width &&
        CVPixelBufferGetHeight(src) == height &&
        CVPixelBufferGetPixelFormatType(src) == pixelFormat) {
        return src; // already retained
    }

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

        CVPixelBufferPoolRef rPool = [self _poolForWidth:rotW height:rotH format:srcFmt isRot:YES];
        if (rPool && CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, rPool, &rotatedBuf) == kCVReturnSuccess) {
            if (VTPixelRotationSessionRotateImage(_rotationSession, src, rotatedBuf) == noErr) {
                transferSrc = rotatedBuf;
            } else {
                CVPixelBufferRelease(rotatedBuf);
                rotatedBuf = NULL;
            }
        }
    }

    // If rotatedBuf already matches destination, return it directly
    if (rotatedBuf &&
        CVPixelBufferGetWidth(rotatedBuf) == width &&
        CVPixelBufferGetHeight(rotatedBuf) == height &&
        CVPixelBufferGetPixelFormatType(rotatedBuf) == pixelFormat) {
        os_unfair_lock_unlock(&_transferLock);
        CVPixelBufferRelease(src);
        return rotatedBuf;
    }

    CVPixelBufferRef dst = NULL;
    CVPixelBufferPoolRef dPool = [self _poolForWidth:width height:height format:pixelFormat isRot:NO];
    if (dPool && _transferSession &&
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, dPool, &dst) == kCVReturnSuccess) {
        OSStatus st = VTPixelTransferSessionTransferImage(_transferSession, transferSrc, dst);
        if (st != noErr) {
            CVPixelBufferRelease(dst);
            dst = NULL;
        }
    }

    os_unfair_lock_unlock(&_transferLock);
    if (rotatedBuf) CVPixelBufferRelease(rotatedBuf);
    CVPixelBufferRelease(src);
    return dst;
}

- (nullable CVPixelBufferRef)copyTestCardWithWidth:(size_t)width
                                            height:(size_t)height
                                       pixelFormat:(OSType)pixelFormat {
    os_unfair_lock_lock(&_transferLock);
    CVPixelBufferPoolRef pool = [self _poolForWidth:width height:height format:pixelFormat isRot:NO];
    CVPixelBufferRef buf = NULL;
    if (pool) {
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buf);
    }
    uint32_t frame = _testCardFrameCounter++;
    os_unfair_lock_unlock(&_transferLock);

    if (!buf) return NULL;

    CVPixelBufferLockBaseAddress(buf, 0);
    if (CVPixelBufferIsPlanar(buf)) {
        // NV12 (420f / 420v)
        uint8_t *yPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buf, 0);
        size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
        uint8_t *uvPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buf, 1);
        size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(buf, 1);

        // SMPTE-like 8 vertical color bars in Y, U, V
        static const uint8_t barY[8] = { 235, 210, 170, 145, 106,  81,  41,  16 };
        static const uint8_t barU[8] = { 128,  16, 166,  54, 202,  90, 240, 128 };
        static const uint8_t barV[8] = { 128, 146,  16,  34, 222, 240, 110, 128 };

        size_t moveY = (frame * 6) % height;
        for (size_t y = 0; y < height; y++) {
            uint8_t *row = yPlane + y * yStride;
            BOOL isMovingBar = (y >= moveY && y < moveY + 24);
            for (size_t x = 0; x < width; x++) {
                if (isMovingBar) {
                    row[x] = 240;
                } else {
                    size_t bar = (x * 8) / width;
                    if (bar > 7) bar = 7;
                    row[x] = barY[bar];
                }
            }
        }
        for (size_t y = 0; y < height / 2; y++) {
            uint8_t *row = uvPlane + y * uvStride;
            for (size_t x = 0; x < width / 2; x++) {
                size_t bar = (x * 16) / width;
                if (bar > 7) bar = 7;
                row[x * 2]     = barU[bar];
                row[x * 2 + 1] = barV[bar];
            }
        }
    } else {
        // BGRA fallback
        uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(buf);
        size_t stride = CVPixelBufferGetBytesPerRow(buf);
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
    }
    CVPixelBufferUnlockBaseAddress(buf, 0);
    return buf;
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
