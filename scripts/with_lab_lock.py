#!/usr/bin/env python3
"""Coordinate Mac builds, GPU checks and benchmarks across GrahamGraphicsLab."""

import argparse
from contextlib import ExitStack
import fcntl
import math
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


LOCK_DIR = Path.home() / "Library" / "Caches" / "GrahamGraphicsLab"
OWNER_ENV = "GRAHAM_GRAPHICS_LAB_LOCK_OWNER"
BUSY = 75


def group_exists(pgid):
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    return True


def signal_group(pgid, signum):
    try:
        os.killpg(pgid, signum)
    except ProcessLookupError:
        pass


def supervise(command, timeout, descriptors, mode):
    requested_signal = 0

    def request_stop(signum, frame):
        nonlocal requested_signal
        requested_signal = signum

    with ExitStack() as handlers:
        for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            previous = signal.signal(signum, request_stop)
            handlers.callback(signal.signal, signum, previous)
        env = os.environ.copy()
        env[OWNER_ENV] = f"{os.getpid()}:{mode}"
        process = subprocess.Popen(command, env=env, start_new_session=True, pass_fds=descriptors)
        print(f"lab-lock mode={mode} owner={os.getpid()} pgid={process.pid}", file=sys.stderr, flush=True)
        deadline = time.monotonic() + timeout if timeout is not None else math.inf
        kill_deadline = math.inf
        stop_status = None
        while True:
            result = process.poll()  # Reap the leader before checking for remaining group members.
            if result is not None and not group_exists(process.pid):
                if stop_status is not None:
                    return stop_status
                return result if result >= 0 else 128 - result
            now = time.monotonic()
            if stop_status is None and (requested_signal or now >= deadline):
                stop_status = 128 + requested_signal if requested_signal else 124
                signal_group(process.pid, requested_signal or signal.SIGTERM)
                kill_deadline = now + 3.0
            elif now >= kill_deadline:
                signal_group(process.pid, signal.SIGKILL)
                kill_deadline = math.inf
            time.sleep(0.05)


def run(mode, command, timeout=None, lock_dir=LOCK_DIR):
    if os.environ.get(OWNER_ENV):
        print("lab-lock: nested launch; invoke the inner command directly", file=sys.stderr)
        return 64
    lock_dir.mkdir(parents=True, exist_ok=True)
    requests = [("host-load.lock", fcntl.LOCK_EX if mode == "benchmark" else fcntl.LOCK_SH)]
    if mode in ("gpu", "benchmark"):
        requests.append(("gpu-validation.lock", fcntl.LOCK_EX))

    with ExitStack() as locks:
        descriptors = []
        for name, access in requests:
            fd = os.open(lock_dir / name, os.O_RDWR | os.O_CREAT, 0o600)
            locks.callback(os.close, fd)
            try:
                fcntl.flock(fd, access | fcntl.LOCK_NB)
            except BlockingIOError:
                print(f"lab-lock busy: {name}", file=sys.stderr)
                return BUSY
            descriptors.append(fd)
        return supervise(command, timeout, tuple(descriptors), mode)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=float, help="maximum group lifetime in seconds")
    parser.add_argument("mode", choices=("build", "gpu", "benchmark"))
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("a command is required")
    if args.timeout is not None and (not math.isfinite(args.timeout) or args.timeout <= 0):
        parser.error("--timeout must be finite and positive")
    return run(args.mode, command, args.timeout)


if __name__ == "__main__":
    sys.exit(main())
