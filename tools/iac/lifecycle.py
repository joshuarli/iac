from __future__ import annotations

import fcntl
import hashlib
import json
import math
import os
import re
import secrets
import shlex
import socket
import sys
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

from . import deploy as contract
from .deploy import ConfigFile, DeployError, Descriptor, Probe, Restart, Target
from .deploy import check_desired
from .inventory import Host
from .plan import atomic_bytes, atomic_json
from .transport import Transport, TransportError

SCHEMA = 2
RUN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$")
CONTAINER_TIMEOUT = 600
RETAIN_CONTAINER = 2
PROBE_RETRY_SECONDS = 2
SETTLED = frozenset(
    {"deployed", "no-op", "recovered", "rolled-back", "rollback-failed", "failed", "abandoned", "superseded"}
)



@dataclass(frozen=True)
class Marker:
    id: str
    version: str
    message: str
    at_ms: int


Emit = Callable[[Marker], None]


class MarkerRejected(Exception):
    """Stats permanently refused a marker; retrying the same marker cannot succeed."""


class LifecycleError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{location}: {message}")


def _fail(location: str, message: str) -> None:
    raise LifecycleError(location, message)


def new_run(now: datetime | None = None) -> str:
    moment = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    return f"{moment:%Y%m%dT%H%M%S%fZ}-{secrets.token_hex(4)}"


def _check_run(run: str, label: str) -> None:
    if not RUN.fullmatch(run):
        _fail(label, f"run {run!r} is not a safe run identity")


@dataclass(frozen=True)
class Observed:
    current: str | None
    configs: tuple[tuple[str, str], ...]

    def to_json(self) -> dict[str, Any]:
        return {"current": self.current, "configs": dict(self.configs)}


@dataclass(frozen=True)
class ContainerObserved:
    id: str | None
    started_at: str | None
    image_id: str | None

    def to_json(self) -> dict[str, Any]:
        return {"id": self.id, "started_at": self.started_at, "image_id": self.image_id}


@dataclass(frozen=True)
class Plan:
    target: Target
    descriptor: Descriptor
    root: str
    run: str
    observed: Observed
    services: tuple[str, ...] = ()
    config: tuple[ConfigFile, ...] = ()
    probe: Probe | None = None
    retain: int = 2
    restart: Restart | None = None
    restart_on_release: bool = True
    account: contract.Account | None = None
    secrets: tuple[contract.SecretFile, ...] = ()


@dataclass(frozen=True)
class ContainerPlan:
    target: Target
    descriptor: Descriptor
    run: str
    observed: ContainerObserved
    mode: str
    container: str
    port: int
    health_host: str
    install_root: str
    staging_root: str
    activator: tuple[str, ...]
    mounts: tuple[str, ...]
    probe: Probe
    retain: int = RETAIN_CONTAINER


@dataclass(frozen=True)
class Receipt:
    target: str
    run: str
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
            "run": self.run,
            "release": self.release,
            "result": self.result,
            "previous": self.previous,
            "restarted": list(self.restarted),
            "marker": self.marker,
            "errors": list(self.errors),
        }


def _read_json(path: Path) -> dict[str, Any]:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except (UnicodeDecodeError, json.JSONDecodeError):
        return {}
    return document if isinstance(document, dict) else {}


def _write_json(path: Path, document: dict[str, Any]) -> None:
    atomic_json(path.parent, path.name, document)


@dataclass(frozen=True)
class _Remote:
    host: Host
    transport: Transport
    directory: str


def _compact(document: dict[str, Any]) -> str:
    return json.dumps(document, sort_keys=True, separators=(",", ":")) + "\n"


class Store:
    """Lifecycle state for one target: kept on the target under <root>/deploy/state, cached in the controller's state directory."""

    def __init__(self, state_dir: Path, label: str) -> None:
        self.state_dir = state_dir
        self.label = label
        self.name = label.replace(":", "_").replace("@", "_").replace("/", "_")
        self.remote: _Remote | None = None

    def mirror(self, relative: str, document: dict[str, Any]) -> None:
        """Write one state file on the target through a temporary file and a rename."""
        if self.remote is None:
            return
        path = f"{self.remote.directory}/{relative}"
        script = f"set -eu\numask 077\nmkdir -p {path.rsplit('/', 1)[0]}\ncat > {path}.new || {{ rm -f {path}.new; exit 1; }}\nmv -f {path}.new {path}\n"
        try:
            self.remote.transport.run(self.remote.host, script, stdin=_compact(document))
        except TransportError as error:
            raise LifecycleError(self.label, f"cannot record {relative} on the target: {error}") from error

    @property
    def journal_path(self) -> Path:
        return self.state_dir / f"{self.name}.json"

    def journal(self) -> dict[str, Any]:
        return _read_json(self.journal_path)

    def write_journal(self, journal: dict[str, Any], *, required: bool = True) -> None:
        """Record the journal on the target before the controller; a required write fails the step when the target copy fails."""
        try:
            self.mirror("journal.json", journal)
        except LifecycleError:
            _write_json(self.journal_path, journal)
            if required:
                raise
            return
        _write_json(self.journal_path, journal)

    def release_path(self, release: str) -> Path:
        return self.state_dir / "releases" / self.name / f"{release}.json"

    def release(self, release: str) -> dict[str, Any] | None:
        if not contract.RELEASE.fullmatch(release):
            return None
        record = _read_json(self.release_path(release))
        return record if record.get("release") == release else None

    def record_release(self, record: dict[str, Any]) -> None:
        self.mirror(f"releases/{record['release']}.json", record)
        _write_json(self.release_path(record["release"]), record)

    def recorded_releases(self) -> list[str]:
        directory = self.state_dir / "releases" / self.name
        return sorted(path.stem for path in directory.glob("*.json")) if directory.is_dir() else []

    @property
    def activations_path(self) -> Path:
        return self.state_dir / "activations" / f"{self.name}.json"

    def activations(self) -> list[dict[str, Any]]:
        items = _read_json(self.activations_path).get("activations", [])
        return [item for item in items if isinstance(item, dict)] if isinstance(items, list) else []

    def write_activations(self, items: list[dict[str, Any]]) -> None:
        document = {"schema": SCHEMA, "activations": items}
        _write_json(self.activations_path, document)
        try:
            self.mirror("activations.json", document)
        except LifecycleError:
            # Best effort: attach() pushes the controller's activations to the target at its next operation.
            pass

    def receipt(self, receipt: Receipt) -> None:
        run = receipt.run if RUN.fullmatch(receipt.run) else f"rejected-{secrets.token_hex(4)}"
        atomic_json(self.state_dir, f"{self.name}.{run}.receipt", receipt.to_json())


def _mark(store: Store, journal: dict[str, Any], step: str, **facts: Any) -> dict[str, Any]:
    steps = journal.setdefault("steps", [])
    if step not in steps:
        steps.append(step)
    journal.update(facts)
    store.write_journal(journal)
    return journal


def _error(store: Store, journal: dict[str, Any], message: str) -> None:
    journal.setdefault("errors", []).append(message)
    store.write_journal(journal, required=False)


def _settle(store: Store, journal: dict[str, Any], result: str) -> dict[str, Any]:
    journal["result"] = result
    store.write_journal(journal, required=False)
    return journal


def _finish(store: Store, journal: dict[str, Any], result: str, emit: Emit | None) -> Receipt:
    journal = _settle(store, journal, result)
    marker = None
    if emit is not None:
        sync_markers(store, emit)
    for item in store.activations():
        if item.get("id") == journal.get("run") and item.get("marker") != "none":
            marker = item.get("marker")
    receipt = Receipt(
        target=store.label,
        run=journal["run"],
        release=journal.get("release", ""),
        result=result,
        previous=journal.get("previous"),
        restarted=tuple(journal.get("restarted", [])),
        marker=marker,
        errors=tuple(journal.get("errors", [])),
    )
    store.receipt(receipt)
    return receipt


def _early(store: Store, run: str, release: str, message: str) -> Receipt:
    receipt = Receipt(store.label, run, release, "failed", None, (), None, (message,))
    store.receipt(receipt)
    return receipt


def _activate_log(
    store: Store, journal: dict[str, Any], release: str, kind: str, result: str, *, marked: bool
) -> None:
    """Record what runs after this run; only a healthy activation of a workload with a marker service queues a Stats marker."""
    items = [item for item in store.activations() if item.get("id") != journal["run"]]
    items.append(
        {
            "id": journal["run"],
            "release": release,
            "previous": journal.get("previous"),
            "kind": kind,
            "result": result,
            "at_ms": time.time_ns() // 1_000_000,
            "marker": "pending" if marked and journal.get("markers", True) else "none",
        }
    )
    store.write_activations(items)
    journal["activation"] = journal["run"]
    store.write_journal(journal)


def marker_id(label: str, run: str) -> str:
    """Stats marker ids allow letters, digits and ._:-; one id per activation run."""
    workload_environment, _, host = label.partition("@")
    _, _, environment = workload_environment.partition(":")
    return f"{environment}:{host}:{run}"[:128]


def sync_markers(store: Store, emit: Emit) -> dict[str, int]:
    items = store.activations()
    counts = {"recorded": 0, "pending": 0, "rejected": 0}
    blocked = False
    for item in items:
        if item.get("marker") != "pending":
            continue
        if blocked:
            counts["pending"] += 1
            continue
        marker = Marker(
            id=marker_id(store.label, item["id"]),
            version=item["release"],
            message=f"iac {item['kind']} {item['release']}",
            at_ms=item["at_ms"],
        )
        try:
            emit(marker)
        except MarkerRejected as error:
            item["marker"] = "rejected"
            item["marker_error"] = str(error)[:200]
            counts["rejected"] += 1
            continue
        except Exception as error:
            item["marker_error"] = str(error)[:200]
            counts["pending"] += 1
            blocked = True
            continue
        item["marker"] = "recorded"
        item.pop("marker_error", None)
        counts["recorded"] += 1
    store.write_activations(items)
    return counts


def previous_release(store: Store, current: str | None) -> str | None:
    for item in reversed(store.activations()):
        if item.get("release") != current:
            continue
        previous = item.get("previous")
        if isinstance(previous, str) and previous != current and store.release(previous):
            return previous
    return None


def _state_directory(root: str) -> str:
    return f"{root}/deploy/state"


def _journal_rank(journal: dict[str, Any]) -> tuple[str, bool, int, int]:
    """Order two journals: the later run, then a settled one, then the one with more steps and errors."""
    return (
        str(journal.get("run", "")),
        "result" in journal,
        len(journal.get("steps", [])),
        len(journal.get("errors", [])),
    )


def _merge_activations(*sources: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Union activations by id; a marker another controller already recorded or that Stats rejected stays settled."""
    merged: dict[str, dict[str, Any]] = {}
    for items in sources:
        for item in items:
            ident = item.get("id")
            if not isinstance(ident, str):
                continue
            known = merged.get(ident)
            if known is None or (known.get("marker") == "pending" and item.get("marker") != "pending"):
                merged[ident] = item
    return sorted(merged.values(), key=lambda item: (item.get("at_ms", 0), item["id"]))


def _read_remote(host: Host, transport: Transport, directory: str) -> dict[str, dict[str, Any]]:
    script = (
        "set -eu\n"
        f"[ -d {directory} ] || exit 0\n"
        f"cd {directory}\n"
        "for f in journal.json activations.json releases/*.json; do\n"
        "  [ -f \"$f\" ] || continue\n"
        "  printf '%s ' \"$f\"; cat \"$f\"\n"
        "done\n"
    )
    files: dict[str, dict[str, Any]] = {}
    for line in _run(host, transport, script).splitlines():
        name, _, text = line.partition(" ")
        try:
            document = json.loads(text)
        except json.JSONDecodeError as error:
            raise LifecycleError(host.id, f"{directory}/{name} on the target is not JSON: {error}") from error
        if isinstance(document, dict):
            files[name] = document
    return files


def attach(store: Store, host: Host, transport: Transport, root: str, *, push: bool = True) -> Store:
    """Bind store to the target's state and reconcile the two copies.

    The target copy wins: it carries what every controller recorded. Records
    only this controller holds (written before the target kept state, or while
    the target was unreachable) are pushed to the target unless push is false.
    """
    directory = _state_directory(root)
    files = _read_remote(host, transport, directory)
    store.remote = _Remote(host, transport, directory) if push else None
    for name, record in files.items():
        release = record.get("release")
        if (
            name.startswith("releases/")
            and isinstance(release, str)
            and contract.RELEASE.fullmatch(release)
            and name == f"releases/{release}.json"
            and store.release(release) != record
        ):
            _write_json(store.release_path(release), record)
    if push:
        for release in store.recorded_releases():
            if f"releases/{release}.json" not in files and (record := store.release(release)) is not None:
                store.mirror(f"releases/{release}.json", record)
    local = store.activations()
    remote = [item for item in files.get("activations.json", {}).get("activations", []) if isinstance(item, dict)]
    merged = _merge_activations(remote, local)
    if merged != local:
        _write_json(store.activations_path, {"schema": SCHEMA, "activations": merged})
    if push and merged != remote:
        store.mirror("activations.json", {"schema": SCHEMA, "activations": merged})
    mine, theirs = store.journal(), files.get("journal.json", {})
    if theirs and (not mine or _journal_rank(theirs) >= _journal_rank(mine)):
        if theirs != mine:
            _write_json(store.journal_path, theirs)
    elif mine and push:
        store.mirror("journal.json", mine)
    return store


def _run(host: Host, transport: Transport, script: str, *, timeout: int | None = None) -> str:
    try:
        if timeout is None:
            return transport.run(host, script).stdout
        return transport.run(host, script, timeout=timeout).stdout
    except TransportError as error:
        raise LifecycleError(host.id, str(error)) from error


def _feed(host: Host, transport: Transport, state_dir: Path, dest: str, data: bytes) -> None:
    uploads = state_dir / "uploads"
    digest = hashlib.sha256(data).hexdigest()
    tmp = uploads / digest
    if not tmp.is_file() or hashlib.sha256(tmp.read_bytes()).hexdigest() != digest:
        atomic_bytes(uploads, digest, data)
    try:
        transport.upload(host, tmp, dest)
    except TransportError as error:
        raise LifecycleError(host.id, f"upload to {dest} failed: {error}") from error


_CLAIMS: dict[str, int] = {}


def _claim_path(state_dir: Path, run: str) -> Path:
    return state_dir / "runs" / f"{run}.lock"


def _flock(path: Path) -> int | None:
    """Open path and take its exclusive lock without waiting; None while another open file holds it."""
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def _claim(state_dir: Path, run: str, label: str) -> None:
    """Hold run's claim file for as long as this process works on the run; the kernel drops it when the process dies."""
    path = _claim_path(state_dir, run)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = _flock(path)
    if fd is None:
        _fail(label, f"run {run} is still active in another iac process on this controller")
    _CLAIMS[run] = fd


def _unclaim(state_dir: Path, run: str, *, remove: bool) -> None:
    fd = _CLAIMS.pop(run, None)
    if fd is not None:
        os.close(fd)
    if remove:
        _claim_path(state_dir, run).unlink(missing_ok=True)


def _owner(state_dir: Path, run: str) -> str:
    return f"{socket.gethostname()}\n{_claim_path(state_dir, run).resolve()}"


def _prove_stopped(owner: str, state_dir: Path, run: str, label: str, takeover: str | None) -> None:
    """Refuse to settle run unless its original process is proven gone or the operator takes the run over by name."""
    host, _, path = owner.partition("\n")
    if takeover == run:
        return
    if host == socket.gethostname() and path:
        claim = Path(path)
        if claim == _claim_path(state_dir, run).resolve():
            return
        if claim.is_file():
            fd = _flock(claim)
            if fd is None:
                _fail(label, f"run {run} is still active in another iac process on this controller")
            os.close(fd)
            return
    who = f"controller {host}" if host else "an unrecorded controller"
    _fail(
        label,
        f"interrupted run {run} belongs to {who}; once that controller has stopped, "
        f"settle it with `iac settle {label.partition('@')[0]} --takeover {run}`",
    )


def _acquire(
    host: Host, transport: Transport, root: str, run: str, state_dir: Path, *, takeover: str | None = None
) -> None:
    """Take the target lock for run; a lock run already holds is resumed only once its original process is proven gone."""
    _claim(state_dir, run, root)
    owner = shlex.quote(_owner(state_dir, run))
    script = (
        "set -eu\n"
        f"mkdir -p {root}/deploy\n"
        f"if mkdir {root}/deploy/lock 2>/dev/null; then\n"
        f"  printf '%s' '{run}' > {root}/deploy/lock/run\n"
        f"  printf '%s' {owner} > {root}/deploy/lock/owner\n"
        "  printf 'locked\\n'\n"
        "else\n"
        f"  holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n"
        f"  if [ \"$holder\" = '{run}' ]; then printf 'resumed\\n'; cat {root}/deploy/lock/owner 2>/dev/null || true; "
        "else printf 'held\\n'; fi\n"
        "fi\n"
    )
    try:
        try:
            out = transport.run(host, script).stdout
        except TransportError as error:
            raise LifecycleError(root, str(error)) from error
        state, _, prior = out.partition("\n")
        if state == "held":
            _fail(root, "target lock is held by another run")
        if state == "resumed":
            _prove_stopped(prior, state_dir, run, root, takeover)
            _run(host, transport, f"set -eu\nprintf '%s' {owner} > {root}/deploy/lock/owner\n")
    except BaseException:
        _unclaim(state_dir, run, remove=True)
        raise


def _release_lock(host: Host, transport: Transport, root: str, run: str, state_dir: Path) -> None:
    script = (
        "set -eu\n"
        f"holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n"
        f"if [ \"$holder\" = '{run}' ]; then rm -f {root}/deploy/lock/run {root}/deploy/lock/owner; "
        f"rmdir {root}/deploy/lock 2>/dev/null || true; fi\n"
    )
    released = False
    try:
        transport.run(host, script)
        released = True
    except TransportError:
        pass
    finally:
        _unclaim(state_dir, run, remove=released)


def _read_current(
    host: Host, transport: Transport, root: str, config: tuple[ConfigFile, ...]
) -> tuple[str | None, dict[str, str]]:
    wants = " ".join(entry.path for entry in config)
    script = (
        "set -eu\n"
        f"if [ -L {root}/current ]; then readlink {root}/current; else printf missing; fi\n"
        f"printf '\\n'\n"
        f"for path in {wants}; do\n"
        "  if [ -f \"$path\" ]; then digest=$(sha256sum < \"$path\" | cut -d' ' -f1); else digest=missing; fi\n"
        "  printf '%s %s\\n' \"$digest\" \"$path\"\n"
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
        if path.strip():
            digests[path.strip()] = digest.strip()
    return current, digests


def observe(host: Host, transport: Transport, root: str, config: tuple[ConfigFile, ...]) -> Observed:
    current, digests = _read_current(host, transport, root, config)
    return Observed(
        current=current,
        configs=tuple(sorted((entry.path, digests.get(entry.path, "missing")) for entry in config)),
    )


def _check_observed(
    host: Host, transport: Transport, root: str, config: tuple[ConfigFile, ...], planned: Observed, label: str
) -> Observed:
    now = observe(host, transport, root, config)
    if now != planned:
        _fail(label, f"observed state changed since the plan: planned {planned.to_json()}, found {now.to_json()}")
    return now


def manifest_text(files: tuple[contract.DescriptorFile, ...]) -> str:
    lines = []
    for item in sorted(files, key=lambda item: item.path):
        if item.link is not None:
            lines.append(f"l {item.link} {item.path}\n")
        else:
            lines.append(f"{item.mode} {item.bytes} {item.sha256} {item.path}\n")
    return "".join(lines)


def _verify_tree(host: Host, transport: Transport, manifest: str, tree: str, state_dir: Path, label: str) -> None:
    _feed(host, transport, state_dir, f"{tree}.manifest", manifest.encode())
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
    try:
        out = _run(host, transport, script).strip()
    except LifecycleError as error:
        raise LifecycleError(label, f"tree {tree} failed verification: {error.message}") from error
    if out != "verified":
        _fail(label, f"tree {tree} failed verification: {out}")


def _stage(host: Host, transport: Transport, plan: Plan, archive: Path, state_dir: Path) -> None:
    stage = f"{plan.root}/staging/{plan.run}"
    label = plan.target.label
    _run(host, transport, f"set -eu\nmkdir -p {stage}\n")
    try:
        transport.upload(host, archive, f"{stage}/archive.tar.gz")
    except TransportError as error:
        raise LifecycleError(label, f"archive upload failed: {error}") from error
    digest = _run(host, transport, f"set -eu\nsha256sum < {stage}/archive.tar.gz | cut -d' ' -f1\n").strip()
    try:
        staged_bytes = int(_run(host, transport, f"set -eu\nwc -c < {stage}/archive.tar.gz\n").strip())
    except ValueError as error:
        raise LifecycleError(label, f"staged archive has no readable size: {error}") from error
    try:
        contract.verify_archive(plan.descriptor, digest, staged_bytes)
    except DeployError as error:
        raise LifecycleError(label, f"staged archive failed verification: {error}") from error
    _run(host, transport, f"set -eu\nrm -rf {stage}/tree\nmkdir -p {stage}/tree\ntar -xzf {stage}/archive.tar.gz -C {stage}/tree\n")
    _verify_tree(host, transport, manifest_text(plan.descriptor.files), f"{stage}/tree", state_dir, label)


def _release_present(host: Host, transport: Transport, root: str, release: str) -> bool:
    target = f"{root}/releases/{release}"
    return _run(host, transport, f"set -eu\nif [ -d {target} ]; then printf present; else printf absent; fi\n").strip() == "present"


def _refuse_rewrite(host: Host, transport: Transport, plan: Plan, store: Store) -> None:
    """A release id names one set of bytes; refuse to replace the retained tree of that id with different ones."""
    release = plan.descriptor.release
    record = store.release(release)
    if record is None or record.get("manifest") == manifest_text(plan.descriptor.files):
        return
    if _release_present(host, transport, plan.root, release):
        _fail(
            plan.target.label,
            f"release {release} is already installed from different bytes (recorded tree "
            f"{str(record.get('tree_sha256'))[:12]}, artifact tree {plan.descriptor.tree_sha256[:12]}); "
            "build from a new revision instead of redeploying the same release id",
        )


def _install_tree(host: Host, transport: Transport, plan: Plan, state_dir: Path) -> bool:
    root = plan.root
    release = plan.descriptor.release
    manifest = manifest_text(plan.descriptor.files)
    target = f"{root}/releases/{release}"
    label = plan.target.label
    if _release_present(host, transport, root, release):
        try:
            _verify_tree(host, transport, manifest, target, state_dir, label)
            return False
        except LifecycleError:
            pass
    _run(
        host,
        transport,
        f"set -eu\nrm -rf {target}\nmkdir -p {target}\n"
        f"tar -xzf {root}/staging/{plan.run}/archive.tar.gz -C {target}\n",
    )
    _verify_tree(host, transport, manifest, target, state_dir, label)
    return True


def _read_config(host: Host, transport: Transport, path: str) -> dict[str, str] | None:
    out = _run(
        host,
        transport,
        f"set -eu\nif [ -f {path} ]; then stat -L -c %a {path}; cat {path}; else printf missing; fi\n",
    )
    if out == "missing":
        return None
    mode, _, content = out.partition("\n")
    return {"mode": mode.strip().rjust(4, "0"), "content": content}


def _put_config(host: Host, transport: Transport, state_dir: Path, path: str, mode: str, content: str) -> None:
    _feed(host, transport, state_dir, f"{path}.new", content.encode())
    _run(host, transport, f"set -eu\nchmod {mode} {path}.new\nmv -f {path}.new {path}\n")


def _configure(
    host: Host,
    transport: Transport,
    store: Store,
    journal: dict[str, Any],
    config: tuple[ConfigFile, ...],
    found: dict[str, str],
) -> list[str]:
    changed: list[str] = []
    backup = journal.setdefault("config_backup", {})
    journal.setdefault("config_existed", sorted(path for path, digest in found.items() if digest != "missing"))
    for entry in config:
        if found.get(entry.path) == hashlib.sha256(entry.content.encode()).hexdigest():
            continue
        if entry.path not in backup:
            backup[entry.path] = _read_config(host, transport, entry.path)
            store.write_journal(journal)
        _put_config(host, transport, store.state_dir, entry.path, entry.mode, entry.content)
        changed.append(entry.path)
    return changed


def _restore_config(host: Host, transport: Transport, state_dir: Path, backup: dict[str, Any]) -> None:
    for path, saved in reversed(list(backup.items())):
        if saved is None:
            _run(host, transport, f"set -eu\nrm -f {path}\n")
            continue
        if not isinstance(saved, dict) or not isinstance(saved.get("content"), str):
            _fail(path, "config backup is not a table")
        _put_config(host, transport, state_dir, path, str(saved.get("mode", "0644")), saved["content"])


def _switch(host: Host, transport: Transport, root: str, run: str, release: str | None) -> None:
    if release is None:
        _run(host, transport, f"set -eu\nif [ -L {root}/current ]; then rm -f {root}/current; fi\n")
        return
    _run(
        host,
        transport,
        "set -eu\n"
        f"if [ -e {root}/current ] && [ ! -L {root}/current ]; then exit 5; fi\n"
        f"rm -f {root}/current.{run}\n"
        f"ln -s releases/{release} {root}/current.{run}\n"
        f"mv -T {root}/current.{run} {root}/current\n",
    )


def _services(
    host: Host, transport: Transport, services: tuple[str, ...], action: str, restart: Restart | None = None
) -> list[str]:
    done: list[str] = []
    for service in services:
        if action == "enable":
            _run(host, transport, f"set -eu\nrc-update add {service} default\n")
        elif action == "restart" and restart is not None:
            command = restart.command.replace("{service}", shlex.quote(service))
            _run(host, transport, f"set -eu\n{command}\n", timeout=restart.timeout)
        else:
            _run(host, transport, f"set -eu\nrc-service {service} {action}\n")
        done.append(service)
    return done


def probe_error(
    host: Host, transport: Transport, probe: Probe | None, release: str | None, *, timeout: int | None = None
) -> str | None:
    if probe is None:
        return None
    command = probe.command.replace("{release}", release or "")
    try:
        out = transport.run(host, command, timeout=timeout or probe.timeout).stdout
    except TransportError as error:
        return f"readiness probe failed: {error}"
    if probe.expect not in out:
        return f"readiness probe missed {probe.expect!r}"
    if probe.release_field is not None:
        lines = [line for line in out.splitlines() if line.strip()]
        try:
            document = json.loads(lines[-1]) if lines else None
        except json.JSONDecodeError:
            return f"readiness probe is not JSON; cannot read {probe.release_field!r}"
        if not isinstance(document, dict) or document.get(probe.release_field) != release:
            found = document.get(probe.release_field) if isinstance(document, dict) else None
            return f"readiness probe {probe.release_field!r} is {found!r}, not release {release}"
    return None


def _check_probe(host: Host, transport: Transport, probe: Probe | None, release: str | None, label: str) -> None:
    problem = probe_error(host, transport, probe, release)
    if problem is not None:
        _fail(label, problem)


def _await_probe(host: Host, transport: Transport, probe: Probe | None, release: str, label: str) -> None:
    """Probe until healthy or until the probe's timeout has passed; a restarted service may take a while to answer."""
    if probe is None:
        return
    deadline = time.monotonic() + probe.timeout
    while True:
        remaining = math.ceil(deadline - time.monotonic())
        problem = probe_error(host, transport, probe, release, timeout=max(1, remaining))
        if problem is None:
            return
        if time.monotonic() + PROBE_RETRY_SECONDS >= deadline:
            _fail(label, problem)
        time.sleep(PROBE_RETRY_SECONDS)


def _record_order(host: Host, transport: Transport, root: str, release: str) -> None:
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


def _prune(host: Host, transport: Transport, root: str, retain: int, keep: set[str]) -> None:
    recorded = _run(host, transport, f"set -eu\ncat {root}/releases/order 2>/dev/null || true\n")
    ordered = [line.strip() for line in recorded.splitlines() if line.strip()]
    kept = set(keep)
    for release in reversed(ordered):
        if len(kept) >= retain or release in kept:
            continue
        kept.add(release)
    for release in ordered:
        if release not in kept:
            _run(
                host,
                transport,
                f"set -eu\nrm -rf {root}/releases/{release} {root}/releases/{release}.manifest "
                f"{_state_directory(root)}/artifacts/{release}\n",
            )


def _retain_artifact(
    host: Host, transport: Transport, root: str, descriptor: Descriptor, staged_archive: str
) -> None:
    """Keep the deployed descriptor and archive on the target, so a controller without them can fetch the release."""
    directory = f"{_state_directory(root)}/artifacts/{descriptor.release}"
    archive = shlex.quote(f"{directory}/{descriptor.archive_path}")
    _run(
        host,
        transport,
        f"set -eu\numask 077\nmkdir -p $(dirname {archive})\ncp {staged_archive} {archive}.new || {{ rm -f {archive}.new; exit 1; }}\nmv -f {archive}.new {archive}\n",
    )
    try:
        transport.run(
            host,
            f"set -eu\numask 077\ncat > {directory}/artifact.json.new || {{ rm -f {directory}/artifact.json.new; exit 1; }}\nmv -f {directory}/artifact.json.new {directory}/artifact.json\n",
            stdin=descriptor.descriptor_path.read_bytes().decode(),
        )
    except TransportError as error:
        raise LifecycleError(host.id, f"cannot keep the artifact of {descriptor.release} on the target: {error}") from error


def keep_artifact(host: Host, transport: Transport, root: str, descriptor: Descriptor, archive: Path) -> bool:
    """Give the target a copy of an artifact it does not yet keep; return whether anything was written."""
    directory = f"{_state_directory(root)}/artifacts/{descriptor.release}"
    wanted = hashlib.sha256(descriptor.descriptor_path.read_bytes()).hexdigest()
    kept = _run(
        host,
        transport,
        f"set -eu\nif [ -f {directory}/artifact.json ]; then sha256sum < {directory}/artifact.json | cut -d' ' -f1; "
        "else printf missing; fi\n",
    ).strip()
    if kept == wanted:
        return False
    target = f"{directory}/{descriptor.archive_path}"
    _run(host, transport, f"set -eu\numask 077\nmkdir -p $(dirname {shlex.quote(target)})\n")
    try:
        transport.upload(host, archive, f"{target}.new")
    except TransportError as error:
        try:
            transport.run(host, f"rm -f {shlex.quote(target + '.new')}\n")
        except TransportError:
            pass
        raise LifecycleError(host.id, f"cannot copy the artifact of {descriptor.release} to the target: {error}") from error
    _run(host, transport, f"set -eu\nmv -f {shlex.quote(target + '.new')} {shlex.quote(target)}\n")
    try:
        transport.run(
            host,
            f"set -eu\numask 077\ncat > {directory}/artifact.json.new || {{ rm -f {directory}/artifact.json.new; exit 1; }}\nmv -f {directory}/artifact.json.new {directory}/artifact.json\n",
            stdin=descriptor.descriptor_path.read_bytes().decode(),
        )
    except TransportError as error:
        raise LifecycleError(host.id, f"cannot keep the artifact of {descriptor.release} on the target: {error}") from error
    return True


def fetch_artifact(host: Host, transport: Transport, root: str, release: str, destination: Path) -> Path:
    """Download a release's retained descriptor and archive from its target into destination; the caller verifies them."""
    if not contract.RELEASE.fullmatch(release):
        _fail(host.id, f"{release!r} is not a release")
    directory = f"{_state_directory(root)}/artifacts/{release}"
    destination.mkdir(parents=True, exist_ok=True)
    try:
        transport.download(host, f"{directory}/artifact.json", destination / "artifact.json")
        descriptor = contract.load_descriptor(destination / "artifact.json")
        archive = destination / descriptor.archive_path
        archive.parent.mkdir(parents=True, exist_ok=True)
        transport.download(host, f"{directory}/{descriptor.archive_path}", archive)
    except TransportError as error:
        raise LifecycleError(host.id, f"release {release} has no artifact retained on the target: {error}") from error
    except DeployError as error:
        raise LifecycleError(host.id, f"the artifact retained for {release} is invalid: {error.message}") from error
    return destination


def prepare(
    host: Host,
    transport: Transport,
    account: contract.Account | None,
    secrets: tuple[contract.SecretFile, ...],
    *,
    apply: bool,
) -> list[str]:
    """Check the host preparation a record declares; with apply, create a missing account and secret directory.

    Return what still stands in the way: a secret file the operator has not
    provided, or one whose owner or mode differs from the record.
    """
    if account is None and not secrets:
        return []
    lines = ["set -eu"]
    if account is not None:
        name = account.name
        lines += [
            f"if ! getent group {name} >/dev/null 2>&1; then",
            f"  addgroup -S {name}" if apply else f"  echo 'group {name} is missing'",
            "fi",
            f"if ! getent passwd {name} >/dev/null 2>&1; then",
            f"  adduser -S -D -H -h {account.home} -s /sbin/nologin -G {name} {name}"
            if apply
            else f"  echo 'account {name} is missing'",
            "fi",
        ]
    for secret in secrets:
        directory = secret.path.rsplit("/", 1)[0]
        group = secret.owner.partition(":")[2]
        wanted = f"{secret.owner} {int(secret.mode, 8):o}"
        lines += [
            f"if [ ! -d {directory} ]; then",
            f"  mkdir -p {directory}; chown root:{group} {directory}; chmod 0750 {directory}"
            if apply
            else f"  echo 'directory {directory} is missing'",
            "fi",
            f"if [ ! -f {secret.path} ]; then",
            f"  echo 'secret {secret.path} is missing; provide it as {secret.owner} {secret.mode}'",
            "else",
            f"  found=$(stat -c '%U:%G %a' {secret.path})",
            f"  [ \"$found\" = '{wanted}' ] || echo \"secret {secret.path} is $found, not {secret.owner} {secret.mode}\"",
            "fi",
        ]
    return [line for line in _run(host, transport, "\n".join(lines) + "\n").splitlines() if line.strip()]


def _prepared(host: Host, transport: Transport, account: contract.Account | None, secrets: tuple[contract.SecretFile, ...], label: str) -> None:
    problems = prepare(host, transport, account, secrets, apply=True)
    if problems:
        _fail(label, "host preparation is incomplete: " + "; ".join(problems))


def _native_record(store: Store, release: str, source_revision: str, tree: str, manifest: str, config: tuple[ConfigFile, ...]) -> None:
    store.record_release(
        {
            "schema": SCHEMA,
            "kind": contract.NATIVE,
            "release": release,
            "source_revision": source_revision,
            "tree_sha256": tree,
            "manifest": manifest,
            "config": [{"path": entry.path, "mode": entry.mode, "content": entry.content} for entry in config],
        }
    )


def _record_config(record: dict[str, Any]) -> tuple[ConfigFile, ...]:
    return tuple(
        ConfigFile(path=item["path"], content=item["content"], mode=item["mode"])
        for item in record.get("config", [])
    )


@dataclass(frozen=True)
class _Native:
    host: Host
    transport: Transport
    store: Store
    root: str
    services: tuple[str, ...]
    probe: Probe | None
    retain: int
    restart: Restart | None = None
    restart_on_release: bool = True


def _restart_services(ctx: _Native, journal: dict[str, Any]) -> None:
    restarted = journal.setdefault("restarted", [])
    for service in _services(ctx.host, ctx.transport, ctx.services, "restart", ctx.restart):
        if service not in restarted:
            restarted.append(service)


def _revert(ctx: _Native, journal: dict[str, Any]) -> str:
    """Return the target to the release and config it had before this run mutated it."""
    host, transport, store = ctx.host, ctx.transport, ctx.store
    previous = journal.get("previous")
    untouched = not ctx.restart_on_release and not journal.get("config_backup")
    journal = _mark(store, journal, "reverting")
    try:
        if previous is not None:
            record = store.release(previous)
            if record is None:
                _error(store, journal, f"rollback: {previous} has no verified record; restored the bytes that were running")
            else:
                _verify_tree(
                    host, transport, record["manifest"], f"{ctx.root}/releases/{previous}", store.state_dir, store.label
                )
        _restore_config(host, transport, store.state_dir, journal.get("config_backup") or {})
        _switch(host, transport, ctx.root, journal["run"], previous)
        if previous is None:
            if untouched:
                pass
            elif journal.get("config_existed") or any(
                saved is not None for saved in (journal.get("config_backup") or {}).values()
            ):
                _restart_services(ctx, journal)
            else:
                _services(host, transport, ctx.services, "stop")
            _mark(store, journal, "reverted")
            return "failed"
        if not untouched:
            _restart_services(ctx, journal)
        _check_probe(host, transport, ctx.probe, previous, store.label)
    except LifecycleError as error:
        _error(store, journal, f"rollback: {error.message}")
        return "rollback-failed"
    _mark(store, journal, "reverted")
    return "rolled-back"


def _reverted(kind: Any, result: str) -> str:
    """A revert to the prior live release completes a failed deploy, but it fails the rollback that asked for another release."""
    return "failed" if kind == "rollback" and result == "rolled-back" else result


def _current_release(host: Host, transport: Transport, root: str) -> str | None:
    out = _run(
        host, transport, f"set -eu\nif [ -L {root}/current ]; then readlink {root}/current; else printf missing; fi\n"
    ).strip()
    return out.removeprefix("releases/") if out.startswith("releases/") else None


def _superseded(ctx: _Native, journal: dict[str, Any]) -> str | None:
    """Return why an open journal no longer describes the target: a later run moved `current` somewhere this run never put it."""
    current = _current_release(ctx.host, ctx.transport, ctx.root)
    expected = {journal.get("release"), journal.get("previous")}
    if current in expected:
        return None
    return (
        f"current is {current or 'missing'}, not {journal.get('release')} or "
        f"{journal.get('previous') or 'missing'}; a later run changed the target, so nothing was reverted"
    )


def _settle_interrupted(ctx: _Native, takeover: str | None = None) -> str | None:
    """Finish a run this controller left unsettled before a new run starts; return how it settled, or None."""
    store = ctx.store
    journal = store.journal()
    if journal.get("schema") != SCHEMA or journal.get("result") in SETTLED or not journal.get("run"):
        return None
    run = journal["run"]
    _acquire(ctx.host, ctx.transport, ctx.root, run, ctx.store.state_dir, takeover=takeover)
    try:
        steps = journal.get("steps", [])
        mutated = "mutating" in steps
        if "healthy" in steps:
            result = "deployed" if journal.get("kind") == "deploy" else "rolled-back"
            if not journal.get("activation"):
                _activate_log(store, journal, journal.get("release", ""), journal.get("kind", "deploy"), result, marked=True)
        elif mutated and (moved := _superseded(ctx, journal)) is not None:
            result = "superseded"
            _error(store, journal, moved)
        elif mutated:
            result = _revert(ctx, journal)
            if (
                result != "rollback-failed"
                and journal.get("kind") in {"deploy", "rollback"}
                and (result != "failed" or journal.get("previous") is not None)
            ):
                _activate_log(store, journal, journal.get("previous") or "", journal["kind"], result, marked=False)
            result = _reverted(journal.get("kind"), result)
        else:
            result = "abandoned"
        _error(store, journal, f"interrupted run settled as {result}")
        store.receipt(
            Receipt(
                store.label, run, journal.get("release", ""), result, journal.get("previous"),
                tuple(journal.get("restarted", [])), None, tuple(journal.get("errors", [])),
            )
        )
        _settle(store, journal, result)
        if result == "rollback-failed":
            _fail(store.label, f"interrupted run {run} could not be rolled back; inspect the target")
        return result
    finally:
        _release_lock(ctx.host, ctx.transport, ctx.root, run, ctx.store.state_dir)


def settle(
    host: Host,
    transport: Transport,
    desired: contract.Desired | contract.ContainerDesired,
    state_dir: Path,
    *,
    takeover: str | None = None,
) -> str | None:
    """Settle an interrupted run so the next plan observes the settled target; return how it settled, or None."""
    store = attach(Store(state_dir, desired.target.label), host, transport, _lock_root(desired))
    if isinstance(desired, contract.ContainerDesired):
        return _container_settle(_container_ctx(host, transport, store, desired), takeover)
    return _settle_interrupted(
        _Native(
            host, transport, store, desired.root, desired.services, desired.probe, desired.retain,
            desired.restart, desired.restart_on_release,
        ),
        takeover,
    )


def _apply(
    ctx: _Native,
    journal: dict[str, Any],
    release: str,
    config: tuple[ConfigFile, ...],
    found: dict[str, str],
    kind: str,
) -> str:
    """Mutate the target to release and config; revert on any failure after the first write."""
    host, transport, store = ctx.host, ctx.transport, ctx.store
    journal = _mark(store, journal, "mutating")
    try:
        changed = _configure(host, transport, store, journal, config, found)
        journal = _mark(store, journal, "configured", configs_changed=changed)
        _switch(host, transport, ctx.root, journal["run"], release)
        journal = _mark(store, journal, "activated")
        journal = _mark(store, journal, "enabled", enabled=_services(host, transport, ctx.services, "enable"))
        restarted = (
            _services(host, transport, ctx.services, "restart", ctx.restart)
            if ctx.restart_on_release or changed
            else []
        )
        journal = _mark(store, journal, "restarted", restarted=restarted)
        _check_probe(host, transport, ctx.probe, release, store.label)
    except LifecycleError as error:
        _error(store, journal, error.message)
        result = _revert(ctx, journal)
        if result != "failed" or journal.get("previous") is not None:
            _activate_log(store, journal, journal.get("previous") or "", kind, result, marked=False)
        return _reverted(kind, result)
    journal = _mark(store, journal, "healthy")
    _activate_log(store, journal, release, kind, "deployed" if kind == "deploy" else "rolled-back", marked=True)
    return "deployed" if kind == "deploy" else "rolled-back"


def deploy(
    host: Host,
    transport: Transport,
    plan: Plan,
    archive: Path,
    state_dir: Path,
    emit: Emit | None = None,
) -> Receipt:
    label = plan.target.label
    store = Store(state_dir, label)
    release = plan.descriptor.release
    try:
        _check_run(plan.run, label)
        try:
            contract.bind(plan.descriptor, plan.target)
            check_desired(
                contract.Desired(
                    target=plan.target, root=plan.root, services=plan.services, config=plan.config,
                    probe=plan.probe, retain=plan.retain, restart=plan.restart,
                    restart_on_release=plan.restart_on_release,
                ),
                label,
            )
        except DeployError as error:
            _fail(label, error.message)
        if plan.descriptor.kind != contract.NATIVE:
            _fail(label, f"kind {plan.descriptor.kind!r} needs a container backend")
        try:
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        except OSError as error:
            _fail(label, f"cannot read the archive: {error.strerror or error}")
        try:
            contract.verify_archive(plan.descriptor, digest, archive.stat().st_size)
        except DeployError as error:
            _fail(label, f"selected archive failed verification: {error}")
    except LifecycleError as error:
        return _early(store, plan.run, release, error.message)
    ctx = _Native(
        host, transport, store, plan.root, plan.services, plan.probe, plan.retain,
        plan.restart, plan.restart_on_release,
    )
    try:
        attach(store, host, transport, plan.root)
        _settle_interrupted(ctx)
    except LifecycleError as error:
        return _early(store, plan.run, release, error.message)
    journal: dict[str, Any] = {"schema": SCHEMA, "run": plan.run, "kind": "deploy", "release": release, "steps": [], "markers": emit is not None}
    try:
        _acquire(host, transport, plan.root, plan.run, state_dir)
    except LifecycleError as error:
        return _early(store, plan.run, release, error.message)
    try:
        journal = _mark(store, journal, "locked")
        found = _check_observed(host, transport, plan.root, plan.config, plan.observed, label)
        digests = dict(found.configs)
        current = found.current
        journal = _mark(store, journal, "read", previous=current)
        _refuse_rewrite(host, transport, plan, store)
        _prepared(host, transport, plan.account, plan.secrets, label)
        _stage(host, transport, plan, archive, state_dir)
        journal = _mark(store, journal, "staged")
        reinstalled = _install_tree(host, transport, plan, state_dir)
        _record_order(host, transport, plan.root, release)
        manifest = manifest_text(plan.descriptor.files)
        _native_record(store, release, plan.descriptor.source_revision, plan.descriptor.tree_sha256, manifest, plan.config)
        _retain_artifact(host, transport, plan.root, plan.descriptor, f"{plan.root}/staging/{plan.run}/archive.tar.gz")
        journal = _mark(store, journal, "installed")
        unchanged = all(
            digests.get(entry.path) == hashlib.sha256(entry.content.encode()).hexdigest()
            for entry in plan.config
        )
        if current == release and unchanged and not reinstalled:
            result = "no-op"
            if probe_error(host, transport, plan.probe, release) is not None:
                journal = _mark(
                    store, journal, "restarted",
                    restarted=_services(host, transport, plan.services, "restart", plan.restart),
                )
                _check_probe(host, transport, plan.probe, release, label)
                result = "recovered"
            _run(host, transport, f"set -eu\nrm -rf {plan.root}/staging/{plan.run}\n")
            journal = _mark(store, journal, result)
            return _finish(store, journal, result, emit)
        result = _apply(ctx, journal, release, plan.config, digests, "deploy")
        if result == "deployed":
            keep = {release} | ({current} if current else set())
            _prune(host, transport, plan.root, plan.retain, keep)
            _run(host, transport, f"set -eu\nrm -rf {plan.root}/staging/{plan.run}\n")
            journal = _mark(store, journal, "pruned")
        return _finish(store, journal, result, emit)
    except LifecycleError as error:
        _error(store, journal, error.message)
        return _finish(store, journal, "failed", emit)
    finally:
        _release_lock(host, transport, plan.root, plan.run, state_dir)


def rollback(
    host: Host,
    transport: Transport,
    desired: contract.Desired,
    state_dir: Path,
    *,
    run: str,
    observed: Observed,
    release: str | None = None,
    emit: Emit | None = None,
) -> Receipt:
    label = desired.target.label
    store = Store(state_dir, label)
    try:
        _check_run(run, label)
        try:
            check_desired(desired, label)
        except DeployError as error:
            _fail(label, error.message)
        attach(store, host, transport, desired.root)
        if release is None:
            release = previous_release(store, observed.current)
            if release is None:
                _fail(label, "no verified previous release is recorded; name the release to roll back to")
        record = store.release(release)
        if record is None:
            _fail(label, f"release {release} has no verified record from an earlier deploy")
    except LifecycleError as error:
        return _early(store, run, release or "", error.message)
    ctx = _Native(
        host, transport, store, desired.root, desired.services, desired.probe, desired.retain,
        desired.restart, desired.restart_on_release,
    )
    try:
        _settle_interrupted(ctx)
        _acquire(host, transport, desired.root, run, state_dir)
    except LifecycleError as error:
        return _early(store, run, release, error.message)
    journal: dict[str, Any] = {"schema": SCHEMA, "run": run, "kind": "rollback", "release": release, "steps": [], "markers": emit is not None}
    try:
        journal = _mark(store, journal, "locked")
        config = _record_config(record)
        paths = tuple(sorted({entry.path for entry in config} | {entry.path for entry in desired.config}))
        found = _check_observed(host, transport, desired.root, desired.config, observed, label)
        _, digests = _read_current(host, transport, desired.root, tuple(ConfigFile(path=p, content="") for p in paths))
        journal = _mark(store, journal, "read", previous=found.current)
        if found.current == release:
            _fail(label, f"release {release} is already current")
        _prepared(host, transport, desired.account, desired.secrets, label)
        _verify_tree(host, transport, record["manifest"], f"{desired.root}/releases/{release}", state_dir, label)
        journal = _mark(store, journal, "verified")
        result = _apply(ctx, journal, release, config, digests, "rollback")
        return _finish(store, journal, result, emit)
    except LifecycleError as error:
        _error(store, journal, error.message)
        return _finish(store, journal, "failed", emit)
    finally:
        _release_lock(host, transport, desired.root, run, state_dir)


def _target_digest(host: Host, transport: Transport, path: str) -> str:
    out = _run(host, transport, f"set -eu\nsha256sum < {shlex.quote(path)} | cut -d' ' -f1\n").strip()
    if not contract.SHA256.fullmatch(out):
        _fail(host.id, f"{path!r} has no readable digest")
    return out


@dataclass(frozen=True)
class BackupRecord:
    target: str
    run: str
    digest: str
    release: str
    path: Path

    def to_json(self) -> dict[str, Any]:
        return {"target": self.target, "run": self.run, "digest": self.digest, "release": self.release, "path": str(self.path)}


def _backup_dir(store: Store) -> Path:
    return store.state_dir / "backups" / store.name


def _file_digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _lock_root(desired: contract.Desired | contract.ContainerDesired) -> str:
    return desired.install_root if isinstance(desired, contract.ContainerDesired) else desired.root


def _recorded_release(store: Store) -> str | None:
    """The release this controller last made live: the newest activation, which a revert records as the release it restored."""
    for item in reversed(store.activations()):
        release = item.get("release")
        if isinstance(release, str) and contract.RELEASE.fullmatch(release):
            return release
    return None


def _held_release(
    host: Host,
    transport: Transport,
    desired: contract.Desired | contract.ContainerDesired,
    observed: Observed | ContainerObserved,
    label: str,
    store: Store,
) -> str:
    """Under the target lock: confirm the observed state and return the live release."""
    if isinstance(desired, contract.ContainerDesired):
        facts = _container_facts(_container_inspect(host, transport, desired.container))
        if facts is None or _observed_container(facts) != observed:
            _fail(label, "observed state changed since the plan")
        release = probe_release(host, transport, desired.probe) or _recorded_release(store)
    else:
        if not isinstance(observed, Observed):
            _fail(label, "a native target needs a native observation")
        release = _check_observed(host, transport, desired.root, desired.config, observed, label).current
    if release is None:
        raise LifecycleError(label, "no live release to back up or restore")
    return release


def _with_services_stopped(
    host: Host, transport: Transport, desired: contract.Desired | contract.ContainerDesired, action: Callable[[], None]
) -> None:
    """Run `action` with the native services stopped; every stopped service is started again, and the first error wins."""
    services = () if isinstance(desired, contract.ContainerDesired) else desired.services
    stopped: list[str] = []
    try:
        for service in services:
            _run(host, transport, f"set -eu\nrc-service {service} stop\n")
            stopped.append(service)
        action()
    finally:
        failures: list[LifecycleError] = []
        for service in stopped:
            try:
                _run(host, transport, f"set -eu\nrc-service {service} start\n")
            except LifecycleError as error:
                failures.append(error)
        if failures and sys.exc_info()[1] is None:
            raise failures[0]


def _private(spec: contract.Backup) -> str:
    """The export command, run so the export file is readable by root only, whatever existed at its path."""
    return f"umask 077\n{spec.export}\nchmod 600 {shlex.quote(spec.path)}\n"


def _command(host: Host, transport: Transport, command: str, timeout: int, label: str, what: str) -> None:
    try:
        transport.run(host, command, timeout=timeout)
    except TransportError as error:
        raise LifecycleError(label, f"{what} failed: {error}") from error


def backup(
    host: Host,
    transport: Transport,
    desired: contract.Desired | contract.ContainerDesired,
    state_dir: Path,
    *,
    run: str,
    observed: Observed | ContainerObserved,
) -> BackupRecord:
    """Export application state on the target and keep a digest-verified copy in the local store."""
    label = desired.target.label
    _check_run(run, label)
    spec = desired.backup
    if spec is None:
        _fail(label, "the workload record declares no backup")
    root = _lock_root(desired)
    store = attach(Store(state_dir, label), host, transport, root)
    _acquire(host, transport, root, run, state_dir)
    try:
        release = _held_release(host, transport, desired, observed, label, store)
        _with_services_stopped(
            host, transport, desired, lambda: _command(host, transport, _private(spec), spec.timeout, label, "export")
        )
        digest = _target_digest(host, transport, spec.path)
        directory = _backup_dir(store)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        partial = directory / f".{digest}.{secrets.token_hex(4)}"
        try:
            try:
                transport.download(host, spec.path, partial, timeout=spec.timeout)
            except TransportError as error:
                raise LifecycleError(label, f"backup download failed: {error}") from error
            if _file_digest(partial) != digest:
                _fail(label, "the downloaded backup does not match the target digest")
            partial.replace(directory / digest)
        finally:
            partial.unlink(missing_ok=True)
        _await_probe(host, transport, desired.probe, release, label)
        record = BackupRecord(target=label, run=run, digest=digest, release=release, path=directory / digest)
        index = _read_json(directory.parent / f"{store.name}.json")
        index.setdefault("backups", []).append({"run": run, "digest": digest, "release": release})
        _write_json(directory.parent / f"{store.name}.json", index)
        return record
    finally:
        _release_lock(host, transport, root, run, state_dir)


def backups(state_dir: Path, label: str) -> list[dict[str, Any]]:
    store = Store(state_dir, label)
    return list(_read_json(store.state_dir / "backups" / f"{store.name}.json").get("backups", []))


def restore(
    host: Host,
    transport: Transport,
    desired: contract.Desired | contract.ContainerDesired,
    state_dir: Path,
    *,
    run: str,
    observed: Observed | ContainerObserved,
    digest: str,
) -> str:
    """Upload a stored backup, verify it on the target, restore it and probe the live release."""
    label = desired.target.label
    _check_run(run, label)
    spec = desired.backup
    if spec is None:
        _fail(label, "the workload record declares no backup")
    if not contract.SHA256.fullmatch(digest):
        _fail(label, "a backup is named by its 64-hex digest")
    store = Store(state_dir, label)
    local = _backup_dir(store) / digest
    if not local.is_file() or _file_digest(local) != digest:
        _fail(label, f"backup {digest[:12]} is not in the local store or failed verification")
    root = _lock_root(desired)
    attach(store, host, transport, root)
    _acquire(host, transport, root, run, state_dir)
    try:
        release = _held_release(host, transport, desired, observed, label, store)
        staged = f"{spec.path}.iac-{run}"
        try:
            transport.upload(host, local, staged, timeout=spec.timeout)
        except TransportError as error:
            _run(host, transport, f"rm -f {shlex.quote(staged)}\n")
            raise LifecycleError(label, f"backup upload failed: {error}") from error
        _run(host, transport, f"set -eu\nchmod 600 {shlex.quote(staged)}\n")
        if _target_digest(host, transport, staged) != digest:
            _run(host, transport, f"rm -f {shlex.quote(staged)}\n")
            _fail(label, "the uploaded backup does not match its digest")

        def put_back() -> None:
            _run(host, transport, f"set -eu\nmv -f {shlex.quote(staged)} {shlex.quote(spec.path)}\n")
            _command(host, transport, spec.restore, spec.timeout, label, "restore")

        _with_services_stopped(host, transport, desired, put_back)
        _await_probe(host, transport, desired.probe, release, label)
        if spec.settle is not None:
            _command(host, transport, spec.settle, spec.timeout, label, "settle")
        return release
    finally:
        _release_lock(host, transport, root, run, state_dir)


def _container_inspect(host: Host, transport: Transport, name: str) -> dict[str, Any] | None:
    quoted = shlex.quote(name)
    out = _run(
        host,
        transport,
        f"set -eu\nif docker inspect {quoted} >/dev/null 2>&1; then docker inspect {quoted}; else printf absent; fi\n",
    )
    if out.strip() == "absent":
        return None
    try:
        document = json.loads(out)
    except json.JSONDecodeError as error:
        _fail(host.id, f"docker inspect returned no JSON: {error.msg}")
    if not isinstance(document, list) or len(document) != 1 or not isinstance(document[0], dict):
        _fail(host.id, "docker inspect did not return one container object")
    return document[0]


def _container_facts(document: dict[str, Any] | None) -> dict[str, Any] | None:
    if document is None:
        return None
    state = document.get("State") if isinstance(document.get("State"), dict) else {}
    config = document.get("Config") if isinstance(document.get("Config"), dict) else {}
    network = document.get("NetworkSettings") if isinstance(document.get("NetworkSettings"), dict) else {}
    raw_mounts = document.get("Mounts") if isinstance(document.get("Mounts"), list) else []
    mounts: dict[str, dict[str, str]] = {}
    for item in raw_mounts:
        if isinstance(item, dict) and isinstance(item.get("Destination"), str):
            mounts[item["Destination"]] = {
                "source": str(item.get("Source") or ""),
                "type": str(item.get("Type") or ""),
            }
    return {
        "name": str(document.get("Name") or "").lstrip("/"),
        "id": str(document.get("Id") or ""),
        "image_id": str(document.get("Image") or ""),
        "user": config.get("User"),
        "running": bool(state.get("Running")),
        "started_at": state.get("StartedAt"),
        "mounts": mounts,
        "ports": network.get("Ports") if isinstance(network.get("Ports"), dict) else {},
    }


def _observed_container(facts: dict[str, Any] | None) -> ContainerObserved:
    if facts is None:
        return ContainerObserved(id=None, started_at=None, image_id=None)
    return ContainerObserved(id=facts["id"], started_at=facts["started_at"], image_id=facts["image_id"])


def observe_container(host: Host, transport: Transport, name: str) -> ContainerObserved:
    return _observed_container(_container_facts(_container_inspect(host, transport, name)))


def _container_image_id(host: Host, transport: Transport, image: str) -> str | None:
    out = _run(
        host,
        transport,
        f"set -eu\nif docker image inspect {shlex.quote(image)} >/dev/null 2>&1; "
        f"then docker image inspect {shlex.quote(image)} --format '{{{{.Id}}}}'; else printf absent; fi\n",
    ).strip()
    return None if out == "absent" or not out else out


@dataclass(frozen=True)
class _Container:
    host: Host
    transport: Transport
    store: Store
    target: Target
    mode: str
    container: str
    port: int
    install_root: str
    staging_root: str
    activator: tuple[str, ...]
    mounts: tuple[str, ...]
    probe: Probe
    retain: int


def _container_problems(ctx: _Container, facts: dict[str, Any] | None, image_id: str, user: str | None) -> list[str]:
    if facts is None:
        return ["container is absent"]
    problems: list[str] = []
    if not facts["running"]:
        problems.append("container is not running")
    if facts["name"] != ctx.container:
        problems.append(f"container name is {facts['name']!r}")
    if facts["image_id"] != image_id:
        problems.append("container image does not match the descriptor")
    if facts["user"] != user:
        problems.append(f"container user is {facts['user']!r}")
    for destination in ctx.mounts:
        if destination not in facts["mounts"]:
            problems.append(f"mount {destination} is absent")
    published = False
    for bindings in facts["ports"].values():
        if not isinstance(bindings, list):
            continue
        for binding in bindings:
            if not isinstance(binding, dict):
                continue
            if binding.get("HostPort") == str(ctx.port) and binding.get("HostIp") in {"127.0.0.1", "::1"}:
                published = True
    if not published:
        problems.append(f"loopback port {ctx.port} is not published")
    return problems


def _container_argv(ctx: _Container, release: str, stage: str, image: str, image_id: str) -> list[str]:
    values = {"mode": ctx.mode, "release": release, "stage": stage, "image": image, "image_id": image_id}
    return [contract.PLACEHOLDER.sub(lambda match: values[match.group(1)], item) for item in ctx.activator]


def _retained_stage(ctx: _Container, release: str) -> str:
    return f"{ctx.staging_root}/releases/{release}"


def _activate_container(
    ctx: _Container, journal: dict[str, Any], release: str, stage: str, image: str, user: str | None
) -> str | None:
    """Run the activator for release; return a problem, or None when the container is verified healthy."""
    image_id = _container_image_id(ctx.host, ctx.transport, image)
    if image_id is None:
        return f"selected image {image} is absent on the target"
    try:
        ctx.transport.run(
            ctx.host, shlex.join(_container_argv(ctx, release, stage, image, image_id)), timeout=CONTAINER_TIMEOUT
        )
    except TransportError as error:
        return f"activation failed: {error}"
    facts = _container_facts(_container_inspect(ctx.host, ctx.transport, ctx.container))
    problems = _container_problems(ctx, facts, image_id, user)
    problem = probe_error(ctx.host, ctx.transport, ctx.probe, release)
    if problem is not None:
        problems.append(problem)
    journal["after"] = _observed_container(facts).to_json()
    return "; ".join(problems) if problems else None


def _container_revert(ctx: _Container, journal: dict[str, Any], before: dict[str, Any] | None) -> str:
    store = ctx.store
    previous = journal.get("previous")
    after = _container_facts(_container_inspect(ctx.host, ctx.transport, ctx.container))
    if before is not None and after is not None and after["id"] == before["id"] and after["running"]:
        if previous is None or probe_error(ctx.host, ctx.transport, ctx.probe, previous) is None:
            _mark(store, journal, "reverted")
            return "rolled-back"
    record = store.release(previous) if previous else None
    if record is None:
        _error(store, journal, "rollback: no verified record of the previous release is retained")
        return "rollback-failed" if before is not None else "failed"
    _mark(store, journal, "reverting")
    stage = _retained_stage(ctx, previous)
    try:
        _verify_tree(ctx.host, ctx.transport, record["manifest"], stage, store.state_dir, store.label)
    except LifecycleError as error:
        _error(store, journal, f"rollback: {error.message}")
        return "rollback-failed"
    problem = _activate_container(ctx, journal, previous, stage, record["image"], record.get("user"))
    if problem is not None:
        _error(store, journal, f"rollback: {problem}")
        return "rollback-failed"
    _mark(store, journal, "reverted", restarted=[ctx.container])
    return "rolled-back"


def _refuse_container_rewrite(ctx: _Container, plan: ContainerPlan, manifest: str) -> None:
    """A release id names one tree, image and user; refuse to replace a retained stage of that id with different ones."""
    release = plan.descriptor.release
    record = ctx.store.release(release)
    if record is None or (
        record.get("manifest") == manifest
        and record.get("image") == plan.descriptor.image
        and record.get("user") == plan.descriptor.user
    ):
        return
    if _release_present(ctx.host, ctx.transport, ctx.staging_root, release):
        _fail(
            plan.target.label,
            f"release {release} is already retained from a different tree, image or user (recorded tree "
            f"{str(record.get('tree_sha256'))[:12]}, artifact tree {plan.descriptor.tree_sha256[:12]}); "
            "build from a new revision instead of redeploying the same release id",
        )


def _retain_stage(ctx: _Container, release: str, stage: str, manifest: str) -> None:
    """Keep the first verified stage of a release; a byte-identical redeploy discards its own stage instead."""
    retained = _retained_stage(ctx, release)
    if _release_present(ctx.host, ctx.transport, ctx.staging_root, release):
        try:
            _verify_tree(ctx.host, ctx.transport, manifest, retained, ctx.store.state_dir, ctx.store.label)
        except LifecycleError:
            pass
        else:
            _run(ctx.host, ctx.transport, f"set -eu\nrm -rf {stage}\n")
            return
    _run(
        ctx.host,
        ctx.transport,
        f"set -eu\nmkdir -p {ctx.staging_root}/releases\nrm -rf {retained}\nmv {stage} {retained}\n",
    )


def _container_retain(ctx: _Container, keep: set[str]) -> None:
    root = f"{ctx.staging_root}/releases"
    out = _run(ctx.host, ctx.transport, f"set -eu\nls -1t {root} 2>/dev/null || true\n")
    names = [line.strip() for line in out.splitlines() if contract.RELEASE.fullmatch(line.strip())]
    kept = set(keep)
    for name in names:
        if len(kept) >= ctx.retain or name in kept:
            continue
        kept.add(name)
    for name in names:
        if name not in kept:
            _run(
                ctx.host,
                ctx.transport,
                f"set -eu\nrm -rf {root}/{name} {root}/{name}.manifest {_state_directory(ctx.install_root)}/artifacts/{name}\n",
            )


def probe_release(host: Host, transport: Transport, probe: Probe) -> str | None:
    """Read the release a running workload reports through its probe; None when it names none or cannot be read."""
    if probe.release_field is None:
        return None
    try:
        out = transport.run(host, probe.command.replace("{release}", ""), timeout=probe.timeout).stdout
    except TransportError:
        return None
    lines = [line for line in out.splitlines() if line.strip()]
    try:
        document = json.loads(lines[-1]) if lines else None
    except json.JSONDecodeError:
        return None
    value = document.get(probe.release_field) if isinstance(document, dict) else None
    return value if isinstance(value, str) and contract.RELEASE.fullmatch(value) else None


def _container_live_release(ctx: _Container, facts: dict[str, Any] | None) -> str | None:
    if facts is None:
        return None
    return probe_release(ctx.host, ctx.transport, ctx.probe)


def _container_ctx(host: Host, transport: Transport, store: Store, plan: ContainerPlan | contract.ContainerDesired) -> _Container:
    return _Container(
        host=host, transport=transport, store=store, target=plan.target, mode=plan.mode, container=plan.container,
        port=plan.port, install_root=plan.install_root, staging_root=plan.staging_root, activator=plan.activator,
        mounts=plan.mounts, probe=plan.probe,
        retain=plan.retain if isinstance(plan, ContainerPlan) else RETAIN_CONTAINER,
    )


def _check_container_plan(plan: ContainerPlan) -> None:
    label = plan.target.label
    _check_run(plan.run, label)
    try:
        contract.bind(plan.descriptor, plan.target)
    except DeployError as error:
        _fail(label, error.message)
    if plan.descriptor.kind != contract.CONTAINER:
        _fail(label, f"kind {plan.descriptor.kind!r} is not a container artifact")
    try:
        contract.check_container(
            contract.ContainerDesired(
                target=plan.target, mode=plan.mode, container=plan.container, port=plan.port,
                health_host=plan.health_host, install_root=plan.install_root, staging_root=plan.staging_root,
                activator=plan.activator, mounts=plan.mounts, probe=plan.probe,
            ),
            label,
        )
    except DeployError as error:
        _fail(label, error.message)
    for index, item in enumerate(plan.activator):
        for name in contract.PLACEHOLDER.findall(item):
            if name not in contract.ACTIVATOR_VALUES:
                _fail(label, f"activator[{index}] has an unknown placeholder {{{name}}}")


def _container_settle(ctx: _Container, takeover: str | None = None) -> str | None:
    store = ctx.store
    journal = store.journal()
    if journal.get("schema") != SCHEMA or journal.get("result") in SETTLED or not journal.get("run"):
        return None
    run = journal["run"]
    _acquire(ctx.host, ctx.transport, ctx.install_root, run, ctx.store.state_dir, takeover=takeover)
    try:
        steps = journal.get("steps", [])
        if "healthy" in steps:
            result = "deployed" if journal.get("kind") == "deploy" else "rolled-back"
        elif "mutating" in steps:
            before = journal.get("before") or {}
            facts = {"id": before.get("id"), "running": True} if before.get("id") else None
            result = _container_revert(ctx, journal, facts)
            result = _reverted(journal.get("kind"), result)
        else:
            result = "abandoned"
        _error(store, journal, f"interrupted run settled as {result}")
        store.receipt(
            Receipt(
                store.label, run, journal.get("release", ""), result, journal.get("previous"),
                tuple(journal.get("restarted", [])), None, tuple(journal.get("errors", [])),
            )
        )
        _settle(store, journal, result)
        if result == "rollback-failed":
            _fail(store.label, f"interrupted run {run} could not be rolled back; inspect the target")
        return result
    finally:
        _release_lock(ctx.host, ctx.transport, ctx.install_root, run, ctx.store.state_dir)


def deploy_container(
    host: Host,
    transport: Transport,
    plan: ContainerPlan,
    archive: Path,
    state_dir: Path,
    emit: Emit | None = None,
) -> Receipt:
    label = plan.target.label
    store = Store(state_dir, label)
    release = plan.descriptor.release
    try:
        _check_container_plan(plan)
        try:
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        except OSError as error:
            _fail(label, f"cannot read the archive: {error.strerror or error}")
        try:
            contract.verify_archive(plan.descriptor, digest, archive.stat().st_size)
        except DeployError as error:
            _fail(label, f"selected archive failed verification: {error}")
    except LifecycleError as error:
        return _early(store, plan.run, release, error.message)
    ctx = _container_ctx(host, transport, store, plan)
    try:
        attach(store, host, transport, plan.install_root)
        _container_settle(ctx)
        _acquire(host, transport, plan.install_root, plan.run, state_dir)
    except LifecycleError as error:
        return _early(store, plan.run, release, error.message)
    journal: dict[str, Any] = {"schema": SCHEMA, "run": plan.run, "kind": "deploy", "release": release, "steps": [], "markers": emit is not None}
    run_root = f"{plan.staging_root}/{plan.run}"
    manifest = manifest_text(plan.descriptor.files)
    try:
        journal = _mark(store, journal, "locked")
        before = _container_facts(_container_inspect(host, transport, plan.container))
        if _observed_container(before) != plan.observed:
            _fail(
                label,
                f"observed state changed since the plan: planned {plan.observed.to_json()}, "
                f"found {_observed_container(before).to_json()}",
            )
        journal = _mark(store, journal, "read", previous=_container_live_release(ctx, before), before=_observed_container(before).to_json())
        _refuse_container_rewrite(ctx, plan, manifest)
        stage = f"{run_root}/stage"
        _run(host, transport, f"set -eu\nmkdir -p {plan.staging_root}\nrm -rf {run_root}\nmkdir -p {stage}\n")
        try:
            transport.upload(host, archive, f"{run_root}/archive")
        except TransportError as error:
            raise LifecycleError(label, f"archive upload failed: {error}") from error
        staged = _run(host, transport, f"set -eu\nsha256sum < {run_root}/archive | cut -d' ' -f1\n").strip()
        try:
            staged_bytes = int(_run(host, transport, f"set -eu\nwc -c < {run_root}/archive\n").strip())
            contract.verify_archive(plan.descriptor, staged, staged_bytes)
        except ValueError as error:
            raise LifecycleError(label, f"staged archive has no readable size: {error}") from error
        except DeployError as error:
            raise LifecycleError(label, f"staged archive failed verification: {error}") from error
        _run(host, transport, f"set -eu\ntar -xf {run_root}/archive -C {stage}\n")
        _verify_tree(host, transport, manifest, stage, state_dir, label)
        if _container_image_id(host, transport, plan.descriptor.image) is None:
            _fail(label, f"selected image {plan.descriptor.image} is absent on the target")
        journal = _mark(store, journal, "staged")
        journal = _mark(store, journal, "mutating")
        problem = _activate_container(ctx, journal, release, stage, plan.descriptor.image, plan.descriptor.user)
        if problem is not None:
            _error(store, journal, problem)
            result = _container_revert(ctx, journal, before)
            if result != "failed":
                _activate_log(store, journal, journal.get("previous") or "", "deploy", result, marked=False)
            return _finish(store, journal, result, emit)
        after = journal.get("after") or {}
        if before is not None and after.get("id") == before["id"] and after.get("started_at") == before["started_at"]:
            result = "no-op"
        else:
            result = "deployed"
            journal = _mark(store, journal, "healthy", restarted=[plan.container])
            _activate_log(store, journal, release, "deploy", "deployed", marked=True)
        _retain_stage(ctx, release, stage, manifest)
        _retain_artifact(host, transport, plan.install_root, plan.descriptor, f"{run_root}/archive")
        store.record_release(
            {
                "schema": SCHEMA,
                "kind": contract.CONTAINER,
                "release": release,
                "source_revision": plan.descriptor.source_revision,
                "tree_sha256": plan.descriptor.tree_sha256,
                "manifest": manifest,
                "image": plan.descriptor.image,
                "user": plan.descriptor.user,
            }
        )
        _container_retain(ctx, {release} | ({journal["previous"]} if journal.get("previous") else set()))
        journal = _mark(store, journal, result)
        return _finish(store, journal, result, emit)
    except LifecycleError as error:
        _error(store, journal, error.message)
        return _finish(store, journal, "failed", emit)
    finally:
        try:
            _run(host, transport, f"set -eu\nrm -rf {run_root}\n")
        except LifecycleError:
            pass
        _release_lock(host, transport, plan.install_root, plan.run, state_dir)


def rollback_container(
    host: Host,
    transport: Transport,
    desired: contract.ContainerDesired,
    state_dir: Path,
    *,
    run: str,
    observed: ContainerObserved,
    release: str | None = None,
    emit: Emit | None = None,
) -> Receipt:
    label = desired.target.label
    store = Store(state_dir, label)
    ctx = _container_ctx(host, transport, store, desired)
    try:
        _check_run(run, label)
        attach(store, host, transport, desired.install_root)
        if release is None:
            release = previous_release(store, probe_release(host, transport, desired.probe))
            if release is None:
                _fail(label, "no verified previous release is recorded; name the release to roll back to")
        record = store.release(release)
        if record is None or record.get("kind") != contract.CONTAINER:
            _fail(label, f"release {release} has no verified record from an earlier deploy")
        _container_settle(ctx)
        if probe_release(host, transport, desired.probe) is None:
            _fail(label, "cannot read the running release from the probe; a rollback needs it to revert")
        _acquire(host, transport, desired.install_root, run, state_dir)
    except LifecycleError as error:
        return _early(store, run, release or "", error.message)
    journal: dict[str, Any] = {"schema": SCHEMA, "run": run, "kind": "rollback", "release": release, "steps": [], "markers": emit is not None}
    try:
        journal = _mark(store, journal, "locked")
        before = _container_facts(_container_inspect(host, transport, desired.container))
        if _observed_container(before) != observed:
            _fail(label, f"observed state changed since the plan: planned {observed.to_json()}, found {_observed_container(before).to_json()}")
        journal = _mark(store, journal, "read", previous=_container_live_release(ctx, before))
        if journal.get("previous") == release:
            _fail(label, f"release {release} is already current")
        stage = _retained_stage(ctx, release)
        _verify_tree(host, transport, record["manifest"], stage, state_dir, label)
        journal = _mark(store, journal, "verified")
        journal = _mark(store, journal, "mutating")
        problem = _activate_container(ctx, journal, release, stage, record["image"], record.get("user"))
        if problem is not None:
            _error(store, journal, problem)
            result = _container_revert(ctx, journal, before)
            _activate_log(store, journal, journal.get("previous") or "", "rollback", result, marked=False)
            return _finish(store, journal, _reverted("rollback", result), emit)
        journal = _mark(store, journal, "healthy", restarted=[desired.container])
        _activate_log(store, journal, release, "rollback", "rolled-back", marked=True)
        return _finish(store, journal, "rolled-back", emit)
    except LifecycleError as error:
        _error(store, journal, error.message)
        return _finish(store, journal, "failed", emit)
    finally:
        _release_lock(host, transport, desired.install_root, run, state_dir)
