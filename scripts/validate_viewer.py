#!/usr/bin/env python3
"""Run the actual viewer, serialize shared Mac GPU use and encode RGB readback."""
import argparse
import binascii
import json
import math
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
        return 0

    if __package__:
        from . import with_lab_lock
    else:
        import with_lab_lock
    deadline = time.monotonic() + timeout
    while True:
        status = with_lab_lock.run("gpu", command, timeout=120)
        if status != with_lab_lock.BUSY:
            return status
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return status
        time.sleep(min(0.25, remaining))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("viewer", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--lock-timeout", default=60., type=float)
    args = parser.parse_args()
    if not math.isfinite(args.lock_timeout) or args.lock_timeout < 0:
        parser.error("--lock-timeout must be finite and nonnegative")
    args.directory.mkdir(parents=True, exist_ok=True)
    status = run(args.viewer, args.directory, args.lock_timeout)
    if status:
        return status
    for ppm in args.directory.glob("*-framebuffer.ppm"):
        encode_framebuffer(ppm)
    print(json.loads((args.directory / "pixel-check.json").read_text()))


if __name__ == "__main__":
    sys.exit(main())
