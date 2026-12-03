"""Test build/source and installed-byte provenance using a disposable Git repository."""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from metal_package import DELIVERED_SOURCES, check_checkout, source_identity


def run():
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        source, stage = base / "source", base / "staged"
        source.mkdir()
        def git(*args):
            subprocess.run(["git", *args], cwd=source, check=True, capture_output=True)
        git("init", "-q")
        files = DELIVERED_SOURCES | {"metal/host.mm", ".gitignore", "scripts/metal_identity.py", "scripts/package.py"}
        for name in files:
            for directory in (source, stage):
                path = directory / name
                path.parent.mkdir(exist_ok=True, parents=True)
                path.write_bytes(b"*.inc\n/build/\n" if name == ".gitignore" else name.encode())
        for name in ("scripts/metal_identity.py", "scripts/package.py"):
            (source / name).write_bytes((ROOT / name).read_bytes())
        def version_header():
            out = base / "generated"
            subprocess.run(["cmake", f"-DROOT={source}", "-DPT_METAL_BUILD=ON", f"-DOUT={out}",
                            "-P", ROOT / "cmake/Version.cmake"], check=True)
            return (out / "pt_version.hpp").read_text()
        git("add", ".")
        git("-c", "user.email=fixture@localhost", "-c", "user.name=fixture", "commit", "-qm", "fixture")
        sha, dirty = source_identity(source)
        assert not dirty and f'"{sha}"' in version_header()
        check_checkout(source, stage, sha)
        for name in ("metal/host.mm", "scripts/with_lab_lock.py", "docs/metal-viewer.md"):
            path = source / name
            data = path.read_bytes()
            path.write_bytes(data + b"modified")
            assert source_identity(source) == (sha, True), name
            if name == "scripts/with_lab_lock.py":
                assert f'"{sha}-dirty"' in version_header()
                try:
                    check_checkout(source, stage, sha)
                except ValueError as error:
                    assert "requires clean inputs" in str(error)
                else:
                    raise AssertionError("dirty launcher accepted at create")
            path.write_bytes(data)
        for name in ("metal/import.metalh", "metal/generated.inc", "scripts/package_helper.py"):
            path = source / name
            path.write_text("extra input")
            assert source_identity(source) == (sha, True), name
            path.unlink()
        (source / "build").mkdir()
        (source / "build/pt.metallib").write_text("product")
        (source / "stage").mkdir()
        (source / "stage/output.zip").write_text("product")
        assert source_identity(source) == (sha, False)
        launcher = stage / "scripts/with_lab_lock.py"
        launcher.write_bytes(launcher.read_bytes() + b"staged edit")
        try:
            check_checkout(source, stage, sha)
        except ValueError as error:
            assert "installed bytes differ from Git: scripts/with_lab_lock.py" in str(error)
        else:
            raise AssertionError("changed staged launcher labeled clean")
        print("clean / tracked / untracked / ignored input / build products / changed staged launcher passed")


if __name__ == "__main__":
    run()
