import hashlib
import io
import json
import tarfile
import tempfile
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tools.iac import deploy, lifecycle
from tools.iac.inventory import Host, Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
REVISION = "d" * 40
RELEASE = "d" * 12
RELEASE2 = "e" * 12
DIGEST = "b" * 64


def file_entry(path="tansu", mode="0755", digest=DIGEST, nbytes=8):
    return {"path": path, "mode": mode, "sha256": digest, "bytes": nbytes}


def link_entry(path, target):
    return {"path": path, "link": target}


def tree_digest(entries):
    from tools.iac.ownership import tree_sha256
    files = []
    for entry in entries:
        if "link" in entry:
            encoded = entry["link"].encode()
            files.append(
                deploy.DescriptorFile(
                    path=entry["path"], mode="0777",
                    sha256=hashlib.sha256(encoded).hexdigest(),
                    bytes=len(encoded), link=entry["link"],
                )
            )
        else:
            files.append(
                deploy.DescriptorFile(
                    path=entry["path"], mode=entry["mode"],
                    sha256=entry["sha256"], bytes=entry["bytes"],
                )
            )
    return tree_sha256(tuple(files))


def build_archive(directory, files):
    path = Path(directory) / "release.tar.gz"
    with tarfile.open(path, "w:gz") as archive:
        for item in files:
            if isinstance(item, dict):
                if "link" in item:
                    info = tarfile.TarInfo(item["path"])
                    info.type = tarfile.SYMTYPE
                    info.linkname = item["link"]
                    archive.addfile(info)
                    continue
                name = item["path"]
            else:
                name = item
            info = tarfile.TarInfo(name)
            info.size = 8
            info.mode = 0o755
            archive.addfile(info, io.BytesIO(b"x" * 8))
    raw = path.read_bytes()
    return path, hashlib.sha256(raw).hexdigest(), len(raw)


def descriptor_document(release, archive_digest, archive_bytes, files):
    return {
        "schema": 2,
        "workload": "tansu",
        "environment": "disposable",
        "kind": "native",
        "source_revision": release + "a" * 28,
        "release": release,
        "archive": {"path": "release.tar.gz", "sha256": archive_digest, "bytes": archive_bytes},
        "tree_sha256": tree_digest(files),
        "files": files,
        "entry": {"executable": "tansu"},
        "values": {"vars": {"PORT": "8080"}, "secrets": ["DEPOT_TOKEN"]},
        "built_at": "2026-12-12T00:00:00Z",
    }


class FakeTarget:
    def __init__(self, descriptor_files):
        self.healthy = None
        self.descriptor_files = descriptor_files
        self.current = None
        self.releases = {}
        self.configs = {}
        self.blobs = {}
        self.restarts = []
        self.lock = None
        self.probe_output = "ok release\n"
        self.probe_down = False
        self.fail_restart = set()
        self.order: list[str] = []
        self.file_text: dict[str, tuple[str, str]] = {}
        self.tree_links: dict[str, str] = {}
        self.release_links: dict[str, dict[str, str]] = {}
        self.release_extractions: list[str] = []
        self.calls = []

    def file_map(self):
        return {entry["path"]: entry for entry in self.descriptor_files}


class FakeTransport(Transport):
    def __init__(self, target, probe_output=None):
        super().__init__({})
        self.target = target
        if probe_output is not None:
            target.probe_output = probe_output

    def run(self, host, script, *, timeout=120):
        self.target.calls.append(script)
        return CommandResult(stdout=self.handle(host, script), stderr="")

    def upload(self, host, source, destination, *, timeout=120):
        self.target.calls.append(f"upload {destination}")
        self.target.blobs[destination] = source.read_bytes()
        return CommandResult(stdout="", stderr="")

    def handle(self, host, script):
        target = self.target
        fail = TransportError(host.id, "injected network loss")
        if getattr(target, "blackout", False):
            raise fail
        if "deploy/lock" in script and "rmdir" in script:
            if target.lock is not None and f"'{target.lock}'" in script:
                target.lock = None
            return ""
        if "mkdir" in script and "deploy/lock" in script:
            run = script.split("printf '%s' '")[1].split("'")[0]
            if target.lock is not None and target.lock != run:
                raise TransportError(host.id, "command exited 3: held by other")
            target.lock = run
            return "locked\n" if target.lock == run else "resumed\n"
        if "readlink" in script and "current" in script:
            if target.current is None:
                return "missing\n"
            return f"releases/{target.current}\n"
        if "releases/order" in script and "grep -v" in script:
            release = script.split('grep -v "^')[1].split('$"')[0]
            target.order = [entry for entry in target.order if entry != release] + [release]
            return ""
        if "releases/order" in script and script.strip().startswith("set -eu\ncat "):
            return "\n".join(target.order) + "\n" if target.order else ""
        if "for path in" in script:
            lines = []
            for chunk in script.split("for path in", 1)[1].split(";")[0].split():
                digest = target.configs.get(chunk, "missing")
                lines.append(f"{digest} {chunk}")
            return "\n".join(lines) + "\n"
        if "while read -r kind a b c" in script:
            tree = script.split("target=")[1].split('/"')[0]
            manifest = script.split("done < ")[1].split()[0]
            if tree.endswith("/tree"):
                available = target.file_map()
                links = target.tree_links
            else:
                release = tree.split("/releases/")[1]
                stored = target.releases.get(release, [])
                available = {entry["path"]: entry for entry in stored}
                links = target.release_links.get(release, {})
            problems = []
            for line in target.blobs[manifest].decode().splitlines():
                if line.startswith("l "):
                    _, want, path = line.split(" ", 2)
                    if links.get(path) != want:
                        problems.append(f"link {path}")
                    continue
                mode, nbytes, digest, path = line.split(" ", 3)
                entry = available.get(path)
                if entry is None:
                    problems.append(f"absent {path}")
                elif entry["sha256"] != digest:
                    problems.append(f"digest {path}")
            if problems:
                raise TransportError(host.id, "command exited 4: " + "; ".join(problems))
            return "verified\n"
        if "sha256sum <" in script:
            path = script.split("sha256sum <")[1].split()[0]
            blob = target.blobs.get(path)
            if blob is not None:
                return hashlib.sha256(blob).hexdigest() + "\n"
            return (target.configs.get(path, "missing")) + "\n"
        if "wc -c <" in script:
            path = script.split("wc -c <")[1].split()[0]
            return f"{len(target.blobs[path])}\n"
        if "tar -xzf" in script:
            if "/releases/" in script:
                release = script.split("/releases/")[1].split()[0]
                target.releases[release] = list(target.file_map().values())
                target.release_links[release] = dict(target.tree_links)
                target.release_extractions.append(release)
            return ""
        if "if [ -d " in script and "releases" in script:
            release = script.split("releases/")[1].split("]")[0].strip()
            return "present\n" if release in target.releases else "absent\n"
        if ".new" in script and "mv -f" in script and "chmod" in script:
            moved = script.split("mv -f ")[1].split()
            staged, path = moved[0], moved[1]
            assert staged == f"{path}.new", script
            mode = script.split("chmod ")[1].split()[0]
            target.configs[path] = hashlib.sha256(target.blobs[staged]).hexdigest()
            target.file_text[path] = (mode, target.blobs[staged].decode())
            return ""
        if "stat -c %a" in script and "if [ -f " in script:
            path = script.split("if [ -f ")[1].split(" ]")[0]
            if path in target.file_text:
                mode, text = target.file_text[path]
                return f"{mode}\n{text}"
            return "missing"
        if script.startswith("set -eu\nrm -f ") and "releases/" not in script:
            path = script.split("rm -f ")[1].split()[0]
            target.configs.pop(path, None)
            target.file_text.pop(path, None)
            return ""
        if "ln -s releases/" in script:
            release = script.split("ln -s releases/")[1].split()[0]
            target.current = release
            return ""
        if "ls -1" in script and "releases" in script:
            return "\n".join(reversed(list(target.releases))) + "\n"
        if script.startswith("set -eu\nrm -rf ") and "releases/" in script:
            release = script.split("releases/")[1].split()[0]
            target.releases.pop(release, None)
            return ""
        if script.startswith("set -eu\nrm -rf "):
            return ""
        if script.startswith("set -eu\nmkdir -p "):
            return ""
        if "rc-update add " in script:
            target.restarts.append("enable:" + script.split("rc-update add ")[1].split()[0])
            return ""
        if script == "export-auth":
            target.blobs["/var/lib/synth/auth.db"] = b"export-bytes"
            return "backup ok\n"
        if script == "import-auth":
            return "restore ok\n"
        if "rc-service " in script and script.rstrip().endswith(" stop"):
            target.restarts.append("stop:" + script.split("rc-service ")[1].split()[0])
            return ""
        if "rc-service " in script and script.rstrip().endswith(" start"):
            target.restarts.append("start:" + script.split("rc-service ")[1].split()[0])
            target.probe_down = False
            return ""
        if "rc-service " in script and "restart" in script:
            service = script.split("rc-service ")[1].split()[0]
            if service in target.fail_restart:
                raise TransportError(host.id, f"command exited 1: {service} failed to start")
            target.restarts.append(service)
            target.probe_down = False
            return ""
        if script == "probe-service":
            if target.probe_output is None or target.probe_down:
                raise TransportError(host.id, "command exited 1: probe refused")
            if target.healthy is not None and target.current != target.healthy:
                raise TransportError(host.id, "command exited 1: probe refused")
            return target.probe_output
        raise TransportError(host.id, f"unexpected script: {script[:80]!r}")


def make_plan(release, run, descriptor, observed_at=None, retain=2, mark_version=None):
    inventory = Inventory.load(ROOT)
    target = deploy.resolve_target("tansu", "disposable", "lisa", True, inventory)
    moment = observed_at or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return lifecycle.Plan(
        target=target,
        descriptor=descriptor,
        root="/opt/synth",
        run=run,
        services=("synth",),
        config=(deploy.ConfigFile(path="/etc/synth.env", content="PORT=8080\n"),),
        probe=deploy.Probe(command="probe-service", expect="ok", timeout=5),
        mark_version=mark_version,
        retain=retain,
        observed_at=moment,
    )


def desired_of(plan):
    return deploy.Desired(
        target=plan.target,
        root=plan.root,
        services=plan.services,
        config=plan.config,
        probe=plan.probe,
        retain=plan.retain,
    )


class LifecycleTest(unittest.TestCase):
    def setUp(self):
        self.work = self.enterContext(tempfile.TemporaryDirectory())
        self.state = Path(self.work) / "state"
        self.host = Host(
            id="proof", kind="external", managed=True, transport="local", init="openrc",
            elevate="none", tailnet=None, placement=None, provisioner_profile="server",
            provisioner_revision="d" * 40, ssh=None, ssh_config=None, ssh_host=None,
            port=None, key_reference=None, known_hosts_reference=None,
            host_key_alias=None, runner=None, jump=None,
        )

    def fixture(self, release=RELEASE, files=None):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        if files is None:
            files = [file_entry()]
        archive, digest, size = build_archive(directory, files)
        document = descriptor_document(release, digest, size, files)
        path = Path(directory) / "descriptor.json"
        path.write_text(json.dumps(document))
        descriptor = deploy.load_descriptor(path)
        return descriptor, archive

    def link_fixture(self, release=RELEASE, links=None):
        files = [file_entry()]
        if links is None:
            links = {"current-bin": "tansu"}
        files.extend(link_entry(path, target) for path, target in links.items())
        return self.fixture(release, files)

    def test_stale_observation_fails_before_contact(self):
        descriptor, archive = self.fixture()
        old = (datetime.now(timezone.utc) - timedelta(seconds=3600)).strftime("%Y-%m-%dT%H:%M:%SZ")
        plan = make_plan(RELEASE, "run-1", descriptor, observed_at=old)
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("stale", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_target_substitution_fails_before_contact(self):
        descriptor, archive = self.fixture()
        inventory = Inventory.load(ROOT)
        other = deploy.resolve_target("stats", "disposable", "lisa", True, inventory)
        plan = replace(make_plan(RELEASE, "run-1", descriptor), target=other)
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("does not match", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_tampered_archive_fails_before_contact(self):
        descriptor, archive = self.fixture()
        archive.write_bytes(b"tampered")
        plan = make_plan(RELEASE, "run-1", descriptor)
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("verification", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_lock_contention_fails(self):
        descriptor, archive = self.fixture()
        plan = make_plan(RELEASE, "run-1", descriptor)
        target = FakeTarget([file_entry()])
        target.lock = "other-run"
        transport = FakeTransport(target)
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("held by another run", receipt.errors[0])

    def test_container_kind_needs_a_backend(self):
        descriptor, archive = self.fixture()
        container = replace(descriptor, kind="container")
        plan = make_plan(RELEASE, "run-1", container)
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("container backend", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_first_deploy_and_no_op(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        emitted = []
        plan = make_plan(RELEASE, "run-1", descriptor, mark_version="v1")
        receipt = lifecycle.deploy(
            self.host, transport, plan, archive, self.state, emit=lambda i, v, m: emitted.append((i, v))
        )
        self.assertEqual(receipt.result, "deployed")
        self.assertIsNone(receipt.previous)
        self.assertEqual(receipt.restarted, ("synth",))
        self.assertEqual(receipt.marker, "recorded")
        self.assertEqual(target.current, RELEASE)
        self.assertIsNone(target.lock)
        rerun = replace(plan, run="run-2")
        again = lifecycle.deploy(
            self.host, transport, rerun, archive, self.state, emit=lambda i, v, m: emitted.append((i, v))
        )
        self.assertEqual(again.result, "no-op")
        self.assertEqual(again.restarted, ())
        self.assertEqual(len(emitted), 1)

    def test_no_op_new_run_does_not_rewrite_the_release(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        first = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(first.result, "deployed")
        self.assertEqual(target.release_extractions, [RELEASE])
        again = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-2", descriptor), archive, self.state)
        self.assertEqual(again.result, "no-op")
        self.assertEqual(again.restarted, ())
        self.assertEqual(target.release_extractions, [RELEASE])

    def test_stale_release_bytes_are_reinstalled(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        first = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(first.result, "deployed")
        target.releases[RELEASE] = [file_entry(digest="c" * 64)]
        again = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-2", descriptor), archive, self.state)
        self.assertEqual(again.result, "deployed")
        self.assertEqual(again.restarted, ("synth",))
        self.assertEqual(target.release_extractions, [RELEASE, RELEASE])

    def test_upgrade_rolls_back_on_failed_health(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        first = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(first.result, "deployed")
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))
        upgraded = deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n")
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.healthy = RELEASE
        plan2 = replace(make_plan(RELEASE2, "run-2", descriptor2), config=(upgraded,))
        receipt = lifecycle.deploy(self.host, transport, plan2, archive2, self.state)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(receipt.previous, RELEASE)
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))

    def test_linked_files_deploy_and_verify(self):
        descriptor, archive = self.link_fixture()
        target = FakeTarget([file_entry()])
        target.tree_links = {"current-bin": "tansu"}
        transport = FakeTransport(target)
        receipt = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(receipt.result, "deployed")
        self.assertEqual(target.release_links[RELEASE], {"current-bin": "tansu"})

    def test_substituted_link_fails_verification(self):
        descriptor, archive = self.link_fixture()
        target = FakeTarget([file_entry()])
        target.tree_links = {"current-bin": "other"}
        transport = FakeTransport(target)
        receipt = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("link current-bin" in error for error in receipt.errors))

    def test_drifted_service_is_recovered(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        first = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(first.result, "deployed")
        target.probe_down = True
        rerun = lifecycle.deploy(
            self.host, transport, make_plan(RELEASE, "run-2", descriptor), archive, self.state
        )
        self.assertEqual(rerun.result, "recovered")
        self.assertEqual(rerun.restarted, ("synth",))
        self.assertEqual(target.current, RELEASE)

    def test_export_records_a_digest(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor)
        spec = deploy.SnapshotSpec(command="export-auth", path="/var/lib/synth/auth.db", expect="backup", timeout=5)
        digest = lifecycle.export_snapshot(self.host, transport, plan, spec, self.state)
        self.assertEqual(digest, hashlib.sha256(b"export-bytes").hexdigest())
        self.assertIn("stop:synth", target.restarts)
        self.assertIn("start:synth", target.restarts)

    def test_import_rejects_a_substituted_snapshot(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor)
        spec = deploy.SnapshotSpec(command="export-auth", path="/var/lib/synth/auth.db", expect="backup", timeout=5)
        digest = lifecycle.export_snapshot(self.host, transport, plan, spec, self.state)
        target.blobs["/var/lib/synth/auth.db"] = b"tampered"
        restore = deploy.SnapshotSpec(command="import-auth", path="/var/lib/synth/auth.db", expect="restore", timeout=5)
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.import_snapshot(self.host, transport, plan, restore, digest, self.state)
        self.assertIn("does not match", str(context.exception))

    def test_import_restores_and_probes(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor)
        spec = deploy.SnapshotSpec(command="export-auth", path="/var/lib/synth/auth.db", expect="backup", timeout=5)
        digest = lifecycle.export_snapshot(self.host, transport, plan, spec, self.state)
        restore = deploy.SnapshotSpec(command="import-auth", path="/var/lib/synth/auth.db", expect="restore", timeout=5)
        lifecycle.import_snapshot(self.host, transport, plan, restore, digest, self.state)
        calls = " ".join(target.calls)
        self.assertIn("import-auth", calls)

    def test_snapshot_rejects_stale_observation(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        old = (datetime.now(timezone.utc) - timedelta(seconds=3600)).strftime("%Y-%m-%dT%H:%M:%SZ")
        plan = make_plan(RELEASE, "run-1", descriptor, observed_at=old)
        spec = deploy.SnapshotSpec(command="export-auth", path="/var/lib/synth/auth.db", expect="backup", timeout=5)
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.export_snapshot(self.host, FakeTransport(target), plan, spec, self.state)
        self.assertIn("stale", str(context.exception))
        self.assertEqual(target.calls, [])

    def test_first_install_failure_has_no_rollback(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        receipt = lifecycle.deploy(
            self.host, FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive, self.state
        )
        self.assertEqual(receipt.result, "failed")
        self.assertIsNone(receipt.previous)

    def test_rollback_to_missing_release_fails(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        first = lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        self.assertEqual(first.result, "deployed")
        plan = make_plan(RELEASE, "run-9", descriptor)
        receipt = lifecycle.rollback(
            self.host, transport, desired_of(plan), "f" * 12, self.state,
            run="run-9", observed_at=plan.observed_at,
        )
        self.assertEqual(receipt.result, "rollback-failed")

    def test_explicit_rollback(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        descriptor2, archive2 = self.fixture(RELEASE2)
        second = lifecycle.deploy(
            self.host, transport, make_plan(RELEASE2, "run-2", descriptor2), archive2, self.state
        )
        self.assertEqual(second.result, "deployed")
        plan = make_plan(RELEASE2, "run-3", descriptor2)
        receipt = lifecycle.rollback(
            self.host, transport, desired_of(plan), RELEASE, self.state,
            run="run-3", observed_at=plan.observed_at,
        )
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(target.current, RELEASE)

    def test_retention_keeps_current_and_previous(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        lifecycle.deploy(self.host, transport, make_plan(RELEASE, "run-1", descriptor), archive, self.state)
        for index, release in enumerate(["b" * 12, "c" * 12], start=2):
            files = [file_entry()]
            directory = self.enterContext(tempfile.TemporaryDirectory())
            staged, digest, size = build_archive(directory, ["tansu"])
            document = descriptor_document(release, digest, size, files)
            path = Path(directory) / "descriptor.json"
            path.write_text(json.dumps(document))
            next_descriptor = deploy.load_descriptor(path)
            receipt = lifecycle.deploy(
                self.host, transport, make_plan(release, f"run-{index}", next_descriptor),
                Path(directory) / "release.tar.gz", self.state,
            )
            self.assertEqual(receipt.result, "deployed")
        self.assertEqual(sorted(target.releases), ["b" * 12, "c" * 12])

    def test_retention_keeps_the_newest_releases(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        releases = ["b" * 12, "c" * 12, "d" * 12, "e" * 12, "f" * 12]
        for index, release in enumerate(releases, start=1):
            descriptor, archive = self.fixture(release)
            receipt = lifecycle.deploy(
                self.host,
                transport,
                make_plan(release, f"run-{index}", descriptor, retain=3),
                archive,
                self.state,
            )
            self.assertEqual(receipt.result, "deployed")
        self.assertEqual(sorted(target.releases), ["d" * 12, "e" * 12, "f" * 12])

    def test_marker_outage_then_retry(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor, mark_version="v1")

        def outage(ident, version, message):
            raise RuntimeError("telemetry down")

        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state, emit=outage)
        self.assertEqual(receipt.result, "deployed")
        self.assertEqual(receipt.marker, "pending")
        emitted = []
        status = lifecycle.sync_markers(self.state, plan.target.label, "v1", lambda i, v, m: emitted.append((i, v)))
        self.assertEqual(status, "recorded")
        status = lifecycle.sync_markers(self.state, plan.target.label, "v1", lambda i, v, m: emitted.append((i, v)))
        self.assertEqual(status, "recorded")
        self.assertEqual(len(emitted), 1)

    def test_crash_resumes_the_same_run(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.fail_restart.add("synth")
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor)
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        unpacks = [call for call in target.calls if "tar -xzf" in call and "/releases/" in call]
        self.assertEqual(len(unpacks), 1)
        target.fail_restart.clear()
        calls_before = len(target.calls)
        retry = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(retry.result, "deployed")
        resumed = target.calls[calls_before:]
        self.assertFalse(any("tar -xzf" in call and "/releases/" in call for call in resumed))

    def test_network_loss_then_retry(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.blackout = True
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor)
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        target.blackout = False
        retry = lifecycle.deploy(self.host, transport, replace(plan, run="run-2"), archive, self.state)
        self.assertEqual(retry.result, "deployed")

    def test_unsafe_root_is_refused(self):
        descriptor, archive = self.fixture()
        plan = replace(make_plan(RELEASE, "run-1", descriptor), root="/")
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("root", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_config_inside_the_release_root_is_refused(self):
        descriptor, archive = self.fixture()
        plan = make_plan(RELEASE, "run-1", descriptor)
        bad = replace(plan, config=(deploy.ConfigFile(path="/opt/synth/releases/x", content="y"),))
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = lifecycle.deploy(self.host, transport, bad, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("release root", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])


if __name__ == "__main__":
    unittest.main()
