import dataclasses
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

from tools.iac.adapters import RenderedFile, render_scope
from tools.iac.apply import ApplyError, NonEmptyPlan, StalePlan, apply
from tools.iac.identity import MAX_OBSERVATION_AGE_S
from tools.iac.inventory import Inventory
from tools.iac.observe import write
from tools.iac.plan import PlanError, build, load, stale, write as write_plan

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "valid"
SNAPSHOT = Path(__file__).resolve().parent / "fixtures" / "obs" / "valid.json"
OBSERVED = "2026-11-30T00:00:00Z"
NOW = datetime(2026, 11, 30, 0, 0, 30, tzinfo=timezone.utc)
REVISION = "abc123"
def stamp(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def snapshot(
    host: str,
    services: list[str],
    containers: list[str],
    *,
    observed_at: str = OBSERVED,
    stopped: tuple[str, ...] = (),
    image: str | None = None,
    image_id: str | None = None,
    files: dict[str, str] | None = None,
) -> dict:
    document = json.loads(SNAPSHOT.read_text(encoding="utf-8"))
    document["host"] = host
    document["transport"] = "guest_ssh" if host == "beta" else "ssh"
    document["observed_at"] = observed_at
    document["services"] = [
        {
            "name": name,
            "runlevel": "default",
            "state": "stopped" if name in stopped else "started",
        }
        for name in services
    ]
    document["containers"] = [
        {
            "name": name,
            "image": image or "example/" + name + ":1",
            "image_id": image_id or "sha256:" + "d" * 64,
            "state": "running",
            "started_at": OBSERVED,
            "user": "",
            "ports": [],
            "mounts": [],
            "env_names": [],
        }
        for name in containers
    ]
    document["files"] = [
        {
            "path": path,
            "sha256": digest,
            "mode": "0644",
            "owner": "root",
            "group": "root",
            "size": 1,
        }
        for path, digest in sorted((files or {}).items())
    ]
    return document


class PlanTests(unittest.TestCase):
    def fixture_root(self) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        shutil.copytree(VALID / "inventory", root / "inventory")
        return root

    def snapshots(
        self,
        root: Path,
        *,
        alpha_services: tuple[str, ...] = ("sshd", "alpha-agent"),
        stopped: tuple[str, ...] = (),
        image: str | None = None,
        image_id: str | None = None,
        files: dict[str, str] | None = None,
        observed_at: str = OBSERVED,
    ) -> Path:
        observations = root / ".work" / "obs"
        write(
            root,
            observations,
            snapshot(
                "alpha",
                list(alpha_services),
                ["alpha-example"],
                observed_at=observed_at,
                stopped=stopped,
                image=image,
                image_id=image_id,
                files=files,
            ),
        )
        write(
            root,
            observations,
            snapshot("beta", ["sshd"], [], observed_at=observed_at),
        )
        return observations

    def planned(
        self,
        inventory: Inventory,
        observations: Path,
        *,
        revision: str = REVISION,
        now: datetime = NOW,
    ):
        return build(inventory, "core", observations, revision, now=now)

    def test_empty_plan(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        self.assertTrue(plan.empty)
        self.assertEqual(len(plan.resources), 2)
        path = write_plan(root, root / ".work" / "plans", plan)
        self.assertEqual(load(path), plan)
        self.assertFalse(stale(plan, inventory, observations, revision=REVISION, now=NOW))

    def test_identity_covers_each_contract(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        self.assertEqual(plan.identity.revision, REVISION)
        self.assertEqual(plan.identity.renderer, "absent")
        self.assertEqual(len(plan.identity.inventory_sha256), 64)
        self.assertEqual(len(plan.identity.artifacts_sha256), 64)
        self.assertEqual(len(plan.identity.tools_sha256), 64)
        self.assertEqual(plan.identity.observed_at, OBSERVED)
        self.assertEqual(plan.identity.max_age, MAX_OBSERVATION_AGE_S)
        self.assertEqual(plan.to_json()["evaluation"], "offline-snapshot")

    def test_missing_resource(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root, alpha_services=("sshd",))
        plan = self.planned(inventory, observations)
        self.assertEqual(len(plan.changes), 1)
        self.assertIn("alpha-agent", plan.changes[0].detail)

    def test_stopped_service_fails(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root, stopped=("alpha-agent",))
        plan = self.planned(inventory, observations)
        self.assertFalse(plan.empty)
        self.assertIn("stopped", plan.changes[0].detail)
        with self.assertRaises(NonEmptyPlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_changed_container_image(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        self.snapshots(root, image="example/alpha-example:2")
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))
        with self.assertRaises(StalePlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_changed_container_image_id(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        self.snapshots(root, image_id="sha256:" + "e" * 64)
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))

    def test_changed_configuration_hash(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        content = b"listen=127.0.0.1\n"
        rendered = (
            RenderedFile(
                host="alpha",
                path="/etc/alpha.conf",
                source="render/core/alpha.conf",
                mode=0o644,
                owner="root",
                group="root",
                content=content,
            ),
        )
        with mock.patch("tools.iac.identity.render_scope", return_value=rendered):
            observations = self.snapshots(
                root, files={"/etc/alpha.conf": hashlib.sha256(content).hexdigest()}
            )
            plan = self.planned(inventory, observations)
            self.assertTrue(plan.empty)
            self.assertEqual(plan.identity.renderer, "present")
            self.snapshots(root, files={"/etc/alpha.conf": "b" * 64})
            self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))

    def test_changed_rendered_configuration(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        content = b"listen=127.0.0.1\n"
        observed = hashlib.sha256(content).hexdigest()

        def rendered(value: bytes) -> tuple[RenderedFile, ...]:
            return (
                RenderedFile(
                    host="alpha",
                    path="/etc/alpha.conf",
                    source="render/core/alpha.conf",
                    mode=0o644,
                    owner="root",
                    group="root",
                    content=value,
                ),
            )

        with mock.patch("tools.iac.identity.render_scope", return_value=rendered(content)):
            observations = self.snapshots(root, files={"/etc/alpha.conf": observed})
            plan = self.planned(inventory, observations)
            self.assertTrue(plan.empty)
            with mock.patch(
                "tools.iac.identity.render_scope", return_value=rendered(b"listen=127.0.0.1\n\n")
            ):
                self.assertTrue(
                    stale(plan, inventory, observations, revision=REVISION, now=NOW)
                )

    def test_changed_transport(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        inventory.hosts["alpha"] = dataclasses.replace(
            inventory.hosts["alpha"], ssh="josh@elsewhere"
        )
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))

    def test_changed_selected_artifact(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        path = root / "inventory" / "artifacts" / "core.toml"
        path.write_text(
            path.read_text(encoding="utf-8").replace("e" * 64, "f" * 64),
            encoding="utf-8",
        )
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))

    def test_unrelated_revision_fails(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        self.assertTrue(
            stale(plan, inventory, observations, revision="def456", now=NOW)
        )
        with self.assertRaises(StalePlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision="def456",
                now=NOW,
            )

    def test_substituted_plan_revision_fails(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        path = write_plan(root, root / ".work" / "plans", plan)
        document = json.loads(path.read_text(encoding="utf-8"))
        document["revision"] = "f" * 40
        document["identity"]["implementation"]["revision"] = "f" * 40
        path.write_text(json.dumps(document), encoding="utf-8")
        substituted = load(path)
        with self.assertRaises(StalePlan):
            apply(
                substituted,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_plan_revision_must_match_identity(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        path = write_plan(root, root / ".work" / "plans", plan)
        document = json.loads(path.read_text(encoding="utf-8"))
        document["identity"]["implementation"]["revision"] = "f" * 40
        path.write_text(json.dumps(document), encoding="utf-8")
        with self.assertRaisesRegex(PlanError, "does not match its identity"):
            load(path)

    def test_expired_observation_fails(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        expired = NOW + timedelta(seconds=MAX_OBSERVATION_AGE_S + 1)
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=expired))
        with self.assertRaises(StalePlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=expired,
            )
        with self.assertRaises(PlanError):
            build(inventory, "core", observations, REVISION, now=expired)

    def test_stale_plan(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        document = snapshot("alpha", ["sshd", "alpha-agent"], ["alpha-example"])
        document["system"]["boot_id"] = "11111111-1111-1111-1111-111111111111"
        write(root, observations, document)
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))
        with self.assertRaises(StalePlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_stale_missing_snapshot(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        (observations / "alpha.json").unlink()
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))
        with self.assertRaises(StalePlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_stale_ledger(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        inventory.resources["core/alpha-example"] = dataclasses.replace(
            inventory.resources["core/alpha-example"], state="draining"
        )
        self.assertTrue(stale(plan, inventory, observations, revision=REVISION, now=NOW))

    def test_nonempty_refused(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root, alpha_services=("sshd",))
        plan = self.planned(inventory, observations)
        with self.assertRaises(NonEmptyPlan):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_scope_isolation(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        crossed = dataclasses.replace(
            plan, resources=plan.resources + ("other/escape",)
        )
        with self.assertRaises(ApplyError):
            apply(
                crossed,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_nonapplying_scope_refused(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        inventory.scopes["core"] = dataclasses.replace(
            inventory.scopes["core"], production_apply=False
        )
        with self.assertRaises(ApplyError):
            apply(
                plan,
                inventory,
                observations,
                root / "state",
                revision=REVISION,
                now=NOW,
            )

    def test_receipt(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.snapshots(root)
        plan = self.planned(inventory, observations)
        receipt = apply(
            plan,
            inventory,
            observations,
            root / "state",
            revision=REVISION,
            now=NOW,
        )
        self.assertEqual(receipt.outcome, "no-change")
        self.assertEqual(receipt.identity_digest, plan.identity.digest())
        receipts = list((root / "state" / "receipts").glob("*.json"))
        self.assertEqual(len(receipts), 1)
        document = json.loads(receipts[0].read_text())
        self.assertEqual(document["outcome"], "no-change")
        self.assertEqual(document["identity_digest"], plan.identity.digest())

    def test_unknown_scope(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        with self.assertRaises(PlanError):
            build(inventory, "ghost", root / ".work" / "obs", REVISION, now=NOW)

    def test_cli_plan_apply(self) -> None:
        root = self.fixture_root()
        self.snapshots(root, observed_at=stamp(datetime.now(timezone.utc)))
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


class RenderedIdentityTests(unittest.TestCase):
    def observations(self, root: Path, files: dict[str, str]) -> Path:
        observations = root / ".work" / "edge"
        write(
            root,
            observations,
            snapshot(
                "lisa",
                ["stuff-caddy", "stuff-dns", "stuff-identity", "stuff-tunnel"],
                ["stuff-dns", "stuff-edge", "stuff-identity", "stuff-tunnel"],
                files=files,
            ),
        )
        return observations

    def test_edge_plan_uses_adapter_render(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        inventory = Inventory.load(ROOT)
        files = render_scope("edge", ROOT, inventory)
        observed = {
            item.path: hashlib.sha256(item.content).hexdigest() for item in files
        }
        observations = self.observations(root, observed)
        plan = build(inventory, "edge", observations, REVISION, now=NOW)
        self.assertTrue(plan.empty, plan.changes)
        self.assertEqual(plan.identity.renderer, "present")
        changed = tuple(
            dataclasses.replace(item, content=item.content + b"\n")
            if index == 0
            else item
            for index, item in enumerate(files)
        )
        with mock.patch("tools.iac.identity.render_scope", return_value=changed):
            self.assertTrue(
                stale(plan, inventory, observations, revision=REVISION, now=NOW)
            )


if __name__ == "__main__":
    unittest.main()
