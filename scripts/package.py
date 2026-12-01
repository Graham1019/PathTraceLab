#!/usr/bin/env python3
"""Create or extract a PathTraceLab portable desktop package."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import struct
import subprocess
import tempfile
import zipfile


MANIFEST = "manifest.json"
DOCUMENTS = {"README.md", "docs/BUILD.md", "docs/DEPENDENCIES.md", "docs/ASSET_LICENSES.md",
             "docs/USER_ACCEPTANCE.md", "docs/RENDERING_CONVENTIONS.md"}
DEPENDENCIES = {
    "GLFW": {
        "version": "3.4",
        "source": "https://github.com/glfw/glfw",
        "commit": "7b6aead9fb88b3623e3b3725ebb42670cbe4c579",
        "license": "Zlib",
        "notice": "licenses/GLFW.md",
    },
    "Dear ImGui": {
        "version": "1.91.9b",
        "source": "https://github.com/ocornut/imgui",
        "commit": "f5befd2d29e66809cd1110a152e375a7f1981f06",
        "license": "MIT",
        "notice": "licenses/Dear-ImGui.txt",
    },
}
TARGETS = {"macOS-arm64": ("Darwin", "arm64", ""), "Windows-x64": ("Windows", "x64", ".exe")}
SCENES = {"cornell": "procedural", "gallery": "procedural", "lab": "procedural"}


def binaries(target):
    return ["bin/" + name + TARGETS[target][2] for name in ("pt_cli", "pt_viewer")]


def members(target):
    return DOCUMENTS | {dep["notice"] for dep in DEPENDENCIES.values()} | set(binaries(target))


def binary_target(path):
    with path.open("rb") as stream:
        header = stream.read(64)
        if len(header) >= 32 and header[:4] == b"\xcf\xfa\xed\xfe":
            cpu = struct.unpack_from("<I", header, 4)[0]
            filetype = struct.unpack_from("<I", header, 12)[0]
            if cpu == 0x0100000c and filetype == 2:  # CPU_TYPE_ARM64, MH_EXECUTE
                return "macOS-arm64"
        if len(header) >= 64 and header[:2] == b"MZ":
            stream.seek(struct.unpack_from("<I", header, 60)[0])
            pe = stream.read(26)
            if len(pe) == 26 and pe[:4] == b"PE\0\0" and pe[4:6] == b"\x64\x86" and pe[24:26] == b"\x0b\x02":
                return "Windows-x64"
    raise ValueError(f"{path} is not a supported arm64 Mach-O or x64 PE32+ executable")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def archive_hash(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def checked_identity(root, target, expected_sha):
    native = platform.system() == TARGETS[target][0]
    if native and target == "macOS-arm64":
        native = platform.machine().lower() == "arm64"
    for name in binaries(target):
        path = (root / name).absolute()
        if binary_target(path) != target:
            raise ValueError(f"{name} disagrees with the package architecture")
        if native:
            result = subprocess.run([str(path), "--version"], cwd=root, check=True, timeout=20,
                                    capture_output=True, text=True)
            if result.stdout.strip().split() != [expected_sha, "Release"]:
                raise ValueError(f"{name} --version returned {result.stdout.strip()!r}")
    return "passed" if native else "not_run_foreign_host"


def strict_files(root, expected):
    actual = set()
    for path in root.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"symbolic link in installation: {path}")
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError(f"non-regular file in installation: {path}")
        actual.add(path.relative_to(root).as_posix())
    if actual != expected:
        raise ValueError(f"installation layout mismatch: missing {sorted(expected-actual)}, extra {sorted(actual-expected)}")


def zip_file(archive, name, data, executable=False):
    entry = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
    entry.create_system = 3
    entry.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
    archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)


def write_archive(root, target, expected_sha, output):
    expected = members(target)
    strict_files(root, expected)
    if checked_identity(root, target, expected_sha) != "passed":
        raise ValueError("create must run on the target platform to execute both identity checks")
    files = {}
    with zipfile.ZipFile(output, "w") as archive:
        for name in sorted(expected):
            data = (root / name).read_bytes()
            if not data:
                raise ValueError(f"empty package member: {name}")
            files[name] = {"bytes": len(data), "sha256": sha256(data)}
            zip_file(archive, name, data, name in binaries(target))
        manifest = {
            "format": 1,
            "source_sha": expected_sha,
            "configuration": "Release",
            "target": target,
            "platform": TARGETS[target][0],
            "architecture": TARGETS[target][1],
            "binary_versions": {name: f"{expected_sha} Release" for name in binaries(target)},
            "dependencies": DEPENDENCIES,
            "scenes": SCENES,
            "files": files,
        }
        zip_file(archive, MANIFEST, (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode())


def extract_checked(archive_path, root, expected_sha):
    with zipfile.ZipFile(archive_path) as archive:
        names = archive.namelist()
        if len(names) != len(set(names)) or MANIFEST not in names:
            raise ValueError("duplicate ZIP entry or missing manifest")
        manifest = json.loads(archive.read(MANIFEST))
        target = manifest["target"]
        if target not in TARGETS:
            raise ValueError(f"unsupported target: {target}")
        expected = members(target)
        if set(names) != expected | {MANIFEST} or set(manifest["files"]) != expected:
            raise ValueError("archive members or manifest differ from the desktop installation layout")
        expected_versions = {name: f"{expected_sha} Release" for name in binaries(target)}
        if (manifest["format"] != 1 or manifest["source_sha"] != expected_sha
                or manifest["configuration"] != "Release" or manifest["binary_versions"] != expected_versions
                or manifest["platform"] != TARGETS[target][0] or manifest["architecture"] != TARGETS[target][1]
                or manifest["dependencies"] != DEPENDENCIES or manifest["scenes"] != SCENES):
            raise ValueError("package identity, dependencies, or scene inventory mismatch")
        for info in archive.infolist():
            name = info.filename
            if not stat.S_ISREG(info.external_attr >> 16):
                raise ValueError(f"non-regular archive entry: {name}")
            data = archive.read(info)
            if name != MANIFEST:
                actual = {"bytes": len(data), "sha256": sha256(data)}
                if actual != manifest["files"][name]:
                    raise ValueError(f"size or SHA-256 mismatch: {name}")
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("xb") as stream:
                stream.write(data)
            if os.name != "nt":
                path.chmod(0o755 if name in binaries(target) else 0o644)
    return target, checked_identity(root, target, expected_sha)


def create(root, archive, expected_sha):
    if root.is_symlink() or not root.is_dir():
        raise ValueError("stage must be a directory")
    root = root.resolve()
    if root == archive.resolve() or root in archive.resolve().parents:
        raise ValueError("archive must be outside the stage")
    if os.path.lexists(archive):
        raise FileExistsError(f"output already exists: {archive}")
    target = "Windows-x64" if (root / "bin/pt_cli.exe").is_file() else "macOS-arm64"
    archive.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=archive.parent) as tmp:
        temp_path = Path(tmp) / "portable.zip"
        write_archive(root, target, expected_sha, temp_path)
        unpacked = Path(tmp) / "roundtrip"
        unpacked.mkdir()
        extract_checked(temp_path, unpacked, expected_sha)
        # 'xb' preserves prior output, including a concurrent first writer.
        with archive.open("xb") as destination:
            try:
                with temp_path.open("rb") as source:
                    shutil.copyfileobj(source, destination)
                destination.flush()
            except OSError:
                destination.close()
                archive.unlink()
                raise
    return target, "passed"


def verify(archive, destination, expected_sha):
    if destination.is_symlink() or (destination.exists() and (not destination.is_dir() or any(destination.iterdir()))):
        raise FileExistsError(f"verify requires a new or empty directory: {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as tmp:
        root = Path(tmp) / "verified"
        root.mkdir()
        target, runtime = extract_checked(archive, root, expected_sha)
        if destination.exists():
            destination.rmdir()  # Fails if the caller added anything during verification.
        root.rename(destination)
    return target, runtime


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    creator = commands.add_parser("create")
    creator.add_argument("stage", type=Path)
    verifier = commands.add_parser("verify")
    for sub in (creator, verifier):
        sub.add_argument("archive", type=Path)
        sub.add_argument("--sha", required=True)
    verifier.add_argument("destination", type=Path)
    args = parser.parse_args()
    if not re.fullmatch("[0-9a-f]{40}", args.sha):
        parser.error("--sha requires a full lowercase Git commit SHA")
    if args.command == "create":
        target, runtime = create(args.stage, args.archive, args.sha)
    else:
        target, runtime = verify(args.archive, args.destination, args.sha)
    print(json.dumps({"archive": str(args.archive), "archive_sha256": archive_hash(args.archive),
                      "target": target, "source_sha": args.sha, "runtime_version_check": runtime}))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, zipfile.BadZipFile, subprocess.SubprocessError) as error:
        raise SystemExit(f"package: {error}")
