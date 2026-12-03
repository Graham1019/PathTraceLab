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
    for args in [["--width","0"],["--spp","nan"],["--height","-1"],["--threads","0"],["--gallery-roughness","nan"],
                 ["--seed","18446744073709551616"],["--width","16384","--height","16384"],
                 ["--output",str(root/"missing"/"file.png")],["--output",str(root/"bad.jpg")],
                 ["--scene","bad"],["--max-depth"],["--unknown","test"]]:
        assert subprocess.run([exe,*args],cwd=root,capture_output=True).returncode != 0, args

    # Check every possible existing-file set before either encoding or replacing.
    from itertools import combinations
    suffixes=(".png",".pfm",".json")
    for count in range(1,4):
        for existing in combinations(suffixes,count):
            directory=root/("-".join(ext[1:] for ext in existing))
            directory.mkdir()
            target=directory/"shot.png"
            old={target.with_suffix(ext): b"owner\x00"+ext.encode() for ext in existing}
            for path, content in old.items():
                path.write_bytes(content)
            command=[exe,"--scene","pattern","--width","3","--height","2","--output",str(target)]
            denied=subprocess.run(command,capture_output=True)
            assert denied.returncode!=0 and all(path.name.encode() in denied.stderr for path in old),existing
            assert {p:p.read_bytes() for p in directory.iterdir()}==old
            subprocess.run(command+["--overwrite"],check=True,stdout=subprocess.DEVNULL)
            assert set(directory.iterdir())=={target.with_suffix(ext) for ext in suffixes}
            assert all(path.read_bytes()!=content for path,content in old.items())
    # Four independent CLI processes publish the same stem. The winning image
    # can vary, but PNG, PFM and JSON must describe the same generation.
    shared = root / "simultaneous.png"
    renders = [
        subprocess.Popen([exe, "--scene", "pattern", "--width", str(width), "--height", str(height),
                          "--output", str(shared)], stdout=subprocess.DEVNULL)
        for width, height in ((192,145),(190,147),(201,149),(211,153))
    ]
    assert [render.wait() for render in renders].count(0) == 1
    info = json.loads(shared.with_suffix(".json").read_text())
    assert (info["width"],info["height"]) == struct.unpack_from(">II",shared.read_bytes(),16)
    assert tuple(map(int,shared.with_suffix(".pfm").read_bytes().split(b"\n",2)[1].split())) == (info["width"],info["height"])
    assert not any(p.name.startswith(".pt-export-") for p in root.iterdir())

    if sys.platform == "darwin":
        # Force the second rename to fail after the new PNG has been published.
        # An owner-set file flag works without superuser privileges on macOS.
        import os
        import stat
        components = [shared.with_suffix(suffix) for suffix in (".png",".pfm",".json")]
        old = [p.read_bytes() for p in components]
        os.chflags(components[1],stat.UF_IMMUTABLE)
        try:
            failed = subprocess.run([exe,"--scene","pattern","--width","44","--height","31",
                                     "--output",str(shared),"--overwrite"],capture_output=True)
            assert failed.returncode != 0
        finally:
            os.chflags(components[1],0)
        assert [p.read_bytes() for p in components] == old
        assert not any(p.name.startswith(".pt-export-") for p in root.iterdir())
