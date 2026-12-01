import hashlib
import json
import re
import shlex
import tarfile
import tempfile
import unittest
from pathlib import Path

from tests.test_ownership import (
    RECORD,
    build_artifact,
    config_summary,
    container_document,
    installed_document,
)
from tools.iac import cli, ownership, ownership_recovery
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
TOKEN = "9f" * 32


class FakeTunnel:
    def __init__(self, *, fail_wait: bool = False) -> None:
        self.fail_wait = fail_wait
        self.started = 0
        self.waited: list[float] = []
        self.stopped = 0

    def start(self) -> None:
        self.started += 1

    def wait(self, *, timeout: float = 30.0) -> None:
        self.waited.append(timeout)
        if self.fail_wait:
            raise TransportError("lisa", "tunnel did not accept a connection")

    def stop(self) -> None:
        self.stopped += 1


class RecoveryTransport:
    def __init__(
        self,
        deployment: ownership.Deployment,
        artifact: ownership.Artifact,
        *,
        token: str = TOKEN,
        gate: str = "closed",
        epoch: str = "epoch-0001",
        bootstrap_status: int = 200,
        gate_write_ignored: bool = False,
        candidate_rolls_back: bool = True,
        restart_error: Exception | None = None,
        gate_after_restart: str | None = None,
        health_release_after_restart: str | None = None,
        tunnel_fail_wait: bool = False,
    ) -> None:
        self.deployment = deployment
        self.artifact = artifact
        self.token = token
        self.gate = gate
        self.epoch = epoch
        self.bootstrap_status = bootstrap_status
        self.gate_write_ignored = gate_write_ignored
        self.candidate_rolls_back = candidate_rolls_back
        self.restart_error = restart_error
        self.gate_after_restart = gate_after_restart
        self.health_release_after_restart = health_release_after_restart
        self.fake_tunnel = FakeTunnel(fail_wait=tunnel_fail_wait)
        self.release = artifact.release
        self.started_at = "2026-11-30T12:00:00Z"
        self.restart_count = 0
        self.uploaded: Path | None = None
        self.uploads: list[tuple[Path, str]] = []
        self.commands: list[tuple[str, str | None]] = []

    def tunnel(self, host, *, local_port: int, remote_port: int) -> FakeTunnel:
        self.tunnel_ports = (local_port, remote_port)
        return self.fake_tunnel

    def run(self, host, script: str, *, timeout: int = 0, stdin: str | None = None) -> CommandResult:
        self.commands.append((script, stdin))
        if "IAC_RECOVERY_CONFIG" in script:
            return self._api(script, stdin)
        if "docker restart" in script:
            if self.restart_error is not None:
                raise self.restart_error
            self.restart_count += 1
            self.started_at = f"2026-11-30T13:00:{self.restart_count:02d}Z"
            return CommandResult("", "")
        if "docker inspect" in script:
            document = container_document(self.deployment, self.release)
            document["State"]["StartedAt"] = self.started_at
            return CommandResult(json.dumps([document]), "")
        if "IAC_OWNERSHIP_CONFIG" in script:
            path = shlex.split(script.splitlines()[0])[2]
            match = re.search(r"wrangler-([0-9a-f]{12})\.json$", path)
            if match is None:
                raise AssertionError(f"unknown config path {path}")
            return CommandResult(json.dumps(config_summary(self.deployment, match.group(1))), "")
        if "IAC_OWNERSHIP_TREE" in script:
            return self._tree()
        if "sha256sum" in script:
            assert self.uploaded is not None
            data = self.uploaded.read_bytes()
            return CommandResult(f"{hashlib.sha256(data).hexdigest()}  archive.tar\n{len(data)}\n", "")
        if "IAC_OWNERSHIP_INSTALLED" in script:
            return CommandResult(json.dumps(installed_document(self.artifact)), "")
        if "exec node" in script:
            parts = shlex.split(script)
            release = next(
                (part for part in parts if re.fullmatch(r"[0-9a-f]{12}", part)),
                self.artifact.release,
            )
            if release != self.artifact.release:
                if self.candidate_rolls_back:
                    self.started_at = "2026-11-30T12:30:00Z"
                else:
                    self.release = release
                raise TransportError("lisa", "activation failed")
            self.release = release
            return CommandResult("", "")
        if "curl -fsS" in script:
            release = self.release
            if self.restart_count and self.health_release_after_restart is not None:
                release = self.health_release_after_restart
            return CommandResult(json.dumps({"ok": True, "release": release}), "")
        if "mkdir" in script or "rm -rf" in script:
            return CommandResult("", "")
        raise AssertionError(f"unexpected command: {script.splitlines()[0]}")

    def upload(self, host, source: Path, destination: str, *, timeout: int = 0) -> CommandResult:
        self.uploaded = Path(source)
        self.uploads.append((Path(source), destination))
        return CommandResult("", "")

    def _api(self, script: str, stdin: str | None) -> CommandResult:
        if stdin != self.token:
            raise AssertionError("the bootstrap token was not passed on stdin")
        if self.token in script:
            raise AssertionError("the bootstrap token appeared in the command")
        method = re.search(r'request = "([A-Z]+)"', script)
        url = re.search(r'url = "([^"]+)"', script)
        if method is None or url is None:
            raise AssertionError("the API request is malformed")
        body_match = re.search(r"<<'IAC_RECOVERY_BODY'\n(.*?)\nIAC_RECOVERY_BODY", script, re.S)
        body = json.loads(body_match.group(1)) if body_match else {}
        if "Host: 127.0.0.1" not in script:
            raise AssertionError("the Host header is missing the installed research host")
        if url.group(1).endswith(ownership_recovery.BOOTSTRAP_PATH):
            if self.bootstrap_status != 200:
                return self._envelope(
                    self.bootstrap_status,
                    {"error": {"code": "forbidden", "message": f"invalid bootstrap token {self.token}"}},
                )
            return self._envelope(
                200,
                {
                    "credential": {
                        "id": "credential-1",
                        "principalId": "owner",
                        "label": "owner bootstrap",
                        "createdAtMs": 1,
                        "expiresAtMs": None,
                        "revokedAtMs": None,
                    }
                },
            )
        if url.group(1).endswith(ownership_recovery.STATUS_PATH):
            gate = self.gate
            if self.restart_count and self.gate_after_restart is not None:
                gate = self.gate_after_restart
            return self._envelope(200, {"launchGate": gate, "dataEpoch": self.epoch, "queue": {}})
        if url.group(1).endswith(ownership_recovery.LAUNCH_GATE_PATH):
            if body.get("expected_data_epoch") != self.epoch:
                return self._envelope(
                    409, {"error": {"code": "idempotency_conflict", "message": "data epoch changed"}}
                )
            if not self.gate_write_ignored:
                self.gate = body["state"]
            return self._envelope(200, {"state": self.gate})
        raise AssertionError(f"unexpected API request {url.group(1)}")

    @staticmethod
    def _envelope(status: int, document: dict) -> CommandResult:
        return CommandResult(json.dumps({"status": status, "body": json.dumps(document)}), "")

    def _tree(self) -> CommandResult:
        assert self.uploaded is not None
        files: dict[str, tuple[bytes, int]] = {}
        with tarfile.open(self.uploaded, mode="r:") as archive:
            for member in archive.getmembers():
                if member.isdir():
                    continue
                name = member.name
                while name.startswith("./"):
                    name = name[2:]
                handle = archive.extractfile(member)
                assert handle is not None
                files[name] = (handle.read(), member.mode & 0o777)
        manifest = tuple(
            ownership.ArtifactFile(
                path=name,
                mode=f"{mode:04o}",
                sha256=hashlib.sha256(content).hexdigest(),
                bytes=len(content),
            )
            for name, (content, mode) in sorted(files.items())
        )
        digests = {
            name: hashlib.sha256(files[name][0]).hexdigest()
            for name in ("activate.mjs", "serve-config.mjs", "wrangler.json", "workerd")
        }
        return CommandResult(
            json.dumps(
                {"files": len(files), "tree_sha256": ownership.tree_sha256(manifest), "digests": digests}
            ),
            "",
        )


def report_document(
    *,
    job: str = "export-20261130",
    manifest: str = "a" * 64,
    rows: int = 12,
    chunks: int = 3,
    before: str = "open",
    after: str = "open",
    target: str = "replacement-20261130",
    verified: bool = True,
    omitted: list | None = None,
    extra: dict | None = None,
) -> dict:
    document = {
        "export": {"job_id": job, "manifest_hash": manifest, "rows": rows, "chunks": chunks},
        "launch_gate": {"before": before, "after": after},
        "restore": {"space": target, "verified": verified},
        "omitted": omitted if omitted is not None else [],
    }
    if extra:
        document.update(extra)
    return document


class Recovery(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = Inventory.load(ROOT)
        cls.deployment = ownership.load_deployment(ROOT, cls.inventory, RECORD)

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.state = self.root / "state"
        self.app = self.root / "app"
        self.app.mkdir()
        self.artifact_dir = self.root / "artifact"
        self.artifact_dir.mkdir()
        self.descriptor, loaded = build_artifact(self.artifact_dir, self.deployment)
        self.artifact = ownership.verify_artifact(loaded)
        self.token_path = self.artifact_dir / ownership_recovery.TOKEN_NAME
        self.token_path.write_bytes(TOKEN.encode())
        self.token_path.chmod(0o600)

    def script(self, name: str, lines: list[str]) -> Path:
        path = self.root / name
        path.write_text("#!/bin/sh\nset -eu\n" + "\n".join(lines) + "\n", encoding="utf-8")
        path.chmod(0o755)
        return path

    def report_script(self, document: dict, *, marker: Path | None = None) -> Path:
        lines = [
            f"printf '%s\\n' {shlex.quote(json.dumps(document))}",
        ]
        if marker is not None:
            lines.insert(
                0,
                "printf '%s\\n' \"$DISCOVER_RESEARCH_URL\" > " + shlex.quote(str(marker))
                + "\n[ -d \"$WORK\" ] && printf 'work-ok\\n' >> " + shlex.quote(str(marker)),
            )
        return self.script("report.sh", lines)

    def recover(self, script: Path, transport: RecoveryTransport, **kwargs):
        return ownership_recovery.recover(
            self.inventory,
            RECORD,
            self.descriptor,
            transport,
            token_path=self.token_path,
            state_dir=self.state,
            work_dir=self.root / "work",
            application_root=self.app,
            command=str(script),
            tunnel_timeout=5.0,
            command_timeout=10.0,
            **kwargs,
        )

    def test_tunnel_command_is_a_loopback_forward(self) -> None:
        tunnel = Transport(self.inventory.hosts).tunnel(
            self.inventory.hosts["lisa"], local_port=18466, remote_port=18466
        )
        self.assertIn("127.0.0.1:18466:127.0.0.1:18466", tunnel.command)
        self.assertEqual(tunnel.command[-1], "josh@lisa")
        self.assertEqual(tunnel.port, 18466)
        with self.assertRaises(TransportError):
            Transport(self.inventory.hosts).tunnel(
                self.inventory.hosts["work"], local_port=18466, remote_port=18466
            )

    def test_candidate_is_a_well_formed_corrupt_artifact(self) -> None:
        directory = self.root / "candidate"
        directory.mkdir()
        candidate = ownership_recovery.build_candidate(self.artifact, self.deployment, directory)
        self.assertNotEqual(candidate.release, self.artifact.release)
        self.assertTrue(candidate.source_revision.startswith(candidate.release))
        self.assertEqual(len(candidate.source_revision), 40)
        self.assertNotEqual(candidate.sha256, self.artifact.sha256)
        self.assertNotEqual(candidate.tree_sha256, self.artifact.tree_sha256)
        self.assertNotEqual(candidate.descriptor_sha256, self.artifact.descriptor_sha256)
        loaded = ownership.load_artifact(directory / "artifact.json", self.deployment)
        self.assertEqual(loaded.release, candidate.release)
        self.assertNotEqual(
            next(item.sha256 for item in candidate.files if item.path == self.artifact.main),
            next(item.sha256 for item in self.artifact.files if item.path == self.artifact.main),
        )
        with tarfile.open(candidate.archive_path, mode="r:") as archive:
            members = {member.name.removeprefix("./"): member for member in archive.getmembers()}
            wrangler = json.loads(archive.extractfile(members["wrangler.json"]).read())
            corrupted = archive.extractfile(members[self.artifact.main]).read()
        self.assertEqual(wrangler["vars"]["RELEASE"], candidate.release)
        self.assertNotEqual(corrupted, b"export default {};\n")
        ownership.verify_artifact(candidate)

    def test_successful_recovery_writes_receipt(self) -> None:
        marker = self.root / "marker"
        transport = RecoveryTransport(self.deployment, self.artifact)
        script = self.report_script(report_document(), marker=marker)
        receipt = self.recover(script, transport)
        self.assertTrue(receipt.ok, receipt.errors)
        self.assertEqual(receipt.result, "recovered")
        self.assertTrue(receipt.path.is_file())
        self.assertEqual(receipt.path.parent, self.state / "recoveries")
        self.assertEqual(receipt.token, {"path": str(self.token_path)})
        self.assertTrue(receipt.bootstrap["ok"])
        self.assertEqual(receipt.gate["before"], "closed")
        self.assertEqual(receipt.gate["written"], "open")
        self.assertEqual(receipt.gate["after_write"], "open")
        self.assertEqual(receipt.gate["after_command"], "open")
        self.assertEqual(receipt.gate["after_rollback"], "open")
        self.assertEqual(receipt.gate["after_restart"], "open")
        self.assertTrue(receipt.gate["persisted"])
        self.assertEqual(
            set(receipt.status),
            {"before", "after_write", "after_command", "after_rollback", "after_restart"},
        )
        self.assertEqual(receipt.recovery["export"]["job_id"], "export-20261130")
        self.assertEqual(receipt.recovery["export"]["manifest_hash"], "a" * 64)
        self.assertEqual(receipt.recovery["export"]["rows"], 12)
        self.assertEqual(receipt.recovery["export"]["chunks"], 3)
        self.assertEqual(receipt.recovery["restore"]["target"], "replacement-20261130")
        self.assertTrue(receipt.recovery["restore"]["verified"])
        self.assertEqual(receipt.recovery["omitted"], [])
        self.assertNotEqual(receipt.candidate["release"], self.artifact.release)
        self.assertNotEqual(receipt.candidate["sha256"], self.artifact.sha256)
        self.assertEqual(receipt.rollback["result"], "rolled-back")
        self.assertEqual(receipt.rollback["after_release"], self.artifact.release)
        self.assertTrue(Path(receipt.rollback["receipt"]).is_file())
        self.assertTrue(receipt.verification["after_rollback"]["ok"])
        self.assertTrue(receipt.verification["final"]["ok"])
        self.assertEqual(receipt.restart["command"], f"docker restart {self.deployment.container}")
        self.assertNotEqual(
            receipt.restart["before"]["started_at"], receipt.restart["after"]["started_at"]
        )
        self.assertEqual(receipt.errors, ())
        text = receipt.path.read_text(encoding="utf-8")
        self.assertNotIn(TOKEN, text)
        self.assertNotIn("drill/pitr", text)
        self.assertEqual(transport.fake_tunnel.started, 1)
        self.assertEqual(transport.fake_tunnel.stopped, 1)
        self.assertEqual(transport.fake_tunnel.waited, [5.0])
        self.assertEqual(transport.tunnel_ports, (self.deployment.port, self.deployment.port))
        self.assertEqual(marker.read_text().splitlines()[0], "http://127.0.0.1:18466")
        self.assertEqual(marker.read_text().splitlines()[1], "work-ok")
        self.assertFalse(any("/drill/pitr" in script for script, _ in transport.commands))
        self.assertTrue(
            any('"expected_data_epoch"' in script for script, _ in transport.commands)
        )
        stored = json.loads(text)
        self.assertEqual(stored["schema"], 1)
        self.assertEqual(stored["result"], "recovered")
        self.assertEqual(stored["target"]["container"], self.deployment.container)

    def test_report_accepts_extra_and_alias_fields(self) -> None:
        document = {
            "exportJobId": "job-alias",
            "manifestHash": "b" * 64,
            "total_rows": 0,
            "totalChunks": 0,
            "gateBefore": "closed",
            "gateAfter": "open",
            "restoreTarget": "replacement-alias",
            "restoreVerified": True,
            "steps": [{"name": "export", "status": "complete"}],
            "note": "non-secret extra",
        }
        report = ownership_recovery.parse_report(document)
        self.assertEqual(report.job_id, "job-alias")
        self.assertEqual(report.manifest_hash, "b" * 64)
        self.assertEqual(report.rows, 0)
        self.assertEqual(report.gate_before, "closed")
        self.assertEqual(report.gate_after, "open")
        self.assertEqual(report.restore_target, "replacement-alias")
        self.assertTrue(report.restore_verified)

    def test_live_logical_report_is_accepted(self) -> None:
        document = {
            "ok": True,
            "status": {"schemaVersion": 19, "activeLeases": 0, "launchGate": "closed"},
            "export": {
                "jobId": "backup-1796084727777",
                "manifestHash": "2d" + "e1" * 31,
                "rows": 18,
                "chunks": 1,
                "counts": {"catalog_state": 1, "counters": 3},
            },
            "gate": {"before": "closed", "after": "open"},
            "restore": {
                "space": "replacement-iac-8a8774bc",
                "epoch": "iac-3c8eac9e63302478",
                "outcome": {"dataEpoch": "iac-3c8eac9e63302478", "rows": 18},
                "verification": {
                    "manifestHash": "2d" + "e1" * 31,
                    "manifestRows": 18,
                    "restoredRows": 18,
                    "epochMatches": True,
                },
            },
            "omitted": [
                {
                    "step": "pitr-drill",
                    "reason": "runtime point-in-time recovery is unavailable; logical restore is used",
                }
            ],
        }
        report = ownership_recovery.parse_report(document)
        self.assertEqual(report.job_id, "backup-1796084727777")
        self.assertEqual(report.rows, 18)
        self.assertEqual(report.chunks, 1)
        self.assertEqual(report.restore_target, "replacement-iac-8a8774bc")
        self.assertTrue(report.restore_verified)
        self.assertEqual(report.method, "logical-export-restore")
        self.assertEqual(len(report.notes), 1)
        self.assertIn("point-in-time", report.notes[0])
        self.assertEqual(report.to_json()["omitted"], [])

    def test_report_rejects_a_restore_verification_mismatch(self) -> None:
        document = report_document(extra={
            "restore": {
                "space": "replacement-20261130",
                "verification": {
                    "manifestHash": "a" * 64,
                    "manifestRows": 12,
                    "restoredRows": 11,
                    "epochMatches": True,
                },
            }
        })
        with self.assertRaisesRegex(ownership_recovery.RecoveryError, "not verified"):
            ownership_recovery.parse_report(document)

    def test_missing_token_is_refused(self) -> None:
        self.token_path.unlink()
        transport = RecoveryTransport(self.deployment, self.artifact)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("bootstrap token is missing", caught.exception.receipt.errors[0])
        self.assertEqual(transport.commands, [])

    def test_token_with_newline_is_refused(self) -> None:
        self.token_path.write_bytes(TOKEN.encode() + b"\n")
        transport = RecoveryTransport(self.deployment, self.artifact)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("no newline", caught.exception.receipt.errors[0])
        self.assertEqual(transport.commands, [])

    def test_wrong_token_shape_is_refused(self) -> None:
        self.token_path.write_bytes(b"a" * 63)
        transport = RecoveryTransport(self.deployment, self.artifact)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("64 lowercase hex", caught.exception.receipt.errors[0])
        self.assertEqual(transport.commands, [])

    def test_bootstrap_403_is_recorded_without_the_token(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact, bootstrap_status=403)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        receipt = caught.exception.receipt
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("bootstrap: HTTP 403" in error for error in receipt.errors))
        self.assertNotIn(TOKEN, receipt.path.read_text(encoding="utf-8"))
        self.assertEqual(transport.fake_tunnel.started, 0)

    def test_gate_read_back_mismatch_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact, gate_write_ignored=True)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("launch gate: wrote", caught.exception.receipt.errors[0])
        self.assertEqual(transport.fake_tunnel.started, 0)

    def test_report_gate_mismatch_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        script = self.report_script(report_document(before="open", after="closed"))
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(script, transport)
        self.assertIn("does not match the recovery report", caught.exception.receipt.errors[0])
        self.assertEqual(transport.fake_tunnel.stopped, 1)

    def test_report_restore_not_verified_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document(verified=False)), transport)
        self.assertIn("restore is not verified", caught.exception.receipt.errors[0])
        self.assertEqual(transport.fake_tunnel.stopped, 1)

    def test_report_omitted_step_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        document = report_document(omitted=["artifact bytes"])
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(document), transport)
        self.assertIn("omitted or skipped", caught.exception.receipt.errors[0])

    def test_report_flagged_step_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        document = report_document(extra={"steps": [{"name": "restore", "status": "skipped"}]})
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(document), transport)
        self.assertIn("omitted or skipped", caught.exception.receipt.errors[0])

    def test_report_bad_restore_target_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document(target="preview")), transport)
        self.assertIn("replacement- space", caught.exception.receipt.errors[0])

    def test_report_bad_manifest_hash_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document(manifest="abc")), transport)
        self.assertIn("manifest hash", caught.exception.receipt.errors[0])

    def test_command_failure_stops_the_tunnel_and_hides_the_token(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        script = self.script(
            "fail.sh",
            [
                "printf 'token=%s\\n' \"$DISCOVER_RESEARCH_OPERATOR_TOKEN\"",
                "printf 'not json\\n'",
                "exit 7",
            ],
        )
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(script, transport)
        receipt = caught.exception.receipt
        self.assertIn("recovery command exited 7", receipt.errors[0])
        self.assertEqual(transport.fake_tunnel.started, 1)
        self.assertEqual(transport.fake_tunnel.stopped, 1)
        self.assertNotIn(TOKEN, receipt.path.read_text(encoding="utf-8"))

    def test_tunnel_wait_failure_stops_the_tunnel(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact, tunnel_fail_wait=True)
        marker = self.root / "marker"
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document(), marker=marker), transport)
        self.assertIn("tunnel did not accept", caught.exception.receipt.errors[0])
        self.assertEqual(transport.fake_tunnel.started, 1)
        self.assertEqual(transport.fake_tunnel.stopped, 1)
        self.assertFalse(marker.exists())

    def test_rollback_failure_result_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact, candidate_rolls_back=False)
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("rollback: the activator reported", caught.exception.receipt.errors[0])
        receipt = caught.exception.receipt
        self.assertEqual(receipt.result, "failed")
        self.assertIsNotNone(receipt.candidate)

    def test_gate_not_surviving_restart_fails(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact, gate_after_restart="closed")
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("did not survive the restart", caught.exception.receipt.errors[0])
        self.assertEqual(transport.restart_count, 1)

    def test_restart_failure_fails(self) -> None:
        transport = RecoveryTransport(
            self.deployment, self.artifact, restart_error=TransportError("lisa", "docker restart failed")
        )
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("docker restart failed", caught.exception.receipt.errors[0])
        self.assertEqual(transport.restart_count, 0)

    def test_health_failure_after_restart_fails(self) -> None:
        transport = RecoveryTransport(
            self.deployment, self.artifact, health_release_after_restart="b" * 12
        )
        with self.assertRaises(ownership_recovery.RecoveryFailed) as caught:
            self.recover(self.report_script(report_document()), transport)
        self.assertIn("base release is not healthy after restart", caught.exception.receipt.errors[0])
        self.assertEqual(transport.restart_count, 1)

    def test_verify_recovery_is_read_only(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        receipt = self.recover(self.report_script(report_document()), transport)
        before = len(transport.commands)
        uploads = list(transport.uploads)
        result = ownership_recovery.verify_recovery(
            self.inventory, RECORD, self.descriptor, transport, receipt.path
        )
        self.assertTrue(result.ok, result.errors)
        later = transport.commands[before:]
        self.assertTrue(later)
        self.assertFalse(any("IAC_RECOVERY_CONFIG" in script for script, _ in later))
        self.assertFalse(any("exec node" in script for script, _ in later))
        self.assertFalse(any("docker restart" in script for script, _ in later))
        self.assertEqual(transport.uploads, uploads)

    def test_verify_recovery_rejects_a_tampered_gate(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        receipt = self.recover(self.report_script(report_document()), transport)
        document = json.loads(receipt.path.read_text(encoding="utf-8"))
        document["gate"]["after_restart"] = "closed"
        tampered = self.root / "tampered.json"
        tampered.write_text(json.dumps(document), encoding="utf-8")
        result = ownership_recovery.verify_recovery(
            self.inventory, RECORD, self.descriptor, transport, tampered
        )
        self.assertFalse(result.ok)
        self.assertTrue(any("did not survive restart" in error for error in result.errors))

    def test_verify_recovery_rejects_a_rollback_without_a_container_cycle(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        receipt = self.recover(self.report_script(report_document()), transport)
        document = json.loads(receipt.path.read_text(encoding="utf-8"))
        rollback_path = Path(document["rollback"]["receipt"])
        rollback = json.loads(rollback_path.read_text(encoding="utf-8"))
        rollback["after"]["started_at"] = rollback["before"]["started_at"]
        rollback_path.write_text(json.dumps(rollback), encoding="utf-8")
        result = ownership_recovery.verify_recovery(
            self.inventory, RECORD, self.descriptor, transport, receipt.path
        )
        self.assertFalse(result.ok)
        self.assertTrue(any("did not cycle" in error for error in result.errors))

    def test_verify_recovery_rejects_a_token_value(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        receipt = self.recover(self.report_script(report_document()), transport)
        document = json.loads(receipt.path.read_text(encoding="utf-8"))
        document["token"] = {"path": str(self.token_path), "value": TOKEN}
        tampered = self.root / "tampered-token.json"
        tampered.write_text(json.dumps(document), encoding="utf-8")
        result = ownership_recovery.verify_recovery(
            self.inventory, RECORD, self.descriptor, transport, tampered
        )
        self.assertFalse(result.ok)
        self.assertTrue(
            any("bootstrap-token path" in error for error in result.errors)
        )

    def test_interrupt_stops_the_tunnel_and_writes_no_receipt(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        script = self.script("interrupt.sh", ["kill -INT $PPID", "exit 0"])
        with self.assertRaises(KeyboardInterrupt):
            self.recover(script, transport)
        self.assertEqual(transport.fake_tunnel.started, 1)
        self.assertEqual(transport.fake_tunnel.stopped, 1)
        self.assertFalse((self.state / "recoveries").exists())

    def test_latest_receipt_finds_the_scope(self) -> None:
        transport = RecoveryTransport(self.deployment, self.artifact)
        receipt = self.recover(self.report_script(report_document()), transport)
        self.assertEqual(ownership_recovery.latest_receipt(self.state, "discover"), receipt.path)
        with self.assertRaises(ownership_recovery.RecoveryError):
            ownership_recovery.latest_receipt(self.state, "stats")

    def test_cli_rejects_recovery_flags_on_other_commands(self) -> None:
        with self.assertRaises(SystemExit) as caught:
            cli.main(["hosts", "--recovery"])
        self.assertEqual(caught.exception.code, 2)
        with self.assertRaises(SystemExit) as caught:
            cli.main(["deploy", "--deployment", RECORD, "--artifact", "x", "--token", "t"])
        self.assertEqual(caught.exception.code, 2)
        with self.assertRaises(SystemExit) as caught:
            cli.main(["hosts", "--app-root", "x"])
        self.assertEqual(caught.exception.code, 2)
