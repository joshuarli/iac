from __future__ import annotations

import hashlib
import json
import os
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

from . import deploy as contract
from .deploy import DeployError, Descriptor, Target
from .inventory import Host
from .plan import atomic_json
from .transport import Transport, TransportError

SCHEMA = 1
PROBE_TIMEOUT_S = 30
MARKER_OUTAGE = "marker outage does not undo a healthy deployment"


class LifecycleError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{location}: {message}")


def _fail(location: str, message: str) -> None:
    raise LifecycleError(location, message)


@dataclass(frozen=True)
class Probe:
    command: str
    expect: str
    timeout: int = PROBE_TIMEOUT_S


@dataclass(frozen=True)
class ConfigFile:
    path: str
    content: str
    mode: str = "0644"


@dataclass(frozen=True)
class Plan:
    target: Target
    descriptor: Descriptor
    root: str
    run: str
    services: tuple[str, ...] = ()
    config: tuple[ConfigFile, ...] = ()
    probe: Probe | None = None
    mark_version: str | None = None
    retain: int = 2
    observed_at: str = ""
    max_age: int = 300


@dataclass(frozen=True)
class Receipt:
    target: str
    release: str
    result: str
    previous: str | None
    restarted: tuple[str, ...]
    marker: str | None
    errors: tuple[str, ...]

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "target": self.target,
            "release": self.release,
            "result": self.result,
            "previous": self.previous,
            "restarted": list(self.restarted),
            "marker": self.marker,
            "errors": list(self.errors),
        }


def _label(plan: Plan) -> str:
    return plan.target.label


def _check_root(plan: Plan) -> None:
    root = plan.root
    if not root.startswith("/") or "//" in root:
        _fail(_label(plan), "root must be an absolute path without empty components")
    parts = [part for part in root.split("/") if part]
    if any(part in {".", ".."} for part in parts):
        _fail(_label(plan), "root must not contain dot components")
    if len(parts) < 2:
        _fail(_label(plan), "root must name a workload directory below a base")
    for service in plan.services:
        if not contract.WORKLOAD.fullmatch(service):
            _fail(_label(plan), f"service {service!r} is not a valid service name")
    for entry in plan.config:
        if not entry.path.startswith("/"):
            _fail(_label(plan), f"config {entry.path!r} must be absolute")
        if any(part in {".", ".."} for part in entry.path.split("/")):
            _fail(_label(plan), f"config {entry.path!r} contains an empty or parent component")
        inside = entry.path == root or entry.path.startswith(root.rstrip("/") + "/")
        if inside:
            _fail(_label(plan), f"config {entry.path!r} must live outside the release root")
        if not contract.MODE.fullmatch(entry.mode):
            _fail(_label(plan), f"config {entry.path!r} needs a four-digit octal mode")
    if plan.retain < 1:
        _fail(_label(plan), "retain must keep at least the current release")
    if not plan.run or "/" in plan.run:
        _fail(_label(plan), "run must be a non-empty single path component")


def _journal_path(state_dir: Path, plan: Plan) -> Path:
    name = plan.target.label.replace(":", "_").replace("@", "_")
    return state_dir / f"{name}.json"


def _read_journal(path: Path) -> dict[str, Any]:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except (UnicodeDecodeError, json.JSONDecodeError):
        return {}
    return document if isinstance(document, dict) else {}


def _write_journal(path: Path, document: dict[str, Any]) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _run(host: Host, transport: Transport, script: str) -> str:
    try:
        return transport.run(host, script).stdout
    except TransportError as error:
        raise LifecycleError(host.id, str(error)) from error


def _feed(host: Host, transport: Transport, state_dir: Path, dest: str, data: bytes) -> None:
    uploads = state_dir / "uploads"
    uploads.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = uploads / hashlib.sha256(data).hexdigest()[:16]
    if not tmp.exists():
        tmp.write_bytes(data)
    try:
        transport.upload(host, tmp, dest)
    except TransportError as error:
        raise LifecycleError(host.id, f"upload to {dest} failed: {error}") from error


def _acquire(host: Host, transport: Transport, plan: Plan) -> None:
    root = plan.root
    script = (
        "set -eu\n"
        f"mkdir -p {root}/deploy\n"
        f"if mkdir {root}/deploy/lock 2>/dev/null; then\n"
        f"  printf '%s' '{plan.run}' > {root}/deploy/lock/run\n"
        "  printf locked\n"
        "else\n"
        f"  holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n"
        f"  if [ \"$holder\" = '{plan.run}' ]; then printf resumed; else printf \"held by %s\" \"$holder\"; exit 3; fi\n"
        "fi\n"
    )
    try:
        transport.run(host, script)
    except TransportError as error:
        if "exited 3" in str(error):
            _fail(_label(plan), "target lock is held by another run")
        raise LifecycleError(_label(plan), str(error)) from error


def _release(host: Host, transport: Transport, plan: Plan) -> None:
    root = plan.root
    script = (
        "set -eu\n"
        f"holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n"
        f"if [ \"$holder\" = '{plan.run}' ]; then rm -f {root}/deploy/lock/run; rmdir {root}/deploy/lock 2>/dev/null || true; fi\n"
    )
    try:
        transport.run(host, script)
    except TransportError:
        pass


def _read_current(host: Host, transport: Transport, plan: Plan) -> tuple[str | None, dict[str, str]]:
    root = plan.root
    wants = " ".join(plan.config[i].path for i in range(len(plan.config)))
    script = (
        "set -eu\n"
        f"if [ -L {root}/current ]; then readlink {root}/current; else printf missing; fi\n"
        f"printf '\\n'\n"
        f"for path in {wants}; do\n"
        "  if [ -f \"$path\" ]; then sha256sum < \"$path\" | cut -d' ' -f1; else printf missing; fi\n"
        "  printf ' %s\\n' \"$path\"\n"
        "done\n"
    )
    out = _run(host, transport, script).splitlines()
    link = out[0].strip() if out else "missing"
    current: str | None = None
    if link.startswith("releases/"):
        current = link.removeprefix("releases/")
    digests: dict[str, str] = {}
    for line in out[1:]:
        digest, _, path = line.partition(" ")
        digests[path.strip()] = digest.strip()
    return current, digests


def _manifest(plan: Plan) -> str:
    return "".join(
        f"{item.mode} {item.bytes} {item.sha256} {item.path}\n"
        for item in sorted(plan.descriptor.files, key=lambda item: item.path)
    )


def _verify_tree(host: Host, transport: Transport, plan: Plan, tree: str, state_dir: Path) -> None:
    _feed(host, transport, state_dir, f"{tree}.manifest", _manifest(plan).encode())
    script = (
        "set -eu\n"
        "fail=0\n"
        f"while read -r mode bytes digest path; do\n"
        f"  target={tree}/\"$path\"\n"
        '  if [ ! -f "$target" ]; then printf "absent %s\\n" "$path"; fail=1; continue; fi\n'
        '  actual=$(sha256sum < "$target" | cut -d" " -f1)\n'
        '  if [ "$actual" != "$digest" ]; then printf "digest %s\\n" "$path"; fail=1; continue; fi\n'
        '  found=$(stat -c %a "$target")\n'
        '  want=$(printf "%s" "$mode" | sed "s/^0*//")\n'
        '  if [ "$found" != "$want" ]; then printf "mode %s\\n" "$path"; fail=1; fi\n'
        f"done < {tree}.manifest\n"
        'if [ "$fail" != 0 ]; then exit 4; fi\n'
        "printf verified\n"
    )
    out = _run(host, transport, script).strip()
    if out != "verified":
        _fail(_label(plan), f"installed tree failed verification: {out}")


def _stage(host: Host, transport: Transport, plan: Plan, archive: Path, state_dir: Path) -> None:
    root = plan.root
    stage = f"{root}/staging/{plan.run}"
    _run(host, transport, f"set -eu\nmkdir -p {stage}\n")
    try:
        transport.upload(host, archive, f"{stage}/archive.tar.gz")
    except TransportError as error:
        raise LifecycleError(_label(plan), f"archive upload failed: {error}") from error
    digest = _run(
        host, transport, f"set -eu\nsha256sum < {stage}/archive.tar.gz | cut -d' ' -f1\n"
    ).strip()
    try:
        staged_bytes = int(_run(host, transport, f"set -eu\nwc -c < {stage}/archive.tar.gz\n").strip())
    except ValueError as error:
        raise LifecycleError(_label(plan), f"staged archive has no readable size: {error}") from error
    try:
        contract.verify_archive(plan.descriptor, digest, staged_bytes)
    except DeployError as error:
        raise LifecycleError(_label(plan), f"staged archive failed verification: {error}") from error
    _run(host, transport, f"set -eu\nrm -rf {stage}/tree\nmkdir -p {stage}/tree\ntar -xzf {stage}/archive.tar.gz -C {stage}/tree\n")
    _verify_tree(host, transport, plan, f"{stage}/tree", state_dir)


def _install_tree(host: Host, transport: Transport, plan: Plan, state_dir: Path) -> None:
    root = plan.root
    release = plan.descriptor.release
    stage = f"{root}/staging/{plan.run}"
    script = (
        "set -eu\n"
        f"mkdir -p {root}/releases\n"
        f"if [ -d {root}/releases/{release} ]; then printf present; else printf absent; fi\n"
    )
    if _run(host, transport, script).strip() != "present":
        _run(
            host,
            transport,
            f"set -eu\nrm -rf {root}/releases/{release}\nmkdir -p {root}/releases/{release}\n"
            f"tar -xzf {stage}/archive.tar.gz -C {root}/releases/{release}\n",
        )
    _verify_tree(host, transport, plan, f"{root}/releases/{release}", state_dir)


def _write_config(
    host: Host, transport: Transport, plan: Plan, entry: ConfigFile, state_dir: Path
) -> bool:
    want = hashlib.sha256(entry.content.encode()).hexdigest()
    current = _run(
        host,
        transport,
        f"set -eu\nif [ -f {entry.path} ]; then sha256sum < {entry.path} | cut -d' ' -f1; else printf missing; fi\n",
    ).strip()
    if current == want:
        return False
    _feed(host, transport, state_dir, f"{entry.path}.new", entry.content.encode())
    _run(
        host,
        transport,
        f"set -eu\nchmod {entry.mode} {entry.path}.new\nmv -f {entry.path}.new {entry.path}\n",
    )
    return True


def _configure(host: Host, transport: Transport, plan: Plan, state_dir: Path) -> tuple[str, ...]:
    changed: list[str] = []
    for entry in plan.config:
        if _write_config(host, transport, plan, entry, state_dir):
            changed.append(entry.path)
    return tuple(changed)


def _relink(host: Host, transport: Transport, plan: Plan) -> tuple[bool, str | None]:
    root = plan.root
    release = plan.descriptor.release
    out = _run(
        host,
        transport,
        f"set -eu\nif [ -L {root}/current ]; then readlink {root}/current; else printf missing; fi\n",
    ).strip()
    if out == f"releases/{release}":
        return False, release
    previous = out.removeprefix("releases/") if out.startswith("releases/") else None
    _run(
        host,
        transport,
        "set -eu\n"
        f"if [ -e {root}/current ] && [ ! -L {root}/current ]; then exit 5; fi\n"
        f"rm -f {root}/current\n"
        f"ln -s releases/{release} {root}/current\n",
    )
    return True, previous


def _enable(host: Host, transport: Transport, plan: Plan) -> tuple[str, ...]:
    enabled: list[str] = []
    for service in plan.services:
        _run(host, transport, f"set -eu\nrc-update add {service} default\n")
        enabled.append(service)
    return tuple(enabled)


def _restart(host: Host, transport: Transport, plan: Plan) -> tuple[str, ...]:
    restarted: list[str] = []
    for service in plan.services:
        _run(host, transport, f"set -eu\nrc-service {service} restart\n")
        restarted.append(service)
    return tuple(restarted)


def _check_probe(host: Host, transport: Transport, plan: Plan) -> None:
    probe = plan.probe
    if probe is None:
        return
    try:
        out = transport.run(host, probe.command, timeout=probe.timeout).stdout
    except TransportError as error:
        raise LifecycleError(_label(plan), f"readiness probe failed: {error}") from error
    if probe.expect not in out:
        raise LifecycleError(_label(plan), f"readiness probe missed {probe.expect!r}")


def _record_order(host: Host, transport: Transport, plan: Plan) -> None:
    root = plan.root
    release = plan.descriptor.release
    _run(
        host,
        transport,
        "set -eu\n"
        f"order={root}/releases/order\n"
        'touch "$order"\n'
        f'grep -v "^{release}$" "$order" > "$order.tmp" || true\n'
        f'printf "%s\\n" "{release}" >> "$order.tmp"\n'
        'mv -f "$order.tmp" "$order"\n',
    )


def _prune(host: Host, transport: Transport, plan: Plan, current: str) -> None:
    root = plan.root
    recorded = _run(host, transport, f"set -eu\ncat {root}/releases/order 2>/dev/null || true\n")
    ordered = [line.strip() for line in recorded.splitlines() if line.strip()]
    disk = _run(host, transport, f"set -eu\nls -1td {root}/releases/*/ 2>/dev/null || true\n")
    for line in disk.splitlines():
        name = line.strip().removesuffix("/").rsplit("/", 1)[-1]
        if name and name != "*" and name not in ordered:
            ordered.append(name)
    keep = {current}
    for release in reversed(ordered):
        if len(keep) >= plan.retain or release in keep:
            continue
        keep.add(release)
    for release in ordered:
        if release not in keep:
            _run(host, transport, f"set -eu\nrm -rf {root}/releases/{release} {root}/releases/{release}.manifest\n")


def _marker_id(plan: Plan) -> str:
    version = plan.mark_version or plan.descriptor.release
    return f"{plan.target.label}#{version}"


def _marker_path(state_dir: Path, plan: Plan) -> Path:
    return state_dir / "markers" / (_journal_path(state_dir, plan).stem + ".json")


def read_marker(state_dir: Path, plan: Plan) -> dict[str, Any]:
    marker = _read_journal(_marker_path(state_dir, plan)).get("marker", {})
    return marker if isinstance(marker, dict) else {}


def sync_markers(
    state_dir: Path,
    plan: Plan,
    emit: Callable[[str, str, str], None],
    message: str = "",
) -> str:
    path = _marker_path(state_dir, plan)
    journal = _read_journal(path)
    marker = journal.get("marker", {})
    if not isinstance(marker, dict):
        marker = {}
    ident = _marker_id(plan)
    if marker.get("id") == ident and marker.get("status") == "recorded":
        return "recorded"
    try:
        emit(ident, plan.mark_version or plan.descriptor.release, message)
    except Exception as error:
        journal["marker"] = {"id": ident, "status": "pending", "error": str(error)[:200]}
        _write_journal(path, journal)
        return "pending"
    journal["marker"] = {"id": ident, "status": "recorded"}
    _write_journal(path, journal)
    return "recorded"


def _load_plan(
    plan: Plan, archive: Path, state_dir: Path, now: datetime | None
) -> tuple[Path, dict[str, Any]]:
    try:
        contract.bind(plan.descriptor, plan.target)
    except DeployError as error:
        _fail(_label(plan), error.message)
    _check_root(plan)
    if plan.descriptor.kind != contract.NATIVE:
        _fail(_label(plan), f"kind {plan.descriptor.kind!r} needs a container backend")
    moment = now or datetime.now(timezone.utc)
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    stale = contract.observation_errors(plan.observed_at, moment, plan.max_age)
    if stale:
        _fail(_label(plan), f"stale observation: {stale[0]}")
    try:
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    except OSError as error:
        _fail(_label(plan), f"cannot read the archive: {error.strerror or error}")
    try:
        contract.verify_archive(plan.descriptor, digest, archive.stat().st_size)
    except DeployError as error:
        _fail(_label(plan), f"selected archive failed verification: {error}")
    path = _journal_path(state_dir, plan)
    journal = _read_journal(path)
    if journal.get("run") not in (None, plan.run):
        journal = {}
    journal["run"] = plan.run
    return path, journal


def _mark(path: Path, journal: dict[str, Any], step: str, **facts: Any) -> dict[str, Any]:
    steps = journal.get("steps", [])
    if not isinstance(steps, list):
        steps = []
    if step not in steps:
        steps.append(step)
    journal["steps"] = steps
    journal.update(facts)
    _write_journal(path, journal)
    return journal


def _receipt(state_dir: Path, plan: Plan, result: str, journal: dict[str, Any]) -> Receipt:
    receipt = Receipt(
        target=plan.target.label,
        release=plan.descriptor.release,
        result=result,
        previous=journal.get("previous"),
        restarted=tuple(journal.get("restarted", [])),
        marker=(journal.get("marker") or {}).get("status"),
        errors=tuple(journal.get("errors", [])),
    )
    name = _journal_path(state_dir, plan).stem + f".{plan.run}.receipt"
    atomic_json(state_dir, name, receipt.to_json())
    return receipt


def _rollback_to(
    host: Host, transport: Transport, plan: Plan, release: str, journal: dict[str, Any]
) -> None:
    root = plan.root
    present = _run(host, transport, f"set -eu\nif [ -d {root}/releases/{release} ]; then printf present; else printf absent; fi\n").strip()
    if present != "present":
        _fail(_label(plan), f"rollback release {release} is not retained")
    _run(
        host,
        transport,
        "set -eu\n"
        f"if [ -e {root}/current ] && [ ! -L {root}/current ]; then exit 5; fi\n"
        f"rm -f {root}/current\n"
        f"ln -s releases/{release} {root}/current\n",
    )
    journal["previous"] = release
    restarted = list(journal.get("restarted", []))
    for service in plan.services:
        _run(host, transport, f"set -eu\nrc-service {service} restart\n")
        if service not in restarted:
            restarted.append(service)
    journal["restarted"] = restarted


def _desired_digests(plan: Plan) -> dict[str, str]:
    return {entry.path: hashlib.sha256(entry.content.encode()).hexdigest() for entry in plan.config}


def deploy(
    host: Host,
    transport: Transport,
    plan: Plan,
    archive: Path,
    state_dir: Path,
    emit: Callable[[str, str, str], None] | None = None,
    now: datetime | None = None,
) -> Receipt:
    try:
        journal_path, journal = _load_plan(plan, archive, state_dir, now)
    except LifecycleError as error:
        journal = {"run": plan.run, "steps": [], "errors": [error.message]}
        return _receipt(state_dir, plan, "failed", journal)
    steps = journal.get("steps", [])
    if not isinstance(steps, list):
        steps = []
    try:
        _acquire(host, transport, plan)
        journal = _mark(journal_path, journal, "locked")
        current, digests = _read_current(host, transport, plan)
        journal = _mark(journal_path, journal, "read", previous=current)
        release = plan.descriptor.release
        changed = [path for path, want in _desired_digests(plan).items() if digests.get(path) != want]
        if "staged" not in steps:
            _stage(host, transport, plan, archive, state_dir)
        journal = _mark(journal_path, journal, "staged")
        if "installed" not in steps:
            _install_tree(host, transport, plan, state_dir)
        _record_order(host, transport, plan)
        journal = _mark(journal_path, journal, "installed")
        if "configured" not in steps:
            changed = list(_configure(host, transport, plan, state_dir))
        journal = _mark(journal_path, journal, "configured", configs_changed=changed)
        if "activated" not in steps:
            relinked, previous = _relink(host, transport, plan)
            journal = _mark(journal_path, journal, "activated", previous=previous)
        else:
            relinked = journal.get("previous") != release or current != release
            previous = journal.get("previous")
        if not relinked and not changed and current == release:
            try:
                _check_probe(host, transport, plan)
            except LifecycleError:
                try:
                    restarted = _restart(host, transport, plan)
                    journal = _mark(journal_path, journal, "restarted", restarted=list(restarted))
                    _check_probe(host, transport, plan)
                except LifecycleError as error:
                    journal = _mark(journal_path, journal, "failed", errors=[error.message])
                    return _receipt(state_dir, plan, "failed", journal)
                journal = _mark(journal_path, journal, "recovered")
                marker = sync_markers(state_dir, plan, emit) if emit is not None and plan.mark_version else None
                journal = _mark(journal_path, journal, "marked", marker=read_marker(state_dir, plan))
                return _receipt(state_dir, plan, "recovered", journal)
            journal = _mark(journal_path, journal, "no-op")
            marker = sync_markers(state_dir, plan, emit) if emit is not None and plan.mark_version else None
            journal = _mark(journal_path, journal, "marked", marker=read_marker(state_dir, plan))
            return _receipt(state_dir, plan, "no-op", journal)
        try:
            enabled = _enable(host, transport, plan)
            journal = _mark(journal_path, journal, "enabled", enabled=list(enabled))
            restarted = _restart(host, transport, plan)
            journal = _mark(journal_path, journal, "restarted", restarted=list(restarted))
            _check_probe(host, transport, plan)
        except LifecycleError as error:
            journal = _mark(journal_path, journal, "probe-failed", errors=[error.message])
            if previous is not None:
                try:
                    _rollback_to(host, transport, plan, previous, journal)
                    _check_probe(host, transport, plan)
                except LifecycleError as rollback_error:
                    journal = _mark(
                        journal_path, journal, "rollback-failed", errors=[rollback_error.message]
                    )
                    return _receipt(state_dir, plan, "rollback-failed", journal)
                journal = _mark(journal_path, journal, "rolled-back")
                return _receipt(state_dir, plan, "rolled-back", journal)
            journal = _mark(journal_path, journal, "failed")
            return _receipt(state_dir, plan, "failed", journal)
        journal = _mark(journal_path, journal, "healthy")
        _prune(host, transport, plan, release)
        _run(host, transport, f"set -eu\nrm -rf {plan.root}/staging/{plan.run}\n")
        journal = _mark(journal_path, journal, "pruned")
        marker = sync_markers(state_dir, plan, emit) if emit is not None and plan.mark_version else None
        journal = _read_journal(journal_path)
        journal = _mark(journal_path, journal, "marked", marker=read_marker(state_dir, plan))
        return _receipt(state_dir, plan, "deployed", journal)
    except LifecycleError as error:
        errors = journal.get("errors", [])
        if not isinstance(errors, list):
            errors = []
        errors.append(error.message)
        journal = _mark(journal_path, journal, "failed", errors=errors)
        return _receipt(state_dir, plan, "failed", journal)
    finally:
        _release(host, transport, plan)


def rollback(
    host: Host,
    transport: Transport,
    plan: Plan,
    release: str,
    state_dir: Path,
    now: datetime | None = None,
) -> Receipt:
    try:
        contract.bind(plan.descriptor, plan.target)
    except DeployError as error:
        journal = {"run": plan.run, "steps": [], "errors": [error.message]}
        return _receipt(state_dir, plan, "failed", journal)
    _check_root(plan)
    if plan.descriptor.kind != contract.NATIVE:
        _fail(_label(plan), f"kind {plan.descriptor.kind!r} needs a container backend")
    moment = now or datetime.now(timezone.utc)
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    stale = contract.observation_errors(plan.observed_at, moment, plan.max_age)
    if stale:
        journal = {"run": plan.run, "steps": [], "errors": [f"stale observation: {stale[0]}"]}
        return _receipt(state_dir, plan, "failed", journal)
    journal_path = _journal_path(state_dir, plan)
    journal = _read_journal(journal_path)
    if journal.get("run") not in (None, plan.run):
        journal = {}
    journal["run"] = plan.run
    try:
        _acquire(host, transport, plan)
        try:
            _rollback_to(host, transport, plan, release, journal)
            _check_probe(host, transport, plan)
        except LifecycleError as error:
            errors = journal.get("errors", [])
            if not isinstance(errors, list):
                errors = []
            errors.append(error.message)
            journal = _mark(journal_path, journal, "rollback-failed", errors=errors)
            return _receipt(state_dir, plan, "rollback-failed", journal)
        journal = _mark(journal_path, journal, "rolled-back")
        return _receipt(state_dir, plan, "rolled-back", journal)
    except LifecycleError as error:
        journal = _mark(journal_path, journal, "failed", errors=[error.message])
        return _receipt(state_dir, plan, "failed", journal)
    finally:
        _release(host, transport, plan)
