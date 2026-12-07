#!/usr/bin/env python3
"""Read native process data for launcher environment and watcher checks."""

import ctypes
import os
from pathlib import Path
import struct
import sys


CTL_KERN = 1
KERN_ARGMAX = 8
KERN_PROCARGS2 = 49


def darwin_process(pid):
    sysctl = ctypes.CDLL(None, use_errno=True).sysctl
    sysctl.argtypes = [
        ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t,
    ]
    sysctl.restype = ctypes.c_int

    def read(mib, buffer):
        size = ctypes.c_size_t(ctypes.sizeof(buffer))
        names = (ctypes.c_int * len(mib))(*mib)
        if sysctl(names, len(mib), ctypes.byref(buffer), ctypes.byref(size), None, 0):
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        if size.value > ctypes.sizeof(buffer):
            raise ValueError("oversized process environment buffer")
        return size.value

    argmax = ctypes.c_int()
    if read([CTL_KERN, KERN_ARGMAX], argmax) != ctypes.sizeof(argmax):
        raise ValueError("invalid process argument limit")
    if not 0 < argmax.value <= 64 * 1024 * 1024:
        raise ValueError("invalid process argument limit")
    buffer = ctypes.create_string_buffer(argmax.value)
    size = read([CTL_KERN, KERN_PROCARGS2, pid], buffer)
    return parse_darwin_process(buffer.raw[:size])


def parse_darwin_process(data):
    integer_size = struct.calcsize("@i")
    if len(data) < integer_size:
        raise ValueError("missing process argument count")
    argc = struct.unpack_from("@i", data)[0]
    if not 0 < argc <= len(data) - integer_size:
        raise ValueError("invalid process argument count")

    def next_string(offset):
        end = data.find(b"\0", offset)
        if end < 0:
            raise ValueError("unterminated process entry")
        return end + 1

    offset = next_string(integer_size)
    while offset < len(data) and data[offset] == 0:
        offset += 1
    arguments = []
    for _ in range(argc):
        end = next_string(offset)
        arguments.append(data[offset:end - 1])
        offset = end
    if offset == len(data):
        return arguments, None
    entries = []
    while offset < len(data) and data[offset] != 0:
        end = next_string(offset)
        entries.append(data[offset:end - 1])
        offset = end
    return arguments, entries


def process_snapshot(pid):
    if not 0 < pid <= 2**31 - 1:
        raise ValueError("pid must be a positive native process id")
    if sys.platform == "darwin":
        return darwin_process(pid)
    if sys.platform.startswith("linux"):
        entries = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
        return [], entries
    raise ValueError("native process environment is unsupported")


def environment_value(entries, name, optional=False):
    if not name.isidentifier() or not name.isascii():
        raise ValueError("environment name must be an identifier")
    if entries is None:
        raise ValueError("process environment was withheld")
    prefix = name.encode() + b"="
    matches = [entry[len(prefix):] for entry in entries if entry.startswith(prefix)]
    if optional and len(matches) <= 1:
        return matches[0] if matches else b""
    if len(matches) != 1 or not matches[0]:
        raise ValueError(f"process environment has no unique nonempty {name}")
    return matches[0]


def process_env(pid, name="PATH"):
    _, entries = process_snapshot(pid)
    return environment_value(entries, name)


def process_path(pid):
    return process_env(pid, "PATH")


def main(argv):
    if len(argv) == 3 and argv[1] == "--argv-prefix":
        try:
            arguments, _ = process_snapshot(int(argv[2]))
            if len(arguments) >= 2:
                sys.stdout.buffer.write(b"\0".join(arguments[:2]) + b"\0")
                return 0
        except (OSError, ValueError):
            pass
        return 1
    if len(argv) == 3 and argv[1] == "--watcher-process":
        try:
            if sys.platform != "darwin":
                raise ValueError("watcher process mode requires macOS")
            arguments, entries = process_snapshot(int(argv[2]))
            if len(arguments) < 2 or os.path.basename(arguments[0]) != b"bash":
                raise ValueError("not a Bash watcher process")
            script = arguments[1]
            suffix = b"/bin/fm-watch.sh"
            root = script[:-len(suffix)]
            if not script.endswith(suffix) or not root.startswith(b"/"):
                raise ValueError("not an absolute watcher script path")
            if entries is None:
                sys.stdout.buffer.write(b"\0\0\0")
                return 0
            home, root_override, state = [
                environment_value(entries, name, optional=True)
                for name in ("FM_HOME", "FM_ROOT_OVERRIDE", "FM_STATE_OVERRIDE")
            ]
            if not home and not root_override:
                home = root
        except (OSError, ValueError) as error:
            print(f"error: cannot read watcher process: {error}", file=sys.stderr)
            return 1
        sys.stdout.buffer.write(b"\0".join((home, root_override, state)) + b"\0")
        return 0
    if len(argv) not in (2, 3):
        print("usage: fm-process-path.py <pid> [NAME] | --watcher-process <pid> | --argv-prefix <pid>", file=sys.stderr)
        return 2
    name = argv[2] if len(argv) == 3 else "PATH"
    try:
        value = process_env(int(argv[1]), name)
    except (OSError, ValueError) as error:
        print(f"error: cannot read process {name}: {error}", file=sys.stderr)
        return 1
    sys.stdout.buffer.write(value)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
