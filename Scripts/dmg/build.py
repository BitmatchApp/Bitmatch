"""Create the Finder window without Apple Events or a logged-in Finder."""
import argparse
from contextlib import contextmanager
from importlib.metadata import version
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import time

try:
    from ds_store import DSStore
    from mac_alias import Alias
except ImportError:
    raise SystemExit("Install the pinned packaging tools in Scripts/dmg/requirements.txt (see docs/DEVELOPMENT.md).")

ART = Path(__file__).with_name("Install.tiff")
WIDTH, HEIGHT = 660, 472
ICONS = {"BitMatch.app": (166, 190), "Applications": (494, 190)}
WINDOW = {
    "WindowBounds": "{{150, 120}, {%d, %d}}" % (WIDTH, HEIGHT),
    "ShowSidebar": False, "ShowToolbar": False, "ShowPathbar": False,
    "ShowStatusBar": False, "ShowTabView": False, "ContainerShowSidebar": False,
    "SidebarWidth": 0, "PreviewPaneVisibility": False,
}
OPTIONS = {
    "viewOptionsVersion": 1, "arrangeBy": "none", "backgroundType": 2,
    "backgroundColorRed": 0.1, "backgroundColorGreen": 0.15, "backgroundColorBlue": 0.2,
    "gridOffsetX": 0.0, "gridOffsetY": 0.0, "gridSpacing": 100.0,
    "iconSize": 112.0, "textSize": 14.0, "labelOnBottom": True,
    "showIconPreview": True, "showItemInfo": False,
    "scrollPositionX": 0.0, "scrollPositionY": 0.0,
}


def run(*args):
    subprocess.run(args, check=True)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


@contextmanager
def mounted(image, readonly):
    # Private directories avoid collisions with mounted release images. Never
    # detach by volume name or remove a directory with a mounted filesystem.
    mount = image.parent / "volume"
    run("hdiutil", "attach", "-quiet", "-nobrowse", "-noautoopen", "-owners", "off",
        "-readonly" if readonly else "-readwrite", "-mountpoint", mount, image)
    try:
        require(os.path.ismount(mount), "Image did not mount at the private path")
        yield mount
    finally:
        for delay in (0, 1, 2, 4):
            if delay:
                time.sleep(delay)
            if subprocess.run(["hdiutil", "detach", "-quiet", mount]).returncode == 0:
                break
        else:
            raise RuntimeError(f"Could not eject {mount}. Leaving the work folder in place.")


def write_window(volume):
    background = volume / ".background" / ART.name
    alias = Alias.for_file(str(background))
    # Leave the volume location portable. Its creation date and the file ID
    # survive conversion. A build machine's temporary mount path does not.
    alias.volume.posix_path = b"/Volumes/" + alias.volume.name
    with DSStore.open(str(volume / ".DS_Store"), "w+") as store:
        store["."]["bwsp"] = WINDOW
        store["."]["icvp"] = dict(OPTIONS, backgroundImageAlias=alias.to_bytes())
        store["."]["vSrn"] = "long", 1
        store["."]["icvl"] = "type", b"icnv"
        for name, position in ICONS.items():
            store[name]["Iloc"] = position
        for index, name in enumerate((".background", ".VolumeIcon.icns", ".DS_Store", ".fseventsd", ".Trashes")):
            store[name]["Iloc"] = (WIDTH + 160, 100 + index * 160)
    run("SetFile", "-a", "C", volume)


def check_open_folder(raw):
    # makehybrid writes an Apple partition map. The third HFS+ Finder info
    # word is the folder to open on mount. Catalog ID 2 is the volume root.
    with raw.open("rb") as stream:
        for sector in range(1, 65):
            stream.seek(512 * sector)
            entry = stream.read(512)
            if entry[:2] != b"PM":
                break
            if entry[48:80].rstrip(b"\0") == b"Apple_HFS":
                start = struct.unpack_from(">I", entry, 8)[0]
                stream.seek(start * 512 + 1024)
                header = stream.read(512)
                require(header[:2] == b"H+" and struct.unpack_from(">I", header, 88)[0] == 2,
                        "Missing HFS+ Finder open-folder setting")
                return
    raise RuntimeError("Missing HFS+ partition")


def check_contents(volume):
    names = {item.name for item in volume.iterdir() if not item.name.startswith(".")}
    require(names == set(ICONS), f"Unexpected installer contents {names}")
    require(os.readlink(volume / "Applications") == "/Applications", "Invalid Applications shortcut")
    app = volume / "BitMatch.app"
    require(app.is_dir() and not app.is_symlink(), "Missing app bundle")
    run("codesign", "--verify", "--deep", "--strict", app)
    require((volume / ".VolumeIcon.icns").read_bytes() ==
            (app / "Contents/Resources/AppIcon.icns").read_bytes(), "Wrong volume icon")
    picture = volume / ".background" / ART.name
    require(picture.read_bytes() == ART.read_bytes(), "Wrong background")
    with DSStore.open(str(volume / ".DS_Store"), "r") as store:
        for name, position in ICONS.items():
            require(store[name]["Iloc"] == position, f"Wrong position for {name}")
        require(store["."]["bwsp"] == WINDOW and store["."]["icvl"][1] == b"icnv",
                "Wrong window settings")
        options = store["."]["icvp"]
        target = Alias.from_bytes(options.pop("backgroundImageAlias"))
        require(options == OPTIONS and target.target.cnid == picture.stat().st_ino and
                target.target.posix_path == f"/.background/{ART.name}",
                "Invalid Finder picture or icon settings")


def build(app, title, output):
    require(app.name == "BitMatch.app" and app.is_dir() and not app.is_symlink(), "Expected BitMatch.app")
    require(output.suffix == ".dmg" and not os.path.lexists(output), "Expected a new .dmg path")
    work = Path(tempfile.mkdtemp(prefix=".installer-", dir=output.parent))
    try:
        root = work / "contents"
        (root / ".background").mkdir(parents=True)
        (root / "Applications").symlink_to("/Applications")
        shutil.copyfile(ART, root / ".background" / ART.name)
        shutil.copyfile(app / "Contents/Resources/AppIcon.icns", root / ".VolumeIcon.icns")
        hybrid, raw, final = (work / name for name in ("hybrid.dmg", "layout.dmg", "final.dmg"))
        run("hdiutil", "makehybrid", "-quiet", "-hfs", "-hfs-openfolder", root,
            "-hfs-volume-name", title, "-o", hybrid, root)
        run("hdiutil", "convert", "-quiet", hybrid, "-format", "UDRW", "-o", raw)
        # Hybrid images are tightly packed. Add working space for HFS+
        # catalog updates before writing the Finder records.
        app_bytes = sum(p.lstat().st_size for p in app.rglob("*"))
        run("hdiutil", "resize", "-size", f"{(raw.stat().st_size + app_bytes) // 1048576 + 32}m", raw)
        with mounted(raw, False) as volume:
            # makehybrid can attach Finder metadata to executables. Copy the
            # signed app onto the formatted volume instead.
            run("ditto", app, volume / app.name)
            write_window(volume)
        check_open_folder(raw)
        run("hdiutil", "convert", "-quiet", raw, "-format", "UDZO", "-o", final)
        run("hdiutil", "verify", "-quiet", final)
        with mounted(final, True) as volume:
            check_contents(volume)
        # No existing release, even a concurrent one, can be overwritten.
        os.link(final, output)
    finally:
        if not os.path.ismount(work / "volume"):
            shutil.rmtree(work)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Check packaging prerequisites only")
    parser.add_argument("--app", type=Path)
    parser.add_argument("--title")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    for spec in Path(__file__).with_name("requirements.txt").read_text().splitlines():
        name, expected = spec.split()[0].split("==")
        require(version(name) == expected, f"Install {name} {expected} from Scripts/dmg/requirements.txt")
    require(ART.is_file(), "Missing installer artwork")
    for tool in ("SetFile", "hdiutil", "codesign", "ditto"):
        require(shutil.which(tool), f"Missing {tool}")
    if not args.check:
        if not args.app or not args.output or not args.title:
            parser.error("Specify --app, --title and --output")
        build(args.app.absolute(), args.title, args.output.absolute())
