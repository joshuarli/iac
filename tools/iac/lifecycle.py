from __future__ import annotations

import hashlib
import json
import os
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

from . import deploy as contract
from .deploy import ConfigFile, DeployError, Descriptor, Probe, Target
from .deploy import check_desired
from .inventory import Host
from .plan import atomic_json
from .transport import Transport, TransportError

SCHEMA = 1


class LifecycleError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{location}: {message}")


def _fail(location: str, message: str) -> None:
    raise LifecycleError(location, message)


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
    try:
        check_desired(
            contract.Desired(
                target=plan.target,
                root=plan.root,
                services=plan.services,
                config=plan.config,
                probe=plan.probe,
                retain=plan.retain,
            ),
            _label(plan),
        )
    except DeployError as error:
        _fail(_label(plan), error.message)
    if not plan.run or "/" in plan.run:
        _fail(_label(plan), "run must be a non-empty single path component")


def _journal_key(state_dir: Path, label: str, run: str) -> Path:
    name = label.replace(":", "_").replace("@", "_")
    return state_dir / f"{name}.json"


def _journal_path(state_dir: Path, plan: Plan) -> Path:
    return _journal_key(state_dir, plan.target.label, plan.run)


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


def _acquire(host: Host, transport: Transport, root: str, run: str) -> None:
    script = (
        "set -eu\n"
        f"mkdir -p {root}/deploy\n"
        f"if mkdir {root}/deploy/lock 2>/dev/null; then\n"
        f"  printf '%s' '{run}' > {root}/deploy/lock/run\n"
        "  printf locked\n"
        "else\n"
        f"  holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n"
        f"  if [ \"$holder\" = '{run}' ]; then printf resumed; else printf \"held by %s\" \"$holder\"; exit 3; fi\n"
        "fi\n"
    )
    try:
        transport.run(host, script)
    except TransportError as error:
        if "exited 3" in str(error):
            _fail(root, "target lock is held by another run")
        raise LifecycleError(root, str(error)) from error


def _release(host: Host, transport: Transport, root: str, run: str) -> None:
    script = (
        "set -eu\n"
        f"holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n"
        f"if [ \"$holder\" = '{run}' ]; then rm -f {root}/deploy/lock/run; rmdir {root}/deploy/lock 2>/dev/null || true; fi\n"
    )
    try:
        transport.run(host, script)
    except TransportError:
        pass


def _read_current(
    host: Host, transport: Transport, root: str, config: tuple[ConfigFile, ...]
) -> tuple[str | None, dict[str, str]]:
    wants = " ".join(entry.path for entry in config)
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
    lines = []
    for item in sorted(plan.descriptor.files, key=lambda item: item.path):
        if item.link is not None:
            lines.append(f"l {item.link} {item.path}\n")
        else:
            lines.append(f"{item.mode} {item.bytes} {item.sha256} {item.path}\n")
    return "".join(lines)


def _verify_tree(host: Host, transport: Transport, plan: Plan, tree: str, state_dir: Path) -> None:
    _feed(host, transport, state_dir, f"{tree}.manifest", _manifest(plan).encode())
    script = (
        "set -eu\n"
        "fail=0\n"
        f"while read -r kind a b c; do\n"
        '  if [ "$kind" = l ]; then\n'
        f"    target={tree}/\"$b\"\n"
        '    if [ ! -L "$target" ]; then printf "absent %s\\n" "$b"; fail=1; continue; fi\n'
        '    actual=$(readlink "$target")\n'
        '    if [ "$actual" != "$a" ]; then printf "link %s\\n" "$b"; fail=1; continue; fi\n'
        "    continue\n"
        "  fi\n"
        "  mode=$kind; bytes=$a; digest=$b; path=$c\n"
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


def _install_tree(
    host: Host, transport: Transport, plan: Plan, state_dir: Path, journal: dict[str, Any]
) -> None:
    root = plan.root
    release = plan.descriptor.release
    stage = f"{root}/staging/{plan.run}"
    script = (
        "set -eu\n"
        f"mkdir -p {root}/releases\n"
        f"if [ -d {root}/releases/{release} ]; then printf present; else printf absent; fi\n"
    )
    installed = journal.get("installed_digests", {})
    if not isinstance(installed, dict):
        installed = {}
    digest = plan.descriptor.archive_sha256
    if _run(host, transport, script).strip() != "present" or installed.get(release) != digest:
        _run(
            host,
            transport,
            f"set -eu\nrm -rf {root}/releases/{release}\nmkdir -p {root}/releases/{release}\n"
            f"tar -xzf {stage}/archive.tar.gz -C {root}/releases/{release}\n",
        )
        installed[release] = digest
        journal["installed_digests"] = installed
    _verify_tree(host, transport, plan, f"{root}/releases/{release}", state_dir)


def _read_config(host: Host, transport: Transport, path: str) -> tuple[str, str] | None:
    out = _run(
        host,
        transport,
        f"set -eu\nif [ -f {path} ]; then stat -c %a {path}; cat {path}; else printf missing; fi\n",
    )
    if out == "missing":
        return None
    mode, _, content = out.partition("\n")
    return mode.strip(), content


def _write_config(
    host: Host, transport: Transport, plan: Plan, entry: ConfigFile, state_dir: Path
) -> tuple[bool, tuple[str, str] | None]:
    want = hashlib.sha256(entry.content.encode()).hexdigest()
    current = _run(
        host,
        transport,
        f"set -eu\nif [ -f {entry.path} ]; then sha256sum < {entry.path} | cut -d' ' -f1; else printf missing; fi\n",
    ).strip()
    if current == want:
        return False, None
    previous = _read_config(host, transport, entry.path)
    _feed(host, transport, state_dir, f"{entry.path}.new", entry.content.encode())
    _run(
        host,
        transport,
        f"set -eu\nchmod {entry.mode} {entry.path}.new\nmv -f {entry.path}.new {entry.path}\n",
    )
    return True, previous


def _configure(
    host: Host, transport: Transport, plan: Plan, state_dir: Path
) -> tuple[tuple[str, ...], dict[str, Any]]:
    changed: list[str] = []
    backup: dict[str, Any] = {}
    for entry in plan.config:
        updated, previous = _write_config(host, transport, plan, entry, state_dir)
        if updated:
            changed.append(entry.path)
            backup[entry.path] = None if previous is None else {"mode": previous[0], "content": previous[1]}
    return tuple(changed), backup


def _restore_config(
    host: Host,
    transport: Transport,
    state_dir: Path,
    path: str,
    saved: Any,
) -> None:
    if saved is None:
        _run(host, transport, f"set -eu\nrm -f {path}\n")
        return
    if not isinstance(saved, dict):
        _fail(path, "config backup is not a table")
    _feed(host, transport, state_dir, f"{path}.new", saved["content"].encode())
    _run(
        host,
        transport,
        f"set -eu\nchmod {saved['mode']} {path}.new\nmv -f {path}.new {path}\n",
    )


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


def _stop(host: Host, transport: Transport, plan: Plan) -> None:
    for service in plan.services:
        _run(host, transport, f"set -eu\nrc-service {service} stop\n")


def _start(host: Host, transport: Transport, plan: Plan) -> None:
    for service in plan.services:
        _run(host, transport, f"set -eu\nrc-service {service} start\n")


def _target_digest(host: Host, transport: Transport, path: str) -> str:
    out = _run(host, transport, f"set -eu\nsha256sum < {path} | cut -d' ' -f1\n").strip()
    if not contract.SHA256.fullmatch(out):
        _fail(host.id, f"snapshot {path!r} has no readable digest")
    return out


def _fresh(plan: Plan, now: datetime | None) -> None:
    moment = now or datetime.now(timezone.utc)
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    stale = contract.observation_errors(plan.observed_at, moment, plan.max_age)
    if stale:
        _fail(_label(plan), f"stale observation: {stale[0]}")


def _snapshot_id(plan: Plan, spec: contract.SnapshotSpec) -> str:
    return f"{_label(plan)}#{spec.path.rsplit('/', 1)[-1]}"


def export_snapshot(
    host: Host,
    transport: Transport,
    plan: Plan,
    spec: contract.SnapshotSpec,
    state_dir: Path,
    now: datetime | None = None,
) -> str:
    _check_root(plan)
    _fresh(plan, now)
    _acquire(host, transport, plan.root, plan.run)
    try:
        _stop(host, transport, plan)
        try:
            out = transport.run(host, spec.command, timeout=spec.timeout).stdout
        except TransportError as error:
            raise LifecycleError(_label(plan), f"export failed: {error}") from error
        finally:
            _start(host, transport, plan)
        if spec.expect not in out:
            _fail(_label(plan), f"export missed {spec.expect!r}")
        digest = _target_digest(host, transport, spec.path)
        _check_probe(host, transport, plan.probe, _label(plan))
        path = _journal_path(state_dir, plan)
        journal = _read_journal(path)
        snapshots = journal.get("snapshots", {})
        if not isinstance(snapshots, dict):
            snapshots = {}
        snapshots[_snapshot_id(plan, spec)] = {"path": spec.path, "digest": digest}
        journal["snapshots"] = snapshots
        _write_journal(path, journal)
        return digest
    finally:
        _release(host, transport, plan.root, plan.run)


def import_snapshot(
    host: Host,
    transport: Transport,
    plan: Plan,
    spec: contract.SnapshotSpec,
    digest: str,
    state_dir: Path,
    source: Path | None = None,
    now: datetime | None = None,
) -> None:
    _check_root(plan)
    _fresh(plan, now)
    _acquire(host, transport, plan.root, plan.run)
    try:
        if source is not None:
            _feed(host, transport, state_dir, spec.path, source.read_bytes())
        if _target_digest(host, transport, spec.path) != digest:
            _fail(_label(plan), "snapshot digest does not match the recorded export")
        _stop(host, transport, plan)
        try:
            out = transport.run(host, spec.command, timeout=spec.timeout).stdout
        except TransportError as error:
            raise LifecycleError(_label(plan), f"import failed: {error}") from error
        finally:
            _start(host, transport, plan)
        if spec.expect not in out:
            _fail(_label(plan), f"import missed {spec.expect!r}")
        _check_probe(host, transport, plan.probe, _label(plan))
        path = _journal_path(state_dir, plan)
        journal = _read_journal(path)
        journal["restored"] = _snapshot_id(plan, spec)
        _write_journal(path, journal)
    finally:
        _release(host, transport, plan.root, plan.run)


def _check_probe(host: Host, transport: Transport, probe: Probe | None, label: str) -> None:
    if probe is None:
        return
    try:
        out = transport.run(host, probe.command, timeout=probe.timeout).stdout
    except TransportError as error:
        raise LifecycleError(label, f"readiness probe failed: {error}") from error
    if probe.expect not in out:
        raise LifecycleError(label, f"readiness probe missed {probe.expect!r}")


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


def _marker_key(state_dir: Path, label: str) -> Path:
    name = label.replace(":", "_").replace("@", "_")
    return state_dir / "markers" / f"{name}.json"


def read_marker(state_dir: Path, label: str) -> dict[str, Any]:
    marker = _read_journal(_marker_key(state_dir, label)).get("marker", {})
    return marker if isinstance(marker, dict) else {}


def sync_markers(
    state_dir: Path,
    label: str,
    version: str,
    emit: Callable[[str, str, str], None],
    message: str = "",
) -> str:
    path = _marker_key(state_dir, label)
    journal = _read_journal(path)
    marker = journal.get("marker", {})
    if not isinstance(marker, dict):
        marker = {}
    ident = f"{label}#{version}"
    if marker.get("id") == ident and marker.get("status") == "recorded":
        return "recorded"
    try:
        emit(ident, version, message)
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
    host: Host,
    transport: Transport,
    root: str,
    services: tuple[str, ...],
    release: str,
    journal: dict[str, Any],
    restore: dict[str, Any] | None,
    state_dir: Path,
) -> None:
    present = _run(host, transport, f"set -eu\nif [ -d {root}/releases/{release} ]; then printf present; else printf absent; fi\n").strip()
    if present != "present":
        _fail(root, f"rollback release {release} is not retained")
    _run(
        host,
        transport,
        "set -eu\n"
        f"if [ -e {root}/current ] && [ ! -L {root}/current ]; then exit 5; fi\n"
        f"rm -f {root}/current\n"
        f"ln -s releases/{release} {root}/current\n",
    )
    journal["previous"] = release
    if restore:
        for path, saved in restore.items():
            _restore_config(host, transport, state_dir, path, saved)
        journal["config_restored"] = sorted(restore)
    restarted = list(journal.get("restarted", []))
    for service in services:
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
        _acquire(host, transport, plan.root, plan.run)
        journal = _mark(journal_path, journal, "locked")
        current, digests = _read_current(host, transport, plan.root, plan.config)
        journal = _mark(journal_path, journal, "read", previous=current)
        release = plan.descriptor.release
        changed = [path for path, want in _desired_digests(plan).items() if digests.get(path) != want]
        if "staged" not in steps:
            _stage(host, transport, plan, archive, state_dir)
        journal = _mark(journal_path, journal, "staged")
        if "installed" not in steps:
            _install_tree(host, transport, plan, state_dir, journal)
        _record_order(host, transport, plan)
        journal = _mark(journal_path, journal, "installed")
        if "configured" not in steps:
            changed, backup = _configure(host, transport, plan, state_dir)
            journal = _mark(
                journal_path, journal, "configured", configs_changed=changed, config_backup=backup
            )
        else:
            backup = journal.get("config_backup", {})
            if not isinstance(backup, dict):
                backup = {}
        if "activated" not in steps:
            relinked, previous = _relink(host, transport, plan)
            journal = _mark(journal_path, journal, "activated", previous=previous)
        else:
            relinked = journal.get("previous") != release or current != release
            previous = journal.get("previous")
        if not relinked and not changed and current == release:
            try:
                _check_probe(host, transport, plan.probe, plan.target.label)
            except LifecycleError:
                try:
                    restarted = _restart(host, transport, plan)
                    journal = _mark(journal_path, journal, "restarted", restarted=list(restarted))
                    _check_probe(host, transport, plan.probe, plan.target.label)
                except LifecycleError as error:
                    journal = _mark(journal_path, journal, "failed", errors=[error.message])
                    return _receipt(state_dir, plan, "failed", journal)
                journal = _mark(journal_path, journal, "recovered")
                marker = None
                if emit is not None and plan.mark_version:
                    marker = sync_markers(state_dir, plan.target.label, plan.mark_version, emit)
                journal = _mark(journal_path, journal, "marked", marker=read_marker(state_dir, plan.target.label))
                return _receipt(state_dir, plan, "recovered", journal)
            journal = _mark(journal_path, journal, "no-op")
            if emit is not None and plan.mark_version:
                sync_markers(state_dir, plan.target.label, plan.mark_version, emit)
            journal = _mark(journal_path, journal, "marked", marker=read_marker(state_dir, plan.target.label))
            return _receipt(state_dir, plan, "no-op", journal)
        try:
            enabled = _enable(host, transport, plan)
            journal = _mark(journal_path, journal, "enabled", enabled=list(enabled))
            restarted = _restart(host, transport, plan)
            journal = _mark(journal_path, journal, "restarted", restarted=list(restarted))
            _check_probe(host, transport, plan.probe, plan.target.label)
        except LifecycleError as error:
            journal = _mark(journal_path, journal, "probe-failed", errors=[error.message])
            if previous is not None:
                try:
                    _rollback_to(
                        host, transport, plan.root, plan.services, previous, journal,
                        backup, state_dir,
                    )
                    _check_probe(host, transport, plan.probe, plan.target.label)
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
        if emit is not None and plan.mark_version:
            sync_markers(state_dir, plan.target.label, plan.mark_version, emit)
        journal = _read_journal(journal_path)
        journal = _mark(journal_path, journal, "marked", marker=read_marker(state_dir, plan.target.label))
        return _receipt(state_dir, plan, "deployed", journal)
    except LifecycleError as error:
        errors = journal.get("errors", [])
        if not isinstance(errors, list):
            errors = []
        errors.append(error.message)
        journal = _mark(journal_path, journal, "failed", errors=errors)
        return _receipt(state_dir, plan, "failed", journal)
    finally:
        _release(host, transport, plan.root, plan.run)


def _rollback_receipt(
    state_dir: Path, desired: contract.Desired, release: str, result: str, journal: dict[str, Any]
) -> Receipt:
    receipt = Receipt(
        target=desired.target.label,
        release=release,
        result=result,
        previous=journal.get("previous"),
        restarted=tuple(journal.get("restarted", [])),
        marker=None,
        errors=tuple(journal.get("errors", [])),
    )
    name = _journal_key(state_dir, desired.target.label, journal.get("run", "run")).stem + ".receipt"
    atomic_json(state_dir, name, receipt.to_json())
    return receipt


def rollback(
    host: Host,
    transport: Transport,
    desired: contract.Desired,
    release: str,
    state_dir: Path,
    *,
    run: str,
    observed_at: str = "",
    max_age: int = 300,
    now: datetime | None = None,
) -> Receipt:
    label = desired.target.label
    try:
        check_desired(desired, label)
    except DeployError as error:
        return _rollback_receipt(state_dir, desired, release, "failed", {"run": run, "errors": [error.message]})
    if not run or "/" in run:
        return _rollback_receipt(state_dir, desired, release, "failed", {"run": run, "errors": ["run must be a non-empty single path component"]})
    moment = now or datetime.now(timezone.utc)
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    stale = contract.observation_errors(observed_at, moment, max_age)
    if stale:
        return _rollback_receipt(
            state_dir, desired, release, "failed", {"run": run, "errors": [f"stale observation: {stale[0]}"]}
        )
    journal_path = _journal_key(state_dir, label, run)
    journal = _read_journal(journal_path)
    if journal.get("run") not in (None, run):
        journal = {}
    journal["run"] = run
    try:
        _acquire(host, transport, desired.root, run)
        try:
            restore = journal.get("config_backup")
            if not isinstance(restore, dict):
                restore = None
            _rollback_to(
                host, transport, desired.root, desired.services, release, journal, restore, state_dir,
            )
            _check_probe(host, transport, desired.probe, label)
        except LifecycleError as error:
            errors = journal.get("errors", [])
            if not isinstance(errors, list):
                errors = []
            errors.append(error.message)
            journal = _mark(journal_path, journal, "rollback-failed", errors=errors)
            return _rollback_receipt(state_dir, desired, release, "rollback-failed", journal)
        journal = _mark(journal_path, journal, "rolled-back")
        return _rollback_receipt(state_dir, desired, release, "rolled-back", journal)
    except LifecycleError as error:
        journal = _mark(journal_path, journal, "failed", errors=[error.message])
        return _rollback_receipt(state_dir, desired, release, "failed", journal)
    finally:
        _release(host, transport, desired.root, run)
