from __future__ import annotations

import hashlib
import io
import json
import os
import re
import secrets
import shlex
import shutil
import subprocess
import tarfile
from dataclasses import dataclass, replace
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from . import ownership
from .inventory import Host, Inventory
from .plan import atomic_json
from .transport import Transport

SCHEMA = 1
TOKEN_NAME = "bootstrap-token"
TOKEN = re.compile(r"^[0-9a-f]{64}$")
MANIFEST_HASH = re.compile(r"^[0-9a-f]{64}$")
RESTORE_TARGET = re.compile(r"^replacement-[A-Za-z0-9][A-Za-z0-9._-]*$")
GATE_STATES = ("open", "closed")
BOOTSTRAP_PATH = "/api/v1/operator/bootstrap"
STATUS_PATH = "/api/v1/operator/status"
LAUNCH_GATE_PATH = "/api/v1/operator/launch-gate"
DEFAULT_APPLICATION_ROOT = "~/repos/discover"
DEFAULT_COMMAND = "make iac-preview-recovery"
TUNNEL_TIMEOUT_S = 30.0
COMMAND_TIMEOUT_S = 1800
API_TIMEOUT_S = 120
RESTART_TIMEOUT_S = 120
RESTART_HEALTH_TIMEOUT_S = 120


class RecoveryError(Exception):
    def __init__(self, message: str) -> None:
        self.message = message
        super().__init__(message)


class RecoveryFailed(Exception):
    def __init__(self, receipt: "RecoveryReceipt") -> None:
        self.receipt = receipt
        detail = "; ".join(receipt.errors) or "no verification evidence"
        super().__init__(f"{receipt.scope}: recovery failed: {detail}")


def _timestamp(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def _scrub(text: str, *values: str) -> str:
    for value in values:
        if value:
            text = text.replace(value, "<redacted>")
    return text


def read_token(path: Path) -> str:
    try:
        data = path.read_bytes()
    except FileNotFoundError:
        raise RecoveryError(f"{path}: bootstrap token is missing") from None
    except OSError as error:
        raise RecoveryError(f"{path}: {error.strerror or error}") from None
    try:
        text = data.decode("ascii")
    except UnicodeDecodeError:
        raise RecoveryError(f"{path}: bootstrap token is not ASCII") from None
    if not TOKEN.fullmatch(text):
        raise RecoveryError(f"{path}: bootstrap token must be 64 lowercase hex characters with no newline")
    return text


API_SCRIPT = r'''set -eu
token=$(cat)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
umask 077
cat > "$dir/request.json" <<'IAC_RECOVERY_BODY'
@BODY@
IAC_RECOVERY_BODY
cat > "$dir/curl.conf" <<IAC_RECOVERY_CONFIG
silent
show-error
request = "@METHOD@"
url = "@URL@"
header = "@HOST_HEADER@"
header = "Content-Type: application/json"
header = "Authorization: Bearer $token"
max-time = 60
@DATA@
output = "$dir/body"
write-out = "%{http_code}"
IAC_RECOVERY_CONFIG
status=$(curl --config "$dir/curl.conf" || true)
python3 - "$status" "$dir/body" <<'IAC_RECOVERY_RESULT'
import json
import sys

status = sys.argv[1].strip()
try:
    with open(sys.argv[2], encoding="utf-8") as stream:
        body = stream.read()
except OSError:
    body = ""
print(json.dumps({"status": int(status) if status.isdigit() else 0, "body": body}))
IAC_RECOVERY_RESULT
'''

WAIT_HEALTH_SCRIPT = """set -eu
attempt=0
while [ "$attempt" -lt 60 ]; do
  if body=$(curl -fsS --max-time 5 -H @HEADER@ @URL@ 2>/dev/null); then
    printf '%s\\n' "$body"
    exit 0
  fi
  attempt=$((attempt + 1))
  sleep 1
done
exit 1
"""


def _error_detail(text: str) -> str:
    try:
        document = json.loads(text)
    except json.JSONDecodeError:
        return ""
    if not isinstance(document, dict):
        return ""
    error = document.get("error")
    if not isinstance(error, dict):
        return ""
    message = error.get("message")
    if not isinstance(message, str) or not message:
        return ""
    return f": {message[:200]}"


def _request(
    host: Host,
    transport: Transport,
    deployment: ownership.Deployment,
    artifact: ownership.Artifact,
    token: str,
    method: str,
    path: str,
    *,
    label: str,
    body: dict[str, Any] | None = None,
) -> dict[str, Any]:
    url = f"http://127.0.0.1:{deployment.port}{path}"
    body_text = json.dumps(body if body is not None else {}, sort_keys=True, separators=(",", ":"))
    data = 'data-binary = "@$dir/request.json"' if body is not None else ""
    script = (
        API_SCRIPT.replace("@METHOD@", method)
        .replace("@URL@", url)
        .replace("@HOST_HEADER@", f"Host: {artifact.research_host}")
        .replace("@DATA@", data)
        .replace("@BODY@", body_text)
    )
    try:
        result = transport.run(host, script, timeout=API_TIMEOUT_S, stdin=token)
    except Exception as error:
        raise RecoveryError(_scrub(f"{label}: {error}", token)) from None
    try:
        envelope = json.loads(result.stdout)
    except json.JSONDecodeError:
        raise RecoveryError(f"{label}: returned no HTTP status") from None
    if not isinstance(envelope, dict):
        raise RecoveryError(f"{label}: returned an unexpected response")
    status = envelope.get("status")
    text = envelope.get("body")
    if not isinstance(status, int) or not isinstance(text, str):
        raise RecoveryError(f"{label}: returned an unexpected response")
    if status not in (200, 201):
        raise RecoveryError(_scrub(f"{label}: HTTP {status}{_error_detail(text)}", token))
    try:
        document = json.loads(text)
    except json.JSONDecodeError:
        raise RecoveryError(f"{label}: returned invalid JSON") from None
    if not isinstance(document, dict):
        raise RecoveryError(f"{label}: expected a JSON object")
    return document


def _status_view(document: dict[str, Any]) -> dict[str, Any]:
    gate = document.get("launchGate")
    if gate not in GATE_STATES:
        raise RecoveryError("status: launchGate is missing or invalid")
    epoch = document.get("dataEpoch")
    if epoch is not None and (not isinstance(epoch, str) or not epoch):
        raise RecoveryError("status: dataEpoch is invalid")
    return {"launch_gate": gate, "data_epoch": epoch}


def _read_status(
    host: Host,
    transport: Transport,
    deployment: ownership.Deployment,
    artifact: ownership.Artifact,
    token: str,
    *,
    label: str,
) -> dict[str, Any]:
    return _status_view(
        _request(host, transport, deployment, artifact, token, "GET", STATUS_PATH, label=label)
    )


def _bootstrap(
    host: Host,
    transport: Transport,
    deployment: ownership.Deployment,
    artifact: ownership.Artifact,
    token: str,
) -> dict[str, Any]:
    document = _request(
        host, transport, deployment, artifact, token, "POST", BOOTSTRAP_PATH, label="bootstrap", body={}
    )
    credential = document.get("credential")
    if not isinstance(credential, dict) or not isinstance(credential.get("id"), str):
        raise RecoveryError("bootstrap: response has no credential summary")
    return {"ok": True, "http_status": 200}


def _write_gate(
    host: Host,
    transport: Transport,
    deployment: ownership.Deployment,
    artifact: ownership.Artifact,
    token: str,
    *,
    state: str,
    epoch: str,
) -> dict[str, Any]:
    body = {
        "state": state,
        "idempotency_key": secrets.token_hex(16),
    }
    if epoch:
        body["expected_data_epoch"] = epoch
    _request(
        host, transport, deployment, artifact, token, "POST", LAUNCH_GATE_PATH, label="launch gate", body=body
    )
    view = _read_status(
        host, transport, deployment, artifact, token, label="status after launch gate"
    )
    if view["launch_gate"] != state:
        raise RecoveryError(
            f"launch gate: wrote {state!r} but status reports {view['launch_gate']!r}"
        )
    return view


def _mapping(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _field(table: Any, *names: str) -> Any:
    if not isinstance(table, dict):
        return None
    for name in names:
        if name in table:
            return table[name]
    return None


def _first(*values: Any) -> Any:
    for value in values:
        if value is not None:
            return value
    return None


def _gate_value(value: Any, label: str) -> str:
    if value in GATE_STATES:
        return value
    if value is True:
        return "open"
    if value is False:
        return "closed"
    raise RecoveryError(f"recovery report: {label} is not open or closed")


def _string_value(value: Any, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise RecoveryError(f"recovery report: {label} is missing")
    return value.strip()


def _count_value(value: Any, label: str) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value < 0:
        raise RecoveryError(f"recovery report: {label} is not a non-negative integer")
    return value


def _omitted_steps(tables: tuple[Any, ...]) -> tuple[list[str], list[str]]:
    found: list[str] = []
    notes: list[str] = []
    for table in tables:
        if not isinstance(table, dict):
            continue
        for key in (
            "omitted",
            "omitted_steps",
            "omittedSteps",
            "skipped",
            "skipped_steps",
            "skippedSteps",
        ):
            value = table.get(key)
            if value is None:
                continue
            if isinstance(value, list):
                for item in value:
                    step = str(item.get("step") or item.get("name") or item) if isinstance(item, dict) else str(item)
                    if step == "pitr-drill":
                        reason = item.get("reason") if isinstance(item, dict) else None
                        notes.append(str(reason or "point-in-time drill unavailable"))
                    else:
                        found.append(step)
                continue
            if isinstance(value, int) and not isinstance(value, bool):
                if value:
                    found.append(f"{key}={value}")
                continue
            raise RecoveryError(f"recovery report: {key} is not a list")
        steps = table.get("steps")
        if not isinstance(steps, list):
            continue
        for index, step in enumerate(steps):
            if not isinstance(step, dict):
                continue
            name = str(step.get("name") or step.get("id") or f"steps[{index}]")
            status = step.get("status")
            if isinstance(status, str) and status.lower() in {"omitted", "skipped", "skipping"}:
                (notes if name == "pitr-drill" else found).append(name)
            for key in ("omitted", "skipped"):
                if step.get(key) is True:
                    (notes if name == "pitr-drill" else found).append(name)
    return found, notes


@dataclass(frozen=True)
class RecoveryReport:
    job_id: str
    manifest_hash: str
    rows: int
    chunks: int
    gate_before: str
    gate_after: str
    restore_target: str
    restore_verified: bool
    method: str
    notes: tuple[str, ...]

    def to_json(self) -> dict[str, Any]:
        return {
            "export": {
                "job_id": self.job_id,
                "manifest_hash": self.manifest_hash,
                "rows": self.rows,
                "chunks": self.chunks,
            },
            "restore": {"target": self.restore_target, "verified": self.restore_verified},
            "gate": {"before": self.gate_before, "after": self.gate_after},
            "method": self.method,
            "notes": list(self.notes),
            "omitted": [],
        }


def parse_report(document: dict[str, Any]) -> RecoveryReport:
    export = document.get("export")
    restore = document.get("restore")
    gate = _first(document.get("launch_gate"), document.get("launchGate"), document.get("gate"))
    if not isinstance(export, dict):
        export = {}
    if not isinstance(restore, dict):
        restore = {}
    if not isinstance(gate, dict):
        gate = {}

    job_id = _string_value(
        _first(
            _field(export, "job_id", "jobId", "export_job_id", "exportJobId", "job"),
            _field(document, "job_id", "jobId", "export_job_id", "exportJobId", "job"),
        ),
        "export job id",
    )
    manifest_hash = _string_value(
        _first(
            _field(export, "manifest_hash", "manifestHash", "manifest_sha256", "manifestSha256", "manifest"),
            _field(document, "manifest_hash", "manifestHash", "manifest_sha256", "manifestSha256", "manifest"),
        ),
        "manifest hash",
    )
    if not MANIFEST_HASH.fullmatch(manifest_hash):
        raise RecoveryError("recovery report: manifest hash is not 64 lowercase hex characters")
    rows = _count_value(
        _first(
            _field(export, "rows", "row_count", "rowCount", "total_rows", "totalRows"),
            _field(document, "rows", "row_count", "rowCount", "total_rows", "totalRows"),
        ),
        "row count",
    )
    chunks = _count_value(
        _first(
            _field(export, "chunks", "chunk_count", "chunkCount", "total_chunks", "totalChunks"),
            _field(document, "chunks", "chunk_count", "chunkCount", "total_chunks", "totalChunks"),
        ),
        "chunk count",
    )
    if rows > 0 and chunks == 0:
        raise RecoveryError("recovery report: row count is non-zero but chunk count is zero")

    gate_before = _gate_value(
        _first(
            _field(gate, "before", "gate_before", "gateBefore", "launch_gate_before", "launchGateBefore"),
            _field(document, "gate_before", "gateBefore", "launch_gate_before", "launchGateBefore"),
        ),
        "launch gate before",
    )
    gate_after = _gate_value(
        _first(
            _field(gate, "after", "gate_after", "gateAfter", "launch_gate_after", "launchGateAfter"),
            _field(document, "gate_after", "gateAfter", "launch_gate_after", "launchGateAfter"),
        ),
        "launch gate after",
    )

    restore_target = _string_value(
        _first(
            _field(restore, "space", "target", "restore_target", "restoreTarget", "name"),
            _field(document, "restore_target", "restoreTarget", "space"),
        ),
        "restore target",
    )
    if not RESTORE_TARGET.fullmatch(restore_target):
        raise RecoveryError(
            f"recovery report: restore target {restore_target!r} is not a replacement- space"
        )
    verified = _first(
        _field(restore, "verified", "restore_verified", "restoreVerified", "ok"),
        _field(document, "restore_verified", "restoreVerified"),
    )
    verification = restore.get("verification")
    if verified is None and isinstance(verification, dict):
        verified = (
            verification.get("epochMatches") is True
            and verification.get("manifestRows") == rows
            and verification.get("restoredRows") == rows
            and verification.get("manifestHash") in (None, manifest_hash)
        )
    if verified is not True:
        raise RecoveryError("recovery report: restore is not verified")

    omitted, notes = _omitted_steps((document, export, restore))
    if omitted:
        raise RecoveryError(f"recovery report: {len(omitted)} omitted or skipped step(s)")

    return RecoveryReport(
        job_id=job_id,
        manifest_hash=manifest_hash,
        rows=rows,
        chunks=chunks,
        gate_before=gate_before,
        gate_after=gate_after,
        restore_target=restore_target,
        restore_verified=True,
        method="logical-export-restore" if notes else "application-command",
        notes=tuple(notes),
    )


def _extract_report(stdout: str) -> dict[str, Any]:
    text = stdout.strip()
    if not text:
        raise RecoveryError("recovery command printed no report")
    try:
        document = json.loads(text)
    except json.JSONDecodeError:
        document = None
    if isinstance(document, dict):
        return document
    for line in reversed(text.splitlines()):
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            candidate = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(candidate, dict):
            return candidate
    raise RecoveryError("recovery command did not print a single JSON object")


def _run_application(
    root: Path,
    command: str,
    *,
    url: str,
    token: str,
    work: Path,
    timeout: float,
) -> RecoveryReport:
    if not root.is_dir():
        raise RecoveryError(f"{root}: application root is not a directory")
    argv = shlex.split(command)
    if not argv:
        raise RecoveryError("recovery command is empty")
    work.mkdir(mode=0o700, parents=True, exist_ok=True)
    environment = dict(os.environ)
    environment["DISCOVER_RESEARCH_URL"] = url
    environment["DISCOVER_RESEARCH_OPERATOR_TOKEN"] = token
    environment["WORK"] = str(work)
    try:
        completed = subprocess.run(
            argv,
            cwd=root,
            env=environment,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError:
        raise RecoveryError(f"recovery command {argv[0]!r} is not executable") from None
    except subprocess.TimeoutExpired:
        raise RecoveryError(f"recovery command timed out after {timeout:g}s") from None
    except OSError as error:
        raise RecoveryError(f"recovery command failed: {error.strerror or error}") from None
    if completed.returncode != 0:
        raise RecoveryError(f"recovery command exited {completed.returncode}")
    return parse_report(_extract_report(completed.stdout))


def _archive_files(path: Path) -> dict[str, tuple[bytes, int]]:
    files: dict[str, tuple[bytes, int]] = {}
    try:
        with tarfile.open(path, mode="r:") as archive:
            for member in archive.getmembers():
                if member.isdir():
                    continue
                if not member.isfile():
                    raise RecoveryError(f"{path}: {member.name}: non-regular entry")
                name = member.name
                while name.startswith("./"):
                    name = name[2:]
                if not name or name.startswith("/") or any(part in {"", ".", ".."} for part in name.split("/")):
                    raise RecoveryError(f"{path}: {member.name}: unsafe member path")
                handle = archive.extractfile(member)
                if handle is None:
                    raise RecoveryError(f"{path}: {member.name}: unreadable member")
                files[name] = (handle.read(), member.mode & 0o777)
    except tarfile.TarError as error:
        raise RecoveryError(f"{path}: {error}") from None
    return files


def build_candidate(
    base: ownership.Artifact, deployment: ownership.Deployment, directory: Path
) -> ownership.Artifact:
    files = _archive_files(base.archive_path)
    if base.main not in files:
        raise RecoveryError(f"{base.archive_path}: the worker main {base.main!r} is missing")
    original, main_mode = files[base.main]
    corrupted = b"export default { /* corrupted candidate */\n"
    if corrupted == original:
        corrupted = corrupted + b"\n"
    files[base.main] = (corrupted, main_mode)

    release = base.release
    while release == base.release:
        release = secrets.token_hex(6)
    revision = release + secrets.token_hex(14)

    wrangler, wrangler_mode = files["wrangler.json"]
    try:
        document = json.loads(wrangler)
    except json.JSONDecodeError:
        raise RecoveryError(f"{base.archive_path}: wrangler.json is not valid JSON") from None
    if not isinstance(document, dict) or not isinstance(document.get("vars"), dict):
        raise RecoveryError(f"{base.archive_path}: wrangler.json has no vars")
    document["vars"]["RELEASE"] = release
    wrangler = json.dumps(document, sort_keys=True, separators=(",", ":")).encode()
    files["wrangler.json"] = (wrangler, wrangler_mode)

    payload = io.BytesIO()
    with tarfile.open(fileobj=payload, mode="w") as archive:
        for name in sorted(files):
            content, mode = files[name]
            info = tarfile.TarInfo("./" + name)
            info.size = len(content)
            info.mode = mode
            info.mtime = 0
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            archive.addfile(info, io.BytesIO(content))
    data = payload.getvalue()
    archive_path = directory / "candidate.tar"
    archive_path.write_bytes(data)

    manifest = tuple(
        ownership.ArtifactFile(
            path=name,
            mode=f"{mode:04o}",
            sha256=hashlib.sha256(content).hexdigest(),
            bytes=len(content),
        )
        for name, (content, mode) in sorted(files.items())
    )
    descriptor = json.loads(base.descriptor_path.read_text(encoding="utf-8"))
    descriptor["source_revision"] = revision
    descriptor["release"] = release
    descriptor["artifact"] = {
        "path": "candidate.tar",
        "sha256": hashlib.sha256(data).hexdigest(),
        "bytes": len(data),
    }
    descriptor["tree_sha256"] = ownership.tree_sha256(manifest)
    descriptor["files"] = [
        {"path": item.path, "mode": item.mode, "sha256": item.sha256, "bytes": item.bytes}
        for item in manifest
    ]
    descriptor["descriptor_sha256"] = hashlib.sha256(wrangler).hexdigest()
    descriptor["environment"]["vars"]["RELEASE"] = release
    descriptor["built_at"] = _timestamp(datetime.now(timezone.utc))
    path = directory / "artifact.json"
    path.write_text(json.dumps(descriptor, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return ownership.verify_artifact(ownership.load_artifact(path, deployment))


def _wait_health(
    host: Host,
    transport: Transport,
    deployment: ownership.Deployment,
    artifact: ownership.Artifact,
) -> dict[str, Any]:
    script = WAIT_HEALTH_SCRIPT.replace(
        "@HEADER@", shlex.quote(f"Host: {deployment.health_host}")
    ).replace("@URL@", shlex.quote(f"http://127.0.0.1:{deployment.port}/healthz"))
    result = transport.run(host, script, timeout=RESTART_HEALTH_TIMEOUT_S)
    try:
        document = json.loads(result.stdout.strip())
    except json.JSONDecodeError:
        raise RecoveryError("healthz: returned invalid JSON") from None
    if not isinstance(document, dict):
        raise RecoveryError("healthz: expected an object")
    if document.get("ok") is not True or document.get("release") != artifact.release:
        raise RecoveryError("healthz: the base release is not healthy after restart")
    return {"ok": document.get("ok"), "release": document.get("release")}


def _restart(
    host: Host,
    transport: Transport,
    deployment: ownership.Deployment,
    artifact: ownership.Artifact,
    before: dict[str, Any],
) -> dict[str, Any]:
    command = f"docker restart {deployment.container}"
    transport.run(host, "set -eu\n" + shlex.join(["docker", "restart", deployment.container]), timeout=RESTART_TIMEOUT_S)
    health = _wait_health(host, transport, deployment, artifact)
    return {"command": command, "before": before, "health": health}


@dataclass(frozen=True)
class RecoveryReceipt:
    path: Path
    scope: str
    host: str
    target: dict[str, Any]
    artifact: dict[str, Any] | None
    token: dict[str, Any]
    bootstrap: dict[str, Any] | None
    status: dict[str, Any]
    gate: dict[str, Any]
    recovery: dict[str, Any] | None
    candidate: dict[str, Any] | None
    rollback: dict[str, Any] | None
    verification: dict[str, Any]
    restart: dict[str, Any] | None
    started_at: str
    finished_at: str
    result: str
    errors: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return self.result == "recovered" and not self.errors

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "scope": self.scope,
            "host": self.host,
            "target": self.target,
            "artifact": self.artifact,
            "token": self.token,
            "bootstrap": self.bootstrap,
            "status": self.status,
            "gate": self.gate,
            "recovery": self.recovery,
            "candidate": self.candidate,
            "rollback": self.rollback,
            "verification": self.verification,
            "restart": self.restart,
            "started_at": self.started_at,
            "finished_at": self.finished_at,
            "result": self.result,
            "errors": list(self.errors),
        }


def _write(receipt: RecoveryReceipt, state_dir: Path) -> RecoveryReceipt:
    name = f"{receipt.started_at.replace('-', '').replace(':', '').replace('.', '')}-{receipt.scope}.json"
    path = atomic_json(state_dir / "recoveries", name, receipt.to_json())
    return replace(receipt, path=path)


def recover(
    inventory: Inventory,
    deployment_id: str,
    descriptor_path: Path,
    transport: Transport,
    *,
    token_path: Path | None = None,
    state_dir: Path | None = None,
    work_dir: Path | None = None,
    application_root: Path | None = None,
    command: str | None = None,
    tunnel_timeout: float = TUNNEL_TIMEOUT_S,
    command_timeout: float = COMMAND_TIMEOUT_S,
    now: datetime | None = None,
) -> RecoveryReceipt:
    moment = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    deployment = ownership.load_deployment(inventory.root, inventory, deployment_id)
    host = inventory.hosts[deployment.host]
    descriptor = Path(descriptor_path)
    token_reference = Path(token_path) if token_path is not None else descriptor.parent / TOKEN_NAME
    state = Path(state_dir) if state_dir is not None else ownership.state_directory()
    root = (
        Path(application_root).expanduser()
        if application_root is not None
        else Path(DEFAULT_APPLICATION_ROOT).expanduser()
    )
    command = command or DEFAULT_COMMAND
    nonce = secrets.token_hex(6)
    work = (
        Path(work_dir) / nonce
        if work_dir is not None
        else state / "recoveries" / "work" / nonce
    )

    receipt = RecoveryReceipt(
        path=Path(),
        scope=deployment.scope,
        host=deployment.host,
        target=deployment.to_json(),
        artifact=None,
        token={"path": str(token_reference)},
        bootstrap=None,
        status={},
        gate={},
        recovery=None,
        candidate=None,
        rollback=None,
        verification={},
        restart=None,
        started_at=_timestamp(moment),
        finished_at=_timestamp(moment),
        result="failed",
        errors=(),
    )
    status: dict[str, Any] = {}
    gate: dict[str, Any] = {}
    errors: list[str] = []
    visible: list[str] = []
    bootstrap: dict[str, Any] | None = None
    recovery_facts: dict[str, Any] | None = None
    candidate_facts: dict[str, Any] | None = None
    rollback_facts: dict[str, Any] | None = None
    verification: dict[str, Any] = {}
    restart_facts: dict[str, Any] | None = None
    interrupted = False

    try:
        refusals = ownership.refusal_errors(deployment, inventory)
        if refusals:
            raise ownership.OwnershipError(deployment.id, "target", "; ".join(refusals))
        base = ownership.verify_artifact(ownership.load_artifact(descriptor, deployment))
        receipt = replace(
            receipt,
            artifact={
                "release": base.release,
                "sha256": base.sha256,
                "source_revision": base.source_revision,
                "tree_sha256": base.tree_sha256,
            },
        )
        token = read_token(token_reference)
        visible.append(token)

        bootstrap = _bootstrap(host, transport, deployment, base, token)
        receipt = replace(receipt, bootstrap=bootstrap)

        before = _read_status(host, transport, deployment, base, token, label="status before")
        status["before"] = before
        gate["before"] = before["launch_gate"]
        target_gate = "closed" if before["launch_gate"] == "open" else "open"
        gate["written"] = target_gate
        after_write = _write_gate(
            host, transport, deployment, base, token, state=target_gate, epoch=before["data_epoch"]
        )
        status["after_write"] = after_write
        gate["after_write"] = after_write["launch_gate"]

        url = f"http://127.0.0.1:{deployment.port}"
        tunnel = transport.tunnel(host, local_port=deployment.port, remote_port=deployment.port)
        try:
            tunnel.start()
            tunnel.wait(timeout=tunnel_timeout)
            report = _run_application(
                root,
                command,
                url=url,
                token=token,
                work=work / "app",
                timeout=command_timeout,
            )
        finally:
            tunnel.stop()

        after_command = _read_status(
            host, transport, deployment, base, token, label="status after the recovery command"
        )
        if after_command["launch_gate"] != report.gate_after:
            raise RecoveryError(
                "status: launchGate "
                f"{after_command['launch_gate']!r} does not match the recovery report "
                f"{report.gate_after!r}"
            )
        status["after_command"] = after_command
        gate["after_command"] = after_command["launch_gate"]
        gate["app_before"] = report.gate_before
        gate["app_after"] = report.gate_after
        recovery_facts = {
            "command": command,
            "root": str(root),
            "url": url,
            "work": str(work / "app"),
            **report.to_json(),
        }
        receipt = replace(receipt, recovery=recovery_facts)

        candidate_dir = work / "candidate"
        candidate_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        candidate = build_candidate(base, deployment, candidate_dir)
        candidate_facts = {
            "release": candidate.release,
            "source_revision": candidate.source_revision,
            "sha256": candidate.sha256,
            "bytes": candidate.bytes,
            "tree_sha256": candidate.tree_sha256,
            "descriptor_sha256": candidate.descriptor_sha256,
            "corrupt_file": base.main,
        }
        receipt = replace(receipt, candidate=candidate_facts)
        try:
            ownership.deploy(
                inventory,
                deployment_id,
                candidate.descriptor_path,
                transport,
                state_dir=state,
            )
        except ownership.DeploymentFailed as error:
            rollback = error.receipt
        else:
            raise RecoveryError("the activator accepted the invalid candidate")
        if rollback.result != "rolled-back":
            raise RecoveryError(f"rollback: the activator reported {rollback.result!r}")
        after_release = (rollback.after or {}).get("release")
        if after_release != base.release:
            raise RecoveryError(
                f"rollback: the active release is {after_release!r}, expected {base.release!r}"
            )
        post_rollback = ownership.verify(inventory, deployment_id, descriptor, transport)
        if not post_rollback.ok:
            raise RecoveryError(
                "rollback: the base release did not verify: " + "; ".join(post_rollback.errors)
            )
        health_release = (post_rollback.facts.get("health") or {}).get("release")
        if health_release != base.release:
            raise RecoveryError(
                f"rollback: health reports {health_release!r}, expected {base.release!r}"
            )
        rollback_facts = {
            "receipt": str(rollback.path),
            "result": rollback.result,
            "after_release": after_release,
            "health_release": health_release,
        }
        verification["after_rollback"] = post_rollback.to_json()
        receipt = replace(receipt, rollback=rollback_facts, verification=dict(verification))

        after_rollback = _read_status(
            host, transport, deployment, base, token, label="status after rollback"
        )
        if after_rollback["launch_gate"] != report.gate_after:
            raise RecoveryError(
                "launch gate: "
                f"{after_rollback['launch_gate']!r} did not survive the rollback"
            )
        status["after_rollback"] = after_rollback
        gate["after_rollback"] = after_rollback["launch_gate"]

        before_restart = post_rollback.facts.get("container") or {}
        restart_facts = _restart(host, transport, deployment, base, before_restart)
        receipt = replace(receipt, restart=restart_facts)

        final = ownership.verify(inventory, deployment_id, descriptor, transport)
        if not final.ok:
            raise RecoveryError(
                "final verification failed: " + "; ".join(final.errors)
            )
        verification["final"] = final.to_json()
        receipt = replace(receipt, verification=dict(verification))
        after_restart = _read_status(
            host, transport, deployment, base, token, label="status after restart"
        )
        if after_restart["launch_gate"] != report.gate_after:
            raise RecoveryError(
                "launch gate: "
                f"{after_restart['launch_gate']!r} did not survive the restart"
            )
        status["after_restart"] = after_restart
        gate["after_restart"] = after_restart["launch_gate"]
        gate["persisted"] = True

        restart_after = final.facts.get("container") or {}
        restart_facts["after"] = restart_after
        if restart_facts["before"].get("started_at") == restart_after.get("started_at"):
            raise RecoveryError("restart: the container start time did not change")
        receipt = replace(receipt, restart=restart_facts, result="recovered")
    except KeyboardInterrupt:
        interrupted = True
        raise
    except Exception as error:
        message = str(error) if isinstance(error, RecoveryError) else f"{type(error).__name__}: {error}"
        errors.append(_scrub(message, *visible)[:400])
    finally:
        shutil.rmtree(work, ignore_errors=True)
        if not interrupted:
            finished = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
            receipt = replace(
                receipt,
                status=status,
                gate=gate,
                bootstrap=bootstrap,
                recovery=recovery_facts,
                candidate=candidate_facts,
                rollback=rollback_facts,
                verification=verification,
                restart=restart_facts,
                errors=tuple(errors),
                finished_at=_timestamp(finished),
            )
            receipt = _write(receipt, state)
    if not receipt.ok:
        raise RecoveryFailed(receipt)
    return receipt


def _validate_receipt(
    inventory: Inventory,
    deployment_id: str,
    descriptor_path: Path,
    document: dict[str, Any],
) -> tuple[dict[str, Any], list[str]]:
    errors: list[str] = []
    facts: dict[str, Any] = {}
    if document.get("schema") != SCHEMA:
        errors.append(f"receipt: unsupported schema {document.get('schema')!r}")
        return facts, errors
    if document.get("result") != "recovered":
        errors.append(f"receipt: result is {document.get('result')!r}")
    deployment = ownership.load_deployment(inventory.root, inventory, deployment_id)
    base = ownership.verify_artifact(ownership.load_artifact(Path(descriptor_path), deployment))
    target = _mapping(document.get("target"))
    if target.get("id") != deployment_id:
        errors.append("receipt: the target does not match the selected deployment")
    if document.get("scope") != deployment.scope or document.get("host") != deployment.host:
        errors.append("receipt: the scope or host does not match the selected deployment")
    token = document.get("token")
    if (
        not isinstance(token, dict)
        or set(token) != {"path"}
        or not isinstance(token.get("path"), str)
        or Path(token["path"]).name != TOKEN_NAME
    ):
        errors.append("receipt: the token is not recorded as a bootstrap-token path")
    bootstrap = _mapping(document.get("bootstrap"))
    if bootstrap.get("ok") is not True or bootstrap.get("http_status") != 200:
        errors.append("receipt: the bootstrap did not succeed")
    artifact = _mapping(document.get("artifact"))
    for key, expected in (
        ("release", base.release),
        ("sha256", base.sha256),
        ("source_revision", base.source_revision),
        ("tree_sha256", base.tree_sha256),
    ):
        if artifact.get(key) != expected:
            errors.append(f"receipt: artifact {key} does not match the selected artifact")

    candidate = _mapping(document.get("candidate"))
    for key in ("release", "source_revision", "sha256", "tree_sha256"):
        value = candidate.get(key)
        if not isinstance(value, str) or not value:
            errors.append(f"receipt: candidate {key} is missing")
    if candidate.get("release") == base.release:
        errors.append("receipt: the candidate release is the base release")
    if candidate.get("sha256") == base.sha256:
        errors.append("receipt: the candidate archive is the base archive")
    if candidate.get("tree_sha256") == base.tree_sha256:
        errors.append("receipt: the candidate tree is the base tree")

    rollback = _mapping(document.get("rollback"))
    if rollback.get("result") != "rolled-back":
        errors.append(f"receipt: rollback result is {rollback.get('result')!r}")
    if rollback.get("after_release") != base.release:
        errors.append("receipt: rollback did not return to the base release")
    if rollback.get("health_release") != base.release:
        errors.append("receipt: the rollback health does not report the base release")
    receipt_path = Path(str(rollback.get("receipt") or ""))
    if not receipt_path.is_file():
        errors.append(f"receipt: rollback receipt {receipt_path} is missing")
    else:
        try:
            rollback_document = json.loads(receipt_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
            errors.append(f"receipt: rollback receipt is unreadable: {error}")
        else:
            if rollback_document.get("result") != "rolled-back":
                errors.append("receipt: the deployment receipt is not rolled-back")
            if _mapping(rollback_document.get("target")).get("id") != deployment_id:
                errors.append("receipt: the deployment receipt names another target")
            if rollback_document.get("release") != candidate.get("release"):
                errors.append("receipt: the deployment receipt names another candidate release")
            if rollback_document.get("source_revision") != candidate.get("source_revision"):
                errors.append("receipt: the deployment receipt names another candidate revision")
            if not rollback_document.get("errors"):
                errors.append("receipt: the deployment receipt has no activation error")
            before_state = _mapping(rollback_document.get("before"))
            after_state = _mapping(rollback_document.get("after"))
            if after_state.get("release") != base.release:
                errors.append("receipt: the deployment receipt did not roll back to the base release")
            if (
                not before_state.get("started_at")
                or not after_state.get("started_at")
                or before_state.get("started_at") == after_state.get("started_at")
            ):
                errors.append("receipt: the deployment receipt did not cycle the container")

    recovery = _mapping(document.get("recovery"))
    try:
        report = parse_report(recovery)
    except RecoveryError as error:
        errors.append(f"receipt: {error}")
    else:
        if report.job_id != _mapping(recovery.get("export")).get("job_id"):
            errors.append("receipt: the export job id is inconsistent")
        if report.gate_after != _mapping(recovery.get("gate")).get("after"):
            errors.append("receipt: the recovery gate is inconsistent")

    gate = _mapping(document.get("gate"))
    before = gate.get("before")
    written = gate.get("written")
    after_write = gate.get("after_write")
    after_command = gate.get("after_command")
    if before not in GATE_STATES:
        errors.append("receipt: the gate before value is invalid")
    if written not in GATE_STATES or written == before:
        errors.append("receipt: the gate write did not change the state")
    if after_write != written:
        errors.append("receipt: the launch gate write was not read back")
    if after_command not in GATE_STATES:
        errors.append("receipt: the gate after the recovery command is invalid")
    if gate.get("app_before") != after_write:
        errors.append("receipt: the recovery report gate before does not match the gate write")
    if gate.get("app_after") != after_command:
        errors.append("receipt: the recovery report gate does not match the live gate")
    for key in ("after_rollback", "after_restart"):
        if gate.get(key) != after_command:
            errors.append(f"receipt: the launch gate did not survive {key.removeprefix('after_')}")
    if gate.get("persisted") is not True:
        errors.append("receipt: the launch gate persistence is not recorded")

    status = _mapping(document.get("status"))
    for key in ("before", "after_write", "after_command", "after_rollback", "after_restart"):
        view = status.get(key)
        if not isinstance(view, dict) or view.get("launch_gate") not in GATE_STATES:
            errors.append(f"receipt: status {key} is invalid")

    restart = _mapping(document.get("restart"))
    if not isinstance(restart.get("command"), str) or "docker restart" not in restart["command"]:
        errors.append("receipt: restart command is missing")
    before_start = _mapping(restart.get("before")).get("started_at")
    after_start = _mapping(restart.get("after")).get("started_at")
    if not before_start or not after_start or before_start == after_start:
        errors.append("receipt: the restart did not change the container start time")

    verification = _mapping(document.get("verification"))
    after_rollback = _mapping(verification.get("after_rollback"))
    if after_rollback.get("ok") is not True:
        errors.append("receipt: the post-rollback verification did not pass")
    rollback_health = _mapping(_mapping(after_rollback.get("facts")).get("health"))
    if rollback_health.get("release") != base.release:
        errors.append("receipt: the post-rollback health does not report the base release")
    final = _mapping(verification.get("final"))
    if final.get("ok") is not True:
        errors.append("receipt: the final verification did not pass")
    health = _mapping(_mapping(final.get("facts")).get("health"))
    if health.get("release") != base.release:
        errors.append("receipt: the final health does not report the base release")
    facts["receipt"] = {
        "path": str(document.get("path") or ""),
        "release": artifact.get("release"),
        "candidate": candidate.get("release"),
        "rollback": rollback.get("result"),
    }
    facts["health"] = health
    return facts, errors


def verify_recovery(
    inventory: Inventory,
    deployment_id: str,
    descriptor_path: Path,
    transport: Transport,
    receipt_path: Path,
) -> ownership.Verification:
    errors: list[str] = []
    facts: dict[str, Any] = {}
    try:
        path = Path(receipt_path)
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            raise RecoveryError(f"{path}: recovery receipt is missing") from None
        except (OSError, UnicodeDecodeError) as error:
            raise RecoveryError(f"{path}: {error}") from None
        except json.JSONDecodeError as error:
            raise RecoveryError(f"{path}: invalid JSON: {error.msg}") from None
        if not isinstance(document, dict):
            raise RecoveryError(f"{path}: expected a JSON object")
        document = dict(document)
        document["path"] = str(path)
        facts, problems = _validate_receipt(inventory, deployment_id, descriptor_path, document)
        errors.extend(problems)
        current = ownership.verify(inventory, deployment_id, descriptor_path, transport)
        facts["deployment"] = current.to_json()
        errors.extend(current.errors)
    except (RecoveryError, ownership.OwnershipError, OSError) as error:
        errors.append(str(error))
    return ownership.Verification(not errors, tuple(errors), facts)


def latest_receipt(state_dir: Path, scope: str) -> Path:
    directory = Path(state_dir) / "recoveries"
    if not directory.is_dir():
        raise RecoveryError(f"{directory}: no recovery receipts")
    for path in sorted(directory.glob("*.json"), reverse=True):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            continue
        if isinstance(document, dict) and document.get("scope") == scope:
            return path
    raise RecoveryError(f"{directory}: no recovery receipt for scope {scope!r}")
