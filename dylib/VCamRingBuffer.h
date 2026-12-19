#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/// Thread-safe PCM ring buffer storing 16-bit signed mono audio at 48000 Hz.
@interface VCamRingBuffer : NSObject

+ (instancetype)sharedBuffer;
+ (instancetype)micBuffer;

/// Append mono int16 PCM samples (48000 Hz) from PC.
- (void)writeSamples:(const int16_t *)samples count:(NSUInteger)count;

/// Clear buffered audio.
- (void)reset;

/// Returns YES if PC has delivered audio within the last 500ms.
- (BOOL)isActive;

/// Read `frameCount` frames at `targetSampleRate` into int16 buffer (linearly resampled).
/// If `channels` > 1 and `interleaved` is YES, mono is duplicated across channels.
- (NSUInteger)readInt16:(int16_t *)outBuf
             frameCount:(NSUInteger)frameCount
       targetSampleRate:(double)targetSampleRate
               channels:(NSUInteger)channels
            interleaved:(BOOL)interleaved;

/// Read `frameCount` frames at `targetSampleRate` into float32 buffer [-1.0, 1.0].
- (NSUInteger)readFloat32:(float *)outBuf
               frameCount:(NSUInteger)frameCount
         targetSampleRate:(double)targetSampleRate
                 channels:(NSUInteger)channels
              interleaved:(BOOL)interleaved;

/// Mix `frameCount` frames (scaled by `gain`) into an existing int16 buffer with clamping.
- (NSUInteger)mixInt16:(int16_t *)ioBuf
            frameCount:(NSUInteger)frameCount
      targetSampleRate:(double)targetSampleRate
              channels:(NSUInteger)channels
           interleaved:(BOOL)interleaved
                  gain:(float)gain;

/// Mix `frameCount` frames (scaled by `gain`) into an existing float32 buffer with clamping.
- (NSUInteger)mixFloat32:(float *)ioBuf
              frameCount:(NSUInteger)frameCount
        targetSampleRate:(double)targetSampleRate
                channels:(NSUInteger)channels
             interleaved:(BOOL)interleaved
                    gain:(float)gain;

@end

NS_ASSUME_NONNULL_END
