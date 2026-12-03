"""Decode Metal PFM/PNG independently and check render identity and batching."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib


def check(condition, message):
    if not condition:
        raise ValueError(message)


def png_pixels(path, width, height):
    data = path.read_bytes()
    check(data[:8] == b"\x89PNG\r\n\x1a\n", "PNG signature")
    pos, compressed = 8, bytearray()
    while pos < len(data):
        size, = struct.unpack_from(">I", data, pos)
        tag, payload = data[pos+4:pos+8], data[pos+8:pos+8+size]
        crc, = struct.unpack_from(">I", data, pos+8+size)
        check(zlib.crc32(tag+payload) == crc, "PNG chunk CRC")
        if tag == b"IHDR":
            check(struct.unpack(">IIBBBBB",payload) == (width,height,8,2,0,0,0), "PNG format/size")
        if tag == b"IDAT":
            compressed.extend(payload)
        pos += size + 12
    raw = zlib.decompress(compressed)
    stride = width*3+1
    check(len(raw) == height*stride and all(raw[y*stride] == 0 for y in range(height)), "PNG rows")
    return b"".join(raw[y*stride+1:(y+1)*stride] for y in range(height))


def display(v):
    mapped = max(0.0,v)/(1.0+max(0.0,v))
    encoded = 12.92*mapped if mapped <= 0.0031308 else 1.055*mapped**(1/2.4)-0.055
    return int(255*encoded+0.5)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable",type=Path)
    parser.add_argument("--development-shader",type=Path)
    args=parser.parse_args()
    exe=str(args.executable.resolve())
    sha=subprocess.check_output([exe,"--version"],text=True).split()[0]
    w,h,spp=31,19,11
    payloads=[]
    with tempfile.TemporaryDirectory(prefix="Metal 导出 ") as temp:
        for i,batch in enumerate((1,7,7)):
            root=Path(temp)
            output=root/f"film-{i}.png"
            cmd=[exe,"--headless","--scene","cornell","--integrator","bsdf","--width",str(w),"--height",str(h),
                 "--seed","161","--spp",str(spp),"--max-depth","5","--batch",str(batch),"--output",str(output)]
            if args.development_shader:
                cmd+=["--development-shader",str(args.development_shader.resolve())]
            subprocess.run(cmd,cwd=root,check=True,stdout=subprocess.DEVNULL)
            info=json.loads(output.with_suffix(".json").read_text())
            for key,expected in {"backend":"metal","source_sha":sha,"scene":"cornell","generation":1,"spp":spp,
                                 "width":w,"height":h,"seed":161,"path_samples":w*h*spp,"nonfinite_count":0}.items():
                check(info[key] == expected,f"metadata {key}")
            magic,dims,scale,pfm=output.with_suffix(".pfm").read_bytes().split(b"\n",3)
            check((magic,dims,scale) == (b"PF",f"{w} {h}".encode(),b"-1.0"),"PFM format/shape")
            vals=struct.unpack(f"<{w*h*3}f",pfm)
            check(all(math.isfinite(v) and v>=0 for v in vals) and max(vals)>1,"linear HDR range")
            expected=bytes(display(v) for y in reversed(range(h)) for v in vals[3*y*w:3*(y+1)*w])
            actual=png_pixels(output,w,h)
            check(max(abs(a-b) for a,b in zip(actual,expected)) <= 1,"PFM/PNG display transform or row order")
            payloads.append(pfm)
        # Reuse the final command's scene with exactly one pre-existing sidecar.
        isolated=root/"sidecar.png"
        sidecar=isolated.with_suffix(".json")
        sidecar.write_bytes(b"existing JSON owner bytes\x00")
        cmd[cmd.index("--output")+1]=str(isolated)
        denied=subprocess.run(cmd,cwd=root,capture_output=True)
        diagnostic=json.loads(denied.stdout)
        check(denied.returncode==1 and diagnostic.get("ok") is False and
              diagnostic["error"].splitlines()==["overwrite approval required",str(sidecar.resolve())],
              f"Metal CLI overwrite response: {diagnostic}")
        check(sidecar.read_bytes()==b"existing JSON owner bytes\x00" and not isolated.exists()
              and not isolated.with_suffix(".pfm").exists(),"refusing overwrite modified files")
        subprocess.run(cmd+["--overwrite"],cwd=root,check=True,stdout=subprocess.DEVNULL)
        check(json.loads(sidecar.read_bytes())["backend"]=="metal","authorized overwrite")
    check(payloads[0]==payloads[1]==payloads[2],"batching/repeated seed changed linear pixels")
    print(json.dumps({"backend":"metal","source_sha":sha,"width":w,"height":h,"spp":spp,
                      "batches":[1,7,7],"linear_payload_sha256":hashlib.sha256(payloads[0]).hexdigest(),"ok":True}))


if __name__=="__main__":
    main()
