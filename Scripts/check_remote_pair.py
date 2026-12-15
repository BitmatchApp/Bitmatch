"""Check the Mac and iOS device products together without launching or signing them."""
import argparse
from pathlib import Path
import subprocess

if __package__:
    from .check_ios_release import check_app, check_product, parse_plist, read_plist
else:
    from check_ios_release import check_app, check_product, parse_plist, read_plist


SOURCE = Path(__file__).resolve().parents[1] / "App" / "BitMatch" / "BitMatch.entitlements"
PIPE = "/Library/Application Support/ParaShoot/erase_mountpoint"
EXCEPTION = "com.apple.security.temporary-exception.files.home-relative-path.read-write"


def signed_entitlements(app):
    # Check the final product after any re-signing. A missing signature or
    # missing entitlement blob must never fall back to the project settings.
    path = str(app.resolve(strict=True))
    for flags in (["--verify", "--deep", "--strict"], ["--display", "--entitlements", "-", "--xml"]):
        result = subprocess.run(["/usr/bin/codesign", *flags, path], capture_output=True, timeout=60)
        if result.returncode:
            raise ValueError(f"Mac codesign {flags[0]} failed. Use --unsigned only for local build checks.")
    return parse_plist(result.stdout, "signed Mac entitlements")


def check_entitlements(values):
    for suffix in ("app-sandbox", "network.client", "network.server",
                   "files.user-selected.read-write", "files.bookmarks.app-scope"):
        key = "com.apple.security." + suffix
        if values.get(key) is not True:
            raise ValueError(f"Missing Mac entitlement {key}")
    if values.get("com.apple.security.get-task-allow", False) is not False:
        raise ValueError("Mac has a debugging entitlement")
    file_exceptions = {key: value for key, value in values.items()
                       if key.startswith("com.apple.security.temporary-exception.files.")}
    if file_exceptions != {EXCEPTION: [PIPE]}:
        raise ValueError("Expected one Mac file exception for the ParaShoot pipe only")


def check_pair(mac, ios, *, unsigned=False):
    check_app(ios)
    contents = mac / "Contents"
    info = read_plist(contents / "Info.plist")
    if info.get("CFBundleIdentifier") != "BitMatchApp.BitMatch" or info.get("CFBundleSupportedPlatforms") != ["MacOSX"]:
        raise ValueError("Expected the BitMatch Mac app")
    check_product(info, contents / "MacOS" / "BitMatch", "macosx")
    check_entitlements(read_plist(SOURCE) if unsigned else signed_entitlements(mac))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("mac", type=Path, help="BitMatch.app")
    parser.add_argument("ios", type=Path, help="BitMatch-iPad.app built for an iOS device")
    parser.add_argument("--unsigned", action="store_true",
                        help="Inspect the Mac project entitlements instead of the signed Mac product")
    args = parser.parse_args()
    try:
        check_pair(args.mac, args.ios, unsigned=args.unsigned)
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        parser.error(str(error))
    print("Both apps declare BitMatch Remote. iOS device, background and privacy declarations checked.")
    if args.unsigned:
        print("Mac project entitlements checked. The signed Mac product still needs verification.")
    else:
        print("Mac signature, sandbox, Remote and ParaShoot entitlements checked.")
