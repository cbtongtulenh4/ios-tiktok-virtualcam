#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface VCamGameBridge : NSObject

+ (instancetype)sharedBridge;

/// Install ObjC swizzles for TikTok Mobile Gaming (IESLiveMTRoomExtensionCommunicatorImpl,
/// IESLiveMTScreenshotStartFragment, IESLiveScreenshotHubImpl).
+ (void)install;

/// Feed one H.264 Annex-B access unit received from PC (called by VCamServer).
- (void)onH264AnnexB:(const uint8_t *)data
              length:(size_t)length
               flags:(uint8_t)flags
               ptsMs:(uint32_t)ptsMs;

/// Feed raw 48kHz mono s16le PCM samples received from PC (called by VCamServer during Game LIVE).
- (void)onAudioPCM:(const int16_t *)monoSamples
             count:(NSUInteger)sampleCount
             ptsMs:(uint32_t)ptsMs;

/// YES when TikTok Mobile Gaming LIVE session is currently active and receiving virtual stream.
@property (atomic, readonly) BOOL gameLiveActive;
@property (atomic, readonly) uint64_t gameVideoSentCount;
@property (atomic, readonly) uint64_t gameAudioSentCount;

@end

NS_ASSUME_NONNULL_END
