#!/usr/bin/env python3
"""Cut real copies off at random moments, recover, and check every byte.

Uses only disk images it creates under /private/tmp/bitmatch-plug-*. It takes no
device or mount path. Build first (see --help), then:

    Scripts/test-pull-the-plug.py --build /private/tmp/bitmatch-plug-build \\
        --lanes 3 --minutes 30 --seed 1

A "power" cut brings back the image exactly as it was at that instant, so
anything the Mac had not yet sent to the disk is lost. It cannot imitate a
drive that lies about having saved data, or a faulty cable or hub.

A round FAILS if:
  - BitMatch says safe and any file on either backup is missing or different,
    after the disks were cut and brought back
  - a file on the card changed, or a file that was already on a backup did
  - nothing gets the card backed up again, not even a new copy
  - an attempt hangs
"""
import argparse, hashlib, json, os, random, shutil, signal, subprocess, sys, threading, time, unicodedata
from pathlib import Path

PACKAGE = Path(__file__).resolve().parent.parent / "Packages/BitMatchEngine"
FILESYSTEMS = {"exfat": "ExFAT", "fat32": "MS-DOS FAT32", "apfs": "APFS", "hfs": "HFS+"}
MODES = ["ordinary", "partial", "partial", "partial", "independent", "cascade"]
CUTS = ["kill", "pull-one", "pull-two", "pull-both", "power", "power"]
MIB = 1024 * 1024
print_lock = threading.Lock()


def sh(*args, check=True):
    done = subprocess.run(args, capture_output=True, text=True, timeout=120)
    if check and done.returncode:
        raise RuntimeError(f"{args[0]} {args[1]}: {done.stderr.strip()}")
    return done


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while block := f.read(4 * MIB):
            h.update(block)
    return h.hexdigest()


def tree(root):
    # Each filesystem spells an accented name its own way.
    return {unicodedata.normalize("NFC", str(p.relative_to(root))): digest(p) for p in sorted(Path(root).rglob("*")) if p.is_file()}


class Disk:
    def __init__(self, work, name, filesystem):
        self.mount, self.image = work / name, work / f"{name}.sparseimage"
        self.filesystem = filesystem
        sh("hdiutil", "create", "-size", "4g", "-type", "SPARSE", "-fs", FILESYSTEMS[filesystem],
           "-volname", "PLUG" + name.upper(), str(self.image))
        self.attach()

    def attach(self):
        self.mount.mkdir(exist_ok=True)
        sh("hdiutil", "attach", "-nobrowse", "-noautoopen", "-owners", "off", "-mountpoint", str(self.mount), str(self.image))
        if not os.path.ismount(self.mount):
            raise RuntimeError(f"{self.filesystem} did not mount again")

    def pull(self):
        for _ in range(20):
            if not os.path.ismount(self.mount):
                return
            sh("hdiutil", "detach", "-force", str(self.mount), check=False)
            time.sleep(0.2)
        raise RuntimeError("could not detach")

    def freeze(self):
        """The disk as it is this instant. clonefile is atomic for one file."""
        sh("cp", "-c", str(self.image), str(self.image) + ".cut")

    def restore_frozen(self):
        # Into the same file: macOS takes an image in a new file for another disk.
        frozen = str(self.image) + ".cut"
        with open(frozen, "rb") as old, open(self.image, "r+b") as image:
            shutil.copyfileobj(old, image, 16 * MIB)
            image.truncate()
        os.remove(frozen)


class Attempt:
    def __init__(self, lane, work, start, mode, delay):
        env = dict(os.environ, PLUG_WORK=str(work), PLUG_START=start, PLUG_MODE=mode,
                   PLUG_WRITE_DELAY=str(delay), PLUG_LINGER="1")
        self.seen, self.pid = [], None
        # swift test holds its output back until the end, so the test writes here.
        self.said = work / "said.txt"
        self.said.write_text("")
        self.reader = open(self.said)
        env["PLUG_SAID"] = str(self.said)
        self.log = open(work / "engine.log", "a")
        self.log.write(f"\n=== {start} {mode} ===\n")
        self.log.flush()
        self.process = subprocess.Popen(
            ["xcrun", "swift", "test", "--skip-build", "--package-path", str(PACKAGE), "--scratch-path", str(lane),
             "--build-system", "native", "--disable-automatic-resolution", "-Xswiftc", "-gnone",
             "-Xswiftc", "-DBITMATCH_EXPERIMENTAL_DIT", "--disable-xctest", "--filter", "PullThePlugTests/attempt"],
            stdout=self.log, stderr=subprocess.STDOUT, env=env, start_new_session=True)

    def until(self, *words, timeout):
        """The first line starting with one of the words, None at exit, or "timeout"."""
        end = time.monotonic() + timeout
        while True:
            over = self.process.poll() is not None
            line = self.reader.readline().strip()
            if not line:
                if over:
                    return None
                if time.monotonic() >= end:
                    return "timeout"
                time.sleep(0.003)
                continue
            self.seen.append(line)
            if line.startswith("pid "):
                self.pid = int(line[4:])
            if line.startswith(words):
                return line

    def kill(self):
        if self.pid:
            try:
                os.kill(self.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        try:
            os.killpg(self.process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        self.process.wait()
        self.log.write("\n".join(self.seen) + "\n")
        self.log.close()
        self.reader.close()


ENDS = ("verdict", "threw", "refused", "nooffer")


class Failure(Exception):
    pass


def make_card(card, rng):
    sizes = [0, 1, MIB, 4 * MIB, 4 * MIB + 1, 9 * MIB + 17] + [rng.randrange(1, 60 * MIB) for _ in range(rng.randrange(2, 6))]
    rng.shuffle(sizes)
    for i, size in enumerate(sizes):
        folder = card / rng.choice(["DCIM/100MEDIA", "PRIVATE/M4ROOT/CLIP", "Ünïcode café"])
        folder.mkdir(parents=True, exist_ok=True)
        (folder / f"C{i:04}.MP4").write_bytes(rng.randbytes(size))
    return sum(sizes)


def check_safe(story, disks, seen, truth, older, card):
    """It said safe: both backups must hold every file, whatever happened since."""
    roots = [s[5:] for s in seen if s.startswith("root ")]
    for d, root, before in zip(disks, roots, older):
        got = tree(root) if os.path.isdir(root) else {}
        wrong = [p for p, sha in truth.items() if got.get(p) != sha]
        if wrong:
            raise Failure(f"SAID SAFE BUT {len(wrong)} FILES ARE WRONG on {d.filesystem} after {story['ending']}: {wrong[:3]}")
        if tree(d.mount / "Older shoot") != before:
            raise Failure(f"an older file changed on {d.filesystem}")
    if len(roots) != len(disks):
        raise Failure("it did not say where the backups are")
    if tree(card) != truth:
        raise Failure("the card changed")


def round_once(lane, work, seed, tally):
    rng = random.Random(seed)
    story = {"seed": seed, "steps": []}
    shutil.rmtree(work, ignore_errors=True)
    (work / "history").mkdir(parents=True)
    card = work / "CARD"
    total = make_card(card, rng)
    truth = tree(card)
    disks, attempt = [], None
    try:
        mode = rng.choice(MODES)
        for name in ("one", "two"):
            # Half copies are only kept for reuse when the first backup is exFAT or FAT32.
            choices = ["exfat", "fat32"] if mode == "partial" and name == "one" and rng.random() < 0.8 else list(FILESYSTEMS)
            disks.append(Disk(work, name, rng.choice(choices)))
        story["disks"] = [d.filesystem for d in disks]
        # Someone else's files, already on each backup.
        for d in disks:
            (d.mount / "Older shoot").mkdir()
            (d.mount / "Older shoot/A.mov").write_bytes(rng.randbytes(3 * MIB))
            os.sync()
        older = [tree(d.mount / "Older shoot") for d in disks]
        story["mode"] = mode
        start, cuts, tries = "new", rng.choice([1, 1, 2, 3]), 0
        while True:
            tries += 1
            if tries > 9:
                raise Failure("never got the card backed up again")
            cutting = cuts > 0
            delay = rng.choice([4000, 10000, 20000]) if cutting else 0
            attempt = Attempt(lane, work, start, mode, delay)
            step = {"start": start}
            story["steps"].append(step)
            line = attempt.until("start", *ENDS, timeout=90)
            if line in (None, "timeout"):
                raise Failure(f"did not start: {line}")
            if cutting and line == "start":
                # Blocks of up to 4 MiB on two disks, slowed so the cut lands inside the copy.
                likely = 0.15 + (total / (4 * MIB)) * delay / 1e6
                wait = rng.uniform(0, likely * 1.3)
                if mode == "partial" and start != "retry" and rng.random() < 0.7:
                    # Most cuts belong just after a half copy was recorded.
                    line = attempt.until("saved", *ENDS, timeout=likely * 1.3)
                    wait = rng.uniform(0, 0.4)
                if line and line.startswith(("start", "saved", "timeout")):
                    line = attempt.until(*ENDS, timeout=wait)
                step["recorded"] = sum(s.startswith("saved") for s in attempt.seen)
                if line == "timeout":
                    cut = rng.choice(CUTS)
                    step["cut"] = cut
                    tally[cut] = tally.get(cut, 0) + 1
                    cuts -= 1
                    if cut == "kill":
                        attempt.kill()
                    elif cut == "power":
                        for d in disks:
                            d.freeze()
                        attempt.kill()
                        for d in disks:
                            d.pull()
                            d.restore_frozen()
                            d.attach()
                    else:
                        gone = {"pull-one": disks[:1], "pull-two": disks[1:], "pull-both": disks}[cut]
                        for d in gone:
                            d.pull()
                        # BitMatch is still running. It must notice.
                        line = attempt.until(*ENDS, timeout=90)
                        step["said"] = line
                        if line == "timeout":
                            raise Failure(f"hung after {cut}")
                        seen = attempt.seen
                        attempt.kill()
                        for d in gone:
                            d.attach()
                        if line == "verdict safe":
                            # Only right if the copy had finished before the disk went.
                            attempt, story["ending"] = None, cut
                            check_safe(story, disks, seen, truth, older, card)
                            tally["finished just before the pull"] = tally.get("finished just before the pull", 0) + 1
                            return story
                    attempt = None
                    if tree(card) != truth:
                        raise Failure("the card changed")
                    for d, before in zip(disks, older):
                        if tree(d.mount / "Older shoot") != before:
                            raise Failure(f"an older file changed on {d.filesystem} after {cut}")
                    if step["recorded"]:
                        tally["cut with a half copy recorded"] = tally.get("cut with a half copy recorded", 0) + 1
                    start = rng.choice(["recover", "recover", "recover", "retry"] if mode == "partial" else ["retry", "retry", "recover"])
                    continue
            elif line == "start":
                line = attempt.until(*ENDS, timeout=180)
                if line == "timeout":
                    raise Failure("an uncut attempt hung")
            step["said"] = line
            step["reused"] = sum(s.startswith("reuses") for s in attempt.seen)
            step["bad"] = [s[4:] for s in attempt.seen if s.startswith("bad ")][:3]
            if line == "verdict safe":
                seen = attempt.seen
                # Cut the power the moment it says safe, or eject normally.
                ending = rng.choice(["power", "eject"])
                story["ending"] = ending
                if ending == "power":
                    for d in disks:
                        d.freeze()
                attempt.kill()
                attempt = None
                for d in disks:
                    d.pull()
                    if ending == "power":
                        d.restore_frozen()
                    d.attach()
                check_safe(story, disks, seen, truth, older, card)
                tally["reused half copies"] = tally.get("reused half copies", 0) + sum(s.get("reused", 0) for s in story["steps"])
                tally["finished by " + start] = tally.get("finished by " + start, 0) + 1
                return story
            attempt.kill()
            attempt = None
            # Not safe and nothing was cut: what a person would try next.
            start = {"recover": "retry", "retry": "new", "new": "retry"}[start]
    except (Failure, RuntimeError, subprocess.TimeoutExpired) as problem:
        story["problem"] = f"{type(problem).__name__}: {problem}"
        return story
    finally:
        if attempt:
            attempt.kill()
        for d in disks:
            try:
                d.pull()
            except RuntimeError as problem:
                story.setdefault("problem", str(problem))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--build", required=True, help="scratch path from: swift build --build-tests --build-system native "
                        "-Xswiftc -gnone -Xswiftc -DBITMATCH_EXPERIMENTAL_DIT --scratch-path <build>")
    parser.add_argument("--lanes", type=int, default=2)
    parser.add_argument("--minutes", type=float, default=1)
    parser.add_argument("--rounds", type=int, default=0, help="stop each lane after this many rounds")
    parser.add_argument("--seed", type=int, default=1)
    args = parser.parse_args()
    base = Path(f"/private/tmp/bitmatch-plug-{os.getpid()}")
    base.mkdir()
    end = time.monotonic() + args.minutes * 60
    stories, tally = [], {}

    def lane(number):
        # swift test locks its build folder, so every lane has a clone of it.
        copy = base / f"build-{number}"
        sh("cp", "-cR", args.build, str(copy))
        count = 0
        while time.monotonic() < end and not (args.rounds and count >= args.rounds):
            if shutil.disk_usage("/private/tmp").free < 25 * 1024 ** 3:
                with print_lock:
                    print("stopping: under 25 GB free", flush=True)
                return
            seed = args.seed * 1_000_000 + number * 100_000 + count
            work = Path(f"{base}/lane-{number}")
            story = round_once(copy, work, seed, tally)
            count += 1
            stories.append(story)
            if "problem" in story:
                kept = base / f"failed-{seed}"
                os.rename(work, kept)
                with print_lock:
                    print("PROBLEM", json.dumps(story, ensure_ascii=False), "kept", kept, flush=True)
            else:
                shutil.rmtree(work)

    threads = [threading.Thread(target=lane, args=(n,)) for n in range(args.lanes)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    bad = [s for s in stories if "problem" in s]
    print(f"{len(stories)} rounds, {len(bad)} with problems, {json.dumps(tally, sort_keys=True)}")
    (base / "stories.json").write_text(json.dumps(stories, indent=1, ensure_ascii=False))
    for path in base.glob("build-*"):
        shutil.rmtree(path)
    for path in base.glob("lane-*"):
        shutil.rmtree(path, ignore_errors=True)
    print("details", base / "stories.json")
    sys.exit(bool(bad) or not stories)


if __name__ == "__main__":
    main()
