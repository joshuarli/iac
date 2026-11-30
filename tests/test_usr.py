import dataclasses
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from tools.iac.adapters import render_scope
from tools.iac.adapters import usr
from tools.iac.inventory import Inventory

ROOT = Path(__file__).resolve().parents[1]
POLICY = ROOT / "render" / "tailscale" / "policy.json"
WORKER = ROOT / "render" / "tailscale" / "worker.config.json"


class UsrTests(unittest.TestCase):
    def inventory(self) -> Inventory:
        return Inventory.load(ROOT)

    def usr_root(self) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "tailscale").mkdir()
        (root / "host" / "workers" / "setup").mkdir(parents=True)
        (root / "tailscale" / "policy.json").write_bytes(POLICY.read_bytes())
        (root / "host" / "workers" / "setup" / "worker.config.json").write_bytes(
            WORKER.read_bytes()
        )
        return root

    def test_render(self) -> None:
        files = render_scope("usr", ROOT, self.inventory())
        self.assertEqual({item.source for item in files}, {
            "render/tailscale/policy.json",
            "render/tailscale/worker.config.json",
        })
        self.assertEqual({item.host for item in files}, {"work"})
        for item in files:
            self.assertEqual(item.sha256, hashlib.sha256((ROOT / item.source).read_bytes()).hexdigest())

    def test_host_map(self) -> None:
        inventory = self.inventory()
        policy = json.loads(POLICY.read_text(encoding="utf-8"))
        self.assertEqual(inventory.host_map(), policy["hosts"])

    def test_verify(self) -> None:
        root = self.usr_root()
        with mock.patch.dict(os.environ, {"IAC_USR_ROOT": str(root)}):
            self.assertEqual(usr.verify(self.inventory(), object()), ())

    def test_verify_mutation(self) -> None:
        root = self.usr_root()
        path = root / "tailscale" / "policy.json"
        path.write_bytes(path.read_bytes().replace(b'"work"', b'"werk"'))
        with mock.patch.dict(os.environ, {"IAC_USR_ROOT": str(root)}):
            errors = usr.verify(self.inventory(), object())
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("differs", errors[0])

    def test_verify_host_drift(self) -> None:
        root = self.usr_root()
        inventory = self.inventory()
        inventory.hosts["lisa"] = dataclasses.replace(
            inventory.hosts["lisa"], tailnet="100.0.0.1"
        )
        with mock.patch.dict(os.environ, {"IAC_USR_ROOT": str(root)}):
            errors = usr.verify(inventory, object())
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("hosts do not match", errors[0])

    def test_cli_hosts(self) -> None:
        result = self.run_cli("hosts", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data["hosts"], self.inventory().host_map())
        self.assertEqual(set(data["hosts"]), {"work", "lisa", "threadripper", "m1-max"})

    def test_cli_accept(self) -> None:
        root = self.usr_root()
        result = self.run_cli("accept", "--scope", "usr", env={"IAC_USR_ROOT": str(root)})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("usr: 2 files", result.stdout)

    def run_cli(self, *arguments: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment.update(env or {})
        return subprocess.run(
            [sys.executable, "-m", "tools.iac", *arguments],
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
            timeout=30,
        )
