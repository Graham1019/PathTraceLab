#!/usr/bin/env python3
"""Record the Metal toolchain, create a native arm64 ZIP or verify and relocate it."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import stat
import struct
import subprocess
import tempfile
import zipfile

from expand_msl import LOCAL_INCLUDE
from metal_identity import DELIVERED_SOURCES, source_identity
from package import SCENES, archive_hash, binary_target, sha256, strict_files, zip_file


TARGET = "macOS-arm64"
BIN = {"bin/pt_cli", "bin/pt_metal_cli", "bin/pt_metal_viewer"}
LOCK = "scripts/with_lab_lock.py"
LIBRARY = "share/pathtracelab/pt.metallib"
RECEIPT = "share/pathtracelab/metal-build.json"
MANIFEST = "manifest.json"
MEMBERS = DELIVERED_SOURCES | BIN | {LIBRARY, RECEIPT}
FUNCTIONS = {"pt_probe", "pt_pattern", "pt_present", "pt_fullscreen", "pt_scene_echo", "pt_geometry_query",
             "pt_first_hit", "pt_trace_paths", "pt_film_display", "pt_bsdf_query", "pt_fixed_paths", "pt_rng_probe"}
FLAGS = ["-std=macos-metal2.4", "-mmacosx-version-min=15.0", "-fno-fast-math"]
SOURCE_SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"[0-9a-f]{64}")
MAX_TOTAL = 256 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def output(args, cwd=None):
    return subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, check=True, timeout=30).stdout.strip()


def member_data(data):
    return {"bytes": len(data), "sha256": sha256(data)}


def library_identity(data, schema=2):
    require(len(data) >= 88 and data[:4] == b"MTLB" and struct.unpack_from("<Q", data, 16)[0] == len(data),
            "invalid metallib magic, length or truncated header")
    functions = FUNCTIONS | ({"pt_accumulation_probe"} if schema == 2 else set())
    for name in functions:
        encoded = name.encode("ascii") + b"\0"
        tag = b"NAME" + struct.pack("<H", len(encoded)) + encoded
        require(tag in data, f"metallib lacks entry point {name}")
    return {**member_data(data), "header_first_16_hex": data[:16].hex(), "required_functions": sorted(functions)}


def source_inputs(root):
    base = (root / "metal").resolve()
    found = {}

    def include(path):
        path = path.resolve()
        require(base in path.parents, f"shader include leaves source directory: {path}")
        name = path.relative_to(root).as_posix()
        if name in found:
            return
        data = path.read_bytes()
        found[name] = sha256(data)
        for line in data.decode().splitlines():
            local = LOCAL_INCLUDE.fullmatch(line)
            if local:
                include(path.parent / local[1])
    include(base / "pathtrace.metal")
    return found


def json_bytes(data):
    return (json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode()


def record_build(lib, receipt, source, cxx, cmake):
    source = source.resolve()
    head, dirty = source_identity(source)
    require(SOURCE_SHA.fullmatch(head), "build requires a Git source identity")
    inputs = source_inputs(source)
    receipt_data = {
        "schema": 2, "source_sha": head, "build_inputs_dirty": bool(dirty), "msl_sources_sha256": inputs,
        "library": library_identity(lib.read_bytes()), "msl_flags": FLAGS,
        "minimum_macos": "15.0", "platform": platform.platform(), "architecture": platform.machine(),
        "xcode": output(["xcodebuild", "-version"]), "sdk": output(["xcrun", "--sdk", "macosx", "--show-sdk-version"]),
        "metal_compiler": output(["xcrun", "--sdk", "macosx", "metal", "-v"]),
        "cxx_compiler": output([cxx, "--version"]), "cmake": output([cmake, "--version"]).splitlines()[0],
    }
    receipt.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=receipt.parent) as tmp:
        path = Path(tmp) / "build.json"
        path.write_bytes(json_bytes(receipt_data))
        os.replace(path, receipt)
    return {"receipt": str(receipt), "source_sha": head, "build_inputs_dirty": bool(dirty)}


def seal_build(shader_receipt, destination, source, binaries):
    head, dirty = source_identity(source)
    receipt = json.loads(shader_receipt.read_bytes())
    require(receipt["source_sha"] == head, "shader receipt and current HEAD differ")
    receipt["build_inputs_dirty"] |= dirty
    receipt["installed_sha256"] = {name: sha256((source / name).read_bytes())
                                   for name in DELIVERED_SOURCES}
    for binary in binaries:
        receipt["installed_sha256"]["bin/" + binary.name] = sha256(binary.read_bytes())
    destination.write_bytes(json_bytes(receipt))


def check_checkout(source, stage, sha):
    require(source_identity(source) == (sha, False), "packaging requires clean inputs at the requested SHA")
    for name in DELIVERED_SOURCES:
        blob = subprocess.check_output(["git", "show", f"{sha}:{name}"], cwd=source)
        require((stage / name).read_bytes() == blob, f"installed bytes differ from Git: {name}")


def version(word):
    major, minor, patch = word >> 16, (word >> 8) & 255, word & 255
    return f"{major}.{minor}" + (f".{patch}" if patch else "")


def mach_metadata(path):
    require(binary_target(path) == TARGET, f"expected arm64 Mach-O executable: {path.name}")
    data = path.read_bytes()
    commands, length = struct.unpack_from("<II", data, 16)
    end = 32 + length
    require(end <= len(data) and commands <= length // 8, "invalid Mach-O command table")
    at = 32
    system = {}
    platform_version = None
    for _ in range(commands):
        require(at + 8 <= end, "short Mach-O load command")
        cmd, size = struct.unpack_from("<II", data, at)
        require(size >= 8 and at + size <= end, "Mach-O load command extends past table")
        if cmd == 0x32:  # LC_BUILD_VERSION
            require(size >= 24 and platform_version is None, "invalid or duplicate LC_BUILD_VERSION")
            target, minimum, sdk = struct.unpack_from("<III", data, at + 8)
            require(target == 1 and version(minimum) == "15.0", "expected macOS 15.0 deployment target")
            platform_version = {"minimum_macos": version(minimum), "sdk": version(sdk)}
        if cmd in {0x0c, 0x80000018, 0x8000001f, 0x80000023, 0x20}:
            require(size >= 24, "short Mach-O dylib command")
            name_at, _, current, compatibility = struct.unpack_from("<IIII", data, at + 8)
            require(24 <= name_at < size, "invalid dylib name offset")
            terminator = data.find(b"\0", at + name_at, at + size)
            require(terminator > at + name_at, "empty or unterminated dylib name")
            name = data[at + name_at:terminator].decode("utf-8")
            require(name.startswith(("/System/Library/Frameworks/", "/usr/lib/")) and ".." not in PurePosixPath(name).parts,
                    f"unpackaged non-system dependency: {name}")
            system[name] = {"linked_version": version(current), "compatibility_version": version(compatibility)}
        at += size
    require(at == end and platform_version and system, f"missing build or dependency metadata for {path.name}")
    return {**platform_version, "system_dependencies": system}


def metadata(root, sha):
    receipt = json.loads((root / RECEIPT).read_text())
    schema = receipt.get("schema")
    require(schema in (1, 2) and receipt.get("source_sha") == sha
            and receipt.get("build_inputs_dirty") is False and receipt.get("architecture") == "arm64"
            and receipt.get("msl_flags") == FLAGS and receipt.get("minimum_macos") == "15.0",
            "shader build receipt SHA, dirty state, target or MSL configuration differs")
    require(receipt.get("library") == library_identity((root / LIBRARY).read_bytes(), schema),
            "metallib does not match the build-time hash and entry points")
    if schema == 2:
        expected = {name: sha256((root / name).read_bytes()) for name in BIN | DELIVERED_SOURCES}
        require(receipt.get("installed_sha256") == expected, "installed bytes differ from build receipt")
    inputs = receipt.get("msl_sources_sha256", {})
    require("metal/pathtrace.metal" in inputs and all(DIGEST.fullmatch(d) for d in inputs.values()),
            "missing shader source hash inventory")
    tool_values = [receipt.get(key) for key in ("platform", "xcode", "sdk", "metal_compiler", "cxx_compiler", "cmake")]
    require(all(isinstance(item, str) and item.strip() for item in tool_values), "missing build tool versions")
    mach = {name: mach_metadata(root / name) for name in sorted(BIN)}
    require(all(binary["sdk"] == receipt["sdk"] for binary in mach.values()), "linked SDK and build receipt disagree")
    return {"format": "pathtracelab-metal-v1", "backend": "metal", "source_sha": sha,
            "target": TARGET, "configuration": "Release", "binary_versions": {k: f"{sha} Release" for k in sorted(BIN)},
            "build": receipt, "binaries": mach, "scenes": SCENES,
            "licenses_and_notices": ["docs/ASSET_LICENSES.md", "docs/DEPENDENCIES.md"],
            "bundled_third_party_libraries": []}


def checked_versions(root, sha):
    native = platform.system() == "Darwin" and platform.machine() == "arm64"
    if native:
        for name in sorted(BIN):
            path = root / name
            require(os.access(path, os.X_OK), f"staged executable has no execute permission: {name}")
            value = output([str(path.resolve()), "--version"], root)
            require(value.split() == [sha, "Release"], f"{name} --version reported {value!r}")
    return native


def permissions(name):
    return 0o755 if name in BIN or name == LOCK else 0o644

def extract(archive, root, sha):
    with zipfile.ZipFile(archive) as z:
        entries = z.infolist()
        names = [entry.filename for entry in entries]
        require(len(names) == len(set(names)) and set(names) == MEMBERS | {MANIFEST},
                "duplicate, missing or unexpected ZIP member")
        require(sum(entry.file_size for entry in entries) <= MAX_TOTAL, "archive exceeds bounded runtime package size")
        for entry in entries:
            mode = entry.external_attr >> 16
            require(entry.create_system == 3 and stat.S_ISREG(mode) and stat.S_IMODE(mode) == permissions(entry.filename),
                    f"invalid entry type or permissions: {entry.filename}")
            require(entry.file_size > 0 and not (entry.flag_bits & 1), f"empty or encrypted entry: {entry.filename}")
        manifest = json.loads(z.read(MANIFEST))
        require(set(manifest["files"]) == MEMBERS, "file inventory differs from required installation")
        for entry in entries:
            name = entry.filename
            data = z.read(entry)
            if name != MANIFEST:
                require(member_data(data) == manifest["files"][name], f"size or SHA-256 mismatch: {name}")
            path = root / name  # All members exactly match the compile-time POSIX whitelist.
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as stream:
                stream.write(data)
            if os.name == "posix":
                path.chmod(permissions(name))
    details = metadata(root, sha)
    require(manifest == {**details, "files": manifest["files"]}, "manifest disagrees with installed bytes or build identity")
    return checked_versions(root, sha)


def create(stage, archive, sha):
    require(stage.is_dir() and not stage.is_symlink(), "expected a real staging directory")
    stage = stage.resolve()
    require(stage != archive.resolve() and stage not in archive.resolve().parents, "archive must be outside staging")
    require(not os.path.lexists(archive), f"archive already exists: {archive}")
    strict_files(stage, MEMBERS)
    source = Path(__file__).resolve().parents[1]
    check_checkout(source, stage, sha)
    details = metadata(stage, sha)
    require(details["build"]["schema"] == 2, "new archives require a sealed build receipt")
    require(details["build"]["msl_sources_sha256"] == source_inputs(source),
            "compiled shader inputs differ from checkout")
    require(checked_versions(stage, sha), "create on macOS arm64 so every executable can verify its Release identity")
    archive.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=archive.parent) as tmp:
        temp = Path(tmp)
        packed = temp / "verified.zip"
        files = {}
        with zipfile.ZipFile(packed, "x") as z:
            for name in sorted(MEMBERS):
                data = (stage / name).read_bytes()
                require(data, f"empty installation member: {name}")
                files[name] = member_data(data)
                zip_file(z, name, data, permissions(name) == 0o755)
            zip_file(z, MANIFEST, json_bytes({**details, "files": files}))
        check = temp / "roundtrip"
        check.mkdir()
        extract(packed, check, sha)
        # Single same-volume publish. A simultaneous creator cannot replace
        # an existing archive and readers never observe partial ZIP bytes.
        os.link(packed, archive)
    return True


def verify(archive, dest, sha, expected_digest):
    require(not dest.is_symlink() and (not dest.exists() or (dest.is_dir() and not any(dest.iterdir()))),
            f"verification requires a new or empty directory: {dest}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        # Validate and report the same archive bytes even if the caller later
        # replaces the download pathname while verification is in progress.
        frozen = Path(tmp) / "input.zip"
        require(archive.stat().st_size <= MAX_TOTAL + (1 << 20), "input archive exceeds runtime package bounds")
        shutil.copyfile(archive, frozen)
        digest = archive_hash(frozen)
        size = frozen.stat().st_size
        if expected_digest:
            require(DIGEST.fullmatch(expected_digest) and digest == expected_digest,
                    "outer ZIP does not match supplied SHA-256")
        unpacked = Path(tmp) / "verified"
        unpacked.mkdir()
        native = extract(frozen, unpacked, sha)
        if dest.exists():
            dest.rmdir()  # Fails if new content appeared after the preflight.
        unpacked.rename(dest)
    return native, size, digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    rec = sub.add_parser("record-build", help="run immediately after the offline metallib compiler")
    rec.add_argument("library", type=Path)
    rec.add_argument("receipt", type=Path)
    rec.add_argument("--source", required=True, type=Path)
    rec.add_argument("--cxx", default="clang++")
    rec.add_argument("--cmake", default="cmake")
    seal = sub.add_parser("seal-build")
    seal.add_argument("shader_receipt", type=Path)
    seal.add_argument("destination", type=Path)
    seal.add_argument("source", type=Path)
    seal.add_argument("binaries", type=Path, nargs="+")
    writer = sub.add_parser("create")
    writer.add_argument("stage", type=Path)
    reader = sub.add_parser("verify")
    for op in (writer, reader):
        op.add_argument("archive", type=Path)
        op.add_argument("--sha", required=True)
    reader.add_argument("destination", type=Path)
    reader.add_argument("--archive-sha256")
    args = parser.parse_args()
    if args.command == "seal-build":
        seal_build(args.shader_receipt, args.destination, args.source, args.binaries)
        return
    if args.command == "record-build":
        result = record_build(args.library, args.receipt, args.source, args.cxx, args.cmake)
    else:
        require(SOURCE_SHA.fullmatch(args.sha), "--sha requires the full lowercase Git SHA")
        if args.command == "create":
            native = create(args.stage, args.archive, args.sha)
            size, digest = args.archive.stat().st_size, archive_hash(args.archive)
        else:
            native, size, digest = verify(args.archive, args.destination, args.sha, args.archive_sha256)
        result = {"source_sha": args.sha, "target": TARGET, "archive": str(args.archive),
                  "archive_bytes": size, "archive_sha256": digest,
                  "runtime_version_check": "passed" if native else "not_run_foreign_host"}
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, TypeError, KeyError, OSError, struct.error, zipfile.BadZipFile,
            subprocess.SubprocessError) as failure:
        raise SystemExit(f"metal package: {failure}")
