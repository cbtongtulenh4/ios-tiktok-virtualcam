# iOS TikTok VirtualCam

Injects a hardware-accelerated **Virtual Camera & Microphone** (`VirtualCam.dylib`) into a decrypted TikTok IPA so you can stream video + audio directly from a Windows PC (MP4 file, desktop screen, or OBS Virtual Camera) into TikTok LIVE Camera mode over **USB (`usbmuxd`)** or **Wi-Fi LAN**.

- **Zero screen-recording / ReplayKit limits** — hooks `AVCaptureVideoDataOutput`, `AVCaptureAudioDataOutput`, and `AudioUnitRender` directly inside TikTok.
- **Hardware decoding** on iPhone via `VideoToolbox` (`VTDecompressionSession` + `VTPixelTransferSession` + `VTPixelRotationSession`).
- **Auto-port by Bundle ID** (ready for future multi-instance parallel streaming):
  - `com.zhiliaoapp.musically.1` → port `9001`
  - `com.zhiliaoapp.musically.2` → port `9002`
  - `com.zhiliaoapp.musically.3` → port `9003`
  - Other → port `9000`
- **USB tunnel immune to VPN/TikProxy** — connects directly through `pymobiledevice3` `usbmuxd`.

## Quick Start

### 1. Build `VirtualCam.dylib` (GitHub Actions macOS)
Push to `main` (or trigger `Build VirtualCam.dylib (iOS arm64)` manually in GitHub Actions). Download `VirtualCam.dylib` from the **Actions Artifact** or **latest Release** into `build/VirtualCam.dylib`.

### 2. Inject `VirtualCam.dylib` into TikTok IPA
```powershell
python pc/inject_ipa.py `
  --ipa datas/Tiktok_ver.4.7.0.ipa `
  --dylib build/VirtualCam.dylib `
  --out dist/TikTok_VirtualCam_p1.ipa `
  --bundle-id com.zhiliaoapp.musically.1 `
  --display-name p1
```
Then sign & install `dist/TikTok_VirtualCam_p1.ipa` using **ESign** on iPhone (or `zsign` + `pymobiledevice3 apps install`).

### 3. Stream from PC to iPhone
1. Open TikTok `p1` on iPhone → go to **LIVE → Camera**.
2. Test hook with built-in color bars:
```powershell
python pc/sender.py --usb --port 9001 --mode testcard
```
3. Stream an MP4 video (with audio, looping):
```powershell
python pc/sender.py --usb --port 9001 --source C:\path\to\video.mp4 --loop
```
4. Stream Windows desktop (720x1280):
```powershell
python pc/sender.py --usb --port 9001 --source screen --width 720 --height 1280
```
5. Stream OBS Virtual Camera:
```powershell
python pc/sender.py --usb --port 9001 --source "dshow:OBS Virtual Camera"
```
6. Rotate if TikTok camera sensor orientation is rotated (`0`, `90`, `180`, `270`):
```powershell
python pc/sender.py --usb --port 9001 --source C:\path\to\video.mp4 --loop --rotation 90
```
