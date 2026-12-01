"""Independent PNG and PFM readers, orientation, transfer and parameter checks."""
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zlib

exe = sys.argv[1]
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    w, h = 273, 97  # cross a stored DEFLATE block boundary
    output = root / "chart.png"
    subprocess.run([exe, "--headless", "--scene", "pattern", "--width", str(w),
                    "--height", str(h), "--output", str(output)], check=True)
    data = output.read_bytes()
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    pos, compressed = 8, b""
    while pos < len(data):
        size, = struct.unpack_from(">I", data, pos)
        tag, payload = data[pos+4:pos+8], data[pos+8:pos+8+size]
        assert zlib.crc32(tag+payload) == struct.unpack_from(">I", data, pos+8+size)[0]
        if tag == b"IHDR":
            assert struct.unpack(">IIBBBBB", payload) == (w,h,8,2,0,0,0)
        if tag == b"IDAT":
            compressed += payload
        pos += size + 12
    raw = zlib.decompress(compressed)
    header, dims, scale, pixels = output.with_suffix(".pfm").read_bytes().split(b"\n",3)
    assert (header,dims,scale) == (b"PF", f"{w} {h}".encode(), b"-1.0")
    assert len(pixels)==12*w*h and len(raw)==(1+3*w)*h
    for y in range(h):
        row = y*(w*3+1)
        assert raw[row] == 0
        for x in range(w):
            wanted = (4*(x+.5)/w, 2*(y+.5)/h, .18 if (x//8+y//8)%2 else .03125)
            linear = struct.unpack_from("<3f", pixels, ((h-1-y)*w+x)*12)
            for c, value in enumerate(wanted):
                assert math.isclose(value, linear[c], rel_tol=1e-6)
                mapped = value/(1+value)
                encoded = 12.92*mapped if mapped <= .0031308 else 1.055*mapped**(1/2.4)-.055
                assert raw[row+1+3*x+c] == int(255*encoded+.5)
    assert json.loads(output.with_suffix(".json").read_text())["spp"] == 1
    for args in [["--width","0"],["--spp","nan"],["--height","-1"],["--threads","0"],
                 ["--seed","18446744073709551616"],["--width","16384","--height","16384"],
                 ["--output",str(root/"missing"/"file.png")],["--output",str(root/"bad.jpg")],
                 ["--scene","bad"],["--max-depth"],["--unknown","test"]]:
        assert subprocess.run([exe,*args],cwd=root,capture_output=True).returncode != 0, args
