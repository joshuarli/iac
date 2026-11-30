from __future__ import annotations

import hashlib
import json
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .adapters import AdapterError, RenderedFile, render_scope
from .artifacts import Artifact, ArtifactError, load as load_artifacts
from .inventory import Inventory, Resource
from .observe import ObservationError, read

SCHEMA = 1
MAX_OBSERVATION_AGE_S = 300
IMPLEMENTATION_ROOT = Path(__file__).resolve().parents[2]


class IdentityError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{location}: {message}")


def canonical(value: Any) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def _digest(value: Any) -> str:
    return hashlib.sha256(canonical(value)).hexdigest()


def _text(value: Any, location: str, source: str) -> str:
    if not isinstance(value, str) or not value:
        raise IdentityError(source, f"{location} must be a non-empty string")
    return value


def _optional_text(value: Any, location: str, source: str) -> str | None:
    if value is None:
        return None
    return _text(value, location, source)


def _integer(value: Any, location: str, source: str) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value < 0:
        raise IdentityError(source, f"{location} must be a non-negative integer")
    return value


def _timestamp(value: Any, location: str, source: str) -> None:
    text = _text(value, location, source)
    try:
        datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError as error:
        raise IdentityError(source, f"{location} is not a UTC timestamp") from error


def freshness_errors(document: dict[str, Any], now: datetime, max_age: int) -> tuple[str, ...]:
    try:
        observed = datetime.strptime(
            str(document["observed_at"]), "%Y-%m-%dT%H:%M:%SZ"
        ).replace(tzinfo=timezone.utc)
    except (KeyError, ValueError):
        return ("observation has no valid observed_at",)
    age = (now - observed).total_seconds()
    if age > max_age:
        return (f"observation is stale by {int(age)}s",)
    if age < -60:
        return ("observation is in the future",)
    return ()


@dataclass(frozen=True)
class Observation:
    host: str
    observed_at: str
    boot_id: str


@dataclass(frozen=True)
class ServiceFact:
    resource: str
    host: str
    name: str
    state: str


@dataclass(frozen=True)
class ContainerFact:
    resource: str
    host: str
    name: str
    image: str
    image_id: str
    state: str
    started_at: str


@dataclass(frozen=True)
class FileFact:
    host: str
    path: str
    sha256: str | None
    mode: str | None


@dataclass(frozen=True)
class Desired:
    scope: str
    resources: tuple[Resource, ...]
    rendered: tuple[RenderedFile, ...]
    inventory_sha256: str
    renderer: str
    configuration_sha256: str
    artifacts_sha256: str
    artifacts: tuple[Artifact, ...]


@dataclass(frozen=True)
class Identity:
    scope: str
    revision: str
    tools_sha256: str
    inventory_sha256: str
    renderer: str
    configuration_sha256: str
    artifacts_sha256: str
    observations: tuple[Observation, ...]
    services: tuple[ServiceFact, ...]
    containers: tuple[ContainerFact, ...]
    files: tuple[FileFact, ...]
    observed_at: str
    max_age: int

    def digest(self) -> str:
        return _digest(self.to_json())

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "scope": self.scope,
            "implementation": {
                "revision": self.revision,
                "tools_sha256": self.tools_sha256,
            },
            "desired": {
                "inventory_sha256": self.inventory_sha256,
                "renderer": self.renderer,
                "configuration_sha256": self.configuration_sha256,
                "artifacts_sha256": self.artifacts_sha256,
            },
            "observations": [
                {
                    "host": item.host,
                    "observed_at": item.observed_at,
                    "boot_id": item.boot_id,
                }
                for item in self.observations
            ],
            "services": [
                {
                    "resource": item.resource,
                    "host": item.host,
                    "name": item.name,
                    "state": item.state,
                }
                for item in self.services
            ],
            "containers": [
                {
                    "resource": item.resource,
                    "host": item.host,
                    "name": item.name,
                    "image": item.image,
                    "image_id": item.image_id,
                    "state": item.state,
                    "started_at": item.started_at,
                }
                for item in self.containers
            ],
            "files": [
                {
                    "host": item.host,
                    "path": item.path,
                    "sha256": item.sha256,
                    "mode": item.mode,
                }
                for item in self.files
            ],
            "freshness": {
                "observed_at": self.observed_at,
                "max_age_seconds": self.max_age,
            },
        }

    @classmethod
    def from_json(cls, document: Any, source: str) -> Identity:
        if not isinstance(document, dict):
            raise IdentityError(source, "identity is not an object")
        if document.get("schema") != SCHEMA:
            raise IdentityError(source, f"unsupported identity schema {document.get('schema')!r}")
        implementation = document.get("implementation")
        desired = document.get("desired")
        freshness = document.get("freshness")
        for name, value in (
            ("implementation", implementation),
            ("desired", desired),
            ("freshness", freshness),
        ):
            if not isinstance(value, dict):
                raise IdentityError(source, f"{name} is not an object")
        try:
            observations = [
                Observation(
                    _text(item["host"], f"observations[{index}].host", source),
                    _text(item["observed_at"], f"observations[{index}].observed_at", source),
                    _text(item["boot_id"], f"observations[{index}].boot_id", source),
                )
                for index, item in enumerate(_array(document["observations"], "observations", source))
            ]
            services = [
                ServiceFact(
                    _text(item["resource"], f"services[{index}].resource", source),
                    _text(item["host"], f"services[{index}].host", source),
                    _text(item["name"], f"services[{index}].name", source),
                    _text(item["state"], f"services[{index}].state", source),
                )
                for index, item in enumerate(_array(document["services"], "services", source))
            ]
            containers = [
                ContainerFact(
                    _text(item["resource"], f"containers[{index}].resource", source),
                    _text(item["host"], f"containers[{index}].host", source),
                    _text(item["name"], f"containers[{index}].name", source),
                    _text(item["image"], f"containers[{index}].image", source),
                    _text(item["image_id"], f"containers[{index}].image_id", source),
                    _text(item["state"], f"containers[{index}].state", source),
                    _text(item["started_at"], f"containers[{index}].started_at", source),
                )
                for index, item in enumerate(_array(document["containers"], "containers", source))
            ]
            files = [
                FileFact(
                    _text(item["host"], f"files[{index}].host", source),
                    _text(item["path"], f"files[{index}].path", source),
                    _optional_text(item["sha256"], f"files[{index}].sha256", source),
                    _optional_text(item["mode"], f"files[{index}].mode", source),
                )
                for index, item in enumerate(_array(document["files"], "files", source))
            ]
            observed_at = _text(freshness["observed_at"], "freshness.observed_at", source)
            _timestamp(observed_at, "freshness.observed_at", source)
            max_age = _integer(freshness["max_age_seconds"], "freshness.max_age_seconds", source)
            return cls(
                scope=_text(document["scope"], "scope", source),
                revision=_text(implementation["revision"], "implementation.revision", source),
                tools_sha256=_text(
                    implementation["tools_sha256"], "implementation.tools_sha256", source
                ),
                inventory_sha256=_text(
                    desired["inventory_sha256"], "desired.inventory_sha256", source
                ),
                renderer=_text(desired["renderer"], "desired.renderer", source),
                configuration_sha256=_text(
                    desired["configuration_sha256"], "desired.configuration_sha256", source
                ),
                artifacts_sha256=_text(
                    desired["artifacts_sha256"], "desired.artifacts_sha256", source
                ),
                observations=tuple(observations),
                services=tuple(services),
                containers=tuple(containers),
                files=tuple(files),
                observed_at=observed_at,
                max_age=max_age,
            )
        except KeyError as error:
            raise IdentityError(source, f"{error.args[0]} is missing") from error


def _array(value: Any, location: str, source: str) -> list[Any]:
    if not isinstance(value, list):
        raise IdentityError(source, f"{location} is not an array")
    entries = []
    for index, item in enumerate(value):
        if not isinstance(item, dict):
            raise IdentityError(source, f"{location}[{index}] is not an object")
        entries.append(item)
    return entries


def current_revision() -> str:
    try:
        from ._version import REVISION
    except ImportError:
        return "unknown"
    return REVISION


def tools_digest() -> str:
    directory = IMPLEMENTATION_ROOT / "tools" / "iac"
    try:
        paths = sorted(directory.rglob("*.py"))
        records = [
            (path.relative_to(directory).as_posix(), hashlib.sha256(path.read_bytes()).hexdigest())
            for path in paths
        ]
    except OSError as error:
        raise IdentityError(str(directory), error.strerror or str(error)) from error
    if not records:
        raise IdentityError(str(directory), "no implementation files")
    return _digest(records)


def _scoped(
    inventory: Inventory, scope: str, *, allow_empty: bool = False
) -> tuple[Resource, ...]:
    if scope not in inventory.scopes:
        raise IdentityError(scope, "unknown scope")
    resources = tuple(
        sorted(
            (resource for resource in inventory.resources.values() if resource.scope == scope),
            key=lambda resource: resource.id,
        )
    )
    if not resources and not allow_empty:
        raise IdentityError(scope, "scope has no resources")
    return resources


def _documents(
    resources: tuple[Resource, ...], directory: Path
) -> tuple[tuple[Observation, ...], dict[str, dict[str, Any]]]:
    records = []
    documents = {}
    for host in sorted({resource.host for resource in resources}):
        path = directory / f"{host}.json"
        try:
            document = read(path)
        except ObservationError as error:
            raise IdentityError(host, str(error)) from error
        if document["host"] != host:
            raise IdentityError(host, f"snapshot names host {document['host']!r}")
        records.append(
            Observation(
                host=host,
                observed_at=str(document["observed_at"]),
                boot_id=str(document["system"]["boot_id"]),
            )
        )
        documents[host] = document
    return tuple(records), documents


def _inventory_digest(inventory: Inventory, scope: str, resources: tuple[Resource, ...]) -> str:
    hosts = sorted({resource.host for resource in resources})
    return _digest(
        {
            "scope": inventory.scopes[scope].to_json(),
            "hosts": [inventory.hosts[host].to_json() for host in hosts],
            "resources": [resource.to_json() for resource in resources],
        }
    )


def _configuration(
    scope: str, inventory: Inventory
) -> tuple[str, tuple[RenderedFile, ...], str]:
    try:
        files = render_scope(scope, inventory.root, inventory)
    except AdapterError as error:
        if str(error) == f"{scope}: no renderer for this scope":
            return "absent", (), _digest([])
        raise IdentityError(scope, str(error)) from error
    ordered = tuple(sorted(files, key=lambda item: (item.host, item.path, item.source)))
    digest = _digest(
        [
            {
                "host": item.host,
                "path": item.path,
                "source": item.source,
                "mode": item.mode,
                "owner": item.owner,
                "group": item.group,
                "sha256": item.sha256,
            }
            for item in ordered
        ]
    )
    return "present", ordered, digest


def _selected_artifacts(
    inventory: Inventory, resources: tuple[Resource, ...]
) -> tuple[Artifact, ...]:
    try:
        artifacts = load_artifacts(inventory.root, inventory.hosts)
    except ArtifactError as error:
        raise IdentityError("inventory/artifacts", str(error)) from error
    owners = {resource.owner for resource in resources}
    return tuple(
        artifacts[name]
        for name in sorted(artifacts)
        if artifacts[name].owner in owners
    )


def desired(
    inventory: Inventory, scope: str, *, allow_empty: bool = False
) -> Desired:
    resources = _scoped(inventory, scope, allow_empty=allow_empty)
    renderer, rendered, configuration = _configuration(scope, inventory)
    artifacts = _selected_artifacts(inventory, resources)
    return Desired(
        scope=scope,
        resources=resources,
        rendered=rendered,
        inventory_sha256=_inventory_digest(inventory, scope, resources),
        renderer=renderer,
        configuration_sha256=configuration,
        artifacts_sha256=_digest([artifact.to_json() for artifact in artifacts]),
        artifacts=artifacts,
    )


def _service_facts(
    resources: tuple[Resource, ...], documents: dict[str, dict[str, Any]]
) -> tuple[ServiceFact, ...]:
    facts = []
    for resource in resources:
        if resource.kind != "service":
            continue
        states = sorted(
            {
                str(item["state"])
                for item in documents[resource.host]["services"]
                if item["name"] == resource.name
            }
        )
        facts.append(
            ServiceFact(
                resource=resource.id,
                host=resource.host,
                name=resource.name,
                state=",".join(states) if states else "absent",
            )
        )
    return tuple(facts)


def _container_facts(
    resources: tuple[Resource, ...], documents: dict[str, dict[str, Any]]
) -> tuple[ContainerFact, ...]:
    facts = []
    for resource in resources:
        if resource.kind != "container":
            continue
        entry = next(
            (
                item
                for item in documents[resource.host]["containers"]
                if item["name"] == resource.name
            ),
            None,
        )
        if entry is None:
            continue
        facts.append(
            ContainerFact(
                resource=resource.id,
                host=resource.host,
                name=resource.name,
                image=str(entry["image"]),
                image_id=str(entry["image_id"]),
                state=str(entry["state"]),
                started_at=str(entry["started_at"]),
            )
        )
    return tuple(facts)


def _file_facts(
    files: tuple[RenderedFile, ...], documents: dict[str, dict[str, Any]]
) -> tuple[FileFact, ...]:
    facts: dict[tuple[str, str], FileFact] = {}
    for item in files:
        key = (item.host, item.path)
        if key in facts:
            continue
        document = documents.get(item.host)
        observed = None
        if document is not None:
            observed = next(
                (entry for entry in document["files"] if entry["path"] == item.path),
                None,
            )
        facts[key] = FileFact(
            host=item.host,
            path=item.path,
            sha256=str(observed["sha256"]) if observed is not None else None,
            mode=str(observed["mode"]) if observed is not None else None,
        )
    return tuple(facts[key] for key in sorted(facts))


def compute(
    inventory: Inventory,
    scope: str,
    observations: Path,
    revision: str,
    *,
    now: datetime | None = None,
    max_age: int = MAX_OBSERVATION_AGE_S,
) -> Identity:
    target = desired(inventory, scope)
    moment = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    records, documents = _documents(target.resources, observations)
    for record in records:
        problems = freshness_errors(documents[record.host], moment, max_age)
        if problems:
            raise IdentityError(record.host, problems[0])
    return Identity(
        scope=scope,
        revision=revision,
        tools_sha256=tools_digest(),
        inventory_sha256=target.inventory_sha256,
        renderer=target.renderer,
        configuration_sha256=target.configuration_sha256,
        artifacts_sha256=target.artifacts_sha256,
        observations=records,
        services=_service_facts(target.resources, documents),
        containers=_container_facts(target.resources, documents),
        files=_file_facts(target.rendered, documents),
        observed_at=min(record.observed_at for record in records),
        max_age=max_age,
    )
