#!/usr/bin/env python3
"""Run the actual viewer, serialize shared Mac GPU use and encode RGB readback."""
import argparse
import binascii
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import time
import zlib


def encode_framebuffer(ppm):
    with ppm.open("rb") as stream:
        if stream.readline() != b"P6\n":
            raise ValueError(f"unexpected PPM header in {ppm}")
        width, height = map(int, stream.readline().split())
        if stream.readline() != b"255\n":
            raise ValueError("framebuffer requires RGB8")
        pixels = stream.read()
    stride = 3 * width
    if width <= 0 or height <= 0 or len(pixels) != stride * height:
        raise ValueError("invalid framebuffer dimensions")
    scanlines = b"".join(b"\0" + pixels[y:y + stride] for y in range(0, len(pixels), stride))

    def chunk(tag, data):
        crc = binascii.crc32(tag + data)
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
    png += chunk(b"IDAT", zlib.compress(scanlines)) + chunk(b"IEND", b"")
    ppm.with_suffix(".png").write_bytes(png)


def run(executable, directory, timeout):
    command = [str(executable.resolve()), "--self-test", str(directory.resolve())]
    if sys.platform != "darwin":
        subprocess.run(command, check=True, timeout=120)
        return
    import fcntl
    lock = Path.home() / "Library/Caches/GrahamGraphicsLab/gpu-validation.lock"
    lock.parent.mkdir(parents=True, exist_ok=True)
    with os.fdopen(os.open(lock, os.O_RDWR | os.O_CREAT, 0o600), "rb+") as owner:
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(owner, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"shared GPU validation lock is busy: {lock}")
                time.sleep(0.25)
        subprocess.run(command, check=True, timeout=120, pass_fds=(owner.fileno(),))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("viewer", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--lock-timeout", default=60., type=float)
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    run(args.viewer, args.directory, args.lock_timeout)
    for ppm in args.directory.glob("*-framebuffer.ppm"):
        encode_framebuffer(ppm)
    print(json.loads((args.directory / "pixel-check.json").read_text()))


if __name__ == "__main__":
    main()
