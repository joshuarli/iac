from __future__ import annotations

import hashlib
import json
import os
import secrets
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

from .identity import (
    MAX_OBSERVATION_AGE_S,
    Identity,
    IdentityError,
    compute,
)
from .inventory import Inventory, Resource
from .observe import work_directory

SCHEMA = 2


class PlanError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{location}: {message}")


@dataclass(frozen=True)
class Change:
    resource: str
    detail: str


@dataclass(frozen=True)
class Plan:
    scope: str
    identity: Identity
    resources: tuple[str, ...]
    changes: tuple[Change, ...]

    @property
    def empty(self) -> bool:
        return not self.changes

    @property
    def revision(self) -> str:
        return self.identity.revision

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "scope": self.scope,
            "revision": self.revision,
            "evaluation": "offline-snapshot",
            "identity": self.identity.to_json(),
            "resources": list(self.resources),
            "changes": [asdict(change) for change in self.changes],
        }

    def digest(self) -> str:
        canonical = json.dumps(self.to_json(), sort_keys=True, separators=(",", ":"))
        return hashlib.sha256(canonical.encode()).hexdigest()


def _evidence(resource: Resource) -> tuple[str, str, str]:
    parts = resource.evidence.split(":", 3)
    if len(parts) != 4 or parts[0] != "obs":
        raise PlanError(resource.id, "evidence must be obs:HOST:KIND:NAME")
    return parts[1], parts[2], parts[3]


def _changes(
    resources: tuple[Resource, ...], identity: Identity
) -> tuple[Change, ...]:
    services = {fact.resource: fact for fact in identity.services}
    containers = {fact.resource: fact for fact in identity.containers}
    changes: list[Change] = []
    for resource in resources:
        host, kind, name = _evidence(resource)
        if (host, kind, name) != (resource.host, resource.kind, resource.name):
            raise PlanError(resource.id, "evidence does not match the resource")
        if resource.state != "active":
            changes.append(Change(resource.id, f"state is {resource.state}"))
            continue
        if resource.kind == "service":
            fact = services.get(resource.id)
            if fact is None or fact.state == "absent":
                changes.append(Change(resource.id, f"service {resource.name!r} is not observed"))
            elif fact.state != "started":
                changes.append(Change(resource.id, f"service {resource.name!r} is {fact.state}"))
        else:
            fact = containers.get(resource.id)
            if fact is None:
                changes.append(Change(resource.id, f"container {resource.name!r} is not observed"))
            elif fact.state != "running":
                changes.append(Change(resource.id, f"container {resource.name!r} is {fact.state}"))
    return tuple(changes)


def _resources(inventory: Inventory, scope: str) -> tuple[Resource, ...]:
    if scope not in inventory.scopes:
        raise PlanError(scope, "unknown scope")
    resources = tuple(
        sorted(
            (resource for resource in inventory.resources.values() if resource.scope == scope),
            key=lambda resource: resource.id,
        )
    )
    if not resources:
        raise PlanError(scope, "scope has no resources")
    return resources


def build(
    inventory: Inventory,
    scope: str,
    observations: Path,
    revision: str,
    *,
    now: datetime | None = None,
    max_age: int = MAX_OBSERVATION_AGE_S,
) -> Plan:
    resources = _resources(inventory, scope)
    try:
        identity = compute(
            inventory, scope, observations, revision, now=now, max_age=max_age
        )
    except IdentityError as error:
        raise PlanError(error.location, error.message) from error
    return Plan(
        scope=scope,
        identity=identity,
        resources=tuple(resource.id for resource in resources),
        changes=_changes(resources, identity),
    )


def stale(
    plan: Plan,
    inventory: Inventory,
    observations: Path,
    *,
    revision: str,
    now: datetime | None = None,
) -> bool:
    try:
        current = compute(
            inventory,
            plan.scope,
            observations,
            revision,
            now=now,
            max_age=plan.identity.max_age,
        )
    except IdentityError:
        return True
    return current != plan.identity


def atomic_json(directory: Path, name: str, document: dict[str, Any]) -> Path:
    return atomic_bytes(directory, name, (json.dumps(document, indent=2, sort_keys=True) + "\n").encode())


def atomic_bytes(directory: Path, name: str, data: bytes) -> Path:
    """Write `data` to `directory/name` through a fsynced temporary file and an atomic rename."""
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = f".{name}.{os.getpid()}.{secrets.token_hex(8)}.tmp"
    descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        handle = os.open(
            temporary,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL,
            0o600,
            dir_fd=descriptor,
        )
        try:
            with os.fdopen(handle, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, name, src_dir_fd=descriptor, dst_dir_fd=descriptor)
            os.fsync(descriptor)
        except BaseException:
            try:
                os.unlink(temporary, dir_fd=descriptor)
            except OSError:
                pass
            raise
    finally:
        os.close(descriptor)
    return directory / name


def write(root: Path, out: Path, plan: Plan) -> Path:
    directory = work_directory(root, out)
    name = f"{plan.scope}.json"
    return atomic_json(directory, name, plan.to_json())


def load(path: Path) -> Plan:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise PlanError(str(path), "plan is missing") from None
    except UnicodeDecodeError as error:
        raise PlanError(str(path), "plan is not UTF-8") from error
    except OSError as error:
        raise PlanError(str(path), error.strerror or str(error)) from error
    except json.JSONDecodeError as error:
        raise PlanError(str(path), f"invalid JSON: {error.msg}") from error
    if not isinstance(document, dict):
        raise PlanError(str(path), "plan is not an object")
    if document.get("schema") != SCHEMA:
        raise PlanError(str(path), f"unsupported schema {document.get('schema')!r}")
    scope = document.get("scope")
    revision = document.get("revision")
    resources = document.get("resources")
    changes = document.get("changes")
    if not isinstance(scope, str) or not isinstance(revision, str):
        raise PlanError(str(path), "scope and revision must be strings")
    if not isinstance(resources, list) or not isinstance(changes, list):
        raise PlanError(str(path), "resources and changes must be arrays")
    try:
        identity = Identity.from_json(document.get("identity"), str(path))
    except IdentityError as error:
        raise PlanError(error.location, error.message) from error
    if identity.scope != scope or identity.revision != revision:
        raise PlanError(str(path), "plan scope or revision does not match its identity")
    entries = []
    for index, item in enumerate(changes):
        if not isinstance(item, dict):
            raise PlanError(str(path), f"changes[{index}] is not a table")
        try:
            entries.append(Change(str(item["resource"]), str(item["detail"])))
        except KeyError as error:
            raise PlanError(str(path), f"changes[{index}].{error.args[0]} is missing") from error
    return Plan(
        scope=scope,
        identity=identity,
        resources=tuple(str(item) for item in resources),
        changes=tuple(entries),
    )
