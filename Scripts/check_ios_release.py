"""Inspect an already built BitMatch iOS device app without signing or exporting."""
import argparse
import os
from pathlib import Path
import plistlib
import zipfile
import zlib
from xml.parsers.expat import ExpatError


BUNDLE_ID = "BitMatchiOS.BitMatch-iPad"


def parse_plist(payload, label):
    try:
        data = plistlib.loads(payload)
    except (ValueError, ExpatError, plistlib.InvalidFileException) as error:
        raise ValueError(f"Cannot read {label}") from error
    if not isinstance(data, dict):
        raise ValueError(f"Expected a dictionary in {label}")
    return data


def read_plist(path):
    try:
        return parse_plist(path.read_bytes(), path.name)
    except OSError as error:
        raise ValueError(f"Cannot read {path.name}") from error


def check_product(info, executable, platform):
    if info.get("DTPlatformName") != platform:
        raise ValueError(f"DTPlatformName must be {platform}")
    if info.get("CFBundlePackageType") != "APPL":
        raise ValueError("CFBundlePackageType must be APPL")
    if (info.get("CFBundleExecutable") != executable.name or executable.is_symlink()
            or not executable.is_file() or not executable.stat().st_size or not os.access(executable, os.X_OK)):
        raise ValueError(f"CFBundleExecutable must identify the executable {executable.name}")
    for key in ("CFBundleVersion", "CFBundleShortVersionString", "NSLocalNetworkUsageDescription"):
        text = info.get(key)
        if not isinstance(text, str) or not text.strip():
            raise ValueError(f"Missing or blank {key}")
    services = info.get("NSBonjourServices")
    if not isinstance(services, list) or "_bitmatch._tcp" not in services:
        raise ValueError("NSBonjourServices must include _bitmatch._tcp")


def check_privacy(path):
    # Match the app's reviewed declarations. This checks structure and
    # coverage, not whether the reasons describe every call the app makes.
    privacy = read_plist(path)
    if privacy.get("NSPrivacyTracking") is not False or privacy.get("NSPrivacyTrackingDomains") != []:
        raise ValueError(f"{path.name} must declare no tracking or tracking domains")
    if privacy.get("NSPrivacyCollectedDataTypes") != []:
        raise ValueError(f"{path.name} must declare the current empty data collection list")
    categories = privacy.get("NSPrivacyAccessedAPITypes")
    if not isinstance(categories, list):
        raise ValueError(f"{path.name} is missing NSPrivacyAccessedAPITypes")
    required = {"NSPrivacyAccessedAPICategory" + name for name in
                ("FileTimestamp", "DiskSpace", "SystemBootTime", "UserDefaults")}
    for entry in categories:
        if not isinstance(entry, dict) or not isinstance(entry.get("NSPrivacyAccessedAPIType"), str):
            raise ValueError(f"{path.name} contains an invalid API category")
        category = entry["NSPrivacyAccessedAPIType"]
        reasons = entry.get("NSPrivacyAccessedAPITypeReasons")
        if not isinstance(reasons, list) or not reasons or not all(isinstance(r, str) and r.strip() for r in reasons):
            raise ValueError(f"{path.name} is missing reasons for {category}")
        required.discard(category)
    if required:
        raise ValueError(f"{path.name} is missing {', '.join(sorted(required))}")


def check_app(app):
    info = read_plist(app / "Info.plist")
    if info.get("CFBundleIdentifier") != BUNDLE_ID:
        raise ValueError(f"Expected CFBundleIdentifier {BUNDLE_ID}")
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]:
        raise ValueError("CFBundleSupportedPlatforms must identify an iOS device build")
    check_product(info, app / "BitMatch-iPad", "iphoneos")
    families = info.get("UIDeviceFamily")
    if (not isinstance(families, list) or any(type(device) is not int for device in families)
            or not {1, 2}.issubset(families)):
        raise ValueError("UIDeviceFamily must include iPhone and iPad")
    camera = info.get("NSCameraUsageDescription")
    if not isinstance(camera, str) or not camera.strip():
        raise ValueError("Missing or blank NSCameraUsageDescription")
    for key, value in (("UIBackgroundModes", "processing"),
                       ("BGTaskSchedulerPermittedIdentifiers", BUNDLE_ID + ".transfer.*")):
        entries = info.get(key)
        if not isinstance(entries, list) or value not in entries:
            raise ValueError(f"{key} must include {value}")
    check_privacy(app / "PrivacyInfo.xcprivacy")
    return info


def same_plist(value, expected):
    # Compare values across XML and binary encodings. A plain equality check
    # would mistake a malformed [true, 2] device list for [1, 2].
    return (plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
            == plistlib.dumps(expected, fmt=plistlib.FMT_BINARY))


def ipa_app_prefix(names):
    roots = {parts[1] for parts in (name.split("/", 2) for name in names)
             if len(parts) == 3 and parts[0] == "Payload" and parts[1].endswith(".app")}
    if len(roots) != 1:
        raise ValueError("Expected one app in the IPA payload")
    return f"Payload/{roots.pop()}/"


def check_export(directory, archived, app):
    """Check the local IPA without unpacking, launching or signing it."""
    products = list(directory.glob("*.ipa"))
    if len(products) != 1 or products[0].is_symlink() or not products[0].is_file():
        raise ValueError(f"Expected one exported IPA in {directory}")
    with zipfile.ZipFile(products[0]) as package:
        names = package.namelist()
        prefix = ipa_app_prefix(names)

        def exported_plist(filename):
            member = prefix + filename
            if names.count(member) != 1:
                raise ValueError(f"Missing or ambiguous IPA {filename}")
            return parse_plist(package.read(member), "IPA " + filename)

        info = exported_plist("Info.plist")
        for key in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion",
                    "CFBundleExecutable", "CFBundlePackageType", "DTPlatformName",
                    "CFBundleSupportedPlatforms", "UIDeviceFamily", "NSBonjourServices",
                    "NSCameraUsageDescription", "NSLocalNetworkUsageDescription",
                    "UIBackgroundModes", "BGTaskSchedulerPermittedIdentifiers"):
            if key not in info or not same_plist(info[key], archived[key]):
                raise ValueError(f"IPA {key} differs from the archive")
        privacy = "PrivacyInfo.xcprivacy"
        if not same_plist(exported_plist(privacy), read_plist(app / privacy)):
            raise ValueError(f"IPA {privacy} differs from the archive")
        executable = prefix + archived["CFBundleExecutable"]
        if names.count(executable) != 1 or not package.getinfo(executable).file_size:
            raise ValueError("Missing or ambiguous executable in the IPA")
        if package.testzip() is not None:
            raise ValueError("Corrupt IPA contents")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("app", type=Path)
    parser.add_argument("--export-dir", type=Path, help="Check the local export against this archive")
    args = parser.parse_args()
    try:
        archived = check_app(args.app)
        if args.export_dir is not None:
            check_export(args.export_dir, archived, args.app)
    except (zipfile.BadZipFile, EOFError, RuntimeError, zlib.error) as error:
        parser.error(f"Cannot read the exported IPA. {error}")
    except (OSError, ValueError) as error:
        parser.error(str(error))
    if args.export_dir is not None:
        print("Local IPA contents checked against the archive.")
    print("BitMatch iOS bundle, Remote and background declarations checked. Privacy declarations checked.")
