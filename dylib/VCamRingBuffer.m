#import "VCamRingBuffer.h"
#import "VCamProtocol.h"
#import <os/lock.h>
#import <mach/mach_time.h>
#import <math.h>
#import <string.h>

static const NSUInteger kRingCapacity = VCAM_AUDIO_SAMPLE_RATE * 2; // 2 seconds mono 48kHz

@implementation VCamRingBuffer {
    os_unfair_lock _lock;
    int16_t _buffer[kRingCapacity];
    NSUInteger _readIdx;
    NSUInteger _writeIdx;
    NSUInteger _available;
    double _resampleFrac;
    int16_t _lastSample;
    CFAbsoluteTime _lastWriteTime;
}

+ (instancetype)sharedBuffer {
    static VCamRingBuffer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCamRingBuffer alloc] init];
    });
    return instance;
}

+ (instancetype)micBuffer {
    static VCamRingBuffer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCamRingBuffer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _readIdx = 0;
        _writeIdx = 0;
        _available = 0;
        _resampleFrac = 0.0;
        _lastSample = 0;
        _lastWriteTime = 0;
    }
    return self;
}

- (void)writeSamples:(const int16_t *)samples count:(NSUInteger)count {
    if (!samples || count == 0) return;

    os_unfair_lock_lock(&_lock);
    // Keep latency low: if buffer has > 250ms backlog, drop oldest to ~80ms
    NSUInteger maxBacklog = (NSUInteger)(VCAM_AUDIO_SAMPLE_RATE * 0.25);
    NSUInteger targetBacklog = (NSUInteger)(VCAM_AUDIO_SAMPLE_RATE * 0.08);
    if (_available + count > maxBacklog) {
        NSUInteger toDrop = (_available + count > targetBacklog) ? (_available + count - targetBacklog) : 0;
        if (toDrop > _available) toDrop = _available;
        _readIdx = (_readIdx + toDrop) % kRingCapacity;
        _available -= toDrop;
    }

    if (count >= kRingCapacity) {
        samples += (count - kRingCapacity);
        count = kRingCapacity;
        _readIdx = 0;
        _writeIdx = 0;
        _available = 0;
    }

    NSUInteger firstChunk = MIN(count, kRingCapacity - _writeIdx);
    memcpy(&_buffer[_writeIdx], samples, firstChunk * sizeof(int16_t));
    if (count > firstChunk) {
        memcpy(&_buffer[0], samples + firstChunk, (count - firstChunk) * sizeof(int16_t));
    }
    _writeIdx = (_writeIdx + count) % kRingCapacity;
    _available += count;
    if (_available > kRingCapacity) {
        NSUInteger overflow = _available - kRingCapacity;
        _readIdx = (_readIdx + overflow) % kRingCapacity;
        _available = kRingCapacity;
    }
    _lastWriteTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&_lock);
}

- (void)reset {
    os_unfair_lock_lock(&_lock);
    _readIdx = 0;
    _writeIdx = 0;
    _available = 0;
    _resampleFrac = 0.0;
    _lastSample = 0;
    _lastWriteTime = 0;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)isActive {
    os_unfair_lock_lock(&_lock);
    CFAbsoluteTime last = _lastWriteTime;
    os_unfair_lock_unlock(&_lock);
    if (last <= 0) return NO;
    return (CFAbsoluteTimeGetCurrent() - last) < 0.5;
}

- (int16_t)_nextResampledLocked:(double)ratio {
    if (_available == 0) {
        return 0;
    }
    if (fabs(ratio - 1.0) < 0.0001) {
        int16_t s = _buffer[_readIdx];
        _readIdx = (_readIdx + 1) % kRingCapacity;
        _available--;
        _lastSample = s;
        return s;
    }

    int16_t s0 = _buffer[_readIdx];
    int16_t s1 = (_available > 1) ? _buffer[(_readIdx + 1) % kRingCapacity] : s0;
    double val = (double)s0 + ((double)s1 - (double)s0) * _resampleFrac;

    _resampleFrac += ratio;
    NSUInteger step = (NSUInteger)_resampleFrac;
    _resampleFrac -= (double)step;
    if (step > _available) step = _available;
    _readIdx = (_readIdx + step) % kRingCapacity;
    _available -= step;

    if (val > 32767.0) val = 32767.0;
    if (val < -32768.0) val = -32768.0;
    _lastSample = (int16_t)val;
    return _lastSample;
}

- (NSUInteger)readInt16:(int16_t *)outBuf
             frameCount:(NSUInteger)frameCount
       targetSampleRate:(double)targetSampleRate
               channels:(NSUInteger)channels
            interleaved:(BOOL)interleaved {
    if (!outBuf || frameCount == 0) return 0;
    if (targetSampleRate <= 0) targetSampleRate = VCAM_AUDIO_SAMPLE_RATE;
    if (channels == 0) channels = 1;

    double ratio = (double)VCAM_AUDIO_SAMPLE_RATE / targetSampleRate;
    os_unfair_lock_lock(&_lock);
    for (NSUInteger i = 0; i < frameCount; i++) {
        int16_t sample = [self _nextResampledLocked:ratio];
        if (interleaved) {
            for (NSUInteger c = 0; c < channels; c++) {
                outBuf[i * channels + c] = sample;
            }
        } else {
            outBuf[i] = sample;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return frameCount;
}

- (NSUInteger)readFloat32:(float *)outBuf
               frameCount:(NSUInteger)frameCount
         targetSampleRate:(double)targetSampleRate
                 channels:(NSUInteger)channels
              interleaved:(BOOL)interleaved {
    if (!outBuf || frameCount == 0) return 0;
    if (targetSampleRate <= 0) targetSampleRate = VCAM_AUDIO_SAMPLE_RATE;
    if (channels == 0) channels = 1;

    double ratio = (double)VCAM_AUDIO_SAMPLE_RATE / targetSampleRate;
    os_unfair_lock_lock(&_lock);
    for (NSUInteger i = 0; i < frameCount; i++) {
        int16_t sample = [self _nextResampledLocked:ratio];
        float f = (float)sample / 32768.0f;
        if (interleaved) {
            for (NSUInteger c = 0; c < channels; c++) {
                outBuf[i * channels + c] = f;
            }
        } else {
            outBuf[i] = f;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return frameCount;
}

- (NSUInteger)mixInt16:(int16_t *)ioBuf
            frameCount:(NSUInteger)frameCount
      targetSampleRate:(double)targetSampleRate
              channels:(NSUInteger)channels
           interleaved:(BOOL)interleaved
                  gain:(float)gain {
    if (!ioBuf || frameCount == 0) return 0;
    if (targetSampleRate <= 0) targetSampleRate = VCAM_AUDIO_SAMPLE_RATE;
    if (channels == 0) channels = 1;

    double ratio = (double)VCAM_AUDIO_SAMPLE_RATE / targetSampleRate;
    os_unfair_lock_lock(&_lock);
    for (NSUInteger i = 0; i < frameCount; i++) {
        int32_t add = (int32_t)((float)[self _nextResampledLocked:ratio] * gain);
        if (interleaved) {
            for (NSUInteger c = 0; c < channels; c++) {
                int32_t mixed = (int32_t)ioBuf[i * channels + c] + add;
                if (mixed > 32767) mixed = 32767;
                if (mixed < -32768) mixed = -32768;
                ioBuf[i * channels + c] = (int16_t)mixed;
            }
        } else {
            int32_t mixed = (int32_t)ioBuf[i] + add;
            if (mixed > 32767) mixed = 32767;
            if (mixed < -32768) mixed = -32768;
            ioBuf[i] = (int16_t)mixed;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return frameCount;
}

- (NSUInteger)mixFloat32:(float *)ioBuf
              frameCount:(NSUInteger)frameCount
        targetSampleRate:(double)targetSampleRate
                channels:(NSUInteger)channels
             interleaved:(BOOL)interleaved
                    gain:(float)gain {
    if (!ioBuf || frameCount == 0) return 0;
    if (targetSampleRate <= 0) targetSampleRate = VCAM_AUDIO_SAMPLE_RATE;
    if (channels == 0) channels = 1;

    double ratio = (double)VCAM_AUDIO_SAMPLE_RATE / targetSampleRate;
    os_unfair_lock_lock(&_lock);
    for (NSUInteger i = 0; i < frameCount; i++) {
        float add = ((float)[self _nextResampledLocked:ratio] / 32768.0f) * gain;
        if (interleaved) {
            for (NSUInteger c = 0; c < channels; c++) {
                float mixed = ioBuf[i * channels + c] + add;
                if (mixed > 1.0f) mixed = 1.0f;
                if (mixed < -1.0f) mixed = -1.0f;
                ioBuf[i * channels + c] = mixed;
            }
        } else {
            float mixed = ioBuf[i] + add;
            if (mixed > 1.0f) mixed = 1.0f;
            if (mixed < -1.0f) mixed = -1.0f;
            ioBuf[i] = mixed;
        }
    }
    os_unfair_lock_unlock(&_lock);
    return frameCount;
}

@end
