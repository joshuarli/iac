import hashlib
import io
import json
import shlex
import tarfile
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path

from tools.iac import deploy, lifecycle
from tools.iac.inventory import Host, Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
RELEASE = "d" * 12
RELEASE2 = "e" * 12
IMAGE = "registry.example.com/app@sha256:" + "a" * 64
USER = "65532:65532"


def file_entry(path="activate.mjs", mode="0755", digest="b" * 64, nbytes=8):
    return {"path": path, "mode": mode, "sha256": digest, "bytes": nbytes}


def tree_digest(entries):
    files = [
        deploy.DescriptorFile(
            path=entry["path"], mode=entry["mode"], sha256=entry["sha256"], bytes=entry["bytes"]
        )
        for entry in entries
    ]
    return deploy.tree_sha256(tuple(files))


def build_archive(directory, files):
    path = Path(directory) / "release.tar.gz"
    with tarfile.open(path, "w:gz") as archive:
        for item in files:
            info = tarfile.TarInfo(item["path"])
            info.size = 8
            info.mode = 0o755
            archive.addfile(info, io.BytesIO(b"x" * 8))
    raw = path.read_bytes()
    return path, hashlib.sha256(raw).hexdigest(), len(raw)


def descriptor_for(directory, release, files, environment="iac-preview"):
    archive, digest, size = build_archive(directory, files)
    document = {
        "schema": 2,
        "workload": "discover",
        "environment": environment,
        "kind": "container",
        "source_revision": release + "a" * 28,
        "release": release,
        "archive": {"path": "release.tar.gz", "sha256": digest, "bytes": size},
        "tree_sha256": tree_digest(files),
        "files": files,
        "entry": {"image": IMAGE, "user": USER},
        "values": {"vars": {}, "secrets": []},
        "built_at": "2026-12-12T00:00:00Z",
    }
    path = Path(directory) / "artifact.json"
    path.write_text(json.dumps(document))
    return deploy.load_descriptor(path), archive


class FakeContainerTarget:
    def __init__(self):
        self.container = None
        self.activation = "deploy"
        self.probe_output = None
        self.corrupt_tree = False
        self.lock = None
        self.owner: str | None = None
        self.state_files: dict[str, str] = {}
        self.blobs = {}
        self.calls = []
        self.activations = 0
        self.plan = None
        self.after = None
        self.image_present = True
        self.release = None
        self.probe_override = None
        self.retained = []
        self.fail_activation_for: set[str] = set()

    def image_id(self):
        return "sha256:" + IMAGE.partition("@sha256:")[2]

    def make(self, release, serial):
        plan = self.plan
        document = {
            "Name": "/" + plan.container,
            "Id": "id-" + serial,
            "Image": self.image_id(),
            "Config": {"User": USER},
            "State": {"Running": True, "StartedAt": "2026-12-12T00:00:" + serial + "Z"},
            "Mounts": [
                {"Destination": destination, "Source": "/src" + destination, "Type": "bind"}
                for destination in plan.mounts
            ],
            "NetworkSettings": {
                "Ports": {"8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(plan.port)}]}
            },
        }
        self.container = document
        self.release = release


class FakeContainerTransport(Transport):
    def __init__(self, target):
        super().__init__({})
        self.target = target

    def run(self, host, script, *, timeout=120, stdin=None):
        if "/deploy/state" in script:
            if not script.startswith("set -eu\nrm -rf "):
                return CommandResult(stdout=self.state_script(script, stdin), stderr="")
            self.state_script(script, stdin)
        self.target.calls.append(script)
        return CommandResult(stdout=self.handle(host, script), stderr="")

    def state_script(self, script, stdin):
        files = self.target.state_files
        if "cat > " in script and stdin is not None:
            path = script.split("cat > ")[1].split()[0].removesuffix(".new")
            files[path] = stdin
            return ""
        if "for f in journal.json" in script:
            directory = script.split("cd ")[1].split()[0]
            lines = []
            for path, text in sorted(files.items()):
                name = path.removeprefix(directory + "/")
                if path.startswith(directory + "/") and (name in ("journal.json", "activations.json") or (name.startswith("releases/") and name.endswith(".json"))):
                    lines.append(f"{name} {text.rstrip()}")
            return "\n".join(lines) + ("\n" if lines else "")
        if "cp " in script and "mkdir -p" in script:
            source, destination = shlex.split(script.split("cp ")[1].split("\n")[0])
            files[destination.removesuffix(".new")] = self.target.blobs.get(source, b"")
            return ""
        if script.startswith("set -eu\nrm -rf "):
            for path in shlex.split(script.split("rm -rf ", 1)[1]):
                for known in list(files):
                    if known == path or known.startswith(path + "/"):
                        del files[known]
        return ""

    def upload(self, host, source, destination, *, timeout=120):
        self.target.calls.append(f"upload {destination}")
        self.target.blobs[destination] = source.read_bytes()
        return CommandResult(stdout="", stderr="")

    def handle(self, host, script):
        target = self.target
        fail = TransportError(host.id, "injected network loss")
        if "deploy/lock" in script and "rmdir" in script:
            if target.lock is not None and f"'{target.lock}'" in script:
                target.lock = None
            return ""
        if "mkdir" in script and "deploy/lock" in script:
            run = script.split("printf '%s' '")[1].split("'")[0]
            owner = shlex.split(script.split("lock/run\n  printf '%s' ")[1].split(" > ")[0])[0]
            if target.lock is not None and target.lock != run:
                raise TransportError(host.id, "command exited 3: held by other")
            if target.lock == run:
                return "resumed\n" + (target.owner or "")
            target.lock, target.owner = run, owner
            return "locked\n"
        if "deploy/lock/owner" in script and script.startswith("set -eu\nprintf "):
            target.owner = shlex.split(script.split("printf '%s' ")[1].split(" > ")[0])[0]
            return ""
        if "docker image inspect" in script:
            return target.image_id() + "\n" if target.image_present else "absent\n"
        if "docker inspect" in script:
            if target.container is None:
                return "absent\n"
            return json.dumps([target.container]) + "\n"
        if "while read -r kind a b c" in script:
            if target.corrupt_tree:
                raise TransportError(host.id, "command exited 4: digest activate.mjs")
            return "verified\n"
        if "tar -xf" in script:
            return ""
        if "sha256sum <" in script:
            path = script.split("sha256sum <")[1].split()[0]
            if path == '"$target"':
                return "stub\n"
            return hashlib.sha256(target.blobs[path]).hexdigest() + "\n"
        if "wc -c <" in script:
            path = script.split("wc -c <")[1].split()[0]
            return f"{len(target.blobs[path])}\n"
        if "activate.mjs" in script:
            target.activations += 1
            release = script.split()[3]
            if release in target.fail_activation_for:
                raise TransportError(host.id, "command exited 1: activator refused")
            if target.activation == "deploy":
                target.make(release, f"{target.activations + 1:02d}")
                return ""
            if target.activation == "noop":
                return ""
            if target.activation == "fail-restore":
                raise TransportError(host.id, "command exited 1: candidate failed")
            if target.activation == "fail-lost":
                target.container = None
                raise TransportError(host.id, "command exited 1: candidate failed")
            raise AssertionError(target.activation)
        if "if [ -d " in script and "/releases/" in script:
            name = script.split("/releases/")[1].split()[0].rstrip("]").strip()
            return "present\n" if name in target.retained else "absent\n"
        if "/releases\nrm -rf " in script and "\nmv " in script:
            target.retained.append(script.rsplit("/", 1)[1].strip())
            return ""
        if "ls -1t " in script:
            return "\n".join(reversed(target.retained)) + "\n"
        if script.startswith("set -eu\nrm -rf ") and "/releases/" in script:
            name = script.split("/releases/")[1].split()[0]
            target.retained = [item for item in target.retained if item != name]
            return ""
        if script.startswith("set -eu\nrm -rf "):
            return ""
        if script.startswith("set -eu\nmkdir -p "):
            return ""
        if "curl -fsS" in script:
            if target.probe_override is not None:
                return target.probe_override + "\n"
            if target.probe_output is None or target.container is None:
                raise TransportError(host.id, "command exited 1: probe refused")
            return json.dumps({"ok": True, "release": target.release}, separators=(",", ":")) + "\n"
        raise TransportError(host.id, f"unexpected script: {script[:100]!r}")


def plan_for(descriptor, run="run-1", **overrides):
    inventory = Inventory.load(ROOT)
    target = deploy.resolve_target("discover", "iac-preview", "lisa", True, inventory)
    values = dict(
        target=target,
        descriptor=descriptor,
        run=run,
        observed=lifecycle.ContainerObserved(id=None, started_at=None, image_id=None),
        mode="iac-preview",
        container="discover-iac-preview-workerd",
        port=18466,
        health_host="hq-iac-preview.17166969.xyz",
        install_root="/home/josh/.work/discover-iac-preview",
        staging_root="/home/josh/.cache/discover-iac-preview",
        activator=("node", "{stage}/activate.mjs", "{mode}", "{release}", "{stage}"),
        mounts=("/app", "/app/wrangler.json", "/state", "/etc/ssl/certs/ca-certificates.crt"),
        probe=deploy.Probe(
            command="curl -fsS -H 'Host: hq-iac-preview.17166969.xyz' http://127.0.0.1:18466/healthz",
            expect='"ok":true',
            timeout=10,
            release_field="release",
        ),
    )
    values.update(overrides)
    return lifecycle.ContainerPlan(**values)


class ContainerDeployTest(unittest.TestCase):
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

    def fixture(self, release=RELEASE):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        return descriptor_for(directory, release, [file_entry()])

    def target(self, plan):
        target = FakeContainerTarget()
        target.plan = plan
        target.probe_output = "live"
        return target

    def bind(self, transport, plan):
        container = transport.target.container
        if container is None:
            observed = lifecycle.ContainerObserved(id=None, started_at=None, image_id=None)
        else:
            observed = lifecycle.ContainerObserved(
                id=container["Id"], started_at=container["State"]["StartedAt"], image_id=container["Image"]
            )
        return replace(plan, observed=observed)

    def deploy(self, transport, plan, archive, emit=None):
        return lifecycle.deploy_container(self.host, transport, self.bind(transport, plan), archive, self.state, emit=emit)

    def test_first_deploy(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        receipt = self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertEqual(receipt.result, "deployed")
        self.assertEqual(receipt.restarted, ("discover-iac-preview-workerd",))
        self.assertEqual(target.container["Config"]["User"], USER)
        self.assertIsNone(target.lock)
        self.assertEqual(target.activations, 1)

    def test_same_release_is_a_no_op(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = FakeContainerTransport(target)
        first = self.deploy(transport, plan, archive)
        self.assertEqual(first.result, "deployed")
        started = target.container["State"]["StartedAt"]
        target.activation = "noop"
        again = self.deploy(transport, plan_for(descriptor, run="run-2"), archive)
        self.assertEqual(again.result, "no-op")
        self.assertEqual(again.restarted, ())
        self.assertEqual(target.container["State"]["StartedAt"], started)
        self.assertEqual(target.activations, 2)

    def test_redeploying_a_release_id_with_other_bytes_is_refused(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = FakeContainerTransport(target)
        self.assertEqual(self.deploy(transport, plan, archive).result, "deployed")
        directory = self.enterContext(tempfile.TemporaryDirectory())
        other, other_archive = descriptor_for(directory, RELEASE, [file_entry(digest="c" * 64)])
        calls = len(target.calls)
        receipt = self.deploy(transport, plan_for(other, run="run-2"), other_archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("already retained from a different tree, image or user", receipt.errors[0])
        self.assertEqual(target.activations, 1)
        self.assertFalse(any(call.startswith("upload") for call in target.calls[calls:]))
        self.assertEqual(target.retained, [RELEASE])
        record = lifecycle.Store(self.state, plan.target.label).release(RELEASE)
        self.assertEqual(record["tree_sha256"], descriptor.tree_sha256)

    def test_redeploying_a_release_id_with_another_image_is_refused(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = FakeContainerTransport(target)
        self.assertEqual(self.deploy(transport, plan, archive).result, "deployed")
        rebuilt = replace(descriptor, image="registry.example.com/app@sha256:" + "f" * 64)
        receipt = self.deploy(transport, plan_for(rebuilt, run="run-2"), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("already retained from a different tree, image or user", receipt.errors[0])
        self.assertEqual(target.activations, 1)

    def test_identical_redeploy_keeps_the_retained_stage(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = FakeContainerTransport(target)
        self.assertEqual(self.deploy(transport, plan, archive).result, "deployed")
        target.activation = "noop"
        calls = len(target.calls)
        self.assertEqual(self.deploy(transport, plan_for(descriptor, run="run-2"), archive).result, "no-op")
        self.assertFalse(any("\nmv " in call for call in target.calls[calls:]))
        self.assertTrue(any(call == "set -eu\nrm -rf /home/josh/.cache/discover-iac-preview/run-2/stage\n" for call in target.calls[calls:]))
        self.assertEqual(target.retained, [RELEASE])

    def test_a_controller_with_a_stale_journal_does_not_revert_a_later_deploy(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        plan_a = plan_for(descriptor_a)
        target = self.target(plan_a)
        transport = FakeContainerTransport(target)
        self.assertEqual(self.deploy(transport, plan_a, archive_a).result, "deployed")
        descriptor_b, archive_b = self.fixture(RELEASE2)
        handle = transport.handle

        def interrupted(host, script):
            if "activate.mjs" in script:
                raise KeyboardInterrupt
            return handle(host, script)

        transport.handle = interrupted
        with self.assertRaises(KeyboardInterrupt):
            self.deploy(transport, plan_for(descriptor_b, run="run-2"), archive_b)
        transport.handle = handle
        other = Path(self.work) / "other-controller"
        newest = "c" * 12
        descriptor_c, archive_c = self.fixture(newest)
        later = lifecycle.deploy_container(
            self.host, transport, self.bind(transport, plan_for(descriptor_c, run="run-3")), archive_c, other
        )
        self.assertEqual(later.result, "deployed", later.errors)
        self.assertEqual(json.loads((other / "discover_iac-preview_lisa.run-2.receipt").read_text())["result"], "rolled-back")
        activations = target.activations
        self.assertIsNone(lifecycle.settle(self.host, transport, deploy.ContainerDesired(
            target=plan_a.target, mode=plan_a.mode, container=plan_a.container, port=plan_a.port,
            health_host=plan_a.health_host, install_root=plan_a.install_root, staging_root=plan_a.staging_root,
            activator=plan_a.activator, mounts=plan_a.mounts, probe=plan_a.probe,
        ), self.state))
        self.assertEqual(target.activations, activations)
        self.assertEqual(target.release, newest)
        self.assertEqual(lifecycle.Store(self.state, later.target).journal()["run"], "run-3")

    def test_failure_that_restores_the_previous_container(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        plan_a = plan_for(descriptor_a)
        target = self.target(plan_a)
        transport = FakeContainerTransport(target)
        self.deploy(transport, plan_a, archive_a)
        before = target.container["Id"]
        descriptor_b, archive_b = self.fixture(RELEASE2)
        target.activation = "fail-restore"
        receipt = self.deploy(transport, plan_for(descriptor_b, run="run-2"), archive_b, self.state
        )
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(target.container["Id"], before)

    def test_failure_that_loses_the_previous_container(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        plan_a = plan_for(descriptor_a)
        target = self.target(plan_a)
        transport = FakeContainerTransport(target)
        self.deploy(transport, plan_a, archive_a)
        descriptor_b, archive_b = self.fixture(RELEASE2)
        target.activation = "fail-lost"
        receipt = self.deploy(transport, plan_for(descriptor_b, run="run-2"), archive_b, self.state
        )
        self.assertEqual(receipt.result, "rollback-failed")
        self.assertIsNone(target.container)

    def test_wrong_image_after_activation_fails(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = FakeContainerTransport(target)
        original = target.make

        def make(release, serial):
            original(release, serial)
            target.container["Image"] = "sha256:" + "c" * 64

        target.make = make
        receipt = self.deploy(transport, plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("image" in error for error in receipt.errors))

    def test_missing_mount_after_activation_fails(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = FakeContainerTransport(target)
        original = target.make

        def make(release, serial):
            original(release, serial)
            target.container["Mounts"] = [item for item in target.container["Mounts"] if item["Destination"] != "/state"]

        target.make = make
        receipt = self.deploy(transport, plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("/state" in error for error in receipt.errors))

    def test_probe_release_mismatch_fails(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.probe_override = json.dumps({"ok": True, "release": RELEASE2}, separators=(",", ":"))
        receipt = self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any(f"not release {RELEASE}" in error for error in receipt.errors))

    def test_missing_image_fails_before_activation(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.image_present = False
        receipt = self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("absent" in error for error in receipt.errors))
        self.assertEqual(target.activations, 0)

    def test_activator_receives_the_target_image_id(self):
        descriptor, archive = self.fixture()
        plan = plan_for(
            descriptor,
            activator=("sh", "{stage}/activate.sh", "{release}", "{image_id}"),
        )
        target = self.target(plan)
        self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertTrue(any(script.startswith("sh ") and target.image_id() in script for script in target.calls))

    def test_corrupted_tree_fails_before_activation(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.corrupt_tree = True
        receipt = self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertEqual(target.activations, 0)

    def test_lock_contention_fails(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.lock = "other-run"
        receipt = self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("held by another run", receipt.errors[0])

    def test_descriptor_environment_mismatch_fails_before_contact(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        descriptor, archive = descriptor_for(directory, RELEASE, [file_entry()], environment="production")
        plan = plan_for(descriptor)
        target = self.target(plan)
        receipt = self.deploy(FakeContainerTransport(target), plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("does not match", receipt.errors[0])
        self.assertEqual(target.calls, [])

    def test_failed_verification_reactivates_the_previous_release(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        target = self.target(plan_for(descriptor_a))
        transport = FakeContainerTransport(target)
        self.assertEqual(self.deploy(transport, plan_for(descriptor_a), archive_a).result, "deployed")
        descriptor_b, archive_b = self.fixture(RELEASE2)
        original = target.make

        def make(release, serial):
            original(release, serial)
            if release == RELEASE2:
                target.container["Mounts"] = []

        target.make = make
        receipt = self.deploy(transport, plan_for(descriptor_b, run="run-2"), archive_b)
        self.assertEqual(receipt.result, "rolled-back", receipt.errors)
        self.assertEqual(receipt.previous, RELEASE)
        self.assertEqual(target.release, RELEASE)
        self.assertTrue(any("mount /state is absent" in error for error in receipt.errors))

    def test_failed_verification_without_a_record_reports_rollback_failed(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        target = self.target(plan_for(descriptor_a))
        target.make(RELEASE, "01")
        transport = FakeContainerTransport(target)
        descriptor_b, archive_b = self.fixture(RELEASE2)
        original = target.make

        def make(release, serial):
            original(release, serial)
            target.container["Mounts"] = []

        target.make = make
        receipt = self.deploy(transport, plan_for(descriptor_b), archive_b)
        self.assertEqual(receipt.result, "rollback-failed")
        self.assertTrue(any("no verified record" in error for error in receipt.errors))

    def test_explicit_rollback_reactivates_a_retained_release(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        target = self.target(plan_for(descriptor_a))
        transport = FakeContainerTransport(target)

        def outage(marker):
            raise RuntimeError("telemetry down")

        self.deploy(transport, plan_for(descriptor_a), archive_a, emit=outage)
        descriptor_b, archive_b = self.fixture(RELEASE2)
        self.assertEqual(self.deploy(transport, plan_for(descriptor_b, run="run-2"), archive_b, emit=outage).result, "deployed")
        plan = self.bind(transport, plan_for(descriptor_b, run="run-3"))
        desired = deploy.ContainerDesired(
            target=plan.target, mode=plan.mode, container=plan.container, port=plan.port,
            health_host=plan.health_host, install_root=plan.install_root, staging_root=plan.staging_root,
            activator=plan.activator, mounts=plan.mounts, probe=plan.probe,
        )
        emitted = []
        receipt = lifecycle.rollback_container(
            self.host, transport, desired, self.state, run="run-3", observed=plan.observed,
            emit=lambda m: emitted.append((m.id, m.version)),
        )
        self.assertEqual(receipt.result, "rolled-back", receipt.errors)
        self.assertEqual(receipt.release, RELEASE)
        self.assertEqual(target.release, RELEASE)
        self.assertEqual([ident.rsplit(":", 1)[1] for ident, _ in emitted], ["run-1", "run-2", "run-3"])

    def test_a_reverted_explicit_rollback_is_failed(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        target = self.target(plan_for(descriptor_a))
        transport = FakeContainerTransport(target)
        self.deploy(transport, plan_for(descriptor_a), archive_a)
        descriptor_b, archive_b = self.fixture(RELEASE2)
        self.assertEqual(self.deploy(transport, plan_for(descriptor_b, run="run-2"), archive_b).result, "deployed")
        plan = self.bind(transport, plan_for(descriptor_b, run="run-3"))
        desired = deploy.ContainerDesired(
            target=plan.target, mode=plan.mode, container=plan.container, port=plan.port,
            health_host=plan.health_host, install_root=plan.install_root, staging_root=plan.staging_root,
            activator=plan.activator, mounts=plan.mounts, probe=plan.probe,
        )
        target.fail_activation_for.add(RELEASE)
        receipt = lifecycle.rollback_container(
            self.host, transport, desired, self.state, run="run-3", observed=plan.observed
        )
        self.assertEqual(receipt.result, "failed", receipt.errors)
        self.assertTrue(any("activation failed" in error for error in receipt.errors))
        self.assertEqual(target.release, RELEASE2)

    def backup_desired(self, plan):
        return deploy.ContainerDesired(
            target=plan.target, mode=plan.mode, container=plan.container, port=plan.port,
            health_host=plan.health_host, install_root=plan.install_root, staging_root=plan.staging_root,
            activator=plan.activator, mounts=plan.mounts, probe=plan.probe,
            backup=deploy.Backup(path="/state/app.db", export="export-state", restore="import-state", timeout=5),
        )

    def stored_backup(self, label):
        data = b"saved-state"
        digest = hashlib.sha256(data).hexdigest()
        directory = self.state / "backups" / lifecycle.Store(self.state, label).name
        directory.mkdir(parents=True)
        (directory / digest).write_bytes(data)
        return digest

    def restore_transport(self, target):
        transport = FakeContainerTransport(target)
        handle = transport.handle

        def restoring(host, script):
            if script.startswith("set -eu\nchmod 600 "):
                return ""
            if script.startswith("set -eu\nmv -f "):
                target.blobs["/state/app.db"] = target.blobs.pop(script.split()[-2])
                return ""
            if script == "import-state":
                target.probe_output = "live"
                return ""
            return handle(host, script)

        transport.handle = restoring
        return transport

    def test_restore_of_an_unhealthy_container_uses_the_engines_record_of_the_live_release(self):
        descriptor, archive = self.fixture(RELEASE)
        plan = plan_for(descriptor)
        target = self.target(plan)
        transport = self.restore_transport(target)
        self.assertEqual(self.deploy(transport, plan, archive).result, "deployed")
        digest = self.stored_backup(plan.target.label)
        target.probe_output = None
        bound = self.bind(transport, plan)
        released = lifecycle.restore(
            self.host, transport, self.backup_desired(plan), self.state, run="run-r", observed=bound.observed, digest=digest
        )
        self.assertEqual(released, RELEASE)
        self.assertEqual(target.blobs["/state/app.db"], b"saved-state")
        self.assertIsNone(target.lock)

    def test_restore_of_an_unhealthy_container_with_no_record_is_refused(self):
        descriptor, _ = self.fixture(RELEASE)
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.make(RELEASE, "01")
        target.probe_output = None
        transport = self.restore_transport(target)
        digest = self.stored_backup(plan.target.label)
        bound = self.bind(transport, plan)
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.restore(
                self.host, transport, self.backup_desired(plan), self.state, run="run-r", observed=bound.observed, digest=digest
            )
        self.assertIn("no live release", str(context.exception))
        self.assertNotIn("import-state", target.calls)
        self.assertIsNone(target.lock)

    def test_changed_observation_fails_before_staging(self):
        descriptor, archive = self.fixture()
        target = self.target(plan_for(descriptor))
        target.make(RELEASE2, "01")
        receipt = lifecycle.deploy_container(
            self.host, FakeContainerTransport(target), plan_for(descriptor), archive, self.state
        )
        self.assertEqual(receipt.result, "failed")
        self.assertIn("observed state changed", receipt.errors[0])
        self.assertFalse(any(call.startswith("upload") for call in target.calls))
        self.assertEqual(target.activations, 0)

    def test_retention_keeps_current_and_previous_stages(self):
        target = None
        transport = None
        for index, release in enumerate(["a" * 12, "b" * 12, "c" * 12], start=1):
            descriptor, archive = self.fixture(release)
            if target is None:
                target = self.target(plan_for(descriptor))
                transport = FakeContainerTransport(target)
            self.assertEqual(self.deploy(transport, plan_for(descriptor, run=f"run-{index}"), archive).result, "deployed")
        self.assertEqual(sorted(target.retained), ["b" * 12, "c" * 12])


if __name__ == "__main__":
    unittest.main()
