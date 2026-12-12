"""Install a complete Mac build, or read its metadata for a Sparkle update."""
import argparse
from contextlib import ExitStack
import fcntl
import hashlib
from pathlib import Path
import re


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def verify_image(image):
    checksum = image.with_name(image.name + ".sha256")
    if image.is_symlink() or not image.is_file() or not image.stat().st_size:
        raise ValueError(f"Missing or empty disk image at {image}")
    if checksum.is_symlink() or not checksum.is_file():
        raise ValueError(f"Missing checksum for {image}")
    value = digest(image)
    if checksum.read_text().strip() != f"{value}  {image.name}":
        raise ValueError(f"Checksum does not match {image}")
    return value


def artifact_stem(version):
    if not re.fullmatch(r"[0-9A-Za-z][0-9A-Za-z.+_-]*", version):
        raise ValueError("Invalid release label")
    return "BitMatch-" + version


def snapshot(dist, version, output):
    """Read the DMG digest and app metadata from a single completed build."""
    stem = artifact_stem(version)
    with (dist / ".bitmatch-products.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        expected = verify_image(dist / (stem + ".dmg"))
        info = dist / (stem + ".xcarchive") / "Products/Applications/BitMatch.app/Contents/Info.plist"
        with output.open("xb") as destination:
            destination.write(info.read_bytes())
        return expected


def install(run, version):
    stem = artifact_stem(version)
    dist = run.parent
    if run.is_symlink() or not run.is_dir() or not run.name.startswith(stem + ".run."):
        raise ValueError(f"Expected a private build folder for {stem}")
    # The checksum marks a complete set. Remove it first, install it last.
    archive, package, image, _ = products = [
        run / (stem + suffix) for suffix in (".xcarchive", ".app.zip", ".dmg", ".dmg.sha256")
    ]
    if archive.is_symlink() or not (archive / "Products/Applications/BitMatch.app").is_dir():
        raise ValueError(f"Missing app in {archive}")
    if package.is_symlink() or not package.is_file() or not package.stat().st_size:
        raise ValueError(f"Missing or empty archive zip at {package}")
    verify_image(image)
    previous = run / "previous"
    # Builds can run separately. Serialize only the local file moves.
    with (dist / ".bitmatch-products.lock").open("a") as lock, ExitStack() as restore:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if previous.exists() or previous.is_symlink():
            raise ValueError(f"Previous products already saved in {previous}")
        for product in reversed(products):
            target = dist / product.name
            if target.is_symlink() or (target.exists() and target.is_dir() != (product == archive)):
                raise ValueError(f"Unexpected item at {target}")
            if target.exists():
                previous.mkdir(exist_ok=True)
                saved = target.rename(previous / target.name)
                restore.callback(saved.rename, target)
        for product in products:
            installed = product.rename(dist / product.name)
            restore.callback(installed.rename, product)
        restore.pop_all()
    if previous.is_dir():
        print(f"Previous release products saved in {previous}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--snapshot", type=Path, help="Read dist into a private appcast plist and print its DMG hash")
    parser.add_argument("version")
    args = parser.parse_args()
    try:
        if args.snapshot is None:
            install(args.directory, args.version)
        else:
            print(snapshot(args.directory, args.version, args.snapshot))
    except (OSError, ValueError) as error:
        parser.error(str(error))
