import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from tools.iac.inventory import Inventory
from tools.iac.projection import ProjectionError, build, render_json, write
from tools.iac.status import load_ownership

ROOT = Path(__file__).resolve().parents[1]


class ProjectionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.inventory = Inventory.load(ROOT)
        self.ownership = load_ownership(ROOT, self.inventory)

    def test_usr_projection(self) -> None:
        projection = build(self.inventory, "usr", self.ownership)
        self.assertEqual(projection["schema"], 1)
        self.assertEqual(projection["kind"], "usr-projection")
        self.assertEqual(projection["scope"]["id"], "usr")
        self.assertEqual(projection["ownership"]["id"], "usr")
        self.assertEqual(projection["ownership"]["state"], "delegated")
        self.assertGreaterEqual(len(projection["hosts"]), 4)
        paths = {item["path"] for item in projection["files"]}
        self.assertEqual(
            paths,
            {
                "/usr/tailscale/policy.json",
                "/usr/host/workers/setup/worker.config.json",
            },
        )
        for item in projection["files"]:
            self.assertEqual(set(item), {"host", "path", "source", "mode", "owner", "group", "sha256"})
            self.assertRegex(item["sha256"], r"^[0-9a-f]{64}$")
            self.assertRegex(item["mode"], r"^[0-7]{4}$")

    def test_projection_is_deterministic(self) -> None:
        first = render_json(build(self.inventory, "usr", self.ownership))
        second = render_json(build(self.inventory, "usr", self.ownership))
        self.assertEqual(first, second)
        self.assertNotIn("timestamp", first)
        self.assertNotIn("revision", first)

    def test_projection_refuses_other_scopes(self) -> None:
        with self.assertRaises(ProjectionError):
            build(self.inventory, "edge", self.ownership)
        with self.assertRaises(ProjectionError):
            build(self.inventory, "discover", self.ownership)

    def test_projection_write(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        path = write(root / "usr.json", build(self.inventory, "usr", self.ownership))
        document = json.loads(path.read_text(encoding="utf-8"))
        self.assertEqual(document["schema"], 1)
        self.assertEqual(path.read_text(encoding="utf-8"), render_json(document))

    def run_cli(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        return subprocess.run(
            [sys.executable, "-m", "tools.iac", *arguments],
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
            timeout=30,
        )

    def test_project_cli(self) -> None:
        result = self.run_cli("project", "--scope", "usr", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        document = json.loads(result.stdout)
        self.assertEqual(document["kind"], "usr-projection")
        self.assertEqual(document["ownership"]["id"], "usr")

        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        target = root / "usr.json"
        written = self.run_cli(
            "project", "--scope", "usr", "--out", str(target), "--json"
        )
        self.assertEqual(written.returncode, 0, written.stderr)
        self.assertEqual(
            json.loads(target.read_text(encoding="utf-8"))["schema"], 1
        )

    def test_project_cli_refuses_other_scope(self) -> None:
        result = self.run_cli("project", "--scope", "edge", "--json")
        self.assertEqual(result.returncode, 2)
        self.assertIn("supports only the usr scope", result.stderr)


if __name__ == "__main__":
    unittest.main()
