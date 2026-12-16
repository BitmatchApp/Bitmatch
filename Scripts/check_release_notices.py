"""Check offline license resources in a local BitMatch app or IPA. Never builds or signs."""
import argparse
import hashlib
import json
from pathlib import Path
import stat
import zipfile
import zlib

if __package__:
    from .check_ios_release import ipa_app_prefix, read_plist
else:
    from check_ios_release import ipa_app_prefix, read_plist


ROOT = Path(__file__).resolve().parents[1]
PINS = ROOT / "BitMatch.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
PACKAGE = ROOT / "Packages/BitMatchEngine"
XXHASH = PACKAGE / "Sources/BitMatchEngine/xxHash-LICENSE.txt"
ENGINE = "BitMatchEngine_BitMatchEngine.bundle/"
# Keep the engine grant independent of future changes to the app. The xxHash
# digest includes both copyright periods from the vendored source and LICENSE.
ENGINE_MIT = "ffa7e7d1fddacce8a6718cc916cc67ddc8ed452d83d48e916bddc0cf0ada5b7b"
XXHASH_LICENSE = "943f5fc0108e9cfc95b8ce7419ca6273d62ae12165c4cf07abf366f34966142c"
# Compare the entire upstream LICENSE again whenever the Sparkle pin changes.
SPARKLE_VERSION = "2.10.0"
SPARKLE_REVISION = "eef1a539a373c1f1a320624b1130fc5de7b2e100"
SPARKLE_LICENSE = "389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def expected_notices(mac, *, sources=False):
    if sources:
        expected = {
            "Packages/BitMatchEngine/LICENSE": ENGINE_MIT,
            "Packages/BitMatchEngine/Sources/BitMatchEngine/BitMatch-LICENSE.txt": ENGINE_MIT,
            XXHASH.relative_to(ROOT).as_posix(): XXHASH_LICENSE,
        }
    else:
        engine = ENGINE + ("Contents/Resources/" if mac else "")
        expected = {engine + "BitMatch-LICENSE.txt": ENGINE_MIT, engine + XXHASH.name: XXHASH_LICENSE}
    if mac:
        pins = json.loads(PINS.read_text(encoding="utf-8"))["pins"]
        sparkle = [p for p in pins if p["identity"] == "sparkle"]
        if (len(sparkle) != 1 or sparkle[0].get("location") != "https://github.com/sparkle-project/Sparkle"
                or sparkle[0]["state"].get("version") != SPARKLE_VERSION
                or sparkle[0]["state"].get("revision") != SPARKLE_REVISION):
            raise ValueError("Sparkle pin changed. Review its LICENSE and update the expected digest.")
        expected["App/BitMatch/Sparkle-LICENSE.txt" if sources else "Sparkle-LICENSE.txt"] = SPARKLE_LICENSE
    return expected


def verify_resources(expected, read):
    issues = []
    for name, wanted in expected.items():
        data = read(name)
        if data is None:
            issues.append(f"missing or ambiguous {name}")
        elif digest(data) != wanted:
            issues.append(f"incorrect contents of {name}")
    if issues:
        raise ValueError("License check failed: " + ", ".join(issues))


def check_files(resources, expected):
    def read(name):
        path = resources / name
        if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(resources.resolve()):
            return None
        return path.read_bytes()

    verify_resources(expected, read)


def check_bundle(app, *, mac):
    resources = app / "Contents/Resources" if mac else app
    if mac:
        framework = app / "Contents/Frameworks/Sparkle.framework/Resources/Info.plist"
        if read_plist(framework).get("CFBundleShortVersionString") != SPARKLE_VERSION:
            raise ValueError("Bundled Sparkle version differs from the reviewed version")
    check_files(resources, expected_notices(mac))


def check_ipa(package):
    names = package.namelist()
    prefix = ipa_app_prefix(names)

    def read(name):
        member = prefix + name
        if names.count(member) != 1 or stat.S_ISLNK(package.getinfo(member).external_attr >> 16):
            return None
        return package.read(member)

    verify_resources(expected_notices(False), read)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    product = parser.add_mutually_exclusive_group(required=True)
    product.add_argument("--sources", choices=("mac", "ios"), help="Check inputs before building")
    product.add_argument("--mac-app", type=Path, help="BitMatch.app in an archive or mounted DMG")
    product.add_argument("--ios-app", type=Path, help="BitMatch-iPad.app in a device archive")
    product.add_argument("--ipa", type=Path, help="Local TestFlight export")
    args = parser.parse_args()
    try:
        if args.sources:
            check_files(ROOT, expected_notices(args.sources == "mac", sources=True))
        elif args.ipa:
            with zipfile.ZipFile(args.ipa) as package:
                check_ipa(package)
        else:
            check_bundle(args.mac_app or args.ios_app, mac=args.mac_app is not None)
    except (OSError, ValueError, KeyError, RuntimeError, zipfile.BadZipFile, zlib.error) as error:
        parser.error(str(error))
    print("License texts match the reviewed copies.")


if __name__ == "__main__":
    main()
