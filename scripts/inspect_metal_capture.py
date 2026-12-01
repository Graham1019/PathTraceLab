#!/usr/bin/env python3
"""Inspect trace bundle bytes, cross-check a runtime sidecar and optionally compare a linear PFM."""
import argparse
import base64
import hashlib
import html
import json
import math
import os
from pathlib import Path
import plistlib
import re
import struct
import sys
import zlib


def check(ok, detail):
    if not ok:
        raise ValueError(detail)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_bundle(root):
    check(root.is_dir(), "expected a .gputrace bundle directory")
    data, files, links = {}, [], {}
    for path in sorted(root.rglob("*")):
        name = path.relative_to(root).as_posix()
        if path.is_symlink():
            links[name] = os.readlink(path)
        elif path.is_file():
            raw = path.read_bytes()
            files.append((name, len(raw), digest(raw)))
            data[name] = raw
    return data, files, links


def zlib_chunks(data):
    # Only accept complete RFC 1950 streams including checksum; never interpret private record offsets.
    for name, raw in data.items():
        if not re.fullmatch(r"store\d+", name):
            continue
        offset = 0
        while offset < len(raw):
            decoder = zlib.decompressobj()
            try:
                block = decoder.decompress(raw[offset:], (64 << 20) + 1)
            except zlib.error:
                break
            if not decoder.eof or len(block) > 64 << 20:
                break
            used = len(raw) - offset - len(decoder.unused_data)
            if used <= 0:
                break
            yield name, offset, used, block
            offset += used


def compiler_numbers(raw):
    if not raw.startswith(b"bplist00"):
        return {}
    doc = plistlib.loads(raw)
    if not isinstance(doc, dict) or doc.get("$archiver") != "NSKeyedArchiver":
        return {}
    objects = doc["$objects"]
    root = objects[doc["$top"]["root"].data]
    if not isinstance(root, dict):
        return {}
    wanted = {"Instruction count", "Spilled bytes", "Temporary register count", "Device load instruction count"}
    return {objects[k.data]: objects[v.data] for k, v in zip(root.get("NS.keys", []), root.get("NS.objects", []))
            if isinstance(objects[k.data], str) and objects[k.data] in wanted
            and isinstance(objects[v.data], (float, int))}


def labels_in(data, names, strings):
    matches = []
    for name in names:
        for label in strings:
            pos = data[name].find(label.encode("utf-8"))
            if pos >= 0:
                matches.append((name, pos, label))
    return sorted(matches, key=lambda row: (row[0], row[1]))


def find_pixels(data, report):
    width, height = report["width"], report["height"]
    check(width > 0 and height > 0, "invalid capture dimensions")
    probes = report["display_verification"]["probes"]
    check(len({tuple(p["xy"]) for p in probes}) >= min(3, width * height), "missing distinct runtime RGB probes")
    matches = []
    for name, raw in data.items():
        if not (name.startswith("MTLBuffer-") or name.startswith("MTLTexture-")):
            continue
        for stride in sorted({width * 4, report["bytes_per_row"]}):
            if stride < width*4 or len(raw) < (height-1)*stride + width*4:
                continue
            anchors = []
            for p in probes:
                x, y = p["xy"]
                check(0 <= x < width and 0 <= y < height, "runtime probe outside drawable")
                anchors.append((y*stride+x*4, bytes([*reversed(p["actual_rgb"]), 255])))
            delta, needle = min(anchors, key=lambda a: raw.count(a[1]))
            start = 0
            while True:
                pos = raw.find(needle, start)
                if pos < 0:
                    break
                start = pos + 1
                base = pos - delta
                if base < 0 or base + (height-1)*stride + width*4 > len(raw):
                    continue
                if not all(raw[base+d:base+d+4] == value for d, value in anchors):
                    continue
                pixels = b"".join(raw[base+y*stride:base+y*stride+width*4] for y in range(height))
                if pixels[3::4].count(255) == width*height:
                    matches.append((name, base, stride, pixels))
                    check(len(matches) <= 32, "pixel anchors do not identify an unambiguous image")
    check(matches, "no opaque BGRA8 payload matches all runtime anchors")
    check(len({digest(row[3]) for row in matches}) == 1, "different images match the runtime anchors")
    return matches


def compare_pfm(path, pixels, width, height):
    raw = path.read_bytes()
    with path.open("rb") as f:
        def header_line():
            while True:
                line = f.readline()
                check(line, "truncated PFM header")
                line = line.partition(b"#")[0].strip()
                if line:
                    return line
        check(header_line() == b"PF", "expected color PFM")
        check(list(map(int, header_line().split())) == [width, height], "PFM dimensions disagree")
        scale = float(header_line())
        check(math.isfinite(scale) and scale != 0, "invalid PFM scale")
        offset = f.tell()
    check(len(raw)-offset == width*height*12, "PFM sample length disagrees")
    rgb = struct.Struct(("<" if scale < 0 else ">") + "fff")
    maximum, failed, total_error = 0, 0, 0
    for i, point in enumerate(rgb.iter_unpack(raw[offset:])):
        y, x = divmod(i, width)  # PFM stores the bottom row first.
        image_index = 4*((height-1-y)*width+x)
        worst = 0
        for c, value in enumerate(point):
            check(math.isfinite(value), "nonfinite PFM radiance")
            linear = max(0, value*abs(scale))
            mapped = linear/(linear + 1.0)  # capture_frame's explicit EV = 0
            code = 12.92*mapped if mapped <= 0.0031308 else 1.055*mapped**(1/2.4)-0.055
            error = abs(pixels[image_index+2-c] - math.floor(255*code+0.5))
            worst = max(worst, error)
            total_error += error
        maximum = max(maximum, worst)
        failed += worst > 1
    check(failed == 0, f"{failed} PFM pixels differ by >1 code; maximum {maximum}")
    return f"{width*height:,} pixels × RGB · max |Δ| {maximum} · mean |Δ| {total_error/(width*height*3):.6f} · tolerance 1 code", digest(raw)


def png_from_bgra(pixels, width, height):
    def chunk(kind, payload):
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind+payload))
    rgb = bytearray(width*height*3)
    for target, source in enumerate((2, 1, 0)):
        rgb[target::3] = pixels[source::4]
    lines = b"".join(b"\0" + rgb[y*width*3:(y+1)*width*3] for y in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B",width,height,8,2,0,0,0))
            + chunk(b"sRGB", b"\0") + chunk(b"IDAT",zlib.compress(lines)) + chunk(b"IEND",b""))


def inspect(trace, json_path, reference):
    data, files, links = read_bundle(trace)
    raw_report = json_path.read_bytes()
    r = json.loads(raw_report)
    check(r.get("command_completed") and r["destination"]=="MTLCaptureDestinationGPUTraceDocument",
          "runtime sidecar does not record a completed Metal document capture")
    meta = plistlib.loads(data["metadata"])
    frames = meta.get("DYCaptureEngine.captured_frames_count")
    check(isinstance(frames, int) and frames > 0, "metadata plist does not identify captured frames")
    total_bytes = sum(row[1] for row in files)
    check((len(files), total_bytes) == (r["document"]["regular_files"], r["document"]["total_bytes"]),
          "sidecar file inventory does not match this trace")
    stages = [r["captured_command_buffer"], "Software BVH path sampling",
              "Resolve float HDR and encode display RGB", "Read completed offscreen display target"]
    stages_seen = labels_in(data, ["capture"], stages)
    check([row[2] for row in stages_seen] == stages, "capture record labels absent or in unexpected order")
    resource_records = [name for name in data if name.startswith("device-resources-")]
    bindings = r["trace_runtime_state"]["bindings"]
    resources = [row["label"] for row in bindings] + [r["target_label"], r["readback_buffer_label"],
                                                         "pt_trace_paths", r["display_fragment"]]
    resource_hits = labels_in(data, resource_records, resources)
    hits = {label: f"{name} +{offset}" for name, offset, label in resource_hits}
    matches = find_pixels(data, r)
    pixels = matches[0][3]
    width, height = r["width"], r["height"]
    sections = []
    def section(title, headings, rows):
        sections.append((title, headings, list(rows)))
    section("Document", ["Trace field", "Observed value"], [
        ("Bundle", trace.name), ("Capture UUID (metadata plist)", meta.get("(uuid)", "")),
        ("Captured frames (metadata plist)", frames), ("Regular files / bytes", f"{len(files)} / {total_bytes:,}"),
        ("Runtime source SHA", r["source_sha"]), ("Runtime device, scene", f'{r["device"]} · {r["scene"]}'),
        ("Runtime grid × threads per group", f'{r["trace_runtime_state"]["threadgroups"]} × {r["trace_runtime_state"]["threads_per_group"]}'),
        ("Runtime sample interval", f'[{r["sample_first"]}, {r["sample_end"]})'),
        ("Input sidecar SHA-256", digest(raw_report))])
    section("Command labels in capture bytes", ["File + byte offset", "UTF-8 label"],
            ((f"{n} +{o}", label) for n,o,label in stages_seen))
    image_rows = [("Payload", f"{n} +{base} · row stride {stride}") for n, base, stride, _ in matches]
    image_rows += [("Dimensions / alpha", f"{width} × {height} · alpha 255 across {width*height:,} pixels"),
                   ("BGRA8 payload SHA-256, no row padding", digest(pixels))]
    if reference:
        result, ref_digest = compare_pfm(reference,pixels,width,height)
        image_rows += [("Independent PFM → Reinhard + sRGB at EV 0", result),
                       ("Reference PFM SHA-256", ref_digest)]
    for p in r["display_verification"]["probes"]:
        x,y=p["xy"]; at=4*(y*width+x)
        image_rows.append((f"Trace RGB8 ({x}, {y})",str(list(pixels[at:at+3][::-1]))))
    section("Captured texture pixels", ["Check", "Observed value"], image_rows)
    section("Compute bindings reported by runtime", ["Slot","Bound resource","Bytes","Label found in capture records"],
            ((x["slot"],x["label"],x["bytes"],hits.get(x["label"],"—")) for x in bindings))
    section("Function and attachment labels in trace", ["UTF-8 label","File + byte offset"],
            ((v,hits[v]) for v in (r["target_label"],r["readback_buffer_label"],"pt_trace_paths",r["display_fragment"]) if v in hits))
    section("Fragment reflection from live display pipeline", ["Slot","Argument","Used"],
            ((v["index"],v["name"],v["used"]) for v in r["display_fragment_bindings"]))
    zero = [(name,len(raw),"all bytes zero") for name,raw in data.items()
            if name.startswith("MTLBuffer-") and raw and raw.count(0)==len(raw)]
    if zero:
        section("Standalone zero-filled buffers",["Bundle entry","Bytes","Contents"],zero)
    chunks=list(zlib_chunks(data))
    decoded=sum(len(c[3]) for c in chunks)
    observations=[("Complete zlib streams",f"{len(chunks)} · {decoded:,} decoded bytes")]
    for name, offset, _, block in chunks:
        if len(block)==48:
            words=struct.unpack("<12I",block)
            if words[:4]==(width,height,r["sample_first"],r["sample_end"]-r["sample_first"]):
                observations.append((f"{name} +{offset} · 48 decoded bytes",
                                     f"Matches application trace parameter layout · {list(words[:4])} {list(words[4:8])} {list(words[8:])}"))
        for label in (r["device"],r["display_pipeline"]):
            if label.encode() in block:
                observations.append((f"{name} +{offset} · decoded bytes contain",label))
    for name, raw in data.items():
        if raw.startswith(b"#include") and b"kernel void pt_trace_paths(" in raw:
            observations.append((f"{name} · captured shader source",f"{len(raw):,} bytes · SHA-256 {digest(raw)}"))
        numbers=compiler_numbers(raw)
        if numbers:
            observations.extend((f"{name} · compiler archive · {k}",v) for k,v in sorted(numbers.items()))
    section("Compressed streams and compiler records",["Evidence","Value"],observations)
    section("Bundle inventory",["Regular file","Bytes","SHA-256"],files)
    if links:
        section("Symbolic links",["Bundle entry","Link target (not followed)"],sorted(links.items()))
    return sections,png_from_bgra(pixels,width,height)


def text_report(sections):
    lines=["Metal GPU capture inspection", "Inspection uses bundle bytes and the supplied runtime sidecar. Xcode replay was not performed."]
    for name,headers,rows in sections:
        lines.extend(("", name, " | ".join(headers)))
        lines.extend(" | ".join(map(str,row)) for row in rows)
    return "\n".join(lines)+"\n"


def html_report(sections, image):
    esc=lambda x: html.escape(str(x))
    blocks=[]
    for name,heads,rows in sections:
        table="<table><thead><tr>"+"".join(f"<th>{esc(h)}</th>" for h in heads)+"</tr></thead><tbody>"
        table+="".join("<tr>"+"".join(f"<td>{esc(v)}</td>" for v in row)+"</tr>" for row in rows)+"</tbody></table>"
        if name=="Captured texture pixels":
            table='<div class="image"><figure><img alt="Actual BGRA8 texture from the GPU trace" src="data:image/png;base64,'+base64.b64encode(image).decode()+'"><figcaption>BGRA8 texture bytes from the trace</figcaption></figure>'+table+'</div>'
        blocks.append("<section><h2>"+esc(name)+"</h2>"+table+"</section>")
    return """<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Metal GPU capture inspection</title><style>
body{font:15px/1.4 -apple-system,BlinkMacSystemFont,sans-serif;color:#15262e;background:#fff;margin:28px auto;padding:0 24px;max-width:1160px}h1{margin:0;font-size:29px}p{color:#43575e;margin:5px 0 19px}h2{font-size:18px;margin:18px 0 6px}table{border-collapse:collapse;width:100%;font-size:13px}th,td{text-align:left;padding:4px 8px;border-bottom:1px solid #d7dfe2;overflow-wrap:anywhere}th{background:#eaf0f2;color:#31464d}section{break-inside:avoid}figure{margin:0}img{width:100%;display:block}figcaption{font-size:12px;color:#53646a;margin-top:5px}.image{display:grid;grid-template-columns:minmax(200px,30%) 1fr;gap:15px;align-items:start}@media(max-width:680px){.image{display:block}figure{max-width:320px}body{padding:0 10px}}
</style><h1>Metal GPU capture inspection</h1><p>Bundle bytes, captured texture and runtime sidecar. Xcode replay was not performed.</p>"""+ "".join(blocks)+"</html>\n"


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace",type=Path)
    parser.add_argument("runtime_json",type=Path)
    parser.add_argument("--reference-pfm",type=Path,help="linear output from an independent identical CLI render")
    parser.add_argument("--text",type=Path)
    parser.add_argument("--html",type=Path)
    args=parser.parse_args()
    explicit=[p.resolve() for p in (args.text,args.html) if p]
    check(len(set(explicit))==len(explicit),"text and HTML need distinct output files")
    inputs={p.resolve() for p in (args.runtime_json,args.reference_pfm) if p}
    for out in explicit:
        check(out!=args.trace.resolve() and args.trace.resolve() not in out.parents and out not in inputs,
              "write reports outside the input trace and input files")
    sections,png=inspect(args.trace,args.runtime_json,args.reference_pfm)
    text=text_report(sections)
    if args.text: args.text.write_text(text,encoding="utf-8")
    if args.html: args.html.write_text(html_report(sections,png),encoding="utf-8")
    if not args.text: sys.stdout.write(text)


if __name__=="__main__":
    try:
        main()
    except (OSError,ValueError,KeyError,plistlib.InvalidFileException,struct.error,zlib.error) as exc:
        raise SystemExit(f"capture inspection: {exc}")
