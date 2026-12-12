#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "VCamProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface VCamServer : NSObject

+ (instancetype)sharedServer;

/// Start TCP server listening on auto-selected port (based on Bundle ID).
- (void)start;

@property (atomic, readonly) uint16_t listenPort;
@property (atomic, readonly) BOOL clientConnected;
@property (atomic, assign) VCamMode mode;
@property (atomic, assign) int rotationDegrees; // 0, 90, 180, 270
@property (atomic, assign) BOOL audioEnabled;

/// Telemetry updated by hooks
- (void)recordVideoFrameWithWidth:(size_t)w height:(size_t)h format:(OSType)fmt;
- (void)recordAudioCaptureHit;
- (void)recordAudioUnitHit:(double)sampleRate channels:(UInt32)channels isFloat:(BOOL)isFloat;

@end

NS_ASSUME_NONNULL_END
