import hashlib
import io
import json
import os
import shlex
import tarfile
import tempfile
import types
import unittest
from dataclasses import replace
from pathlib import Path
from unittest import mock

from tools.iac import ownership
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
RECORD = "discover/iac-preview"
RELEASE = "7ed4cb2b9d35"
REVISION = RELEASE + "a" * 28
SECRET = "1f" * 32


def build_artifact(
    directory: Path,
    deployment: ownership.Deployment,
    *,
    release: str = RELEASE,
    revision: str = REVISION,
    symlink: bool = False,
) -> tuple[Path, ownership.Artifact]:
    stage = directory / "stage"
    files = {
        "activate.mjs": (b"// activate\n", 0o644),
        "serve-config.mjs": (b"// serve config\n", 0o644),
        "worker/bundle/index.js": (b"export default {};\n", 0o644),
        "worker/assets/asset.txt": (b"asset\n", 0o644),
        "ca-certificates.crt": (b"fake ca bundle\n", 0o644),
        "workerd": (b"\x7fELF fake runtime\n", 0o755),
    }
    descriptor = {
        "name": "discover-preview",
        "main": "./worker/bundle/index.js",
        "no_bundle": True,
        "compatibility_date": "2026-10-30",
        "compatibility_flags": ["nodejs_compat"],
        "durable_objects": {"bindings": [{"class_name": "ResearchSpace", "name": "RESEARCH_SPACE"}]},
        "migrations": [{"new_sqlite_classes": ["ResearchSpace"], "tag": "v1"}],
        "r2_buckets": [{"binding": "ARTIFACTS", "bucket_name": "discover-preview-artifacts"}],
        "assets": {"binding": "ASSETS", "directory": "./worker/assets", "run_worker_first": True},
        "vars": {
            "AUTH_ADAPTER": "tailnet",
            "RUNTIME": "workerd",
            "RELEASE": release,
            "ENVIRONMENT": "preview",
            "SPACE_NAME": "iac-preview",
            "HQ_HOST": deployment.health_host,
            "RESEARCH_HOST": "127.0.0.1",
            "HQ_ADMIN_HOST": "hq-iac-preview-admin.17166969.xyz",
            "GATEWAY_SECRET": SECRET,
            "OPERATOR_BOOTSTRAP_SHA256": "2e" * 32,
        },
    }
    files["wrangler.json"] = (json.dumps(descriptor).encode(), 0o644)

    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode="w") as tar:
        for name in sorted(files):
            data, mode = files[name]
            info = tarfile.TarInfo("./" + name)
            info.size = len(data)
            info.mode = mode
            info.mtime = 0
            tar.addfile(info, io.BytesIO(data))
        if symlink:
            info = tarfile.TarInfo("./worker/link")
            info.type = tarfile.SYMTYPE
            info.linkname = "/etc/passwd"
            tar.addfile(info)
    payload = archive.getvalue()
    archive_path = directory / "release.tar"
    archive_path.write_bytes(payload)

    manifest = tuple(
        ownership.ArtifactFile(
            path=name,
            mode=f"{mode:04o}",
            sha256=hashlib.sha256(data).hexdigest(),
            bytes=len(data),
        )
        for name, (data, mode) in sorted(files.items())
    )
    document = {
        "schema": 1,
        "scope": deployment.scope,
        "mode": deployment.mode,
        "host": deployment.host,
        "container": deployment.container,
        "port": deployment.port,
        "root": deployment.installed_root,
        "source_revision": revision,
        "release": release,
        "artifact": {
            "path": "release.tar",
            "sha256": hashlib.sha256(payload).hexdigest(),
            "bytes": len(payload),
        },
        "tree_sha256": ownership.tree_sha256(manifest),
        "files": [
            {"path": item.path, "mode": item.mode, "sha256": item.sha256, "bytes": item.bytes}
            for item in manifest
        ],
        "worker_prefix": "worker",
        "activator_sha256": hashlib.sha256(files["activate.mjs"][0]).hexdigest(),
        "descriptor_sha256": hashlib.sha256(files["wrangler.json"][0]).hexdigest(),
        "runtime_sha256": hashlib.sha256(files["workerd"][0]).hexdigest(),
        "environment": {
            "vars": {
                name: value
                for name, value in descriptor["vars"].items()
                if name not in {"GATEWAY_SECRET", "OPERATOR_BOOTSTRAP_SHA256"}
            },
            "secrets": ["GATEWAY_SECRET", "OPERATOR_BOOTSTRAP_SHA256"],
        },
        "built_at": "2026-11-30T12:00:00.000Z",
    }
    descriptor_path = directory / "artifact.json"
    descriptor_path.write_text(json.dumps(document), encoding="utf-8")
    return descriptor_path, ownership.load_artifact(descriptor_path, deployment)


def edit_descriptor(path: Path, mutate) -> None:
    document = json.loads(path.read_text(encoding="utf-8"))
    mutate(document)
    path.write_text(json.dumps(document), encoding="utf-8")


def container_document(
    deployment: ownership.Deployment,
    release: str,
    *,
    running: bool = True,
    image: str | None = None,
    user: str | None = None,
    label: str | None = None,
    mounts: list[dict[str, object]] | None = None,
    ports: dict[str, list[dict[str, str]]] | None = None,
    started_at: str = "2026-11-30T12:00:00Z",
) -> dict[str, object]:
    if mounts is None:
        mounts = [
            {"Destination": "/app", "Source": deployment.release_path(release), "RW": False},
            {"Destination": "/state", "Source": deployment.state_root, "RW": True},
            {"Destination": "/app/wrangler.json", "Source": deployment.config_path(release), "RW": False},
            {"Destination": "/etc/ssl/certs/ca-certificates.crt", "Source": f"{deployment.config_root}/ca-certificates.crt", "RW": False},
            {"Destination": "/tmp", "Source": "", "RW": True},
        ]
    if ports is None:
        ports = {"8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(deployment.port)}]}
    return {
        "Name": "/" + deployment.container,
        "Config": {
            "Image": image or deployment.image,
            "User": user or deployment.user,
            "Labels": {"discover.release": label or deployment.release_label(release)},
        },
        "HostConfig": {"RestartPolicy": {"Name": "unless-stopped"}, "PortBindings": ports},
        "State": {
            "Running": running,
            "Status": "running" if running else "exited",
            "StartedAt": started_at,
        },
        "Mounts": mounts,
    }


def config_summary(deployment: ownership.Deployment, release: str) -> dict[str, object]:
    return {
        "name": deployment.worker_name,
        "release": release,
        "runtime": "workerd",
        "environment": "preview",
        "space_name": "iac-preview",
    }


def installed_document(artifact: ownership.Artifact) -> dict[str, object]:
    count, tree = ownership.expected_worker_tree(artifact)
    workerd = next(item for item in artifact.files if item.path == "workerd")
    return {
        "worker_files": count,
        "worker_tree_sha256": tree,
        "runtime": {"sha256": artifact.runtime_sha256, "bytes": workerd.bytes, "mode": "0755"},
        "release_wrangler_bytes": 0,
        "config_sha256": "f" * 64,
        "ca_sha256": next(item for item in artifact.files if item.path == "ca-certificates.crt").sha256,
    }


class FakeTransport:
    def __init__(
        self,
        deployment: ownership.Deployment,
        artifact: ownership.Artifact,
        *,
        before: dict[str, object] | None = None,
        after: dict[str, object] | None = None,
        health: dict[str, object] | None = None,
        installed: dict[str, object] | None = None,
        activation_error: Exception | None = None,
        archive_sha256: str | None = None,
        archive_bytes: int | None = None,
    ) -> None:
        self.deployment = deployment
        self.artifact = artifact
        self.before = before
        self.after = after or container_document(deployment, artifact.release)
        self.health = health or {"ok": True, "release": artifact.release}
        self.installed = installed or installed_document(artifact)
        self.activation_error = activation_error
        self.archive_sha256 = archive_sha256 or artifact.sha256
        self.archive_bytes = archive_bytes if archive_bytes is not None else artifact.bytes
        self.uploads: list[tuple[Path, str]] = []
        self.commands: list[str] = []
        self.inspect_calls = 0

    def run(self, host, script: str, *, timeout: int = 0) -> CommandResult:
        self.commands.append(script)
        if "docker inspect" in script:
            self.inspect_calls += 1
            if self.before is None and self.inspect_calls == 1:
                return CommandResult("null\n", "")
            document = self.before if self.inspect_calls == 1 else self.after
            return CommandResult(json.dumps([document]), "")
        if "IAC_OWNERSHIP_CONFIG" in script:
            path = shlex.split(script.splitlines()[0])[2]
            for release in (self.artifact.release, "aaaaaaaaaaaa"):
                if path == self.deployment.config_path(release):
                    return CommandResult(json.dumps(config_summary(self.deployment, release)), "")
            raise AssertionError(f"unknown config path {path}")
        if "IAC_OWNERSHIP_TREE" in script:
            digests = {
                "activate.mjs": self.artifact.activator_sha256,
                "serve-config.mjs": next(
                    item.sha256 for item in self.artifact.files if item.path == "serve-config.mjs"
                ),
                "wrangler.json": self.artifact.descriptor_sha256,
                "workerd": self.artifact.runtime_sha256,
            }
            return CommandResult(
                json.dumps(
                    {"files": len(self.artifact.files), "tree_sha256": self.artifact.tree_sha256, "digests": digests}
                ),
                "",
            )
        if "sha256sum" in script:
            return CommandResult(f"{self.archive_sha256}  release.tar\n{self.archive_bytes}\n", "")
        if "IAC_OWNERSHIP_INSTALLED" in script:
            return CommandResult(json.dumps(self.installed), "")
        if "exec node" in script:
            if self.activation_error is not None:
                raise self.activation_error
            return CommandResult("deployed iac-preview\n", "")
        if "curl -fsS" in script:
            return CommandResult(json.dumps(self.health), "")
        if script.startswith("set -eu\nmkdir") or "rm -rf" in script:
            return CommandResult("", "")
        raise AssertionError(f"unexpected command: {script.splitlines()[0]}")

    def upload(self, host, source: Path, destination: str, *, timeout: int = 0) -> CommandResult:
        self.uploads.append((Path(source), destination))
        return CommandResult("", "")


class Ownership(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = Inventory.load(ROOT)
        cls.deployment = ownership.load_deployment(ROOT, cls.inventory, RECORD)

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.state = self.root / "state"

    def test_committed_record_loads(self) -> None:
        deployments = ownership.load_deployments(ROOT, self.inventory)
        self.assertEqual(set(deployments), {RECORD})
        record = deployments[RECORD]
        self.assertEqual(record.scope, "discover")
        self.assertEqual(record.host, "lisa")
        self.assertEqual(record.mode, "iac-preview")
        self.assertEqual(record.container, "discover-iac-preview-workerd")
        self.assertEqual(record.port, 18466)
        self.assertEqual(record.installed_root, "/home/josh/.work/discover-iac-preview")
        self.assertEqual(record.staging_root, "/home/josh/.cache/discover-iac-preview")
        self.assertTrue(record.disposable)
        self.assertEqual(ownership.refusal_errors(record, self.inventory), ())

    def test_valid_artifact_verifies(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        verified = ownership.verify_artifact(artifact)
        self.assertEqual(verified.main, "worker/bundle/index.js")
        self.assertEqual(verified.research_host, "127.0.0.1")
        self.assertTrue(descriptor.is_file())
        self.assertEqual(verified.release, RELEASE)

    def test_worker_prefix_trailing_slash_is_normalized(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document.update(worker_prefix="worker/"))
        artifact = ownership.load_artifact(descriptor, self.deployment)
        self.assertEqual(artifact.worker_prefix, "worker")
        ownership.verify_artifact(artifact)

    def test_archive_digest_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document["artifact"].update(sha256="0" * 64))
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "sha256"):
            ownership.verify_artifact(artifact)

    def test_archive_bytes_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document["artifact"].update(bytes=document["artifact"]["bytes"] + 1))
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "bytes"):
            ownership.verify_artifact(artifact)

    def test_file_digest_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)

        def mutate(document):
            document["files"][0]["sha256"] = "0" * 64

        edit_descriptor(descriptor, mutate)
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "sha256"):
            ownership.verify_artifact(artifact)

    def test_file_mode_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)

        def mutate(document):
            document["files"][0]["mode"] = "0600"

        edit_descriptor(descriptor, mutate)
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "mode"):
            ownership.verify_artifact(artifact)

    def test_file_size_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)

        def mutate(document):
            document["files"][0]["bytes"] = document["files"][0]["bytes"] + 1

        edit_descriptor(descriptor, mutate)
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "bytes"):
            ownership.verify_artifact(artifact)

    def test_tree_digest_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document.update(tree_sha256="0" * 64))
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "tree_sha256"):
            ownership.verify_artifact(artifact)

    def test_missing_manifest_file(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)

        def mutate(document):
            document["files"] = [item for item in document["files"] if item["path"] != "worker/assets/asset.txt"]

        edit_descriptor(descriptor, mutate)
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "not in the manifest"):
            ownership.verify_artifact(artifact)

    def test_absolute_path_is_refused(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)

        def mutate(document):
            document["files"][0]["path"] = "/etc/passwd"

        edit_descriptor(descriptor, mutate)
        with self.assertRaisesRegex(ownership.OwnershipError, "relative path"):
            ownership.load_artifact(descriptor, self.deployment)

    def test_parent_component_is_refused(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)

        def mutate(document):
            document["files"][0]["path"] = "worker/../escape"

        edit_descriptor(descriptor, mutate)
        with self.assertRaisesRegex(ownership.OwnershipError, "parent component"):
            ownership.load_artifact(descriptor, self.deployment)

    def test_symlink_is_refused(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment, symlink=True)
        artifact = ownership.load_artifact(descriptor, self.deployment)
        with self.assertRaisesRegex(ownership.OwnershipError, "links are not allowed"):
            ownership.verify_artifact(artifact)

    def test_descriptor_target_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document.update(container="discover-production-workerd"))
        with self.assertRaisesRegex(ownership.OwnershipError, "does not match the deployment target"):
            ownership.load_artifact(descriptor, self.deployment)

    def test_descriptor_root_mismatch(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document.update(root="/home/josh/.work/another"))
        with self.assertRaisesRegex(ownership.OwnershipError, "does not match the deployment target"):
            ownership.load_artifact(descriptor, self.deployment)

    def test_descriptor_secret_value_is_refused(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(
            descriptor,
            lambda document: document["environment"]["vars"].update(GATEWAY_SECRET=SECRET),
        )
        with self.assertRaisesRegex(ownership.OwnershipError, "must not carry a secret value"):
            ownership.load_artifact(descriptor, self.deployment)

    def test_research_host_must_be_a_host_name(self) -> None:
        descriptor, _ = build_artifact(self.root, self.deployment)
        edit_descriptor(
            descriptor,
            lambda document: document["environment"]["vars"].update(
                RESEARCH_HOST="http://127.0.0.1:18466"
            ),
        )
        with self.assertRaisesRegex(ownership.OwnershipError, "expected a host name"):
            ownership.load_artifact(descriptor, self.deployment)

    def _record(self, mutate) -> None:
        directory = self.root / "inventory" / "deployments"
        directory.mkdir(parents=True)
        document = {
            "schema": 1,
            "deployments": [
                {
                    "id": RECORD,
                    "scope": "discover",
                    "host": "lisa",
                    "mode": "iac-preview",
                    "container": "discover-iac-preview-workerd",
                    "port": 18466,
                    "installed_root": "/home/josh/.work/discover-iac-preview",
                    "staging_root": "/home/josh/.cache/discover-iac-preview",
                    "worker_name": "discover-preview",
                    "health_host": "hq-iac-preview.17166969.xyz",
                    "image": self.deployment.image,
                    "user": "65532:65532",
                    "disposable": True,
                }
            ],
        }
        mutate(document)
        (directory / "discover-preview.toml").write_text(
            "\n".join(
                [
                    "schema = 1",
                    "",
                    "[[deployments]]",
                    *[
                        f"{key} = {json.dumps(value)}"
                        for key, value in document["deployments"][0].items()
                    ],
                    "",
                ]
            ),
            encoding="utf-8",
        )

    def test_non_disposable_record_is_refused(self) -> None:
        self._record(lambda document: document["deployments"][0].update(disposable=False))
        with self.assertRaisesRegex(ownership.OwnershipError, "explicitly disposable"):
            ownership.load_deployments(self.root, self.inventory)

    def test_production_mode_record_is_refused(self) -> None:
        self._record(
            lambda document: document["deployments"][0].update(
                mode="production", container="discover-production-workerd", port=18462
            )
        )
        with self.assertRaisesRegex(ownership.OwnershipError, "production mode"):
            ownership.load_deployments(self.root, self.inventory)

    def test_apply_container_record_is_refused(self) -> None:
        self._record(
            lambda document: document["deployments"][0].update(container="discover-production-workerd")
        )
        with self.assertRaisesRegex(ownership.OwnershipError, "apply = true"):
            ownership.load_deployments(self.root, self.inventory)

    def test_root_outside_work_is_refused(self) -> None:
        self._record(lambda document: document["deployments"][0].update(installed_root="/opt/discover-iac-preview"))
        with self.assertRaisesRegex(ownership.OwnershipError, "under /home/<user>/.work"):
            ownership.load_deployments(self.root, self.inventory)

    def test_unknown_record_key_is_refused(self) -> None:
        self._record(lambda document: document["deployments"][0].update(extra=True))
        with self.assertRaisesRegex(ownership.OwnershipError, "unknown key"):
            ownership.load_deployments(self.root, self.inventory)

    def test_deploy_bootstraps_an_absent_container(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        transport = FakeTransport(self.deployment, artifact, before=None)
        receipt = ownership.deploy(
            self.inventory, RECORD, descriptor, transport, state_dir=self.state
        )
        self.assertTrue(receipt.ok)
        self.assertEqual(receipt.result, "deployed")
        self.assertEqual(receipt.before, {"present": False})
        self.assertEqual(receipt.after["release"], artifact.release)
        self.assertEqual(receipt.health["release"], artifact.release)
        self.assertEqual(receipt.artifact["sha256"], artifact.sha256)
        self.assertEqual(receipt.artifact["tree_sha256"], artifact.tree_sha256)
        self.assertTrue(receipt.cleanup["removed"])
        self.assertEqual(receipt.command[0], "node")
        self.assertEqual(receipt.command[2], "iac-preview")
        self.assertEqual(receipt.command[3], artifact.release)
        self.assertTrue(receipt.command[4].startswith(f"{self.deployment.staging_root}/runs/"))
        self.assertTrue(receipt.command[4].endswith("/stage"))
        self.assertTrue(receipt.path.is_file())
        stored = json.loads(receipt.path.read_text(encoding="utf-8"))
        self.assertEqual(stored["result"], "deployed")
        self.assertEqual(stored["scope"], "discover")
        self.assertEqual(stored["target"]["container"], self.deployment.container)
        self.assertEqual(len(transport.uploads), 1)
        self.assertEqual(
            transport.uploads[0][1],
            receipt.command[4][: -len("stage")] + artifact.archive_relative,
        )

    def test_deploy_records_the_before_release(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        before = container_document(self.deployment, "aaaaaaaaaaaa")
        transport = FakeTransport(self.deployment, artifact, before=before)
        receipt = ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertTrue(receipt.ok)
        self.assertEqual(receipt.before["release"], "aaaaaaaaaaaa")
        self.assertEqual(receipt.after["release"], artifact.release)

    def test_receipt_has_no_environment_or_secret_values(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        transport = FakeTransport(self.deployment, artifact)
        receipt = ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        text = receipt.path.read_text(encoding="utf-8")
        for name in ("GATEWAY_SECRET", "OPERATOR_BOOTSTRAP_SHA256", SECRET, "environment"):
            self.assertNotIn(name, text)

    def test_activator_failure_after_a_container_cycle_rolls_back(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        before = container_document(self.deployment, "aaaaaaaaaaaa")
        after = container_document(
            self.deployment,
            "aaaaaaaaaaaa",
            started_at="2026-11-30T12:05:00Z",
        )
        transport = FakeTransport(
            self.deployment,
            artifact,
            before=before,
            after=after,
            activation_error=TransportError("lisa", "activation failed"),
        )
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        receipt = caught.exception.receipt
        self.assertEqual(receipt.result, "rolled-back")
        self.assertFalse(receipt.ok)
        self.assertTrue(receipt.path.is_file())
        self.assertTrue(any("activation failed" in error for error in receipt.errors))

    def test_activator_failure_without_a_container_cycle_fails(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        before = container_document(self.deployment, "aaaaaaaaaaaa")
        transport = FakeTransport(
            self.deployment,
            artifact,
            before=before,
            after=container_document(self.deployment, "aaaaaaaaaaaa"),
            activation_error=TransportError("lisa", "activation failed"),
        )
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertEqual(caught.exception.receipt.result, "failed")

    def test_activator_failure_without_a_before_container_fails(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        transport = FakeTransport(
            self.deployment,
            artifact,
            before=None,
            activation_error=TransportError("lisa", "bootstrap failed"),
        )
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertEqual(caught.exception.receipt.result, "failed")

    def test_health_release_mismatch_fails(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        before = container_document(self.deployment, "aaaaaaaaaaaa")
        transport = FakeTransport(
            self.deployment,
            artifact,
            before=before,
            health={"ok": True, "release": "bbbbbbbbbbbb"},
        )
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        receipt = caught.exception.receipt
        self.assertNotEqual(receipt.result, "deployed")
        self.assertTrue(any("healthz" in error for error in receipt.errors))

    def test_installed_worker_mismatch_fails(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        installed = installed_document(artifact)
        installed["worker_tree_sha256"] = "0" * 64
        transport = FakeTransport(self.deployment, artifact, installed=installed)
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertTrue(any("worker tree" in error for error in caught.exception.receipt.errors))

    def test_uploaded_archive_mismatch_fails_before_activation(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        transport = FakeTransport(self.deployment, artifact, archive_sha256="0" * 64)
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertFalse(any("exec node" in command for command in transport.commands))
        self.assertEqual(caught.exception.receipt.result, "failed")

    def test_before_image_mismatch_fails_before_activation(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        before = container_document(self.deployment, "aaaaaaaaaaaa", image="debian:latest")
        transport = FakeTransport(self.deployment, artifact, before=before)
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertFalse(any("exec node" in command for command in transport.commands))
        self.assertEqual(transport.uploads, [])
        self.assertTrue(any("pinned image" in error for error in caught.exception.receipt.errors))

    def test_invalid_descriptor_writes_a_failed_receipt(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        edit_descriptor(descriptor, lambda document: document.update(container="discover-production-workerd"))
        transport = FakeTransport(self.deployment, artifact)
        with self.assertRaises(ownership.DeploymentFailed) as caught:
            ownership.deploy(self.inventory, RECORD, descriptor, transport, state_dir=self.state)
        self.assertEqual(caught.exception.receipt.result, "failed")
        self.assertEqual(transport.commands, [])
        self.assertTrue(caught.exception.receipt.path.is_file())

    def test_verify_checks_installed_release_and_health(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        transport = FakeTransport(
            self.deployment, artifact, before=container_document(self.deployment, artifact.release)
        )
        result = ownership.verify(self.inventory, RECORD, descriptor, transport)
        self.assertTrue(result.ok, result.errors)
        self.assertEqual(result.facts["health"]["release"], artifact.release)
        self.assertEqual(transport.uploads, [])
        self.assertFalse(any("exec node" in command for command in transport.commands))

    def test_verify_reports_a_health_mismatch(self) -> None:
        descriptor, artifact = build_artifact(self.root, self.deployment)
        transport = FakeTransport(
            self.deployment,
            artifact,
            before=container_document(self.deployment, artifact.release),
            health={"ok": True, "release": "cccccccccccc"},
        )
        result = ownership.verify(self.inventory, RECORD, descriptor, transport)
        self.assertFalse(result.ok)
        self.assertTrue(any("healthz" in error for error in result.errors))
