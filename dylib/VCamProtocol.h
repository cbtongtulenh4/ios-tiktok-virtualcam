#ifndef VCAM_PROTOCOL_H
#define VCAM_PROTOCOL_H

#include <stdint.h>

// Wire packet header (12 bytes, big-endian multi-byte fields)
// [0]     type:     1=H264 Annex-B, 2=Audio PCM (s16le 48kHz mono), 3=Control JSON, 4=Telemetry JSON, 5=Mic PCM (s16le 48kHz mono)
// [1]     flags:    bit 0 = keyframe
// [2..3]  reserved: 0
// [4..7]  length:   uint32 big-endian payload length
// [8..11] pts_ms:   uint32 big-endian presentation timestamp in ms

#define VCAM_PKT_HEADER_SIZE 12
#define VCAM_MAX_PAYLOAD_SIZE (8 * 1024 * 1024)

#define VCAM_PKT_VIDEO_H264  0x01
#define VCAM_PKT_AUDIO_PCM   0x02
#define VCAM_PKT_CONTROL     0x03
#define VCAM_PKT_TELEMETRY   0x04
#define VCAM_PKT_MIC_PCM     0x05

#define VCAM_FLAG_KEYFRAME   0x01

#define VCAM_AUDIO_SAMPLE_RATE 48000

typedef enum {
    VCamModePassthrough = 0,
    VCamModeStream      = 1,
    VCamModeTestCard    = 2
} VCamMode;

#endif // VCAM_PROTOCOL_H
