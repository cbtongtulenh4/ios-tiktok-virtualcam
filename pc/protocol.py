"""Binary wire protocol matching dylib/VCamProtocol.h."""

import json
import socket
import struct
from typing import Optional, Tuple

PKT_HEADER_FMT = ">BBHII"  # type(1), flags(1), reserved(2), length(4), pts_ms(4)
PKT_HEADER_SIZE = 12
MAX_PAYLOAD_SIZE = 8 * 1024 * 1024

PKT_VIDEO_H264 = 0x01
PKT_AUDIO_PCM = 0x02
PKT_CONTROL = 0x03
PKT_TELEMETRY = 0x04

FLAG_KEYFRAME = 0x01
AUDIO_SAMPLE_RATE = 48000


def pack_packet(pkt_type: int, payload: bytes, pts_ms: int = 0, flags: int = 0) -> bytes:
    header = struct.pack(
        PKT_HEADER_FMT,
        pkt_type & 0xFF,
        flags & 0xFF,
        0,
        len(payload),
        pts_ms & 0xFFFFFFFF,
    )
    return header + payload


def pack_control(
    mode: Optional[str] = None,
    rotation: Optional[int] = None,
    audio_enabled: Optional[bool] = None,
) -> bytes:
    obj = {}
    if mode is not None:
        obj["mode"] = mode
    if rotation is not None:
        obj["rotation"] = int(rotation) % 360
    if audio_enabled is not None:
        obj["audioEnabled"] = bool(audio_enabled)
    return pack_packet(PKT_CONTROL, json.dumps(obj).encode("utf-8"))


def recv_exact(sock: socket.socket, n: int) -> Optional[bytes]:
    buf = bytearray()
    while len(buf) < n:
        try:
            chunk = sock.recv(n - len(buf))
        except OSError:
            return None
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def read_packet(sock: socket.socket) -> Optional[Tuple[int, int, int, bytes]]:
    hdr = recv_exact(sock, PKT_HEADER_SIZE)
    if not hdr:
        return None
    pkt_type, flags, _reserved, length, pts_ms = struct.unpack(PKT_HEADER_FMT, hdr)
    if length > MAX_PAYLOAD_SIZE:
        raise ValueError(f"Oversized packet: {length}")
    payload = recv_exact(sock, length) if length > 0 else b""
    if payload is None:
        return None
    return pkt_type, flags, pts_ms, payload
