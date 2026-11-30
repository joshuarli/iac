import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from tools.iac.lock import LockError, ScopeLock

ROOT = Path(__file__).resolve().parents[1]


class LockTests(unittest.TestCase):
    def test_exclusive_scope(self) -> None:
        state = Path(self.enterContext(tempfile.TemporaryDirectory()))
        with ScopeLock(state, "core"):
            child = subprocess.run(
                [
                    sys.executable,
                    "-c",
                    "import sys\n"
                    "from pathlib import Path\n"
                    "from tools.iac.lock import LockError, ScopeLock\n"
                    "try:\n"
                    "    ScopeLock(Path(sys.argv[1]), 'core').__enter__()\n"
                    "except LockError:\n"
                    "    print('locked')\n",
                    str(state),
                ],
                cwd=ROOT,
                text=True,
                capture_output=True,
                timeout=30,
            )
            self.assertEqual(child.stdout.strip(), "locked", child.stderr)
        with ScopeLock(state, "core"):
            pass
        lock = state / "locks" / "core.lock"
        self.assertEqual(lock.stat().st_mode & 0o777, 0o600)
        self.assertEqual((state / "locks").stat().st_mode & 0o777, 0o700)

    def test_symlink_refused(self) -> None:
        state = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (state / "locks").mkdir(mode=0o700)
        os.symlink(state / "target", state / "locks" / "core.lock")
        with self.assertRaises(OSError):
            with ScopeLock(state, "core"):
                pass

    def test_different_scopes(self) -> None:
        state = Path(self.enterContext(tempfile.TemporaryDirectory()))
        with ScopeLock(state, "core"):
            with ScopeLock(state, "other"):
                pass
