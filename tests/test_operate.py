import contextlib
import dataclasses
import hashlib
import io
import json
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from tools.iac import deploy, lifecycle, operate
from tools.iac.inventory import Inventory
from tools.iac.transport import Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
INVENTORY = Inventory.load(ROOT)
RELEASE = "d" * 12


def artifact(directory: Path, release=RELEASE, workload="tansu", environment="production", kind="native"):
    content = b"#!/bin/sh\n"
    archive = directory / "release.tar.gz"
    with tarfile.open(archive, "w:gz") as tar:
        info = tarfile.TarInfo("tansu")
        info.size = len(content)
        info.mode = 0o755
        tar.addfile(info, io.BytesIO(content))
    raw = archive.read_bytes()
    files = [{"path": "tansu", "mode": "0755", "sha256": hashlib.sha256(content).hexdigest(), "bytes": len(content)}]
    tree = deploy.tree_sha256((deploy.DescriptorFile(path="tansu", mode="0755", sha256=files[0]["sha256"], bytes=len(content)),))
    document = {
        "schema": 2, "workload": workload, "environment": environment, "kind": kind,
        "source_revision": release + "a" * 28, "release": release,
        "archive": {"path": "release.tar.gz", "sha256": hashlib.sha256(raw).hexdigest(), "bytes": len(raw)},
        "tree_sha256": tree, "files": files, "entry": {"executable": "tansu"},
        "values": {"vars": {}, "secrets": []}, "built_at": "2026-12-12T00:00:00Z",
    }
    (directory / "artifact.json").write_text(json.dumps(document))
    return document


class ResolveTest(unittest.TestCase):
    def test_single_environment_needs_no_name(self):
        desired = operate.resolve(ROOT, INVENTORY, "tansu")
        self.assertEqual(desired.target.label, "tansu:production@lisa")

    def test_several_environments_need_a_name(self):
        with self.assertRaises(operate.OperateError) as context:
            operate.resolve(ROOT, INVENTORY, "discover")
        self.assertTrue(context.exception.usage)
        self.assertIn("discover:preview", str(context.exception))
        self.assertEqual(operate.resolve(ROOT, INVENTORY, "discover:preview").target.environment, "preview")

    def test_malformed_target_is_usage(self):
        with self.assertRaises(operate.OperateError) as context:
            operate.resolve(ROOT, INVENTORY, "Tansu/prod")
        self.assertTrue(context.exception.usage)

    def test_unknown_workload_fails(self):
        with self.assertRaises(operate.OperateError) as context:
            operate.resolve(ROOT, INVENTORY, "nope")
        self.assertFalse(context.exception.usage)


class TransportGuard(Transport):
    def __init__(self):
        super().__init__({})

    def run(self, host, script, *, timeout=120):
        raise AssertionError("contacted the target")

    def upload(self, host, source, destination, *, timeout=120):
        raise AssertionError("contacted the target")

    def download(self, host, source, destination, *, timeout=120):
        raise AssertionError("contacted the target")


class RetainingTarget(Transport):
    """Serve downloads from files a target retained, keyed by their target path."""

    def __init__(self, files):
        super().__init__({})
        self.files = files

    def download(self, host, source, destination, *, timeout=120):
        if source not in self.files:
            raise TransportError(host.id, "command exited 1: no such file")
        destination.write_bytes(self.files[source].read_bytes())


class FetchTest(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.source = self.work / "source"
        self.source.mkdir()
        document = artifact(self.source)
        digest = hashlib.sha256((self.source / "artifact.json").read_bytes()).hexdigest()
        selected = deploy.Selected(release=RELEASE, sha256=document["archive"]["sha256"], descriptor=digest)
        self.desired = dataclasses.replace(operate.resolve(ROOT, INVENTORY, "tansu"), selected=selected)
        self.host = INVENTORY.hosts[self.desired.target.host]
        kept = f"{self.desired.root}/deploy/state/artifacts/{RELEASE}"
        self.retained = {f"{kept}/artifact.json": self.source / "artifact.json", f"{kept}/release.tar.gz": self.source / "release.tar.gz"}

    def test_a_controller_without_the_selected_artifact_fetches_it_from_the_target(self):
        state = self.work / "state"
        stored = operate._selected_artifact(state, self.desired, self.host, RetainingTarget(self.retained))
        self.assertEqual(stored.archive_sha256, self.desired.selected.sha256)
        self.assertTrue(stored.descriptor_path.is_relative_to(state / "artifacts"))
        self.assertFalse(any((state / "fetched").iterdir()))

    def test_a_target_without_the_artifact_is_refused(self):
        with self.assertRaisesRegex(operate.OperateError, "could not be fetched from lisa"):
            operate._selected_artifact(self.work / "state", self.desired, self.host, RetainingTarget({}))

    def test_a_fetched_artifact_other_than_the_selection_is_refused(self):
        other = self.work / "other"
        other.mkdir()
        artifact(other, workload="tansu", environment="production")
        changed = json.loads((other / "artifact.json").read_text())
        changed["values"] = {"vars": {"PORT": "1"}, "secrets": []}
        (other / "artifact.json").write_text(json.dumps(changed))
        retained = dict(self.retained)
        retained[next(path for path in retained if path.endswith("artifact.json"))] = other / "artifact.json"
        with self.assertRaisesRegex(operate.OperateError, "not the selected descriptor"):
            operate._selected_artifact(self.work / "state", self.desired, self.host, RetainingTarget(retained))


class DeployGuardTest(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_production_needs_yes_before_contact(self):
        with self.assertRaises(operate.OperateError) as context:
            operate.deploy(ROOT, INVENTORY, "tansu", self.work, artifact=None, yes=False, transport=TransportGuard())
        self.assertTrue(context.exception.usage)
        self.assertIn("--yes", str(context.exception))

    def test_no_selection_and_no_artifact_is_usage(self):
        load = operate.contract.load_workload
        self.enterContext(mock.patch.object(
            operate.contract, "load_workload", side_effect=lambda *args: dataclasses.replace(load(*args), selected=None)
        ))
        with self.assertRaises(operate.OperateError) as context:
            operate.deploy(ROOT, INVENTORY, "tansu", self.work, artifact=None, yes=True, transport=TransportGuard())
        self.assertIn("no selected artifact", str(context.exception))


class DeployPlanTest(unittest.TestCase):
    def test_the_declared_restart_reaches_the_native_plan(self):
        work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = work / "source"
        source.mkdir()
        artifact(source)
        restart = deploy.Restart(command="restart-one {service}", timeout=900)
        load = operate.contract.load_workload
        self.enterContext(mock.patch.object(
            operate.contract, "load_workload",
            side_effect=lambda *args: dataclasses.replace(load(*args), restart=restart, restart_on_release=False),
        ))
        self.enterContext(mock.patch.object(operate.lifecycle, "settle"))
        self.enterContext(mock.patch.object(operate.lifecycle, "observe", return_value=lifecycle.Observed(current=None, configs=())))
        sent = self.enterContext(mock.patch.object(operate.lifecycle, "deploy"))
        operate.deploy(ROOT, INVENTORY, "tansu", work / "state", artifact=source, yes=True, transport=TransportGuard())
        self.assertEqual(sent.call_args.args[2].restart, restart)
        self.assertFalse(sent.call_args.args[2].restart_on_release)


class BackupGuardTest(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_backup_of_production_needs_yes_before_contact(self):
        with self.assertRaises(operate.OperateError) as context:
            operate.backup(ROOT, INVENTORY, "tansu", self.work, yes=False, transport=TransportGuard())
        self.assertTrue(context.exception.usage)

    def test_a_record_without_backup_is_refused_before_contact(self):
        load = operate.contract.load_workload
        unbacked = mock.patch.object(
            operate.contract, "load_workload", side_effect=lambda *args: dataclasses.replace(load(*args), backup=None)
        )
        self.enterContext(unbacked)
        for call in (
            lambda: operate.backup(ROOT, INVENTORY, "tansu", self.work, yes=True, transport=TransportGuard()),
            lambda: operate.restore(ROOT, INVENTORY, "tansu", self.work, digest="e" * 64, yes=True, transport=TransportGuard()),
        ):
            with self.assertRaises(operate.OperateError) as context:
                call()
            self.assertIn("declares no backup", str(context.exception))


class StoreTest(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.source = self.work / "source"
        self.source.mkdir()
        self.state = self.work / "state"

    def selected(self, directory, document):
        digest = hashlib.sha256((directory / "artifact.json").read_bytes()).hexdigest()
        return deploy.Selected(release=document["release"], sha256=document["archive"]["sha256"], descriptor=digest)

    def test_import_verifies_and_stores_by_digest(self):
        document = artifact(self.source)
        stored = operate.import_artifact(self.state, self.source)
        self.assertEqual(stored.release, RELEASE)
        self.assertEqual(stored.descriptor_path.parent.parent.name, document["archive"]["sha256"])
        again = operate.stored_artifact(self.state, self.selected(self.source, document), "tansu", "production")
        self.assertEqual(again.archive_sha256, document["archive"]["sha256"])

    def test_one_archive_keeps_a_descriptor_per_environment(self):
        lisa, threadripper = self.work / "lisa", self.work / "threadripper"
        lisa.mkdir()
        threadripper.mkdir()
        first = artifact(lisa, workload="stats", environment="agent-lisa")
        second = artifact(threadripper, workload="stats", environment="agent-threadripper")
        self.assertEqual(first["archive"]["sha256"], second["archive"]["sha256"])
        operate.import_artifact(self.state, lisa)
        operate.import_artifact(self.state, threadripper)
        for environment, directory, document in (("agent-lisa", lisa, first), ("agent-threadripper", threadripper, second)):
            with self.subTest(environment):
                stored = operate.stored_artifact(self.state, self.selected(directory, document), "stats", environment)
                self.assertEqual(stored.environment, environment)
        with self.assertRaises(operate.OperateError):
            operate.stored_artifact(self.state, self.selected(lisa, first), "stats", "agent-stuff-primary")
        with self.assertRaisesRegex(operate.OperateError, "not the selected descriptor"):
            operate.stored_artifact(self.state, self.selected(lisa, first), "stats", "agent-threadripper")

    def test_reimport_replaces_a_corrupt_store_entry(self):
        document = artifact(self.source)
        stored = operate.import_artifact(self.state, self.source)
        (stored.descriptor_path.parent / "release.tar.gz").write_bytes(b"truncated")
        again = operate.import_artifact(self.state, self.source)
        self.assertEqual(again.archive_sha256, document["archive"]["sha256"])
        self.assertEqual(sorted(path.name for path in (self.state / "artifacts").iterdir()), [document["archive"]["sha256"]])

    def test_reimport_with_a_changed_descriptor_replaces_the_stored_one(self):
        document = artifact(self.source)
        old = self.selected(self.source, document)
        first = operate.import_artifact(self.state, self.source)
        self.assertEqual(first.built_at, "2026-12-12T00:00:00Z")
        changed = json.loads((self.source / "artifact.json").read_text())
        changed["built_at"] = "2026-12-13T00:00:00Z"
        changed["values"] = {"vars": {"PORT": "9090"}, "secrets": []}
        (self.source / "artifact.json").write_text(json.dumps(changed))
        archive = first.descriptor_path.parent / "release.tar.gz"
        before = archive.read_bytes()
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            again = operate.import_artifact(self.state, self.source)
        self.assertEqual(again.built_at, "2026-12-13T00:00:00Z")
        self.assertEqual(again.variables, {"PORT": "9090"})
        self.assertEqual(json.loads(again.descriptor_path.read_text()), changed)
        self.assertEqual(archive.read_bytes(), before)
        self.assertIn("replaced the stored descriptor", errors.getvalue())
        self.assertEqual(sorted(path.name for path in again.descriptor_path.parent.iterdir()), ["artifact.json", "release.tar.gz"])
        with self.assertRaisesRegex(operate.OperateError, "not the selected descriptor"):
            operate.stored_artifact(self.state, old, "tansu", "production")
        selected = self.selected(self.source, changed)
        self.assertEqual(operate.stored_artifact(self.state, selected, "tansu", "production").built_at, "2026-12-13T00:00:00Z")

    def test_reimport_of_an_identical_descriptor_keeps_the_store_and_stays_quiet(self):
        artifact(self.source)
        first = operate.import_artifact(self.state, self.source)
        stamp = first.descriptor_path.stat().st_mtime_ns
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            again = operate.import_artifact(self.state, self.source)
        self.assertEqual(again.descriptor_path.stat().st_mtime_ns, stamp)
        self.assertEqual(errors.getvalue(), "")

    def test_interrupted_import_leaves_no_staging(self):
        artifact(self.source)
        with mock.patch.object(operate, "atomic_bytes", side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                operate.import_artifact(self.state, self.source)
        store = self.state / "artifacts"
        self.assertEqual(list(store.iterdir()) if store.exists() else [], [])

    def test_tampered_archive_is_refused(self):
        artifact(self.source)
        (self.source / "release.tar.gz").write_bytes(b"tampered")
        with self.assertRaises(operate.OperateError) as context:
            operate.import_artifact(self.state, self.source)
        self.assertIn("failed verification", str(context.exception))
        self.assertFalse((self.state / "artifacts").exists() and any((self.state / "artifacts").iterdir()))

    def test_tampered_store_is_refused(self):
        document = artifact(self.source)
        stored = operate.import_artifact(self.state, self.source)
        (stored.descriptor_path.parent / "release.tar.gz").write_bytes(b"tampered")
        with self.assertRaises(operate.OperateError):
            operate.stored_artifact(self.state, self.selected(self.source, document), "tansu", "production")

    def test_selection_release_must_match_the_stored_descriptor(self):
        document = artifact(self.source)
        operate.import_artifact(self.state, self.source)
        with self.assertRaises(operate.OperateError) as context:
            operate.stored_artifact(
                self.state, dataclasses.replace(self.selected(self.source, document), release="e" * 12), "tansu", "production"
            )
        self.assertIn("does not match", str(context.exception))


class Response:
    def __init__(self, status):
        self.status = status

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class EmitterTest(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(mock.patch.object(operate, "CREDENTIALS", self.home))
        desired = operate.resolve(ROOT, INVENTORY, "tansu")
        self.desired = type(desired)(**{**desired.__dict__, "marker_service": "tansu"})
        self.marker = lifecycle.Marker(id="production:lisa:run-1", version=RELEASE, message="iac deploy", at_ms=1700000000000)

    def test_no_marker_service_means_no_emitter(self):
        self.assertIsNone(operate.emitter(ROOT, operate.resolve(ROOT, INVENTORY, "tansu")))

    def test_missing_credential_keeps_the_marker_pending(self):
        emit = operate.emitter(ROOT, self.desired)
        with self.assertRaises(RuntimeError) as context:
            emit(self.marker)
        self.assertIn("missing", str(context.exception))

    def test_posts_the_activation_with_its_time_and_token(self):
        (self.home / "tansu-deploy.json").write_text(json.dumps({"deployToken": "t0k", "hostIds": ["h1"]}))
        emit = operate.emitter(ROOT, self.desired)
        with mock.patch.object(operate.urllib.request, "urlopen", return_value=Response(201)) as opened:
            emit(self.marker)
        request = opened.call_args.args[0]
        self.assertEqual(request.full_url, "http://threadripper.tailcf741.ts.net:18790/ingest/services/tansu/deployments")
        self.assertEqual(request.get_header("Authorization"), "Bearer t0k")
        body = json.loads(request.data)
        self.assertEqual(body, {"markerId": "production:lisa:run-1", "version": RELEASE, "message": "iac deploy", "hostIds": ["h1"], "atMs": 1700000000000})

    def test_conflict_is_a_permanent_rejection(self):
        (self.home / "tansu-deploy.json").write_text(json.dumps({"deployToken": "t0k", "hostIds": ["h1"]}))
        emit = operate.emitter(ROOT, self.desired)
        error = operate.urllib.error.HTTPError("u", 409, "conflict", {}, None)
        with mock.patch.object(operate.urllib.request, "urlopen", side_effect=error):
            with self.assertRaises(lifecycle.MarkerRejected) as context:
                emit(self.marker)
        self.assertIn("409", str(context.exception))
        self.assertNotIn("t0k", str(context.exception))

    def test_outages_and_throttling_stay_pending(self):
        (self.home / "tansu-deploy.json").write_text(json.dumps({"deployToken": "t0k", "hostIds": ["h1"]}))
        emit = operate.emitter(ROOT, self.desired)
        for failure in (
            operate.urllib.error.HTTPError("u", 503, "unavailable", {}, None),
            operate.urllib.error.HTTPError("u", 429, "slow down", {}, None),
            operate.urllib.error.URLError("refused"),
        ):
            with mock.patch.object(operate.urllib.request, "urlopen", side_effect=failure):
                with self.assertRaises(RuntimeError):
                    emit(self.marker)


class StatusTest(unittest.TestCase):
    def test_render_shows_release_selection_rollback_and_markers(self):
        text = operate.render_status(
            {
                "target": "tansu:production@lisa", "kind": "native", "production": True, "release": RELEASE,
                "healthy": True, "health_error": None, "observed": {}, "selected": {"release": "e" * 12, "sha256": "a" * 64},
                "in_progress": None, "activations": [{"id": "run-1", "kind": "deploy", "result": "deployed", "release": RELEASE, "marker": "pending"}],
                "pending_markers": 1, "marker_service": "tansu", "rollback_to": None, "recorded_releases": [RELEASE],
            }
        )
        self.assertIn("release   " + RELEASE + " (healthy)", text)
        self.assertIn("selected  " + "e" * 12 + " (not running)", text)
        self.assertIn("rollback  no verified previous release", text)
        self.assertIn("1 pending for Stats service tansu", text)


if __name__ == "__main__":
    unittest.main()
