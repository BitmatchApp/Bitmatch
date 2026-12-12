"""Inspect an already built BitMatch iOS device app without signing or exporting."""
import argparse
from pathlib import Path
import plistlib


BUNDLE_ID = "BitMatchiOS.BitMatch-iPad"


def read_plist(path):
    try:
        data = plistlib.loads(path.read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        raise ValueError(f"Cannot read {path.name}") from error
    if not isinstance(data, dict):
        raise ValueError(f"Expected a dictionary in {path.name}")
    return data


def check_app(app):
    info = read_plist(app / "Info.plist")
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise ValueError(f"Expected CFBundleIdentifier {BUNDLE_ID}")
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
        raise ValueError("CFBundleSupportedPlatforms must identify an iOS device build")
    families = info.get("UIDeviceFamily")
    if not isinstance(families, list) or not all(device in families for device in (1, 2)):
        raise ValueError("UIDeviceFamily must include iPhone and iPad")
    for key in ("CFBundleVersion", "CFBundleShortVersionString", "NSCameraUsageDescription",
                "NSLocalNetworkUsageDescription"):
        text = info.get(key)
        if not isinstance(text, str) or not text.strip():
            raise ValueError(f"Missing or blank {key}")
    for key, value in (("NSBonjourServices", "_bitmatch._tcp"),
                       ("UIBackgroundModes", "processing"),
                       ("BGTaskSchedulerPermittedIdentifiers", BUNDLE_ID + ".transfer.*")):
        entries = info.get(key)
        if not isinstance(entries, list) or value not in entries:
            raise ValueError(f"{key} must include {value}")
    read_plist(app / "PrivacyInfo.xcprivacy")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    args = parser.parse_args()
    try:
        check_app(args.app)
    except ValueError as error:
        parser.error(str(error))
    print("BitMatch iOS bundle, Remote and background declarations checked. Privacy manifest is readable.")
