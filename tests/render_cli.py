"""Exercise the shipped CLI from an independent Unicode working directory."""
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

exe = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="PathTraceLab ") as temp:
    cwd = Path(temp) / "离线 渲染"
    cwd.mkdir()
    for scene in ("cornell", "gallery", "lab"):
        name = cwd / (scene + " 像素.png")
        subprocess.run([exe, "--scene", scene, "--width", "23", "--height", "17",
                        "--spp", "3", "--max-depth", "5", "--seed", "103", "--threads", "2",
                        "--output", name], cwd=cwd, check=True)
        meta = json.loads(name.with_suffix(".json").read_bytes())
        identity = subprocess.check_output([exe, "--version"], text=True).split()
        assert [meta["source_sha"], meta["configuration"]] == identity
        assert meta["spp"] == 3 and meta["scene"] == scene and meta["primitive_tests"] > 0
        hdr, dims, scale, pixels = name.with_suffix(".pfm").read_bytes().split(b"\n", 3)
        assert (hdr, dims, scale) == (b"PF", b"23 17", b"-1.0")
        rgb = struct.unpack("<" + str(23*17*3) + "f", pixels)
        assert all(math.isfinite(c) and c >= 0 for c in rgb) and max(rgb) > 0
        assert name.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n"
