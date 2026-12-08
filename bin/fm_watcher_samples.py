"""Read or record watcher samples in the liveness job's private state.

Samples record UTC epoch seconds, health (y/n), and beacon age in seconds
(- when unknown), separated by tabs. A rotated ledger retains its original
start time in a leading comment.
"""

import fcntl
import hashlib
import os
from pathlib import Path
import stat
import sys

MAX_SAMPLES = 4096


def ledger_path(home):
    home = Path(home).resolve()
    base = os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state"
    directory = (Path(base) / "firstmate-watcher-liveness").resolve()
    state = (home / "state").resolve()
    if any(root == directory or root in directory.parents for root in (home, state)):
        raise ValueError("watcher sample ledger must be outside the checked home")
    suffix = hashlib.sha256(os.fsencode(home)).hexdigest()
    return directory / ("watcher-samples-" + suffix + ".tsv")


def open_ledger(path, write=False):
    flags = (os.O_CREAT | os.O_RDWR) if write else os.O_RDONLY
    descriptor = os.open(path, flags | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    info = os.fstat(descriptor)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        os.close(descriptor)
        raise ValueError("watcher sample ledger must be an unaliased file")
    stream = os.fdopen(descriptor, "r+" if write else "r", encoding="ascii", errors="replace")
    fcntl.flock(stream, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
    return stream


def record(home, when, healthy, age):
    path = ledger_path(home)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open_ledger(path, write=True) as stream:
        lines = stream.readlines()
        if len(lines) >= MAX_SAMPLES:
            started = lines[0].removeprefix("# ").split()[0]
            stream.seek(0)
            stream.write("# %s\n" % started)
            stream.writelines(lines[-(MAX_SAMPLES // 2):])
        stream.write("%d\t%s\t%s\n" % (when, healthy, age if age >= 0 else "-"))
        if len(lines) >= MAX_SAMPLES:
            stream.truncate()


def samples(home, through):
    found = {}
    try:
        with open_ledger(ledger_path(home)) as stream:
            first = stream.readline()
            if not first.strip():
                return None, []
            started = int(first.removeprefix("# ").split()[0])
            if not first.startswith("# "):
                stream.seek(0)
            for line in stream:
                fields = line.split()
                if len(fields) != 3 or fields[1] not in ("y", "n"):
                    continue
                try:
                    when = int(fields[0])
                    age = None if fields[2] == "-" else int(fields[2])
                except ValueError:
                    continue
                if 0 < when <= through and (age is None or 0 <= age <= when):
                    found[when] = (fields[1] == "y", age)
    except (OSError, ValueError):
        return None, []
    return started, [(when, healthy, age) for when, (healthy, age) in sorted(found.items())]


if __name__ == "__main__":
    if sys.argv[1:2] == ["--recent"]:
        home, now, age = sys.argv[2:]
        _, history = samples(home, int(now))
        sys.exit(0 if history and int(now) - history[-1][0] <= int(age) else 1)

    try:
        home, now, healthy, age = sys.argv[1:]
        if healthy not in ("y", "n"):
            raise ValueError("invalid watcher health sample")
        record(home, int(now), healthy, int(age))
    except (OSError, ValueError):
        sys.exit("could not record the watcher sample")
