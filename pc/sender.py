"""PC Stream Sender -> iPhone VirtualCam.dylib (USB usbmuxd or Wi-Fi LAN).

Examples:
  # 1. Test hook immediately with built-in animated color bars (no FFmpeg needed):
  python pc/sender.py --usb --port 9001 --mode testcard

  # 2. Stream a local MP4 file (video + audio, looping) over USB to TikTok p1:
  python pc/sender.py --usb --port 9001 --source C:\\path\\to\\video.mp4 --loop

  # 3. Stream Windows desktop (portrait crop 720x1280) over USB:
  python pc/sender.py --usb --port 9001 --source screen --width 720 --height 1280

  # 4. Stream OBS Virtual Camera over Wi-Fi LAN:
  python pc/sender.py --host 192.168.1.50 --port 9001 --source "dshow:OBS Virtual Camera"

  # 5. Restore real iPhone camera:
  python pc/sender.py --usb --port 9001 --mode passthrough
"""

import argparse
import asyncio
import inspect
import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
from typing import Optional

from protocol import (
    AUDIO_SAMPLE_RATE,
    FLAG_KEYFRAME,
    PKT_AUDIO_PCM,
    PKT_TELEMETRY,
    PKT_VIDEO_H264,
    pack_control,
    pack_packet,
    read_packet,
)


def connect_usb(port: int, udid: Optional[str] = None) -> socket.socket:
    try:
        from pymobiledevice3 import usbmux
    except ImportError as exc:
        raise RuntimeError(
            "pymobiledevice3 is required for --usb mode. Install with: pip install pymobiledevice3"
        ) from exc

    async def _connect_async() -> socket.socket:
        dev = await usbmux.select_device(udid)
        if dev is None:
            raise RuntimeError("No iPhone detected over USB. Connect iPhone and unlock it.")
        print(f"[sender] Connecting over USB to {dev.serial} port {port} ...")
        sock = await dev.connect(port)
        return sock

    if inspect.iscoroutinefunction(usbmux.select_device):
        sock = asyncio.run(_connect_async())
    else:
        dev = usbmux.select_device(udid)
        if dev is None:
            raise RuntimeError("No iPhone detected over USB. Connect iPhone and unlock it.")
        print(f"[sender] Connecting over USB to {dev.serial} port {port} ...")
        sock = dev.connect(port)

    sock.setblocking(True)
    sock.settimeout(None)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return sock


def connect_lan(host: str, port: int) -> socket.socket:
    print(f"[sender] Connecting over LAN to {host}:{port} ...")
    sock = socket.create_connection((host, port), timeout=10)
    sock.settimeout(None)
    sock.setblocking(True)
    sock.settimeout(None)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return sock


def telemetry_reader(sock: socket.socket, stop_evt: threading.Event) -> None:
    while not stop_evt.is_set():
        try:
            pkt = read_packet(sock)
        except Exception as e:
            if not stop_evt.is_set():
                print(f"[telemetry] Read error: {e}")
            break
        if pkt is None:
            if not stop_evt.is_set():
                print("[telemetry] Connection closed by iPhone")
            stop_evt.set()
            break
        pkt_type, _flags, _pts, payload = pkt
        if pkt_type == PKT_TELEMETRY:
            try:
                t = json.loads(payload.decode("utf-8"))
                print(
                    f"[iPhone {t.get('bundleId')}:{t.get('port')}] "
                    f"mode={t.get('mode')} rot={t.get('rotation')} | "
                    f"cam={t.get('camWidth')}x{t.get('camHeight')} {t.get('camFormat')} {t.get('camFps')}fps "
                    f"(vHits={t.get('videoHits')}, hasFrame={t.get('hasFrame')}) | "
                    f"audCap={t.get('audioCaptureHits')} audUnit={t.get('audioUnitHits')} "
                    f"(rate={t.get('audioUnitRate')} ch={t.get('audioUnitChannels')} active={t.get('audioActive')})"
                )
            except Exception:
                pass


def build_ffmpeg_input_args(source: str, loop: bool, region: Optional[str], window: Optional[str], fps: int) -> list[str]:
    if source == "screen":
        args = ["-f", "gdigrab", "-framerate", str(fps)]
        if window:
            args += ["-i", f"title={window}"]
        else:
            if region:
                x, y, w, h = region.split(",")
                args += ["-offset_x", x, "-offset_y", y, "-video_size", f"{w}x{h}"]
            args += ["-i", "desktop"]
        return args
    if source.startswith("dshow:"):
        dev = source[len("dshow:") :]
        return ["-f", "dshow", "-framerate", str(fps), "-i", f"video={dev}"]
    # Local file or URL (rtsp/rtmp/http)
    args = []
    if loop and os.path.isfile(source):
        args += ["-stream_loop", "-1"]
    if os.path.isfile(source):
        args += ["-re"]
    args += ["-i", source]
    return args


def split_annexb_access_units(stream, stop_evt: threading.Event):
    """Yield complete H.264 Annex-B access units (grouping SPS+PPS+IDR together).

    Handles both 3-byte (00 00 01) and 4-byte (00 00 00 01) Annex-B start codes.
    """
    buf = bytearray()
    pending_params = bytearray()

    def find_next_sc(data: bytearray, start: int) -> tuple[int, int]:
        n = len(data)
        i = start
        while i + 3 <= n:
            idx = data.find(b"\x00\x00", i)
            if idx < 0 or idx + 3 > n:
                return -1, 0
            if data[idx + 2] == 1:
                return idx, 3
            if idx + 4 <= n and data[idx + 2] == 0 and data[idx + 3] == 1:
                return idx, 4
            i = idx + 1
        return -1, 0

    while not stop_evt.is_set():
        chunk = stream.read(16384)
        if not chunk:
            break
        buf.extend(chunk)

        first, sc_len = find_next_sc(buf, 0)
        if first < 0:
            if len(buf) > 4:
                del buf[:-4]
            continue
        if first > 0:
            del buf[:first]

        while True:
            nxt, next_sc_len = find_next_sc(buf, sc_len)
            if nxt < 0:
                break
            nalu = bytes(buf[:nxt])
            del buf[:nxt]
            cur_sc_len = sc_len
            sc_len = next_sc_len

            if len(nalu) <= cur_sc_len:
                continue
            nal_type = nalu[cur_sc_len] & 0x1F
            if nal_type in (7, 8, 6, 9):  # SPS, PPS, SEI, AUD
                pending_params.extend(nalu)
            elif nal_type in (1, 5):  # Non-IDR or IDR slice
                is_key = nal_type == 5
                au = bytes(pending_params) + nalu
                pending_params.clear()
                yield au, is_key

    # Flush final buffered NALU at EOF
    if len(buf) > 4:
        first, sc_len = find_next_sc(buf, 0)
        if first == 0 and len(buf) > sc_len:
            nal_type = buf[sc_len] & 0x1F
            if nal_type in (1, 5):
                yield bytes(pending_params) + bytes(buf), (nal_type == 5)


def audio_sender_thread(
    ffmpeg_bin: str,
    source: str,
    audio_source: Optional[str],
    loop: bool,
    sock: socket.socket,
    send_lock: threading.Lock,
    stop_evt: threading.Event,
) -> None:
    src = audio_source or source
    if src == "screen" or src.startswith("dshow:"):
        if not audio_source:
            print("[audio] No audio source specified for screen/dshow; audio passthrough active.")
            return

    cmd = [ffmpeg_bin, "-hide_banner", "-loglevel", "error"]
    if src.startswith("dshow:"):
        dev = src[len("dshow:") :]
        cmd += ["-f", "dshow", "-i", f"audio={dev}"]
    else:
        if loop and os.path.isfile(src):
            cmd += ["-stream_loop", "-1"]
        if os.path.isfile(src):
            cmd += ["-re"]
        cmd += ["-i", src]

    cmd += [
        "-vn",
        "-ac", "1",
        "-ar", str(AUDIO_SAMPLE_RATE),
        "-f", "s16le",
        "pipe:1",
    ]

    try:
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except Exception as e:
        print(f"[audio] Failed to start FFmpeg audio: {e}")
        return

    # 20ms chunks = 960 samples * 2 bytes = 1920 bytes
    chunk_bytes = int(AUDIO_SAMPLE_RATE * 0.02) * 2
    t0 = time.monotonic()
    try:
        while not stop_evt.is_set():
            data = proc.stdout.read(chunk_bytes)
            if not data:
                break
            pts_ms = int((time.monotonic() - t0) * 1000)
            pkt = pack_packet(PKT_AUDIO_PCM, data, pts_ms=pts_ms)
            with send_lock:
                sock.sendall(pkt)
    except OSError:
        stop_evt.set()
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except Exception:
            proc.kill()


def main() -> int:
    parser = argparse.ArgumentParser(description="PC -> iPhone TikTok VirtualCam Streamer")
    conn = parser.add_mutually_exclusive_group(required=True)
    conn.add_argument("--usb", action="store_true", help="Connect directly over USB via pymobiledevice3 usbmuxd")
    conn.add_argument("--host", help="iPhone Wi-Fi LAN IP address")

    parser.add_argument("--udid", default=None, help="Optional iPhone UDID for --usb")
    parser.add_argument("--port", type=int, default=9001, help="Target VirtualCam TCP port (p1=9001, p2=9002, p3=9003)")
    parser.add_argument("--mode", choices=["stream", "testcard", "passthrough"], default="stream")
    parser.add_argument("--source", default=None, help="Video source: file.mp4 | screen | dshow:<DeviceName> | rtsp://...")
    parser.add_argument("--audio-source", default=None, help="Optional separate audio source (e.g. dshow:Microphone...)")
    parser.add_argument("--no-audio", action="store_true", help="Disable PC audio injection (keep iPhone mic)")
    parser.add_argument("--loop", action="store_true", help="Loop local file input")
    parser.add_argument("--width", type=int, default=720, help="Output video width (default 720)")
    parser.add_argument("--height", type=int, default=1280, help="Output video height (default 1280)")
    parser.add_argument("--fps", type=int, default=30, help="Output FPS (default 30)")
    parser.add_argument("--bitrate", default="2500k", help="H.264 video bitrate (default 2500k)")
    parser.add_argument("--rotation", type=int, choices=[0, 90, 180, 270], default=0, help="Rotation on iPhone (0/90/180/270)")
    parser.add_argument("--region", default=None, help="Screen crop x,y,w,h (for --source screen)")
    parser.add_argument("--window", default=None, help="Window title to capture (for --source screen)")
    parser.add_argument("--ffmpeg", default=None, help="Path to ffmpeg executable")
    args = parser.parse_args()

    if args.mode == "stream" and not args.source:
        parser.error("--source is required when --mode stream")

    ffmpeg_bin = args.ffmpeg or shutil.which("ffmpeg") or r"C:\ffmpeg\ffmpeg.exe"
    if args.mode == "stream" and not os.path.isfile(ffmpeg_bin) and shutil.which(ffmpeg_bin) is None:
        parser.error(f"FFmpeg not found: {ffmpeg_bin}")

    sock = connect_usb(args.port, args.udid) if args.usb else connect_lan(args.host, args.port)
    send_lock = threading.Lock()
    stop_evt = threading.Event()

    tel_thread = threading.Thread(target=telemetry_reader, args=(sock, stop_evt), daemon=True)
    tel_thread.start()

    # Send initial control packet
    ctrl = pack_control(mode=args.mode, rotation=args.rotation, audio_enabled=(not args.no_audio))
    with send_lock:
        sock.sendall(ctrl)
    print(f"[sender] Connected! Mode={args.mode}, Rotation={args.rotation}, Audio={'ON' if not args.no_audio else 'OFF'}")

    if args.mode in ("testcard", "passthrough"):
        print(f"[sender] Mode '{args.mode}' active. Press Ctrl+C to stop (telemetry prints every 1s)...")
        try:
            while not stop_evt.is_set():
                time.sleep(0.5)
        except KeyboardInterrupt:
            pass
        finally:
            stop_evt.set()
            sock.close()
        return 0

    # Stream mode: start audio thread (if enabled) + video FFmpeg pipeline
    if not args.no_audio:
        aud_thread = threading.Thread(
            target=audio_sender_thread,
            args=(ffmpeg_bin, args.source, args.audio_source, args.loop, sock, send_lock, stop_evt),
            daemon=True,
        )
        aud_thread.start()

    vf = (
        f"scale={args.width}:{args.height}:force_original_aspect_ratio=increase,"
        f"crop={args.width}:{args.height},format=yuv420p"
    )
    in_args = build_ffmpeg_input_args(args.source, args.loop, args.region, args.window, args.fps)
    cmd = (
        [ffmpeg_bin, "-hide_banner", "-loglevel", "warning"]
        + in_args
        + [
            "-an",
            "-vf", vf,
            "-r", str(args.fps),
            "-c:v", "libx264",
            "-preset", "ultrafast",
            "-tune", "zerolatency",
            "-profile:v", "baseline",
            "-bf", "0",
            "-g", str(args.fps),
            "-keyint_min", str(args.fps),
            "-b:v", args.bitrate,
            "-maxrate", args.bitrate,
            "-bufsize", args.bitrate,
            "-x264-params", "repeat-headers=1:annexb=1:sliced-threads=0:slices=1",
            "-f", "h264",
            "pipe:1",
        ]
    )

    print(f"[sender] Starting video stream: {args.source} -> {args.width}x{args.height}@{args.fps}fps ({args.bitrate})")
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    t0 = time.monotonic()
    frames_sent = 0

    try:
        for au, is_key in split_annexb_access_units(proc.stdout, stop_evt):
            if stop_evt.is_set():
                break
            pts_ms = int((time.monotonic() - t0) * 1000)
            flags = FLAG_KEYFRAME if is_key else 0
            pkt = pack_packet(PKT_VIDEO_H264, au, pts_ms=pts_ms, flags=flags)
            with send_lock:
                sock.sendall(pkt)
            frames_sent += 1
    except KeyboardInterrupt:
        print(f"\n[sender] Stopped by user after {frames_sent} video frames.")
    except OSError as e:
        print(f"[sender] Socket closed: {e}")
    finally:
        stop_evt.set()
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except Exception:
            proc.kill()
        sock.close()

    return 0


if __name__ == "__main__":
    sys.exit(main())
