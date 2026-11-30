from __future__ import annotations

import os
import shlex
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from .adapters import AdapterError, RenderedFile, adapter_for, render_scope
from .inventory import HOST_ID, Host, Inventory
from .observe import work_directory
from .plan import Plan, PlanError, build
from .transport import Transport, TransportError


class AcceptError(Exception):
    pass


@dataclass(frozen=True)
class Report:
    scope: str
    plan: Plan | None
    files: tuple[RenderedFile, ...]
    errors: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return not self.errors

    def to_json(self) -> dict[str, Any]:
        return {
            "ok": self.ok,
            "scope": self.scope,
            "plan": None
            if self.plan is None
            else {
                "resources": list(self.plan.resources),
                "changes": [asdict(change) for change in self.plan.changes],
            },
            "files": [
                {"path": item.path, "source": item.source, "sha256": item.sha256}
                for item in self.files
            ],
            "errors": list(self.errors),
        }

    def render_text(self) -> str:
        lines = []
        if self.plan is not None:
            lines.append(f"{self.scope}: {len(self.plan.resources)} resources, {len(self.plan.changes)} changes")
            for change in self.plan.changes:
                lines.append(f"  {change.resource}: {change.detail}")
        for item in self.files:
            lines.append(f"  {item.path:<40} {item.sha256[:12]} {item.source}")
        lines.append(f"{self.scope}: {len(self.files)} files")
        return "\n".join(lines)


def _command(item: RenderedFile) -> str:
    path = shlex.quote(item.path)
    return f"stat -c '%a %U %G' {path} && sha256sum {path}"


def verify_files(
    files: tuple[RenderedFile, ...],
    hosts: dict[str, Host],
    transport: Transport,
) -> tuple[str, ...]:
    errors = []
    for item in files:
        host = hosts.get(item.host)
        if host is None:
            errors.append(f"{item.path}: unknown host {item.host!r}")
            continue
        if not host.managed:
            continue
        try:
            result = transport.run(host, _command(item))
        except TransportError as error:
            errors.append(f"{item.path}: missing or unreadable ({error})")
            continue
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        if len(lines) < 2:
            errors.append(f"{item.path}: verifier returned no metadata")
            continue
        fields = lines[0].split()
        digest = lines[-1].split()
        if len(fields) != 3:
            errors.append(f"{item.path}: verifier returned malformed metadata")
            continue
        mode, owner, group = fields
        if mode != format(item.mode, "o"):
            errors.append(f"{item.path}: mode {mode}, expected {format(item.mode, 'o')}")
        if owner != item.owner or group != item.group:
            errors.append(
                f"{item.path}: owner {owner}:{group}, expected {item.owner}:{item.group}"
            )
        if not digest or digest[0] != item.sha256:
            errors.append(
                f"{item.path}: digest {digest[0] if digest else '<missing>'}, expected {item.sha256}"
            )
    return tuple(errors)


def verify(
    inventory: Inventory,
    root: Path,
    scope: str,
    observations: Path,
    transport: Transport,
    revision: str,
) -> Report:
    if scope not in inventory.scopes:
        raise AcceptError(f"{scope}: unknown scope")
    errors: list[str] = []
    plan: Plan | None = None
    resources = [resource for resource in inventory.resources.values() if resource.scope == scope]
    if resources or inventory.scopes[scope].kind == "deployment":
        try:
            plan = build(inventory, scope, observations, revision)
        except PlanError as error:
            errors.append(str(error))
    try:
        adapter = adapter_for(scope)
        files = render_scope(scope, root, inventory)
    except AdapterError as error:
        adapter = None
        files = ()
        errors.append(str(error))
    if plan is not None:
        for change in plan.changes:
            errors.append(f"{change.resource}: {change.detail}")
    errors.extend(verify_files(files, inventory.hosts, transport))
    if adapter is not None and hasattr(adapter, "verify"):
        try:
            errors.extend(adapter.verify(inventory, transport))
        except AdapterError as error:
            errors.append(str(error))
    return Report(scope=scope, plan=plan, files=files, errors=tuple(errors))


def write(root: Path, out: Path, files: tuple[RenderedFile, ...]) -> tuple[Path, ...]:
    directory = work_directory(root, out)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    written = []
    for item in files:
        if not HOST_ID.fullmatch(item.host):
            raise AcceptError(f"{item.path}: invalid host {item.host!r}")
        relative = Path(item.path)
        parts = relative.parts[1:] if relative.is_absolute() else ()
        if not parts or any(part in {"", ".", ".."} for part in parts):
            raise AcceptError(f"{item.path}: rendered path escapes {directory}")
        host_directory = directory / item.host
        if host_directory.is_symlink():
            raise AcceptError(f"{item.path}: rendered path traverses a symlink")
        host_directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        parent = host_directory
        for part in parts[:-1]:
            parent = parent / part
            if parent.is_symlink():
                raise AcceptError(f"{item.path}: rendered path traverses a symlink")
            parent.mkdir(mode=0o700, exist_ok=True)
        target = parent / parts[-1]
        if target.is_symlink():
            raise AcceptError(f"{item.path}: rendered path is a symlink")
        descriptor = os.open(
            target,
            os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW,
            item.mode,
        )
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(item.content)
            os.fchmod(stream.fileno(), item.mode)
        written.append(target)
    return tuple(written)
