#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

@interface VCamVideoDecoder : NSObject

+ (instancetype)sharedDecoder;

/// Feed one H.264 Annex-B access unit (may contain SPS/PPS/IDR/slice NALUs).
- (void)decodeAnnexB:(const uint8_t *)data length:(size_t)length ptsMs:(uint32_t)ptsMs;

/// Reset decoder state and clear latest frame (e.g. on client disconnect).
- (void)reset;

/// YES if a decoded frame is available and recent (< 3 seconds old).
- (BOOL)hasFreshFrame;

/// Copy/convert the latest decoded frame to match exact target width, height, and pixelFormat.
/// rotationDegrees must be 0, 90, 180, or 270.
/// Caller owns returned CVPixelBufferRef (must CVPixelBufferRelease).
- (nullable CVPixelBufferRef)copyLatestFrameWithWidth:(size_t)width
                                               height:(size_t)height
                                          pixelFormat:(OSType)pixelFormat
                                      rotationDegrees:(int)rotationDegrees CF_RETURNS_RETAINED;

/// Render an animated test card matching target width, height, and pixelFormat.
/// Caller owns returned CVPixelBufferRef (must CVPixelBufferRelease).
- (nullable CVPixelBufferRef)copyTestCardWithWidth:(size_t)width
                                            height:(size_t)height
                                       pixelFormat:(OSType)pixelFormat CF_RETURNS_RETAINED;

@end

NS_ASSUME_NONNULL_END
