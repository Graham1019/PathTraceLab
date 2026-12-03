"""Source identity shared by CMake, the Metal build receipt and the packager."""
from pathlib import Path
import subprocess
import sys

from package import DOCUMENTS


DELIVERED_SOURCES = DOCUMENTS | {"scripts/with_lab_lock.py", "docs/metal-package.md",
                                "docs/metal-viewer.md", "docs/metal-acceptance.md"}
# Repository inputs of the native build and delivery workflows. Build, install
# and evidence trees live outside these roots. Python bytecode is generated.
INPUTS = ["CMakeLists.txt", "CMakePresets.json", ".github/workflows", "cmake", "include",
          "src", "metal", "viewer", "tests", "scripts", *sorted(DELIVERED_SOURCES),
          ":(exclude,glob)**/__pycache__/**", ":(exclude,glob)**/.DS_Store"]


def source_identity(root):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=root)
    head = git("rev-parse", "--verify", "HEAD").decode().strip()
    tracked_changes = git("status", "--porcelain", "--untracked-files=no", "--", *INPUTS)
    # Include even ignored headers or packaged inputs inside the source roots.
    extra_inputs = git("ls-files", "--others", "-z", "--", *INPUTS)
    return head, bool(tracked_changes or extra_inputs)


if __name__ == "__main__":
    head, dirty = source_identity(Path(sys.argv[1]))
    print(head + ("-dirty" if dirty else ""))
