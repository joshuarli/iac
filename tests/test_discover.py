import contextlib
import hashlib
import inspect as pyinspect
import io
import json
import sqlite3
import subprocess
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch
from urllib.parse import quote

from tools.iac.accept import verify_files
from tools.iac.adapters import AdapterError, render_scope
from tools.iac.adapters import discover
from tools.iac.adapters.discover import (
    MODES,
    compare_container,
    compare_descriptor,
    load_contract,
)
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, TransportError

ROOT = Path(__file__).resolve().parents[1]
LIVE = {
    "/opt/discover-workerd/releases/production-784137fa5640/worker/worker.config.json": "33384f11bd2d22076b9a86aa2ac5c37560019a1c8bb9dc7880245bf4220c0401",
    "/opt/discover-workerd/releases/preview-2d5966d44f45/worker/worker.config.json": "0fff40e6a9535535f29101a09cfaf9f9fe21a0f93d7f57a8d04964ff69e22c6b",
    "/opt/discover-workerd/releases/wine-5cdec3e4639a/worker/worker.config.json": "16744b847eb32ab79eaa090d55eaa36eba417af2971659e57e11a33785aabd9d",
}
SECRET_NAMES = ("GATEWAY_SECRET", "OPERATOR_BOOTSTRAP_SHA256", "APPLICATION_EVENTS_TOKEN")


class FakeTransport:
    def __init__(self, files: dict[str, tuple[int, str, str]], digest: dict[str, str] | None = None) -> None:
        self.files = files
        self.digest = digest or {}

    def run(self, host, script):
        for path, (mode, owner, group) in self.files.items():
            if path in script:
                value = self.digest.get(path, hashlib.sha256(b"").hexdigest())
                return CommandResult(stdout=f"{mode:o} {owner} {group}\n{value}  {path}\n", stderr="")
        raise TransportError(host.id, "command exited 1: missing")


class LocalTransport:
    def __init__(self) -> None:
        self.scripts: list[str] = []

    def run(self, host, script):
        self.scripts.append(script)
        result = subprocess.run(
            ["sh", "-c", script],
            text=True,
            capture_output=True,
            timeout=30,
        )
        if result.returncode != 0:
            raise TransportError(host.id, f"command exited {result.returncode}: {result.stderr.strip()}")
        return CommandResult(stdout=result.stdout, stderr=result.stderr)


def schedule_database(path: Path, interval_ms: int) -> sqlite3.Connection:
    path.parent.mkdir(parents=True, exist_ok=True)
    connection = sqlite3.connect(path)
    connection.execute("PRAGMA journal_mode = WAL")
    connection.execute("PRAGMA wal_autocheckpoint = 0")
    connection.execute(
        "CREATE TABLE snapshot_schedule (id TEXT PRIMARY KEY, interval_ms INTEGER NOT NULL, retention INTEGER NOT NULL)"
    )
    connection.execute(
        "INSERT INTO snapshot_schedule (id, interval_ms, retention) VALUES ('snapshot', ?, 7)",
        (interval_ms,),
    )
    connection.commit()
    connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    connection.commit()
    return connection


def container_document(mode) -> dict:
    labels = {} if mode.label is None else {"discover.release": mode.label}
    return {
        "Config": {
            "Image": mode.image,
            "User": mode.user,
            "Cmd": list(mode.command),
            "Labels": labels,
        },
        "HostConfig": {
            "RestartPolicy": {"Name": mode.restart},
            "PortBindings": {
                "8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(mode.port)}]
            },
        },
        "State": {"Status": "running"},
        "Mounts": [
            {"Source": source, "Destination": destination, "RW": rw}
            for destination, source, rw in mode.mounts
        ],
    }


class DiscoverTests(unittest.TestCase):
    def render(self):
        inventory = Inventory.load(ROOT)
        return inventory, render_scope("discover", ROOT, inventory)

    def test_rendered_hashes(self) -> None:
        inventory, files = self.render()
        self.assertEqual({item.host for item in files}, {"lisa"})
        self.assertEqual({item.path for item in files}, set(LIVE))
        for item in files:
            self.assertEqual(item.sha256, LIVE[item.path], item.path)
            self.assertEqual(item.mode, 0o644)
            self.assertEqual((item.owner, item.group), ("root", "root"))
            self.assertEqual((ROOT / item.source).read_bytes(), item.content)
        self.assertTrue(inventory.hosts["lisa"].managed)

    def test_contract_identity(self) -> None:
        contract = load_contract(ROOT)
        self.assertEqual(
            {name: mode.release for name, mode in contract.modes.items()},
            {
                "production": "784137fa5640",
                "preview": "2d5966d44f45",
                "wine": "5cdec3e4639a",
            },
        )
        self.assertEqual(
            {name: mode.descriptor["name"] for name, mode in contract.modes.items()},
            {
                "production": "discover",
                "preview": "discover-preview",
                "wine": "discover-wine",
            },
        )
        self.assertEqual(
            {name: mode.descriptor["durable_objects"]["bindings"][0]["class_name"] for name, mode in contract.modes.items()},
            {"production": "ResearchSpace", "preview": "ResearchSpace", "wine": "WineSpace"},
        )
        self.assertEqual(
            {name: mode.descriptor["r2_buckets"][0]["bucket_name"] for name, mode in contract.modes.items()},
            {
                "production": "discover-artifacts",
                "preview": "discover-preview-artifacts",
                "wine": "discover-wine-artifacts",
            },
        )
        self.assertEqual(
            {name: mode.descriptor["vars"]["SPACE_NAME"] for name, mode in contract.modes.items()},
            {
                "production": "replacement-workerd-production-20261129-current",
                "preview": "replacement-workerd-preview-20261129",
                "wine": "replacement-workerd-wine-20261129",
            },
        )
        self.assertEqual(
            {name: mode.port for name, mode in contract.modes.items()},
            {"production": 18462, "preview": 18461, "wine": 18463},
        )

    def test_contract_records_no_secret(self) -> None:
        text = (ROOT / "render/discover/contract.json").read_text(encoding="utf-8")
        for name in SECRET_NAMES:
            self.assertNotIn(name, text)

    def test_snapshot_schedule_recorded(self) -> None:
        contract = load_contract(ROOT)
        self.assertEqual(contract.interval_ms, 86_400_000)
        self.assertEqual(contract.retention, 7)
        self.assertEqual(contract.cron, "0 9 * * *")
        for name in ("production", "preview"):
            document = json.loads((ROOT / contract.modes[name].render_path).read_text(encoding="utf-8"))
            self.assertEqual(
                document["triggers"],
                [{"type": "scheduled", "schedule": contract.cron}],
            )
        wine = json.loads((ROOT / contract.modes["wine"].render_path).read_text(encoding="utf-8"))
        self.assertNotIn("triggers", wine)

    def test_byte_identical(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {item.path: (item.mode, item.owner, item.group) for item in files},
            {item.path: item.sha256 for item in files},
        )
        self.assertEqual(verify_files(files, inventory.hosts, transport), ())

    def test_negative_fixture_per_file(self) -> None:
        inventory, files = self.render()
        for item in files:
            with self.subTest(item.path):
                changed = item.content[:-1] + bytes([item.content[-1] ^ 1])
                transport = FakeTransport(
                    {entry.path: (entry.mode, entry.owner, entry.group) for entry in files},
                    {
                        entry.path: (
                            hashlib.sha256(changed).hexdigest()
                            if entry.path == item.path
                            else entry.sha256
                        )
                        for entry in files
                    },
                )
                errors = verify_files(files, inventory.hosts, transport)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(item.path, errors[0])
                self.assertIn("digest", errors[0])

    def test_mode_mismatch(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {item.path: (0o600, item.owner, item.group) for item in files},
            {item.path: item.sha256 for item in files},
        )
        errors = verify_files(files, inventory.hosts, transport)
        self.assertEqual(len(errors), 3, errors)
        for error in errors:
            self.assertIn("mode 600, expected 644", error)

    def test_missing_file(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {item.path: (item.mode, item.owner, item.group) for item in files[:-1]},
            {item.path: item.sha256 for item in files},
        )
        errors = verify_files(files, inventory.hosts, transport)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(files[-1].path, errors[0])
        self.assertIn("missing or unreadable", errors[0])

    def test_container_contract(self) -> None:
        contract = load_contract(ROOT)
        for mode in contract.modes.values():
            with self.subTest(mode.name):
                live = container_document(mode)
                self.assertEqual(compare_container(mode, live), ())
                changed = container_document(mode)
                changed["Config"]["User"] = "0:0"
                errors = compare_container(mode, changed)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn("user", errors[0])
                changed = container_document(mode)
                changed["HostConfig"]["PortBindings"]["8080/tcp"][0]["HostPort"] = "8080"
                errors = compare_container(mode, changed)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn("8080/tcp", errors[0])
                changed = container_document(mode)
                changed["Mounts"][0]["Source"] = "/opt/discover-workerd/releases/other"
                errors = compare_container(mode, changed)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn("mount /app", errors[0])

    def test_descriptor_contract(self) -> None:
        contract = load_contract(ROOT)
        mode = contract.modes["production"]
        live = json.loads(json.dumps(mode.descriptor))
        self.assertEqual(compare_descriptor(mode, live), ())
        live["vars"]["SPACE_NAME"] = "personal"
        errors = compare_descriptor(mode, live)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("SPACE_NAME", errors[0])
        live = json.loads(json.dumps(mode.descriptor))
        live["r2_buckets"][0]["bucket_name"] = "other"
        errors = compare_descriptor(mode, live)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("r2_buckets", errors[0])

    def test_contract_rejects_unknown_schema(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        path = root / "render/discover/contract.json"
        path.parent.mkdir(parents=True)
        document = json.loads((ROOT / "render/discover/contract.json").read_text(encoding="utf-8"))
        document["schema"] = 2
        path.write_text(json.dumps(document), encoding="utf-8")
        with self.assertRaisesRegex(AdapterError, "unsupported schema"):
            load_contract(root)

    def local_contract(self, roots: dict[str, Path]):
        contract = load_contract(ROOT)
        modes = {
            name: replace(mode, state=str(roots[name]))
            for name, mode in contract.modes.items()
        }
        return replace(contract, interval_ms=3_600_000, modes=modes)

    def test_wal_only_schedule_change_observed(self) -> None:
        base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        roots = {name: base / name for name in MODES}
        writer = schedule_database(roots["production"] / "space" / "db.sqlite", 86_400_000)
        writer.execute(
            "UPDATE snapshot_schedule SET interval_ms = ? WHERE id = 'snapshot'",
            (3_600_000,),
        )
        writer.commit()
        self.assertTrue((roots["production"] / "space" / "db.sqlite-wal").exists())
        for name in ("preview", "wine"):
            schedule_database(roots[name] / "space" / "db.sqlite", 3_600_000).close()

        contract = self.local_contract(roots)
        inventory = Inventory.load(ROOT)
        transport = LocalTransport()
        try:
            self.assertEqual(discover._schedule(inventory.hosts["lisa"], transport, contract), ())
            immutable = sqlite3.connect(
                "file:"
                + quote(str(roots["production"] / "space" / "db.sqlite"), safe="/")
                + "?immutable=1",
                uri=True,
            )
            try:
                self.assertEqual(
                    immutable.execute(
                        "SELECT interval_ms FROM snapshot_schedule WHERE id = 'snapshot'"
                    ).fetchone(),
                    (86_400_000,),
                )
            finally:
                immutable.close()
        finally:
            writer.close()

    def test_unreadable_schedule_reports_failure(self) -> None:
        base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        roots = {name: base / name for name in MODES}
        for name in MODES:
            path = roots[name] / "space" / "db.sqlite"
            path.parent.mkdir(parents=True)
            if name == "production":
                path.write_bytes(b"not a sqlite database")
            else:
                schedule_database(path, 3_600_000).close()
        errors = discover._schedule(Inventory.load(ROOT).hosts["lisa"], LocalTransport(), self.local_contract(roots))
        self.assertTrue(errors)
        joined = " ".join(errors)
        self.assertIn("snapshot schedule", joined)
        self.assertIn("db.sqlite", joined)

    def test_read_only_verify_does_not_drill(self) -> None:
        inventory = Inventory.load(ROOT)
        with (
            patch.object(discover, "_container", return_value=()),
            patch.object(discover, "_descriptor", return_value=()),
            patch.object(discover, "_health", return_value=()),
            patch.object(discover, "_schedule", return_value=()),
            patch.object(discover, "_drill", side_effect=AssertionError("drill ran during read-only verify")),
        ):
            self.assertEqual(discover.verify(inventory, object()), ())
        self.assertNotIn("_drill(", pyinspect.getsource(discover.verify))

    def test_drill_interrupt_returns_130(self) -> None:
        stderr = io.StringIO()
        with (
            patch.object(discover, "drill", side_effect=KeyboardInterrupt),
            patch.object(discover.signal, "signal"),
            patch.object(discover.os, "kill") as kill,
            contextlib.redirect_stderr(stderr),
        ):
            code = discover._main(["--drill", "--root", str(ROOT)])
        self.assertEqual(code, 130)
        kill.assert_called_once()
        self.assertIn("interrupted", stderr.getvalue())
