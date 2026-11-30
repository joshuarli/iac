from __future__ import annotations

import hashlib
import json
import os
import secrets
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from .inventory import Inventory, Resource
from .observe import ObservationError, read, work_directory

SCHEMA = 1


class PlanError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{location}: {message}")


@dataclass(frozen=True)
class Observation:
    host: str
    observed_at: str
    boot_id: str


@dataclass(frozen=True)
class Change:
    resource: str
    detail: str


@dataclass(frozen=True)
class Plan:
    scope: str
    revision: str
    observations: tuple[Observation, ...]
    resources: tuple[str, ...]
    changes: tuple[Change, ...]

    @property
    def empty(self) -> bool:
        return not self.changes

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "scope": self.scope,
            "revision": self.revision,
            "observations": [asdict(item) for item in self.observations],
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


def _observations(inventory: Inventory, scope: str, directory: Path) -> tuple[Observation, ...]:
    resources = [resource for resource in inventory.resources.values() if resource.scope == scope]
    if not resources:
        raise PlanError(scope, "scope has no resources")
    records: list[Observation] = []
    for host in sorted({resource.host for resource in resources}):
        path = directory / f"{host}.json"
        try:
            document = read(path)
        except ObservationError as error:
            raise PlanError(scope, str(error)) from error
        system = document["system"]
        if not isinstance(system, dict):
            raise PlanError(scope, f"{path}: system is not a table")
        records.append(
            Observation(
                host=host,
                observed_at=str(document["observed_at"]),
                boot_id=str(system["boot_id"]),
            )
        )
    return tuple(records)


def build(inventory: Inventory, scope: str, observations: Path, revision: str) -> Plan:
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
    records = _observations(inventory, scope, observations)
    observed: dict[str, set[tuple[str, str]]] = {}
    for record in records:
        document = read(observations / f"{record.host}.json")
        observed[record.host] = {
            ("service", str(item["name"])) for item in document["services"] if isinstance(item, dict)
        } | {
            ("container", str(item["name"])) for item in document["containers"] if isinstance(item, dict)
        }

    changes: list[Change] = []
    for resource in resources:
        host, kind, name = _evidence(resource)
        if (host, kind, name) != (resource.host, resource.kind, resource.name):
            raise PlanError(resource.id, "evidence does not match the resource")
        if resource.state != "active":
            changes.append(Change(resource.id, f"state is {resource.state}"))
            continue
        if (resource.kind, resource.name) not in observed.get(resource.host, set()):
            changes.append(Change(resource.id, f"{resource.kind} {resource.name!r} is not observed"))
    return Plan(
        scope=scope,
        revision=revision,
        observations=records,
        resources=tuple(resource.id for resource in resources),
        changes=tuple(changes),
    )


def stale(plan: Plan, inventory: Inventory, observations: Path) -> bool:
    try:
        current = _observations(inventory, plan.scope, observations)
    except PlanError:
        return True
    resources = tuple(
        sorted(
            resource.id for resource in inventory.resources.values() if resource.scope == plan.scope
        )
    )
    return current != plan.observations or resources != plan.resources


def atomic_json(directory: Path, name: str, document: dict[str, Any]) -> Path:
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
            with os.fdopen(handle, "w", encoding="utf-8") as stream:
                stream.write(json.dumps(document, indent=2, sort_keys=True) + "\n")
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
    observations = document.get("observations")
    resources = document.get("resources")
    changes = document.get("changes")
    if not isinstance(scope, str) or not isinstance(revision, str):
        raise PlanError(str(path), "scope and revision must be strings")
    if not isinstance(observations, list) or not isinstance(resources, list) or not isinstance(changes, list):
        raise PlanError(str(path), "observations, resources and changes must be arrays")
    records = []
    for index, item in enumerate(observations):
        if not isinstance(item, dict):
            raise PlanError(str(path), f"observations[{index}] is not a table")
        try:
            records.append(Observation(str(item["host"]), str(item["observed_at"]), str(item["boot_id"])))
        except KeyError as error:
            raise PlanError(str(path), f"observations[{index}].{error.args[0]} is missing") from error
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
        revision=revision,
        observations=tuple(records),
        resources=tuple(str(item) for item in resources),
        changes=tuple(entries),
    )
