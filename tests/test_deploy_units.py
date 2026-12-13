import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tools" / "deploy-units.sh"

FAKE_IAC = """#!/bin/sh
set -eu
command=$1
shift
if [ "$command" = package ]; then
  while [ $# -gt 0 ]; do
    case "$1" in
      --tree) tree=$2; shift ;;
      --executable) executable=$2; shift ;;
    esac
    shift
  done
  rm -rf "$RECORD"
  mkdir -p "$RECORD"
  cp -R "$tree" "$RECORD/tree"
  printf '%s' "$executable" > "$RECORD/executable"
fi
"""


class DeployUnitsTest(unittest.TestCase):
    def setUp(self):
        self.repo = Path(self.enterContext(tempfile.TemporaryDirectory())) / "repo"
        (self.repo / "tools").mkdir(parents=True)
        (self.repo / "bin").mkdir()
        shutil.copy(SCRIPT, self.repo / "tools" / "deploy-units.sh")
        (self.repo / "bin" / "iac").write_text(FAKE_IAC)
        (self.repo / "bin" / "iac").chmod(0o755)
        self.record = self.repo.parent / "record"
        self.env = {
            **os.environ,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_SYSTEM": os.devnull,
            "RECORD": str(self.record),
        }
        self.git("init", "-q")

    def git(self, *argv):
        subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", *argv],
            cwd=self.repo, env=self.env, check=True, capture_output=True,
        )

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "fixture")

    def run_script(self, target):
        return subprocess.run(
            ["sh", "tools/deploy-units.sh", target], cwd=self.repo, env=self.env, capture_output=True, text=True
        )

    def test_the_payload_is_the_committed_bytes_not_the_working_tree(self):
        payload = self.repo / "trees" / "w" / "e"
        payload.mkdir(parents=True)
        (payload / "unit.sh").write_text("#!/bin/sh\ntrue\n")
        (payload / "unit.sh").chmod(0o755)
        (self.repo / ".gitignore").write_text("ignored.txt\n")
        self.commit()
        (payload / "untracked.txt").write_text("untracked")
        (payload / "ignored.txt").write_text("ignored")
        result = self.run_script("w:e")
        self.assertEqual(result.returncode, 0, result.stderr)
        names = sorted(path.name for path in (self.record / "tree").iterdir())
        self.assertEqual(names, ["REVISION", "marker", "unit.sh"])
        self.assertTrue(os.access(self.record / "tree" / "unit.sh", os.X_OK))
        self.assertEqual((self.record / "executable").read_text(), "marker")

    def test_an_executable_named_for_the_environment_is_the_entry(self):
        payload = self.repo / "trees" / "w" / "e"
        payload.mkdir(parents=True)
        (payload / "e").write_text("#!/bin/sh\ntrue\n")
        (payload / "e").chmod(0o755)
        self.commit()
        result = self.run_script("w:e")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.record / "executable").read_text(), "e")

    def test_a_record_without_a_committed_payload_gets_a_marker(self):
        (self.repo / "README").write_text("x")
        self.commit()
        stray = self.repo / "trees" / "w" / "e"
        stray.mkdir(parents=True)
        (stray / "untracked.txt").write_text("untracked")
        result = self.run_script("w:e")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(path.name for path in (self.record / "tree").iterdir()), ["REVISION", "marker"])


if __name__ == "__main__":
    unittest.main()
