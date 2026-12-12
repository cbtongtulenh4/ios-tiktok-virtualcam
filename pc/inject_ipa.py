"""Inject VirtualCam.dylib into a decrypted TikTok IPA (pure Python, no external Mach-O tools needed).

Usage:
    python pc/inject_ipa.py \
        --ipa datas/Tiktok_ver.4.7.0.ipa \
        --dylib build/VirtualCam.dylib \
        --out dist/TikTok_VirtualCam.ipa \
        [--bundle-id com.zhiliaoapp.musically.1] \
        [--display-name p1-vcam]
"""

import argparse
import os
import plistlib
import struct
import sys
import zipfile

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_CODE_SIGNATURE = 0x1D
LC_LOAD_WEAK_DYLIB = 0x80000018


def inject_load_dylib(macho_bytes: bytes, dylib_path: str, weak: bool = True) -> bytes:
    """Insert LC_LOAD_WEAK_DYLIB (or LC_LOAD_DYLIB) into a 64-bit Mach-O header (before LC_CODE_SIGNATURE)."""
    data = bytearray(macho_bytes)
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from(
        "<IIIIIIII", data, 0
    )
    if magic != MH_MAGIC_64:
        raise ValueError(f"Expected 64-bit Mach-O (0xfeedfacf), got {hex(magic)}")

    off = 32
    first_text_sect_off = None
    code_sig_off = None
    existing_dylibs = []

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            str_off = struct.unpack_from("<I", data, off + 8)[0]
            name = data[off + str_off : off + cmdsize].split(b"\x00", 1)[0].decode("utf-8", "ignore")
            existing_dylibs.append(name)
        elif cmd == LC_CODE_SIGNATURE:
            code_sig_off = off
        elif cmd == LC_SEGMENT_64:
            segname = data[off + 8 : off + 24].split(b"\x00", 1)[0].decode("utf-8", "ignore")
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            if segname == "__TEXT" and nsects > 0:
                first_text_sect_off = struct.unpack_from("<I", data, off + 72 + 48)[0]
        off += cmdsize

    if dylib_path in existing_dylibs:
        print(f"[inject_ipa] '{dylib_path}' already present in Mach-O load commands (skipping header edit)")
        return bytes(data)

    name_bytes = dylib_path.encode("utf-8") + b"\x00"
    raw_len = 24 + len(name_bytes)
    cmdsize = (raw_len + 7) & ~7  # 8-byte aligned for 64-bit Mach-O
    pad_len = cmdsize - raw_len

    header_end = 32 + sizeofcmds
    if first_text_sect_off is not None and header_end + cmdsize > first_text_sect_off:
        raise RuntimeError(
            f"Insufficient Mach-O header padding: need {cmdsize} bytes, only {first_text_sect_off - header_end} available"
        )

    cmd_val = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
    dylib_cmd = (
        struct.pack("<IIIIII", cmd_val, cmdsize, 24, 2, 0x00010000, 0x00010000)
        + name_bytes
        + (b"\x00" * pad_len)
    )

    if code_sig_off is not None:
        # Insert BEFORE LC_CODE_SIGNATURE so LC_CODE_SIGNATURE remains the final load command
        tail_cmds = bytes(data[code_sig_off:header_end])
        data[code_sig_off : code_sig_off + cmdsize] = dylib_cmd
        data[code_sig_off + cmdsize : header_end + cmdsize] = tail_cmds
    else:
        data[header_end : header_end + cmdsize] = dylib_cmd

    struct.pack_into("<II", data, 16, ncmds + 1, sizeofcmds + cmdsize)
    print(f"[inject_ipa] Injected {dylib_path} ({cmdsize} bytes, ncmds: {ncmds} -> {ncmds + 1}, before LC_CODE_SIGNATURE={code_sig_off is not None})")
    return bytes(data)


def inject_ipa(
    ipa_path: str,
    dylib_path: str,
    out_path: str,
    bundle_id: str | None = None,
    display_name: str | None = None,
    remove_plugins: bool = True,
) -> None:
    if not os.path.isfile(ipa_path):
        raise FileNotFoundError(f"IPA not found: {ipa_path}")
    if not os.path.isfile(dylib_path):
        raise FileNotFoundError(f"Dylib not found: {dylib_path}")

    with open(dylib_path, "rb") as f:
        dylib_bytes = f.read()

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)

    with zipfile.ZipFile(ipa_path, "r") as zin:
        app_dirs = [n for n in zin.namelist() if n.startswith("Payload/") and n.endswith(".app/") and n.count("/") == 2]
        if not app_dirs:
            raise RuntimeError("Could not locate Payload/*.app/ inside IPA")
        app_dir = app_dirs[0]

        info_path = app_dir + "Info.plist"
        info = plistlib.loads(zin.read(info_path))
        orig_bundle_id = info.get("CFBundleIdentifier", "")
        exec_name = info["CFBundleExecutable"]
        exec_path = app_dir + exec_name
        target_dylib_zip_path = app_dir + "Frameworks/VirtualCam.dylib"
        plugins_prefix = app_dir + "PlugIns/"

        print(f"[inject_ipa] App: {app_dir} | Executable: {exec_name} | Original BundleID: {orig_bundle_id}")

        if bundle_id:
            info["CFBundleIdentifier"] = bundle_id
            print(f"[inject_ipa] Updated CFBundleIdentifier -> {bundle_id}")
        if display_name:
            info["CFBundleDisplayName"] = display_name
            info["CFBundleName"] = display_name
            print(f"[inject_ipa] Updated CFBundleDisplayName -> {display_name}")
        if remove_plugins:
            print("[inject_ipa] Stripping PlugIns/*.appex to avoid extension BundleID/entitlement mismatch")

        patched_exec = inject_load_dylib(zin.read(exec_path), "@rpath/VirtualCam.dylib", weak=True)
        patched_info = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)

        print(f"[inject_ipa] Repacking IPA -> {out_path} (this may take 15-30s for a 480MB IPA)...")
        with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
            for item in zin.infolist():
                if item.filename == target_dylib_zip_path:
                    continue
                if remove_plugins and item.filename.startswith(plugins_prefix):
                    continue
                if item.filename == exec_path:
                    zout.writestr(item, patched_exec)
                elif item.filename == info_path and (bundle_id or display_name):
                    zout.writestr(item, patched_info)
                elif (
                    not remove_plugins
                    and bundle_id
                    and orig_bundle_id
                    and item.filename.startswith(plugins_prefix)
                    and item.filename.endswith(".appex/Info.plist")
                ):
                    pinfo = plistlib.loads(zin.read(item.filename))
                    pbid = pinfo.get("CFBundleIdentifier", "")
                    if pbid.startswith(orig_bundle_id + "."):
                        pinfo["CFBundleIdentifier"] = bundle_id + pbid[len(orig_bundle_id) :]
                    zout.writestr(item, plistlib.dumps(pinfo, fmt=plistlib.FMT_BINARY))
                else:
                    zout.writestr(item, zin.read(item.filename))

            # Add VirtualCam.dylib with executable Unix permissions (0755)
            zi = zipfile.ZipInfo(target_dylib_zip_path)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = (0o100755 << 16)
            zout.writestr(zi, dylib_bytes)

    size_mb = os.path.getsize(out_path) / (1024 * 1024)
    print(f"[inject_ipa] Done! Output: {out_path} ({size_mb:.1f} MB)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Inject VirtualCam.dylib into TikTok IPA")
    parser.add_argument("--ipa", default="datas/Tiktok_ver.4.7.0.ipa", help="Input decrypted IPA")
    parser.add_argument("--dylib", default="build/VirtualCam.dylib", help="Compiled arm64 VirtualCam.dylib")
    parser.add_argument("--out", default="dist/TikTok_VirtualCam.ipa", help="Output patched IPA")
    parser.add_argument("--bundle-id", default=None, help="Optional new CFBundleIdentifier (e.g. com.zhiliaoapp.musically.1)")
    parser.add_argument("--display-name", default=None, help="Optional new app display name (e.g. p1)")
    parser.add_argument("--keep-plugins", action="store_true", help="Keep PlugIns/*.appex (rewriting their BundleID prefix)")
    args = parser.parse_args()

    inject_ipa(args.ipa, args.dylib, args.out, args.bundle_id, args.display_name, remove_plugins=(not args.keep_plugins))
    return 0


if __name__ == "__main__":
    sys.exit(main())
