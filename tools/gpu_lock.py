#!/usr/bin/env python3
"""Coarse cross-process GPU lock for the local video production work.

Usage:
  python gpu_lock.py acquire <label> [--wait SECONDS] [--stale-min N]
  python gpu_lock.py touch
  python gpu_lock.py release
  python gpu_lock.py status

The lock is a directory so creation is atomic on Windows and POSIX.
Staleness is judged by the owner timestamp (default 120 minutes).
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import socket
import sys
import tempfile
import time

LOCK = os.environ.get(
    "VIDEO_GPU_LOCK",
    os.environ.get(
        "DSH_GPU_LOCK_DIR",
        os.path.join(tempfile.gettempdir(), "dsh-video-production-gpu.lock"),
    ),
)


def read_owner():
    try:
        with open(os.path.join(LOCK, "owner.json"), "r", encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return None


def write_owner(label):
    try:
        with open(os.path.join(LOCK, "owner.json"), "w", encoding="utf-8") as fh:
            json.dump(
                {
                    "label": label,
                    "host": socket.gethostname(),
                    "acquired_at": time.strftime("%Y-%m-%d %H:%M:%S"),
                    "acquired_ts": time.time(),
                },
                fh,
                ensure_ascii=False,
            )
    except Exception as exc:  # pragma: no cover
        print(f"warn: cannot write owner.json: {exc}", file=sys.stderr)


def stale(owner, stale_min):
    if owner is None:
        try:
            age_min = (time.time() - os.path.getmtime(LOCK)) / 60.0
        except OSError:
            return False
        return age_min > 2.0
    ts = owner.get("acquired_ts")
    if not isinstance(ts, (int, float)):
        return True
    return (time.time() - ts) / 60.0 > stale_min


def force_remove():
    for _ in range(3):
        try:
            shutil.rmtree(LOCK)
            return True
        except FileNotFoundError:
            return True
        except OSError:
            time.sleep(1)
    return not os.path.exists(LOCK)


def acquire(label, wait_s, stale_min):
    deadline = time.time() + max(0, wait_s)
    while True:
        try:
            os.mkdir(LOCK)
            write_owner(label)
            print(f"GPU_LOCK_ACQUIRED label={label}")
            return 0
        except FileExistsError:
            owner = read_owner()
            if stale(owner, stale_min):
                if force_remove():
                    continue
            if time.time() >= deadline:
                who = owner.get("label") if owner else "unknown"
                print(f"GPU_LOCK_TIMEOUT holder={who}", file=sys.stderr)
                return 2
            time.sleep(5)
        except OSError as exc:
            print(f"GPU_LOCK_ERROR {exc}", file=sys.stderr)
            return 1


def touch():
    owner = read_owner() or {"label": "unknown"}
    owner["acquired_ts"] = time.time()
    owner["touched_at"] = time.strftime("%Y-%m-%d %H:%M:%S")
    write_owner_keep = owner
    with open(os.path.join(LOCK, "owner.json"), "w", encoding="utf-8") as fh:
        json.dump(write_owner_keep, fh, ensure_ascii=False)
    print("GPU_LOCK_TOUCHED")


def release():
    owner = read_owner()
    if not os.path.isdir(LOCK):
        print("GPU_LOCK_NOT_HELD")
        return 0
    if force_remove():
        label = owner.get("label") if owner else "unknown"
        print(f"GPU_LOCK_RELEASED label={label}")
        return 0
    print("GPU_LOCK_RELEASE_FAILED", file=sys.stderr)
    return 1


def status():
    owner = read_owner()
    if os.path.isdir(LOCK):
        print("GPU_LOCK_HELD", json.dumps(owner, ensure_ascii=False))
    else:
        print("GPU_LOCK_FREE")
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("acquire")
    a.add_argument("label")
    a.add_argument("--wait", type=int, default=900)
    a.add_argument("--stale-min", type=int, default=120)
    sub.add_parser("touch")
    sub.add_parser("release")
    sub.add_parser("status")
    args = ap.parse_args()
    if args.cmd == "acquire":
        return acquire(args.label, args.wait, args.stale_min)
    if args.cmd == "touch":
        return touch()
    if args.cmd == "release":
        return release()
    return status()


if __name__ == "__main__":
    sys.exit(main())
