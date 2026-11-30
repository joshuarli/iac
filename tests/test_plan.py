import copy
import dataclasses
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from tools.iac.apply import ApplyError, NonEmptyPlan, StalePlan, apply
from tools.iac.inventory import Inventory
from tools.iac.observe import write
from tools.iac.plan import PlanError, build, load, stale, write as write_plan

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "valid"
SNAPSHOT = Path(__file__).resolve().parent / "fixtures" / "obs" / "valid.json"
OBSERVED = "2026-11-30T00:00:00Z"


def snapshot(host: str, services: list[str], containers: list[str]) -> dict:
    document = json.loads(SNAPSHOT.read_text(encoding="utf-8"))
    document["host"] = host
    document["transport"] = "guest_ssh" if host == "beta" else "ssh"
    document["services"] = [
        {"name": name, "runlevel": "default", "state": "started"} for name in services
    ]
    document["containers"] = [
        {
            "name": name,
            "image": "example/" + name + ":1",
            "image_id": "sha256:" + "d" * 64,
            "state": "running",
            "started_at": OBSERVED,
            "user": "",
            "ports": [],
            "mounts": [],
            "env_names": [],
        }
        for name in containers
    ]
    return document


class PlanTests(unittest.TestCase):
    def fixture_root(self) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        shutil.copytree(VALID / "inventory", root / "inventory")
        return root

    def snapshots(self, root: Path, *, alpha_services: tuple[str, ...] = ("sshd", "alpha-agent")) -> Path:
        observations = root / ".work" / "obs"
        write(root, observations, snapshot("alpha", list(alpha_services), ["alpha-example"]))
        write(root, observations, snapshot("beta", ["sshd"], []))
        return observations

    def test_empty_plan(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        self.assertTrue(plan.empty)
        self.assertEqual(len(plan.resources), 2)
        path = write_plan(root, root / ".work" / "plans", plan)
        self.assertEqual(load(path), plan)
        self.assertFalse(stale(plan, inventory, observations))

    def test_missing_resource(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root, alpha_services=("sshd",))
        plan = build(inventory, "core", observations, "abc123")
        self.assertEqual(len(plan.changes), 1)
        self.assertIn("alpha-agent", plan.changes[0].detail)

    def test_stale_plan(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        document = snapshot("alpha", ["sshd", "alpha-agent"], ["alpha-example"])
        document["system"]["boot_id"] = "11111111-1111-1111-1111-111111111111"
        write(root, observations, document)
        self.assertTrue(stale(plan, inventory, observations))
        with self.assertRaises(StalePlan):
            apply(plan, inventory, observations, root / "state")

    def test_stale_missing_snapshot(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        (observations / "alpha.json").unlink()
        self.assertTrue(stale(plan, inventory, observations))
        with self.assertRaises(StalePlan):
            apply(plan, inventory, observations, root / "state")

    def test_stale_ledger(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        inventory.resources["core/alpha-example"] = dataclasses.replace(
            inventory.resources["core/alpha-example"], state="draining"
        )
        self.assertTrue(stale(plan, inventory, observations))

    def test_nonempty_refused(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root, alpha_services=("sshd",))
        plan = build(inventory, "core", observations, "abc123")
        with self.assertRaises(NonEmptyPlan):
            apply(plan, inventory, observations, root / "state")

    def test_scope_isolation(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        crossed = type(plan)(
            scope=plan.scope,
            revision=plan.revision,
            observations=plan.observations,
            resources=plan.resources + ("other/escape",),
            changes=(),
        )
        with self.assertRaises(ApplyError):
            apply(crossed, inventory, observations, root / "state")

    def test_nonapplying_scope_refused(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        inventory.scopes["core"] = dataclasses.replace(
            inventory.scopes["core"], production_apply=False
        )
        with self.assertRaises(ApplyError):
            apply(plan, inventory, observations, root / "state")

    def test_receipt(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = build(inventory, "core", observations, "abc123")
        receipt = apply(plan, inventory, observations, root / "state")
        self.assertEqual(receipt.outcome, "no-change")
        receipts = list((root / "state" / "receipts").glob("*.json"))
        self.assertEqual(len(receipts), 1)
        self.assertEqual(json.loads(receipts[0].read_text())["outcome"], "no-change")

    def test_unknown_scope(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        with self.assertRaises(PlanError):
            build(inventory, "ghost", root / ".work" / "obs", "abc123")

    def test_cli_plan_apply(self) -> None:
        root = self.fixture_root()
        self.snapshots(root)
        planned = self.run_cli(root, "plan", "--scope", "core", "--json")
        self.assertEqual(planned.returncode, 0, planned.stderr)
        data = json.loads(planned.stdout)
        self.assertEqual(data["changes"], [])
        path = data["path"]
        applied = self.run_cli(root, "apply", "--plan", path, "--state", str(root / "state"), "--json")
        self.assertEqual(applied.returncode, 0, applied.stderr)
        self.assertEqual(json.loads(applied.stdout)["outcome"], "no-change")

    def run_cli(self, root: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        return subprocess.run(
            [sys.executable, "-m", "tools.iac", "--root", str(root), *arguments],
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
            timeout=30,
        )
