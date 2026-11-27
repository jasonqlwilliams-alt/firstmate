#!/usr/bin/env python3
"""Supervisor client for an explicitly enabled protected Bearings publisher.

Usage:
  fm-bearings-assignment.py preview SOURCE SEQUENCE POSITION
  fm-bearings-assignment.py publish REQUEST
  fm-bearings-assignment.py handled SOURCE SEQUENCE CAPTURE_DIGEST INBOX
  fm-bearings-assignment.py is-handled SOURCE SEQUENCE CAPTURE_DIGEST INBOX

The client accepts no chat decisions or authority labels. The root-owned
config/bearings-assignment-endpoint.json record belongs to the canonical home
and carries schema fm-bearings-assignment-endpoint.v1, origin (canonical home
path), socket (absolute Unix socket path), and uid (publisher process owner).
The service authenticates the supervisor independently and exposes host
ingress on a separate channel.
Preview uses FM_STATE_OVERRIDE or the state directory in the Firstmate home.
The handled operations apply to captures containing helper requests and take
the inbox holding the capture.
"""
import json
import os
import socket
import stat
import struct
import sys
from pathlib import Path


def endpoint(home):
    manifest = home / "config/bearings-assignment-endpoint.json"
    fd = os.open(manifest, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError("the endpoint record must be protected by the host")
        record = json.loads(stream.read(16384))
    if (record["schema"] != "fm-bearings-assignment-endpoint.v1"
            or record["origin"] != str(home)
            or type(record["uid"]) is not int or record["uid"] <= 0
            or record["uid"] == os.geteuid()
            or not Path(record["socket"]).is_absolute()):
        raise ValueError("the endpoint is not bound to this home and a separate principal")
    return record


def call(home, request):
    try:
        record = endpoint(home)
    except FileNotFoundError as error:
        raise ValueError("assignment routing is unavailable on this chat surface and owner") from error
    if not hasattr(socket, "SO_PEERCRED"):
        raise ValueError("this host cannot verify the protected publisher principal")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(15)
        connection.connect(record["socket"])
        _, uid, _ = struct.unpack("3i", connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if uid != record["uid"]:
            raise ValueError("the connected publisher has the wrong principal")
        connection.sendall(json.dumps({"origin": str(home), **request}).encode() + b"\n")
        with connection.makefile("rb") as stream:
            reply = stream.readline(2**20)
        if not reply.endswith(b"\n"):
            raise ValueError("the protected publisher reply was incomplete")
        response = json.loads(reply)
    if not isinstance(response, dict) or not response.get("ok"):
        detail = response.get("error") if isinstance(response, dict) else None
        raise ValueError(detail or "the protected publisher did not complete the operation")
    return response


def main(command, *args):
    if command in {"-h", "--help"} and not args:
        print(__doc__)
        return
    home = Path(os.environ.get("FM_HOME") or Path(__file__).resolve().parent.parent).resolve(strict=True)
    if command == "publish" and len(args) == 1:
        request = {"request": args[0]}
    elif command == "preview" and len(args) == 3:
        source, sequence, position = args
        state = Path(os.environ.get("FM_STATE_OVERRIDE") or home / "state")
        inbox = (state / "procevent-inbox").resolve(strict=True)
        request = {"source": source, "sequence": int(sequence), "position": int(position), "inbox": str(inbox)}
    elif command in {"handled", "is-handled"} and len(args) == 4:
        source, sequence, capture_digest, inbox = args
        request = {"source": source, "sequence": int(sequence), "digest": capture_digest,
                   "inbox": str(Path(inbox).resolve(strict=True))}
    else:
        raise ValueError("invalid operation or arguments")
    response = call(home, {"operation": command, **request})
    if command in {"handled", "is-handled"}:
        status = response.get("marker")
        if status not in {"handled", "already-handled"}:
            raise ValueError("protected acknowledgement is pending")
        if command == "handled":
            print(status)
    else:
        print(json.dumps(response, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main(*(sys.argv[1:] or ("--help",)))
    except (ValueError, TypeError, KeyError, OSError) as error:
        sys.exit(f"fm-bearings-assignment: {error}")
