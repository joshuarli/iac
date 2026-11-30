from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import signal
import subprocess
import sys
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterable

from .apply import SCHEMA as RECEIPT_SCHEMA
from .apply import ApplyError, Receipt, apply as apply_plan
from .cli import VERSION
from .identity import MAX_OBSERVATION_AGE_S, current_revision, freshness_errors, tools_digest
from .inventory import Host, Inventory, InventoryError, Resource
from .lock import LockError
from .observe import ObservationError, collect, work_directory, write
from .plan import Plan, PlanError, build
from .recover import (
    INPUTS,
    DrillError,
    Evidence,
    InputStatus,
    ScopeIdentity,
    default_evidence_path,
    interrupted_signal,
    interrupts,
    scope_identity,
)
from .transport import Transport, TransportError

try:
    from ._version import REVISION
except ImportError:
    REVISION = "unknown"

SCHEMA = 1
PS_COMMAND = "ps -eo pid=,lstart=,args="
WRAPPERS = {
    "/bin/sh",
    "/bin/setpriv",
    "/usr/bin/docker",
    "/usr/bin/ssh",
    "/usr/local/bin/docker",
}
ENDPOINT = re.compile(r"^\d{1,3}(?:\.\d{1,3}){3}:\d+:\S+$")
LSTART = re.compile(
    r"^\s*(\d+)\s+(\S+\s+\S+\s+\d{1,2}\s+\d{2}:\d{2}:\d{2}\s+\d{4})\s+(.*)$"
)
ASSIGNMENT = re.compile(r"^\s*(command|command_args|agent_args|qemu)\s*=\s*(.*)$")
QCOW = re.compile(r"[A-Za-z0-9_.\-]+\.(?:qcow2|iso)")


class CutoverError(Exception):
    pass


@dataclass(frozen=True)
class Process:
    pid: int
    started: str
    args: str


@dataclass(frozen=True)
class Rule:
    resource: str
    source: str
    anchors: tuple[str, ...]

    def matches(self, args: str) -> bool:
        return all(anchor in args for anchor in self.anchors)


@dataclass(frozen=True)
class Unit:
    source: str
    stem: str
    host: str | None
    anchors: tuple[tuple[str, ...], ...]


@dataclass(frozen=True)
class HostIdentity:
    host: str
    boot_id: str
    processes: tuple[Process, ...]
    services: tuple[tuple[str, str], ...]
    containers: tuple[tuple[str, str], ...]


def _identity_json(item: HostIdentity) -> dict[str, Any]:
    return {
        "host": item.host,
        "boot_id": item.boot_id,
        "processes": [
            {"pid": process.pid, "started": process.started} for process in item.processes
        ],
        "services": [list(service) for service in item.services],
        "containers": [list(container) for container in item.containers],
    }


@dataclass(frozen=True)
class Report:
    scope: str
    revision: str
    drill: str
    verification: str
    production_apply: bool
    plan: Plan | None
    receipt: str | None
    before: tuple[HostIdentity, ...]
    after: tuple[HostIdentity, ...]
    detail: str
    errors: tuple[str, ...]
    evidence: str | None = None

    @property
    def ok(self) -> bool:
        return not self.errors

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "ok": self.ok,
            "scope": self.scope,
            "revision": self.revision,
            "drill": self.drill,
            "evidence": self.evidence,
            "verification": self.verification,
            "production_apply": self.production_apply,
            "plan": None
            if self.plan is None
            else {
                "resources": list(self.plan.resources),
                "changes": [asdict(change) for change in self.plan.changes],
            },
            "receipt": self.receipt,
            "before": [_identity_json(item) for item in self.before],
            "after": [_identity_json(item) for item in self.after],
            "detail": self.detail,
            "errors": list(self.errors),
        }

    def render_text(self) -> str:
        lines = [f"{self.scope}: revision {self.revision or '-'}", f"{self.scope}: drill {self.drill}"]
        if not self.production_apply:
            lines.append(f"{self.scope}: production_apply is false; no production apply")
            lines.append(f"{self.scope}: {self.detail}")
            return "\n".join(lines)
        lines.append(f"{self.scope}: verification live")
        if self.plan is not None:
            lines.append(
                f"{self.scope}: {len(self.plan.resources)} resources, "
                f"{len(self.plan.changes)} changes"
            )
            for change in self.plan.changes:
                lines.append(f"  {change.resource}: {change.detail}")
        lines.append(f"{self.scope}: receipt {self.receipt or '<missing>'}")
        for before, after in zip(self.before, self.after):
            state = "unchanged" if before == after else "CHANGED"
            lines.append(
                f"host {before.host}: {len(before.processes)} processes, "
                f"{len(before.containers)} containers; identity {state}"
            )
            lines.append(
                "  pids: " + (" ".join(str(item.pid) for item in before.processes) or "-")
            )
            lines.append(
                "  containers: "
                + (
                    " ".join(f"{name}@{started}" for name, started in before.containers)
                    or "-"
                )
            )
        return "\n".join(lines)


class TransportProbe:
    def __init__(self, transport: Transport, *, now: datetime | None = None) -> None:
        self.transport = transport
        self.now = now

    def observe(self, host: Host) -> dict[str, Any]:
        return collect(host, self.transport, now=self.now)

    def processes(self, host: Host) -> tuple[Process, ...]:
        return capture_processes(host, self.transport)


def parse_ps(stdout: str) -> tuple[Process, ...]:
    records = []
    for line in stdout.splitlines():
        if not line.strip():
            continue
        match = LSTART.match(line)
        if match is None:
            raise CutoverError("ps output has no pid, start time and args")
        records.append(
            Process(
                pid=int(match.group(1)),
                started=" ".join(match.group(2).split()),
                args=match.group(3).strip(),
            )
        )
    return tuple(records)


def parse_proc(stdout: str) -> tuple[Process, ...]:
    boot_id = ""
    records = []
    for line in stdout.splitlines():
        if line.startswith("B|"):
            boot_id = line[2:].strip()
        elif line.startswith("P|"):
            parts = line.split("|", 3)
            if len(parts) != 4 or not parts[1].isdigit() or not parts[2].isdigit():
                raise CutoverError("proc output has no pid, start time and args")
            records.append(
                Process(
                    pid=int(parts[1]),
                    started=f"boot:{boot_id}:{parts[2]}",
                    args=parts[3].strip(),
                )
            )
    if not boot_id:
        raise CutoverError("proc output has no boot id")
    return tuple(records)


def capture_processes(host: Host, transport: Transport) -> tuple[Process, ...]:
    try:
        result = transport.run(host, PS_COMMAND)
    except TransportError:
        result = None
    if result is not None:
        try:
            return parse_ps(result.stdout)
        except CutoverError:
            pass
    script = (
        "boot=$(cat /proc/sys/kernel/random/boot_id) || exit 1\n"
        "printf 'B|%s\\n' \"$boot\"\n"
        "for p in /proc/[0-9]*; do\n"
        "  [ -r \"$p/stat\" ] || continue\n"
        "  [ -r \"$p/cmdline\" ] || continue\n"
        "  pid=${p#/proc/}\n"
        "  start=$(awk '{print $22}' \"$p/stat\" 2>/dev/null) || continue\n"
        "  args=$(tr '\\0' ' ' < \"$p/cmdline\" 2>/dev/null) || continue\n"
        "  printf 'P|%s|%s|%s\\n' \"$pid\" \"$start\" \"$args\"\n"
        "done\n"
    )
    result = transport.run(host, script)
    return parse_proc(result.stdout)


def _words(value: str) -> list[str]:
    try:
        parts = shlex.split(value, posix=True)
    except ValueError:
        return []
    words: list[str] = []
    for part in parts:
        words.extend(part.split())
    return [
        word.strip("'\"")
        for word in words
        if "$" not in word and "`" not in word
    ]


def _distinctive(tokens: Iterable[str]) -> tuple[str, ...]:
    values: list[str] = []
    tokens = list(tokens)
    for index, token in enumerate(tokens):
        if token == "--name" and index + 1 < len(tokens):
            values.append(tokens[index + 1])
            continue
        if token.startswith("--name="):
            values.append(token.split("=", 1)[1])
            continue
        if token in WRAPPERS:
            continue
        if token.startswith("-"):
            if "=" in token and not token.startswith(("-v", "--env-file")):
                values.append(token)
            continue
        if (
            "/" in token
            or token.endswith((".qcow2", ".iso"))
            or ".qcow2" in token
            or ENDPOINT.match(token)
            or token.startswith(("HostKeyAlias=", "UserKnownHostsFile="))
        ):
            values.append(token)
    return tuple(dict.fromkeys(values))


def parse_unit(source: str, text: str, host: str | None) -> Unit:
    commands: list[str] = []
    argument_sets: list[list[str]] = []
    for line in text.splitlines():
        match = ASSIGNMENT.match(line)
        if match is None:
            continue
        words = _words(match.group(2))
        if match.group(1) in {"command", "qemu"}:
            commands.extend(words)
        else:
            argument_sets.append(words)
    images = QCOW.findall(text)
    variants: list[tuple[str, ...]] = []
    if argument_sets:
        for arguments in argument_sets:
            variants.append(_distinctive([*commands, *arguments, *images]))
    else:
        variants.append(_distinctive([*commands, *images]))
    anchors = tuple(dict.fromkeys(variant for variant in variants if variant))
    return Unit(
        source=source,
        stem=Path(source).stem,
        host=host,
        anchors=anchors,
    )


def _matches_name(stem: str, name: str) -> bool:
    return (
        name == stem
        or name == f"stuff-{stem}"
        or name.startswith(f"{stem}.")
        or (stem == "native" and name.startswith("stuff-native."))
    )


def _unit_files(root: Path, scope: str, inventory: Inventory) -> tuple[Unit, ...]:
    units = []
    for base in (root / "units" / scope, root / "render" / scope):
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*.openrc")):
            relative = path.relative_to(base)
            host = relative.parts[0] if len(relative.parts) > 1 else None
            if host is not None and host not in inventory.hosts:
                host = None
            units.append(
                parse_unit(
                    str(path.relative_to(root)),
                    path.read_text(encoding="utf-8"),
                    host,
                )
            )
    return tuple(units)


def scope_resources(inventory: Inventory, scope: str) -> tuple[Resource, ...]:
    return tuple(
        sorted(
            (resource for resource in inventory.resources.values() if resource.scope == scope),
            key=lambda resource: resource.id,
        )
    )


def filters(
    root: Path, inventory: Inventory, scope: str
) -> dict[str, tuple[Rule, ...]]:
    scoped = inventory.scopes[scope]
    units = _unit_files(root, scope, inventory)
    rules: dict[str, list[Rule]] = {host: [] for host in scoped.hosts}
    for resource in scope_resources(inventory, scope):
        if resource.kind != "service":
            continue
        candidates = [
            unit
            for unit in units
            if (unit.host is None or unit.host == resource.host)
            and _matches_name(unit.stem, resource.name)
        ]
        if not candidates:
            raise CutoverError(
                f"{resource.id}: no committed unit defines its process filter"
            )
        resource_rules = [
            Rule(resource.id, unit.source, anchors)
            for unit in candidates
            for anchors in unit.anchors
        ]
        if not resource_rules:
            raise CutoverError(
                f"{resource.id}: committed unit has no distinctive process anchors"
            )
        rules[resource.host].extend(resource_rules)
    return {host: tuple(items) for host, items in rules.items()}


def _scope_resources_by_host(
    inventory: Inventory, scope: str
) -> dict[str, tuple[Resource, ...]]:
    grouped: dict[str, list[Resource]] = {host: [] for host in inventory.scopes[scope].hosts}
    for resource in scope_resources(inventory, scope):
        grouped[resource.host].append(resource)
    return {host: tuple(items) for host, items in grouped.items()}


def _resource_identity(
    host: str, resources: tuple[Resource, ...], document: dict[str, Any]
) -> tuple[tuple[tuple[str, str], ...], tuple[tuple[str, str], ...]]:
    services = []
    containers = []
    for resource in resources:
        if resource.kind == "service":
            states = tuple(
                sorted(
                    str(item["state"])
                    for item in document["services"]
                    if item["name"] == resource.name
                )
            )
            if not states:
                raise CutoverError(
                    f"{host}: service {resource.name!r} is not observed for {resource.id}"
                )
            services.append((resource.name, ",".join(states)))
        else:
            entry = next(
                (
                    item
                    for item in document["containers"]
                    if item["name"] == resource.name
                ),
                None,
            )
            if entry is None:
                raise CutoverError(
                    f"{host}: container {resource.name!r} is not observed for {resource.id}"
                )
            containers.append((resource.name, str(entry["started_at"])))
    return tuple(sorted(services)), tuple(sorted(containers))


def _capture_identity(
    host: str,
    resources: tuple[Resource, ...],
    document: dict[str, Any],
    rules: tuple[Rule, ...],
    processes: tuple[Process, ...],
) -> HostIdentity:
    matched = tuple(
        process
        for process in processes
        if any(rule.matches(process.args) for rule in rules)
    )
    coverage = []
    for resource in resources:
        if resource.kind != "service":
            continue
        candidates = [rule for rule in rules if rule.resource == resource.id]
        if not candidates:
            raise CutoverError(f"{resource.id}: no process filter")
        if not any(rule.matches(process.args) for process in matched for rule in candidates):
            coverage.append(resource.id)
    if coverage:
        raise CutoverError(
            f"{host}: no live process matches {', '.join(coverage)} from the committed units"
        )
    services, containers = _resource_identity(host, resources, document)
    return HostIdentity(
        host=host,
        boot_id=str(document["system"]["boot_id"]),
        processes=matched,
        services=services,
        containers=containers,
    )


def _process_changes(before: HostIdentity, after: HostIdentity) -> tuple[str, ...]:
    errors = []
    old = {process.pid: process for process in before.processes}
    new = {process.pid: process for process in after.processes}
    for pid in sorted(old.keys() - new.keys()):
        errors.append(f"{before.host}: pid {pid} disappeared")
    for pid in sorted(new.keys() - old.keys()):
        errors.append(f"{before.host}: pid {pid} appeared")
    for pid in sorted(old.keys() & new.keys()):
        if old[pid].started != new[pid].started:
            errors.append(
                f"{before.host}: pid {pid} start time changed "
                f"{old[pid].started} -> {new[pid].started}"
            )
        if old[pid].args != new[pid].args:
            errors.append(f"{before.host}: pid {pid} arguments changed")
    return tuple(errors)


def compare_identity(
    before: tuple[HostIdentity, ...], after: tuple[HostIdentity, ...]
) -> tuple[str, ...]:
    errors = []
    old = {item.host: item for item in before}
    new = {item.host: item for item in after}
    for host in sorted(old.keys() - new.keys()):
        errors.append(f"{host}: identity after apply is missing")
    for host in sorted(new.keys() - old.keys()):
        errors.append(f"{host}: identity before apply is missing")
    for host in sorted(old.keys() & new.keys()):
        left = old[host]
        right = new[host]
        if left.boot_id != right.boot_id:
            errors.append(f"{host}: boot id changed {left.boot_id} -> {right.boot_id}")
        errors.extend(_process_changes(left, right))
        if left.services != right.services:
            errors.append(f"{host}: service state changed")
        if left.containers != right.containers:
            errors.append(f"{host}: container start time or set changed")
    return tuple(errors)


def _freshness(document: dict[str, Any], now: datetime, max_age: int) -> tuple[str, ...]:
    return freshness_errors(document, now, max_age)


def _legacy_errors(inventory: Inventory, scope: str) -> tuple[str, ...]:
    errors = []
    for resource in scope_resources(inventory, scope):
        if resource.state != "active" or not resource.apply:
            continue
        if not resource.legacy_writer or not resource.removal_item:
            errors.append(f"{resource.id}: legacy writer is not recorded")
    return tuple(errors)


def _git(root: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(root), *arguments],
        text=True,
        capture_output=True,
        check=False,
    )


def resolve_revision(root: Path, requested: str | None = None) -> str:
    status = _git(root, "status", "--porcelain", "--untracked-files=no")
    if status.returncode != 0:
        raise CutoverError(f"{root}: not a git checkout")
    if status.stdout.strip():
        raise CutoverError("tracked tree is dirty; commit or restore it before cutover")
    origin = _git(root, "rev-parse", "--verify", "--quiet", "origin/master^{commit}")
    origin_revision = origin.stdout.strip()
    if origin.returncode != 0 or not origin_revision:
        raise CutoverError("origin/master is missing; no pushed revision to record")
    if requested:
        resolved = _git(root, "rev-parse", "--verify", "--quiet", f"{requested}^{{commit}}")
        revision = resolved.stdout.strip()
        if resolved.returncode != 0 or not revision:
            raise CutoverError(f"{requested}: unknown revision")
    else:
        revision = origin_revision
    pushed = _git(root, "merge-base", "--is-ancestor", revision, origin_revision)
    if pushed.returncode != 0:
        raise CutoverError(f"{revision}: revision is not pushed to origin/master")
    differing = _git(root, "diff", "--quiet", revision, "--", "inventory", "units", "render")
    if differing.returncode != 0:
        raise CutoverError(
            f"{revision}: committed inventory, units or render bytes differ from the working tree"
        )
    untracked = _git(
        root, "ls-files", "--others", "--exclude-standard", "--", "inventory", "units", "render"
    )
    if untracked.returncode != 0:
        raise CutoverError(f"{root}: cannot list untracked inventory files")
    if untracked.stdout.strip():
        raise CutoverError("untracked inventory, units or render files change the plan inputs")
    return revision


def _receipt_file(state_dir: Path, receipt: Receipt) -> Path:
    for path in sorted((state_dir / "receipts").glob(f"*-{receipt.scope}.json")):
        try:
            document = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            continue
        if document.get("applied_at") == receipt.applied_at:
            return path
    raise CutoverError(f"{receipt.scope}: apply receipt was not written")


def _check_receipt(path: Path, receipt: Receipt, plan: Plan) -> tuple[str, ...]:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        return (f"{path}: unreadable receipt: {error}",)
    errors = []
    if document.get("schema") != RECEIPT_SCHEMA:
        errors.append(f"{path}: unsupported receipt schema")
    if document.get("scope") != plan.scope:
        errors.append(f"{path}: receipt scope is not {plan.scope}")
    if document.get("revision") != plan.revision:
        errors.append(f"{path}: receipt revision is not the plan revision")
    if document.get("plan_digest") != plan.digest():
        errors.append(f"{path}: receipt plan digest does not match the empty plan")
    if document.get("identity_digest") != plan.identity.digest():
        errors.append(f"{path}: receipt identity digest does not match the plan identity")
    if document.get("outcome") != "no-change":
        errors.append(f"{path}: receipt outcome is not no-change")
    if tuple(document.get("resources", ())) != plan.resources:
        errors.append(f"{path}: receipt resources do not match the plan")
    if document.get("applied_at") != receipt.applied_at:
        errors.append(f"{path}: receipt timestamp does not match the apply result")
    return tuple(errors)


def _write_observations(
    root: Path,
    directory: Path,
    inventory: Inventory,
    hosts: tuple[str, ...],
    probe: Any,
) -> dict[str, dict[str, Any]]:
    documents = {}
    for host in hosts:
        document = probe.observe(inventory.hosts[host])
        write(root, directory, document)
        documents[host] = document
    return documents


def load_evidence(path: Path) -> Evidence:
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        raise CutoverError(
            f"{path}: recovery drill evidence is missing; "
            f"run bin/iac recover --require-real --evidence {path}"
        ) from None
    except UnicodeDecodeError as error:
        raise CutoverError(f"{path}: evidence is not UTF-8: {error}") from error
    except OSError as error:
        raise CutoverError(f"{path}: {error.strerror or error}") from error
    try:
        document = json.loads(text)
    except json.JSONDecodeError as error:
        raise CutoverError(f"{path}: invalid JSON: {error.msg}") from error
    try:
        return Evidence.from_json(document, str(path))
    except DrillError as error:
        raise CutoverError(str(error)) from error


def evidence_errors(
    evidence: Evidence,
    current: ScopeIdentity,
    scope: str,
    *,
    revision: str,
    tools_sha256: str,
    source: str,
) -> tuple[str, ...]:
    errors: list[str] = []
    if not evidence.complete:
        errors.append(f"{source}: evidence record is incomplete; the drill was aborted")
    if evidence.errors:
        errors.append(f"{source}: drill recorded {len(evidence.errors)} error(s): {evidence.errors[0]}")
    if not evidence.ok:
        errors.append(f"{source}: drill did not pass")
    if evidence.revision != revision:
        errors.append(f"{source}: implementation revision {evidence.revision!r} is not {revision!r}")
    if evidence.tools_sha256 != tools_sha256:
        errors.append(
            f"{source}: implementation digest {evidence.tools_sha256[:12]} "
            f"is not {tools_sha256[:12]}"
        )
    if not evidence.require_real:
        errors.append(
            f"{source}: drill mode was local; a production cutover requires real evidence "
            "from --require-real"
        )
    if evidence.real_gate != "passed":
        errors.append(f"{source}: real gate was {evidence.real_gate}, not passed")
    if scope not in evidence.scopes:
        errors.append(
            f"{source}: scope {scope!r} is not in evidence scopes {list(evidence.scopes)}"
        )
    recorded = evidence.identity(scope)
    if recorded is None:
        errors.append(f"{source}: scope {scope!r} has no identity in the evidence")
    else:
        for field in ("inventory_sha256", "renderer", "configuration_sha256", "artifacts_sha256"):
            if getattr(recorded, field) != getattr(current, field):
                errors.append(f"{source}: {scope} {field} in evidence is not the current {field}")
        if recorded.artifacts != current.artifacts:
            errors.append(
                f"{source}: {scope} selected artifacts in evidence are not the current selection"
            )
    results = evidence.scope_results(scope)
    if not results:
        errors.append(f"{source}: scope {scope!r} has no rollback result in the evidence")
    for result in results:
        if not result["ok"]:
            errors.append(
                f"{source}: {scope} {result['kind']} {result['name']} result failed: "
                f"{result['detail']}"
            )
    if results and not any(
        result["kind"] == "application" and result["ok"] for result in results
    ):
        errors.append(f"{source}: scope {scope!r} has no application rollback result")
    for result in evidence.scope_reconstruction(scope):
        if not result["ok"]:
            errors.append(f"{source}: {scope} reconstruction failed: {result['detail']}")
    states = evidence.input_states()
    known = {status.value for status in InputStatus}
    for item in INPUTS:
        state = states.get(item.id)
        if state is None:
            errors.append(f"{source}: input {item.id!r} has no recorded state")
        elif state not in known:
            errors.append(f"{source}: input {item.id!r} has unknown state {state!r}")
        elif state in {"synthetic", "missing", "invalid", "not-exercised"} and not any(
            line.split(":", 1)[0].strip() == item.id for line in evidence.omissions
        ):
            errors.append(
                f"{source}: input {item.id!r} is {state} but no omission records its effect"
            )
    return tuple(errors)


def run(
    inventory: Inventory,
    scope: str,
    root: Path,
    observations: Path,
    state_dir: Path,
    *,
    revision: str | None = None,
    probe: Any | None = None,
    applier: Callable[..., Receipt] = apply_plan,
    now: datetime | None = None,
    max_age: int = MAX_OBSERVATION_AGE_S,
    evidence_path: Path | None = None,
) -> Report:
    if scope not in inventory.scopes:
        raise CutoverError(f"{scope}: unknown scope")
    scoped = inventory.scopes[scope]
    if not scoped.production_apply:
        return Report(
            scope=scope,
            revision="",
            drill="not required (no production apply)",
            verification="none",
            production_apply=False,
            plan=None,
            receipt=None,
            before=(),
            after=(),
            detail="scope has production_apply = false",
            errors=(),
        )
    source = evidence_path or default_evidence_path()
    recorded = load_evidence(source)
    try:
        current = scope_identity(inventory, scope)
    except DrillError as error:
        raise CutoverError(str(error)) from error
    problems = evidence_errors(
        recorded,
        current,
        scope,
        revision=current_revision(),
        tools_sha256=tools_digest(),
        source=str(source),
    )
    if problems:
        raise CutoverError("\n".join(problems))
    drill = f"passed (real evidence {recorded.revision} at {recorded.produced_at})"
    errors = list(_legacy_errors(inventory, scope))
    resolved = resolve_revision(root, revision)
    moment = now or datetime.now(timezone.utc)
    root = root.resolve()
    directory = work_directory(root, observations)
    probe = probe or TransportProbe(Transport(inventory.hosts), now=moment)
    before_documents = _write_observations(root, directory, inventory, scoped.hosts, probe)
    for host in scoped.hosts:
        for problem in _freshness(before_documents[host], moment, max_age):
            errors.append(f"{host}: {problem}")
    if errors:
        return Report(
            scope=scope,
            revision=resolved,
            drill=drill,
            verification="live",
            production_apply=True,
            plan=None,
            receipt=None,
            before=(),
            after=(),
            detail="refused before observing the plan",
            errors=tuple(errors),
            evidence=str(source),
        )
    plan = build(inventory, scope, directory, resolved, now=moment, max_age=max_age)
    if plan.changes:
        return Report(
            scope=scope,
            revision=resolved,
            drill=drill,
            verification="live",
            production_apply=True,
            plan=plan,
            receipt=None,
            before=(),
            after=(),
            detail="non-empty plan; production apply refused",
            errors=tuple(
                f"{change.resource}: {change.detail}" for change in plan.changes
            ),
            evidence=str(source),
        )
    host_rules = filters(root, inventory, scope)
    grouped = _scope_resources_by_host(inventory, scope)
    before = []
    for host in scoped.hosts:
        processes = probe.processes(inventory.hosts[host])
        before.append(
            _capture_identity(
                host,
                grouped[host],
                before_documents[host],
                host_rules[host],
                processes,
            )
        )
    receipt = applier(
        plan, inventory, directory, state_dir, now=moment, revision=resolved
    )
    receipt_path = _receipt_file(state_dir, receipt)
    errors.extend(_check_receipt(receipt_path, receipt, plan))
    after = []
    for host in scoped.hosts:
        document = probe.observe(inventory.hosts[host])
        for problem in _freshness(document, moment, max_age):
            errors.append(f"{host}: {problem}")
        processes = probe.processes(inventory.hosts[host])
        after.append(
            _capture_identity(
                host,
                grouped[host],
                document,
                host_rules[host],
                processes,
            )
        )
    errors.extend(compare_identity(tuple(before), tuple(after)))
    return Report(
        scope=scope,
        revision=resolved,
        drill=drill,
        verification="live",
        production_apply=True,
        plan=plan,
        receipt=str(receipt_path),
        before=tuple(before),
        after=tuple(after),
        detail="no-change receipt written; process, service and container identity unchanged"
        if not errors
        else "identity or receipt check failed",
        errors=tuple(errors),
        evidence=str(source),
    )


def _state_dir(value: str | None) -> Path:
    if value:
        return Path(value).resolve()
    configured = os.environ.get("IAC_STATE_DIR")
    if configured:
        return Path(configured).resolve()
    return Path.home() / ".local" / "state" / "iac"


def _parser() -> argparse.ArgumentParser:
    examples = "\n".join(
        f"  {example}"
        for example in (
            "make accept-cutover SCOPE=edge",
            "make accept-cutover SCOPE=usr",
            "IAC_REVISION=8222f7a make accept-cutover SCOPE=stats",
        )
    )
    parser = argparse.ArgumentParser(
        prog="iac-cutover",
        description="Apply an empty production plan and prove process identity is unchanged",
        epilog=(
            "examples:\n"
            + examples
            + "\n\nCtrl-C stops before the next step; a completed empty-plan apply keeps its receipt."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--scope", required=True, help="deployment scope")
    parser.add_argument("--root", help="repository root (default: this checkout)")
    parser.add_argument("--obs", help="snapshot directory under .work/ (default: .work/cutover/obs)")
    parser.add_argument("--state", help="state directory (default: ~/.local/state/iac)")
    parser.add_argument(
        "--evidence",
        help="recovery drill evidence (default: ~/.local/state/iac/drills/latest.json)",
    )
    parser.add_argument(
        "--revision",
        help="pushed iac revision to record (default: IAC_REVISION or origin/master)",
    )
    parser.add_argument("--json", action="store_true", help="emit stable JSON")
    parser.add_argument(
        "--max-age",
        type=int,
        default=MAX_OBSERVATION_AGE_S,
        help="maximum observation age in seconds",
    )
    parser.add_argument(
        "--version",
        action="version",
        version=f"iac-cutover {VERSION} (git {REVISION})",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parents[2]
    observations = Path(args.obs or ".work/cutover/obs")
    if not observations.is_absolute():
        observations = root / observations
    evidence = Path(args.evidence).resolve() if args.evidence else default_evidence_path()
    try:
        with interrupts():
            inventory = Inventory.load(root)
            report = run(
                inventory,
                args.scope,
                root,
                observations,
                _state_dir(args.state),
                revision=args.revision or os.environ.get("IAC_REVISION"),
                max_age=args.max_age,
                evidence_path=evidence,
            )
    except KeyboardInterrupt:
        number = interrupted_signal() or signal.SIGINT
        print(
            "iac: interrupted; no service was changed by an incomplete step; re-run the cutover proof",
            file=sys.stderr,
        )
        signal.signal(number, signal.SIG_DFL)
        os.kill(os.getpid(), number)
        return 128 + number
    except (
        ApplyError,
        CutoverError,
        InventoryError,
        LockError,
        ObservationError,
        PlanError,
        TransportError,
        OSError,
    ) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(report.to_json(), indent=2, sort_keys=True))
    else:
        print(report.render_text())
        for error in report.errors:
            print(f"iac: {error}", file=sys.stderr)
    return 0 if report.ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
