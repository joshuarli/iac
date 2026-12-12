import hashlib
import io
import json
import tarfile
import tempfile
import unittest
from datetime import datetime, timezone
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
    from tools.iac.ownership import tree_sha256

    files = [
        deploy.DescriptorFile(
            path=entry["path"], mode=entry["mode"], sha256=entry["sha256"], bytes=entry["bytes"]
        )
        for entry in entries
    ]
    return tree_sha256(tuple(files))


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
        self.blobs = {}
        self.calls = []
        self.activations = 0
        self.plan = None
        self.after = None
        self.image_present = True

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
        if "deploy/lock" in script and "rmdir" in script:
            if target.lock is not None and f"'{target.lock}'" in script:
                target.lock = None
            return ""
        if "mkdir" in script and "deploy/lock" in script:
            run = script.split("printf '%s' '")[1].split("'")[0]
            if target.lock is not None and target.lock != run:
                raise TransportError(host.id, "command exited 3: held by other")
            target.lock = run
            return "locked\n"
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
            if target.activation == "deploy":
                target.make(target.plan.descriptor.release, "02")
                return ""
            if target.activation == "noop":
                return ""
            if target.activation == "fail-restore":
                raise TransportError(host.id, "command exited 1: candidate failed")
            if target.activation == "fail-lost":
                target.container = None
                raise TransportError(host.id, "command exited 1: candidate failed")
            raise AssertionError(target.activation)
        if script.startswith("set -eu\nrm -rf "):
            return ""
        if script.startswith("set -eu\nmkdir -p "):
            return ""
        if "curl -fsS" in script:
            if target.probe_output is None:
                raise TransportError(host.id, "command exited 1: probe refused")
            return target.probe_output + "\n"
        raise TransportError(host.id, f"unexpected script: {script[:100]!r}")


def plan_for(descriptor, run="run-1", **overrides):
    inventory = Inventory.load(ROOT)
    target = deploy.resolve_target("discover", "iac-preview", "lisa", True, inventory)
    moment = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    values = dict(
        target=target,
        descriptor=descriptor,
        run=run,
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
        ),
        release_field="release",
        observed_at=moment,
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
        target.probe_output = json.dumps({"ok": True, "release": plan.descriptor.release}, separators=(",", ":"))
        return target

    def test_first_deploy(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        receipt = lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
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
        first = lifecycle.deploy_container(self.host, transport, plan, archive, self.state)
        self.assertEqual(first.result, "deployed")
        started = target.container["State"]["StartedAt"]
        target.activation = "noop"
        again = lifecycle.deploy_container(self.host, transport, plan_for(descriptor, run="run-2"), archive, self.state)
        self.assertEqual(again.result, "no-op")
        self.assertEqual(again.restarted, ())
        self.assertEqual(target.container["State"]["StartedAt"], started)
        self.assertEqual(target.activations, 2)

    def test_failure_that_restores_the_previous_container(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        plan_a = plan_for(descriptor_a)
        target = self.target(plan_a)
        transport = FakeContainerTransport(target)
        lifecycle.deploy_container(self.host, transport, plan_a, archive_a, self.state)
        before = target.container["Id"]
        descriptor_b, archive_b = self.fixture(RELEASE2)
        target.activation = "fail-restore"
        receipt = lifecycle.deploy_container(
            self.host, transport, plan_for(descriptor_b, run="run-2"), archive_b, self.state
        )
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(target.container["Id"], before)

    def test_failure_that_loses_the_previous_container(self):
        descriptor_a, archive_a = self.fixture(RELEASE)
        plan_a = plan_for(descriptor_a)
        target = self.target(plan_a)
        transport = FakeContainerTransport(target)
        lifecycle.deploy_container(self.host, transport, plan_a, archive_a, self.state)
        descriptor_b, archive_b = self.fixture(RELEASE2)
        target.activation = "fail-lost"
        receipt = lifecycle.deploy_container(
            self.host, transport, plan_for(descriptor_b, run="run-2"), archive_b, self.state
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
        receipt = lifecycle.deploy_container(self.host, transport, plan, archive, self.state)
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
        receipt = lifecycle.deploy_container(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("/state" in error for error in receipt.errors))

    def test_probe_release_mismatch_fails(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.probe_output = json.dumps({"ok": True, "release": RELEASE2}, separators=(",", ":"))
        receipt = lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("does not match release" in error for error in receipt.errors))

    def test_missing_image_fails_before_activation(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.image_present = False
        receipt = lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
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
        lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
        self.assertTrue(any(script.startswith("sh ") and target.image_id() in script for script in target.calls))

    def test_corrupted_tree_fails_before_activation(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.corrupt_tree = True
        receipt = lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertEqual(target.activations, 0)

    def test_lock_contention_fails(self):
        descriptor, archive = self.fixture()
        plan = plan_for(descriptor)
        target = self.target(plan)
        target.lock = "other-run"
        receipt = lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("held by another run", receipt.errors[0])

    def test_descriptor_environment_mismatch_fails_before_contact(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        descriptor, archive = descriptor_for(directory, RELEASE, [file_entry()], environment="production")
        plan = plan_for(descriptor)
        target = self.target(plan)
        receipt = lifecycle.deploy_container(self.host, FakeContainerTransport(target), plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("does not match", receipt.errors[0])
        self.assertEqual(target.calls, [])


if __name__ == "__main__":
    unittest.main()
