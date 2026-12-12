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

/// Render latest decoded frame directly into TikTok's existing CVPixelBuffer (in-place, preserving all attachments).
/// Returns YES on success.
- (BOOL)renderLatestFrameIntoPixelBuffer:(CVPixelBufferRef)dstBuf
                         rotationDegrees:(int)rotationDegrees;

/// Render animated color-bar test card directly into TikTok's existing CVPixelBuffer (in-place).
/// Returns YES on success.
- (BOOL)renderTestCardIntoPixelBuffer:(CVPixelBufferRef)dstBuf;

@end

NS_ASSUME_NONNULL_END
