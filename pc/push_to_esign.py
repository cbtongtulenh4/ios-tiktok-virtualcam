"""Push patched IPA or VirtualCam.dylib directly into ESign Documents on iPhone over USB.

Usage:
    python pc/push_to_esign.py --file dist/TikTok_VirtualCam_p1.ipa
    python pc/push_to_esign.py --file build/VirtualCam.dylib
"""

import argparse
import asyncio
import os
import sys

from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.house_arrest import HouseArrestService


async def push_file(local_path: str, bundle_id: str, remote_name: str) -> None:
    if not os.path.isfile(local_path):
        raise FileNotFoundError(f"File not found: {local_path}")

    ld = await create_using_usbmux()
    ha = await HouseArrestService.create(ld, bundle_id=bundle_id, documents_only=True)
    remote_path = f"/Documents/{remote_name}"
    size_mb = os.path.getsize(local_path) / (1024 * 1024)
    print(f"[push_to_esign] Pushing {local_path} ({size_mb:.2f} MB) -> {bundle_id}:{remote_path} ...")
    await ha.push(local_path, remote_path)
    print(f"[push_to_esign] Done! Open ESign on iPhone -> File -> '{remote_name}' -> Import & Sign.")


def main() -> int:
    parser = argparse.ArgumentParser(description="Push IPA or dylib to ESign Documents over USB")
    parser.add_argument("--file", default="dist/TikTok_VirtualCam_p1.ipa", help="Local file to push")
    parser.add_argument("--esign-bundle-id", default="com.nyasami.esign2", help="ESign bundle identifier")
    args = parser.parse_args()

    asyncio.run(push_file(args.file, args.esign_bundle_id, os.path.basename(args.file)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
