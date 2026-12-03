#!/usr/bin/env python3
"""Exercise the macOS lock protocol on disposable inodes, independent of real GPU use."""

import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
DRIVER = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from with_lab_lock import run
raise SystemExit(run(sys.argv[2], sys.argv[5:], float(sys.argv[4]), Path(sys.argv[3])))
"""
CHILD = """
import signal, sys, time
from pathlib import Path
root = Path(sys.argv[1])
def stop(signum, frame):
    (root / "signalled").touch()
    sys.exit(0)
signal.signal(signal.SIGTERM, stop)
(root / "ready").touch()
deadline = time.monotonic() + 8
while not (root / "release").exists() and time.monotonic() < deadline:
    time.sleep(0.01)
"""


class LabLockTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def launch(self, mode, command, timeout=10):
        env = os.environ.copy()
        # These tests use a temporary lock directory, separate from the outer build.
        env.pop("GRAHAM_GRAPHICS_LAB_LOCK_OWNER", None)
        child = subprocess.Popen(
            [sys.executable, "-B", "-c", DRIVER, str(SCRIPTS), mode, str(self.root),
             str(timeout), *command],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.addCleanup(self.finish, child)
        return child

    def finish(self, child):
        if child.poll() is None:
            child.terminate()
            child.wait(timeout=7)

    def wait_ready(self):
        deadline = time.monotonic() + 4
        while not (self.root / "ready").exists():
            if time.monotonic() >= deadline:
                self.fail("group member failed to start")
            time.sleep(0.01)

    def test_second_lock_busy_releases_first(self):
        # Simulate an existing pre-protocol user that owns only gpu-validation.
        with (self.root / "gpu-validation.lock").open("a+b") as old_owner:
            inode = os.fstat(old_owner.fileno()).st_ino
            fcntl.flock(old_owner, fcntl.LOCK_EX)
            self.assertEqual(self.launch("gpu", ["/usr/bin/true"]).wait(timeout=3), 75)
            with (self.root / "host-load.lock").open("r+b") as host:
                fcntl.flock(host, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(self.launch("benchmark", ["/usr/bin/true"]).wait(timeout=3), 0)
        self.assertEqual((self.root / "gpu-validation.lock").stat().st_ino, inode)

    def test_shared_build_and_exclusive_benchmark(self):
        build = self.launch("build", [sys.executable, "-c", CHILD, str(self.root)])
        self.wait_ready()
        for mode, result in [("build", 0), ("gpu", 0), ("benchmark", 75)]:
            self.assertEqual(self.launch(mode, ["/usr/bin/true"]).wait(timeout=3), result)
        (self.root / "release").touch()
        self.assertEqual(build.wait(timeout=3), 0)

    def start_orphan(self, timeout=10):
        # Leader exits immediately and closes its descriptors. Its child lives in
        # the same group and inherits none of the lock FDs.
        code = "import subprocess, sys; subprocess.Popen(sys.argv[1:], close_fds=True)"
        owner = self.launch("benchmark", [sys.executable, "-c", code, sys.executable,
                                          "-c", CHILD, str(self.root)], timeout)
        self.wait_ready()
        self.assertEqual(self.launch("build", ["/usr/bin/true"]).wait(timeout=3), 75)
        self.assertIsNone(owner.poll())
        return owner

    def test_leader_exit_preserves_group_ownership(self):
        owner = self.start_orphan()
        (self.root / "release").touch()
        self.assertEqual(owner.wait(timeout=5), 0)
        self.assertEqual(self.launch("benchmark", ["/usr/bin/true"]).wait(timeout=3), 0)

    def test_signal_reaches_surviving_group(self):
        owner = self.start_orphan()
        owner.send_signal(signal.SIGTERM)
        self.assertEqual(owner.wait(timeout=5), 128 + signal.SIGTERM)
        self.assertTrue((self.root / "signalled").is_file())
        self.assertEqual(self.launch("benchmark", ["/usr/bin/true"]).wait(timeout=3), 0)

    def test_timeout_reaches_surviving_group(self):
        owner = self.start_orphan(timeout=1.5)
        self.assertEqual(owner.wait(timeout=5), 124)
        self.assertTrue((self.root / "signalled").is_file())
        self.assertEqual(self.launch("benchmark", ["/usr/bin/true"]).wait(timeout=3), 0)


if __name__ == "__main__":
    unittest.main()
