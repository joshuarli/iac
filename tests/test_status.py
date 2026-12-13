import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools.iac.inventory import Inventory, InventoryError
from tools.iac.observe import write
from tools.iac.status import (
    OwnershipError,
    inspect,
    ledger,
    load_ownership,
)

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "valid"
SNAPSHOT = Path(__file__).resolve().parent / "fixtures" / "obs" / "valid.json"


def snapshot(host: str, services: list[str], containers: list[dict] | None = None) -> dict:
    document = json.loads(SNAPSHOT.read_text(encoding="utf-8"))
    document["host"] = host
    document["transport"] = "guest_ssh" if host == "beta" else "ssh"
    document["services"] = [
        {"name": name, "runlevel": "default", "state": "started"} for name in services
    ]
    document["containers"] = copy.deepcopy(containers or [])
    return document


class StatusTests(unittest.TestCase):
    def fixture_root(self) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        shutil.copytree(VALID / "inventory", root / "inventory")
        return root

    def mutate(self, root: Path, old: str, new: str) -> None:
        path = root / "inventory" / "services" / "core.toml"
        text = path.read_text(encoding="utf-8")
        self.assertIn(old, text)
        path.write_text(text.replace(old, new, 1), encoding="utf-8")

    def test_committed_ledger(self) -> None:
        inventory = Inventory.load(ROOT)
        self.assertGreaterEqual(len(inventory.resources), 41)
        self.assertEqual(len([item for item in inventory.resources.values() if item.legacy_writer]), 7)
        report = ledger(inventory)
        self.assertGreaterEqual(len(report.resources), 41)
        self.assertTrue(report.ok)

    def test_committed_ownership(self) -> None:
        inventory = Inventory.load(ROOT)
        ownership = load_ownership(ROOT, inventory)
        states = {item.id: item.state for item in ownership.scopes}
        self.assertEqual(states["edge"], "exercised")
        self.assertEqual(states["stats"], "exercised")
        self.assertEqual(states["stuff"], "exercised")
        self.assertEqual(states["discover"], "exercised")
        self.assertEqual(states["usr"], "delegated")
        self.assertEqual(states["inventory"], "inventoried")
        for item in ownership.scopes:
            self.assertEqual(item.operation_exercised, item.id in {"stats", "discover", "stuff", "edge"})
            if item.id == "stats":
                self.assertEqual(
                    [ref for ref in item.evidence if ref.startswith("deployment:")],
                    [
                        "deployment:stats/receiver@20261203T172744584958Z",
                        "deployment:stats/receiver@20261203T172830757349Z",
                        "deployment:stats/receiver@20261203T172837911502Z",
                        "deployment:stats/production@20261213T023742571175Z-2052fe86",
                        "deployment:stats/agent-lisa@20261213T044730396640Z-00b33c14",
                        "deployment:stats/agent-threadripper@20261213T044941782213Z-22c58941",
                        "deployment:stats/agent-stuff-primary@20261213T044950608399Z-1bdbe530",
                        "deployment:stats/agent-stats-recovery-vm@20261213T045003102960Z-14900782",
                        "deployment:stats/recovery@20261213T045019483946Z-0a3959fb",
                        "deployment:stats/observer@20261213T045313400177Z-f30b0d37",
                    ],
                )
        operation = ownership.operation("discover-iac-preview")
        self.assertIsNotNone(operation)
        self.assertEqual(operation.scope, "discover")
        self.assertFalse(operation.production)
        self.assertTrue(operation.exercised)
        self.assertIn("deployment:discover/iac-preview", " ".join(operation.evidence))

    def write_ownership(self, root: Path, text: str) -> None:
        (root / "inventory" / "ownership.toml").write_text(text, encoding="utf-8")

    def ownership_text(self, **changes: str) -> str:
        values = {
            "production": "true",
            "inventoried": "true",
            "parity_verified": "true",
            "delegation_integrated": "true",
            "operation_exercised": "false",
            "evidence": (
                '[\n  "inventory:services/core.toml",\n'
                '  "receipt:no-change:core@20261201T000000000000Z",\n'
                '  "sibling:stats/docs/delegation.md",\n]'
            ),
        }
        values.update(changes)
        body = "\n".join(f"{key} = {value}" for key, value in values.items())
        return f"schema = 1\n\n[scopes.core]\n{body}\n\n[operations]\n"

    def test_ownership_rejects_unknown_field(self) -> None:
        root = self.fixture_root()
        text = self.ownership_text().replace(
            "\n\n[operations]", "\nbogus = true\n\n[operations]"
        )
        self.write_ownership(root, text)
        with self.assertRaises(OwnershipError) as caught:
            load_ownership(root, Inventory.load(root))
        self.assertIn("scopes.core.bogus", str(caught.exception))
        self.assertIn("unknown key", str(caught.exception))

    def test_ownership_rejects_missing_field(self) -> None:
        root = self.fixture_root()
        text = self.ownership_text().replace("production = true\n", "", 1)
        self.write_ownership(root, text)
        with self.assertRaises(OwnershipError) as caught:
            load_ownership(root, Inventory.load(root))
        self.assertIn("scopes.core.production", str(caught.exception))
        self.assertIn("missing required field", str(caught.exception))

    def test_ownership_rejects_no_change_receipt_as_exercised(self) -> None:
        root = self.fixture_root()
        self.write_ownership(
            root,
            self.ownership_text(operation_exercised="true"),
        )
        with self.assertRaises(OwnershipError) as caught:
            load_ownership(root, Inventory.load(root))
        self.assertIn("no-change receipt cannot set operation_exercised", str(caught.exception))

    def test_ownership_rejects_production_exercise_without_deployment(self) -> None:
        root = self.fixture_root()
        self.write_ownership(
            root,
            self.ownership_text(
                operation_exercised="true",
                evidence=(
                    '[\n  "inventory:services/core.toml",\n'
                    '  "render:core",\n'
                    '  "sibling:stats/docs/delegation.md",\n]'
                ),
            ),
        )
        with self.assertRaises(OwnershipError) as caught:
            load_ownership(root, Inventory.load(root))
        self.assertIn("requires deployment: evidence", str(caught.exception))

    def test_engine_deployments_establish_parity(self) -> None:
        root = self.fixture_root()
        deployed = (
            '[\n  "inventory:services/core.toml",\n'
            '  "sibling:stats/docs/delegation.md",\n'
            '  "deployment:core/production@20261213T000000000000Z-00000000",\n]'
        )
        self.write_ownership(root, self.ownership_text(operation_exercised="true", evidence=deployed))
        scope = next(item for item in load_ownership(root, Inventory.load(root)).scopes if item.id == "core")
        self.assertEqual(scope.state, "exercised")
        self.write_ownership(root, self.ownership_text(evidence=deployed.replace("deployment:", "docs:")))
        with self.assertRaises(OwnershipError) as caught:
            load_ownership(root, Inventory.load(root))
        self.assertIn("parity requires", str(caught.exception))

    def test_ownership_rejects_inventory_scope_drift(self) -> None:
        root = self.fixture_root()
        self.write_ownership(root, "schema = 1\n\n[scopes.other]\n" + "production = false\n")
        with self.assertRaises(OwnershipError) as caught:
            load_ownership(root, Inventory.load(root))
        self.assertIn("missing core", str(caught.exception))

    def test_resource_rules(self) -> None:
        cases = [
            ("missing-writer", 'writer = "iac"\n', "", "resources[0].writer"),
            ("bad-state", 'state = "active"', 'state = "drift"', "resources[0].state"),
            (
                "legacy-without-removal",
                'removal_item = "IAC-14"\n',
                "",
                "resources[0].removal_item",
            ),
            (
                "removal-without-legacy",
                'legacy_writer = "alpha:deploy"\n',
                "",
                "resources[0].removal_item",
            ),
            ("unknown-host", 'host = "alpha"', 'host = "ghost"', "resources[0].host"),
            (
                "duplicate-id",
                'id = "core/alpha-example"',
                'id = "core/alpha-agent"',
                "resources[1].id",
            ),
            (
                "scope-prefix",
                'id = "core/alpha-agent"',
                'id = "other/alpha-agent"',
                "resources[0].id",
            ),
            (
                "active-without-apply",
                "apply = true",
                "apply = false",
                "resources[0].apply",
            ),
        ]
        for name, old, new, location in cases:
            with self.subTest(name):
                root = self.fixture_root()
                self.mutate(root, old, new)
                with self.assertRaises(InventoryError) as caught:
                    Inventory.load(root)
                self.assertIn(location, str(caught.exception))
                self.assertIn("inventory/services/core.toml", str(caught.exception))

    def test_duplicate_identity(self) -> None:
        root = self.fixture_root()
        self.mutate(root, 'kind = "container"', 'kind = "service"')
        self.mutate(root, 'name = "alpha-example"', 'name = "alpha-agent"')
        with self.assertRaises(InventoryError) as caught:
            Inventory.load(root)
        self.assertIn("duplicate service 'alpha-agent'", str(caught.exception))

    def test_coverage(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = root / ".work" / "obs"
        build = {
            "name": "build",
            "image": "example/build:1",
            "image_id": "sha256:" + "c" * 64,
            "state": "running",
            "started_at": "2026-11-30T00:00:00Z",
            "user": "",
            "ports": [],
            "mounts": [{"source": "/home/josh/repo", "destination": "/work", "rw": True}],
            "env_names": [],
        }
        buildkit = {
            "name": "buildx_buildkit_test0",
            "image": "moby/buildkit@sha256:" + "c" * 64,
            "image_id": "sha256:" + "c" * 64,
            "state": "running",
            "started_at": "2026-11-30T00:00:00Z",
            "user": "",
            "ports": [],
            "mounts": [{"source": "/var/lib/ctrs/volumes/state", "destination": "/var/lib/buildkit", "rw": True}],
            "env_names": [],
        }
        declared = {
            **self.container("alpha-build"),
            "mounts": [{"source": "/home/josh/worktree", "destination": "/work", "rw": True}],
        }
        (root / "inventory" / "transient.toml").write_text(
            "schema = 1\n\n[[classes]]\n"
            'id = "agent-builds"\nhosts = ["alpha"]\nnames = ["alpha-build", "buildx_buildkit_*"]\n'
            "docker_generated_names = true\n"
            'owner = "agent sessions"\nreason = "short-lived build containers"\n',
            encoding="utf-8",
        )
        inventory = Inventory.load(root)
        generated = {**self.container("gentle_emeagwali"), "ports": []}
        serving = {**self.container("alpha-build"), "name": "buildx_buildkit_serving", "ports": ["0.0.0.0:80->80/tcp"]}
        write(
            root,
            observations,
            snapshot(
                "alpha",
                ["sshd", "alpha-agent"],
                [build, buildkit, declared, generated, serving, self.container("alpha-example")],
            ),
        )
        write(root, observations, snapshot("beta", ["sshd"]))
        report = inspect(inventory, observations)
        self.assertFalse(report.ok)
        errors = " ".join(report.errors)
        self.assertIn("container 'build' has no ledger entry", errors)
        self.assertIn("container 'buildx_buildkit_serving' has no ledger entry", errors)
        reasons = {exclusion.container: exclusion.reason for exclusion in report.exclusions}
        self.assertEqual(set(reasons), {"buildx_buildkit_test0", "alpha-build", "gentle_emeagwali"})
        self.assertEqual(reasons["alpha-build"], "transient agent-builds (agent sessions): short-lived build containers")
        text = report.render_text()
        self.assertIn("excluded buildx_buildkit_test0 on alpha", text)
        self.assertEqual(
            {item["container"] for item in report.to_json()["exclusions"]},
            {"buildx_buildkit_test0", "alpha-build", "gentle_emeagwali"},
        )

        extra = snapshot("alpha", ["sshd", "alpha-agent", "alpha-extra"], [buildkit, declared])
        write(root, observations, extra)
        report = inspect(inventory, observations)
        self.assertFalse(report.ok)
        self.assertIn("alpha-extra", " ".join(report.errors))

    def test_malformed_transient_classes_are_errors(self) -> None:
        root = self.fixture_root()
        observations = root / ".work" / "obs"
        for text in (
            "schema = 2\nclasses = []\n",
            'schema = 1\n[[classes]]\nid = "x"\nhosts = ["nowhere"]\nnames = ["a-*"]\ndocker_generated_names = false\nowner = "o"\nreason = "r"\n',
            'schema = 1\n[[classes]]\nid = "x"\nhosts = ["alpha"]\nnames = ["*"]\ndocker_generated_names = false\nowner = "o"\nreason = "r"\n',
            'schema = 1\n[[classes]]\nid = "x"\nhosts = ["alpha"]\nnames = ["*-*"]\ndocker_generated_names = false\nowner = "o"\nreason = "r"\n',
            'schema = 1\n[[classes]]\nid = "x"\nhosts = [["alpha"]]\nnames = ["ab-*"]\ndocker_generated_names = false\nowner = "o"\nreason = "r"\n',
            'schema = true\nclasses = []\n',
            "schema = 1\nclasses = [\n",
        ):
            with self.subTest(text=text):
                (root / "inventory" / "transient.toml").write_text(text, encoding="utf-8")
                inventory = Inventory.load(root)
                write(root, observations, snapshot("alpha", ["sshd", "alpha-agent"], [self.container("alpha-example")]))
                write(root, observations, snapshot("beta", ["sshd"]))
                report = inspect(inventory, observations)
                self.assertFalse(report.ok)
                self.assertIn("inventory/transient.toml", " ".join(report.errors))
        (root / "inventory" / "transient.toml").write_bytes(b"schema = 1\n\xff\n")
        report = inspect(Inventory.load(root), observations)
        self.assertIn("inventory/transient.toml", " ".join(report.errors))

    def test_workload_containers_count_as_recorded(self) -> None:
        inventory = Inventory.load(ROOT)
        observations = Path(self.enterContext(tempfile.TemporaryDirectory()))
        preview = {**self.container("discover-iac-preview-workerd"), "ports": ["127.0.0.1:18466->8080/tcp"]}
        write(ROOT, observations, snapshot("lisa", ["sshd"], [preview]))
        report = inspect(inventory, observations)
        self.assertNotIn("discover-iac-preview-workerd", " ".join(report.errors))
        self.assertEqual(report.exclusions, ())

    def test_unrecorded_container(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = root / ".work" / "obs"
        orphan = self.container("alpha-orphan")
        write(
            root,
            observations,
            snapshot("alpha", ["sshd", "alpha-agent"], [orphan, self.container("alpha-example")]),
        )
        write(root, observations, snapshot("beta", ["sshd"]))
        report = inspect(inventory, observations)
        self.assertFalse(report.ok)
        self.assertIn("container 'alpha-orphan' has no ledger entry", " ".join(report.errors))
        self.assertEqual(report.exclusions, ())

    def test_evidence_mismatch(self) -> None:
        root = self.fixture_root()
        self.mutate(root, "obs:alpha:service:alpha-agent", "obs:alpha:service:sshd")
        inventory = Inventory.load(root)
        observations = root / ".work" / "obs"
        write(root, observations, snapshot("alpha", ["sshd", "alpha-agent"], [self.container("alpha-example")]))
        write(root, observations, snapshot("beta", ["sshd"]))
        report = inspect(inventory, observations)
        self.assertFalse(report.ok)
        self.assertIn("does not match", " ".join(report.errors))

    def container(self, name: str) -> dict:
        return {
            "name": name,
            "image": "example/" + name + ":1",
            "image_id": "sha256:" + "d" * 64,
            "state": "running",
            "started_at": "2026-11-30T00:00:00Z",
            "user": "",
            "ports": [],
            "mounts": [],
            "env_names": [],
        }

    def test_status_cli(self) -> None:
        result = self.run_cli(ROOT, "status", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertGreaterEqual(data["resources"], 41)
        self.assertEqual(data["legacy_writers"], 7)
        states = {item["id"]: item["state"] for item in data["ownership"]["scopes"]}
        self.assertEqual(states["edge"], "exercised")
        self.assertEqual(states["stats"], "exercised")
        self.assertEqual(states["discover"], "exercised")
        self.assertEqual(states["usr"], "delegated")
        self.assertEqual(states["inventory"], "inventoried")
        operations = {
            item["id"]: item for item in data["ownership"]["operations"]
        }
        self.assertTrue(operations["discover-iac-preview"]["exercised"])

        text = self.run_cli(ROOT, "status")
        self.assertEqual(text.returncode, 0, text.stderr)
        self.assertIn("ownership:", text.stdout)
        self.assertIn("state=delegated", text.stdout)
        self.assertIn("operations:", text.stdout)
        self.assertIn("exercised=yes", text.stdout)

    def test_status_flags(self) -> None:
        cases = (("--host", "lisa"), ("--out", "snapshots"), ("--obs", ".work/obs"))
        for flag in cases:
            with self.subTest(flag):
                result = self.run_cli(ROOT, "status", *flag)
                self.assertEqual(result.returncode, 2)
                self.assertIn("usage:", result.stderr)

    def test_observe_rejects_obs(self) -> None:
        result = self.run_cli(ROOT, "observe", "--check", "--obs", ".work/obs")
        self.assertEqual(result.returncode, 2)
        self.assertIn("only --host, --out, --check and --json are valid with observe", result.stderr)

    def test_status_check_prints_exclusions(self) -> None:
        root = self.fixture_root()
        observations = root / ".work" / "obs"
        (root / "inventory" / "transient.toml").write_text(
            'schema = 1\n[[classes]]\nid = "buildx"\nhosts = ["alpha"]\nnames = ["buildx_buildkit_*"]\n'
            'docker_generated_names = false\nowner = "docker buildx"\nreason = "builder state container"\n',
            encoding="utf-8",
        )
        buildkit = {
            "name": "buildx_buildkit_test0",
            "image": "moby/buildkit@sha256:" + "c" * 64,
            "image_id": "sha256:" + "c" * 64,
            "state": "running",
            "started_at": "2026-11-30T00:00:00Z",
            "user": "",
            "ports": [],
            "mounts": [],
            "env_names": [],
        }
        write(
            root,
            observations,
            snapshot("alpha", ["sshd", "alpha-agent"], [buildkit, self.container("alpha-example")]),
        )
        write(root, observations, snapshot("beta", ["sshd"]))
        result = self.run_cli(root, "status", "--check", "--obs", str(observations))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            "excluded buildx_buildkit_test0 on alpha: transient buildx (docker buildx): builder state container",
            result.stdout,
        )
        result = self.run_cli(root, "status", "--check", "--obs", str(observations), "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(
            data["exclusions"],
            [
                {
                    "host": "alpha",
                    "container": "buildx_buildkit_test0",
                    "reason": "transient buildx (docker buildx): builder state container",
                }
            ],
        )

    def test_status_check_cli(self) -> None:
        root = self.fixture_root()
        observations = root / ".work" / "obs"
        write(root, observations, snapshot("alpha", ["sshd", "alpha-agent"], [self.container("alpha-example")]))
        write(root, observations, snapshot("beta", ["sshd"]))
        result = self.run_cli(root, "status", "--check", "--obs", str(observations), "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(json.loads(result.stdout)["ok"])

        write(root, observations, snapshot("alpha", ["sshd", "alpha-agent", "alpha-extra"], []))
        failed = self.run_cli(root, "status", "--check", "--obs", str(observations))
        self.assertEqual(failed.returncode, 1)
        self.assertIn("alpha-extra", failed.stderr)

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
