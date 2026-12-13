from __future__ import annotations

import fnmatch
import re
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .deploy import ContainerDesired, DeployError, load_workload, workload_environments
from .inventory import Inventory, Resource
from .observe import ObservationError, read

OWNERSHIP = "inventory/ownership.toml"
OWNERSHIP_SCHEMA = 1
OWNERSHIP_KEYS = {"schema", "scopes", "operations"}
OWNERSHIP_SCOPE_KEYS = {
    "production",
    "inventoried",
    "parity_verified",
    "delegation_integrated",
    "operation_exercised",
    "evidence",
}
OWNERSHIP_OPERATION_KEYS = {"scope", "production", "exercised", "evidence"}
EVIDENCE = re.compile(
    r"^(inventory|receipt|render|sibling|deployment|recovery|docs):[^\s]+$"
)
NO_CHANGE = "receipt:no-change:"


class OwnershipError(Exception):
    def __init__(self, location: str, message: str) -> None:
        self.location = location
        self.message = message
        super().__init__(f"{OWNERSHIP}: {location}: {message}")

BASE_SERVICES = {
    "acpid",
    "bootmisc",
    "cgroups",
    "chronyd",
    "cloud-config",
    "cloud-final",
    "cloud-init",
    "cloud-init-hotplugd",
    "cloud-init-local",
    "containerd",
    "crond",
    "ctrs",
    "devfs",
    "dmesg",
    "docker",
    "earlyoom",
    "fsck",
    "hostname",
    "hwclock",
    "hwdrivers",
    "killprocs",
    "loadkmap",
    "local",
    "localmount",
    "mdev",
    "modules",
    "mount-ro",
    "net-online",
    "netmount",
    "networking",
    "ntpd",
    "numlock",
    "osclock",
    "procfs",
    "rdate",
    "rfkill",
    "root",
    "rsyncd",
    "runsvdir",
    "s6-svscan",
    "save-keymaps",
    "save-termencoding",
    "savecache",
    "seedrng",
    "sshd",
    "staticroute",
    "swap",
    "swclock",
    "sysctl",
    "sysfs",
    "sysfsconf",
    "syslog",
    "tailscale",
    "termencoding",
    "unbound",
    "user",
    "watchdog",
}


@dataclass(frozen=True)
class Exclusion:
    host: str
    container: str
    reason: str

    def to_json(self) -> dict[str, str]:
        return {"host": self.host, "container": self.container, "reason": self.reason}

    def render_text(self) -> str:
        return f"  excluded {self.container} on {self.host}: {self.reason}"


@dataclass(frozen=True)
class Report:
    resources: tuple[Resource, ...]
    legacy: tuple[Resource, ...]
    exclusions: tuple[Exclusion, ...]
    errors: tuple[str, ...]
    ownership: Ownership | None = None

    @property
    def ok(self) -> bool:
        return not self.errors

    def to_json(self) -> dict[str, object]:
        data: dict[str, object] = {
            "ok": self.ok,
            "resources": len(self.resources),
            "legacy_writers": len(self.legacy),
            "exclusions": [exclusion.to_json() for exclusion in self.exclusions],
            "errors": list(self.errors),
        }
        if self.ownership is not None:
            data["ownership"] = self.ownership.to_json()
        return data

    def render_text(self) -> str:
        lines = []
        for scope in sorted({resource.scope for resource in self.resources}):
            lines.append(f"{scope}:")
            for resource in sorted(self.resources, key=lambda item: item.id):
                if resource.scope != scope:
                    continue
                legacy = f" legacy {resource.legacy_writer} ({resource.removal_item})" if resource.legacy_writer else ""
                lines.append(
                    f"  {resource.id:<40} {resource.kind:<9} {resource.host:<18} "
                    f"{resource.state:<10} {resource.writer}{legacy}"
                )
        if self.exclusions:
            lines.append("")
            lines.append("exclusions:")
            for exclusion in self.exclusions:
                lines.append(exclusion.render_text())
        if self.ownership is not None:
            lines.append("")
            lines.append(self.ownership.render_text())
        lines.append("")
        lines.append(f"resources: {len(self.resources)}; legacy writers: {len(self.legacy)}")
        return "\n".join(lines)


@dataclass(frozen=True)
class OwnershipScope:
    id: str
    production: bool
    inventoried: bool
    parity_verified: bool
    delegation_integrated: bool
    operation_exercised: bool
    evidence: tuple[str, ...]

    @property
    def state(self) -> str:
        if self.operation_exercised:
            return "exercised"
        if self.delegation_integrated:
            return "delegated"
        if self.parity_verified:
            return "parity"
        if self.inventoried:
            return "inventoried"
        return "none"

    def to_json(self) -> dict[str, object]:
        return {
            "id": self.id,
            "production": self.production,
            "inventoried": self.inventoried,
            "parity_verified": self.parity_verified,
            "delegation_integrated": self.delegation_integrated,
            "operation_exercised": self.operation_exercised,
            "state": self.state,
            "evidence": list(self.evidence),
        }

    def render_text(self) -> str:
        production = "production" if self.production else "non-production"
        return (
            f"  {self.id:<20} {production:<15} "
            f"inventoried={'yes' if self.inventoried else 'no'} "
            f"parity={'yes' if self.parity_verified else 'no'} "
            f"delegation={'yes' if self.delegation_integrated else 'no'} "
            f"exercised={'yes' if self.operation_exercised else 'no'} "
            f"state={self.state}"
        )


@dataclass(frozen=True)
class OwnershipOperation:
    id: str
    scope: str
    production: bool
    exercised: bool
    evidence: tuple[str, ...]

    @property
    def state(self) -> str:
        return "exercised" if self.exercised else "prepared"

    def to_json(self) -> dict[str, object]:
        return {
            "id": self.id,
            "scope": self.scope,
            "production": self.production,
            "exercised": self.exercised,
            "state": self.state,
            "evidence": list(self.evidence),
        }

    def render_text(self) -> str:
        production = "production" if self.production else "non-production"
        return (
            f"  {self.scope}.{self.id:<20} {production:<15} "
            f"exercised={'yes' if self.exercised else 'no'} state={self.state}"
        )


@dataclass(frozen=True)
class Ownership:
    scopes: tuple[OwnershipScope, ...]
    operations: tuple[OwnershipOperation, ...]

    def scope(self, name: str) -> OwnershipScope | None:
        for item in self.scopes:
            if item.id == name:
                return item
        return None

    def operation(self, name: str) -> OwnershipOperation | None:
        for item in self.operations:
            if item.id == name:
                return item
        return None

    def to_json(self) -> dict[str, object]:
        return {
            "schema": OWNERSHIP_SCHEMA,
            "scopes": [item.to_json() for item in self.scopes],
            "operations": [item.to_json() for item in self.operations],
        }

    def render_text(self) -> str:
        lines = ["ownership:"]
        for item in self.scopes:
            lines.append(item.render_text())
        if self.operations:
            lines.append("operations:")
            for item in self.operations:
                lines.append(item.render_text())
        return "\n".join(lines)


def _ownership_fail(location: str, message: str) -> None:
    raise OwnershipError(location, message)


def _ownership_required(
    table: dict[str, Any], key: str, location: str
) -> Any:
    if key not in table:
        _ownership_fail(f"{location}.{key}", "missing required field")
    return table[key]


def _ownership_boolean(value: Any, location: str) -> bool:
    if not isinstance(value, bool):
        _ownership_fail(location, "expected a boolean")
    return value


def _ownership_evidence(value: Any, location: str) -> tuple[str, ...]:
    if not isinstance(value, list) or not value:
        _ownership_fail(location, "expected a non-empty array of evidence references")
    references: list[str] = []
    for index, item in enumerate(value):
        if not isinstance(item, str) or EVIDENCE.fullmatch(item) is None:
            _ownership_fail(
                f"{location}[{index}]",
                "expected a reference such as inventory:..., receipt:..., render:..., "
                "sibling:..., deployment:..., recovery:... or docs:...",
            )
        references.append(item)
    return tuple(references)


def _ownership_known(table: dict[str, Any], allowed: set[str], location: str) -> None:
    for key in table:
        if key not in allowed:
            _ownership_fail(f"{location}.{key}", "unknown key")


def _read_ownership(document: dict[str, Any], inventory: Inventory) -> Ownership:
    _ownership_known(document, OWNERSHIP_KEYS, "document")
    if "schema" not in document:
        _ownership_fail("schema", "missing required field")
    schema = document["schema"]
    if not isinstance(schema, int) or isinstance(schema, bool):
        _ownership_fail("schema", "expected an integer")
    if schema != OWNERSHIP_SCHEMA:
        _ownership_fail("schema", f"unsupported schema {schema}")
    raw_scopes = document.get("scopes")
    if not isinstance(raw_scopes, dict):
        _ownership_fail("scopes", "expected a table of scope records")
    if set(raw_scopes) != set(inventory.scopes):
        missing = sorted(set(inventory.scopes) - set(raw_scopes))
        unknown = sorted(set(raw_scopes) - set(inventory.scopes))
        detail = []
        if missing:
            detail.append("missing " + ", ".join(missing))
        if unknown:
            detail.append("unknown " + ", ".join(unknown))
        _ownership_fail("scopes", "; ".join(detail))
    raw_operations = document.get("operations")
    if not isinstance(raw_operations, dict):
        _ownership_fail("operations", "expected a table of operation records")

    scopes: list[OwnershipScope] = []
    for name in sorted(raw_scopes):
        location = f"scopes.{name}"
        raw = raw_scopes[name]
        if not isinstance(raw, dict):
            _ownership_fail(location, "expected a table")
        for key in OWNERSHIP_SCOPE_KEYS:
            _ownership_required(raw, key, location)
        _ownership_known(raw, OWNERSHIP_SCOPE_KEYS, location)
        production = _ownership_boolean(raw["production"], f"{location}.production")
        inventoried = _ownership_boolean(raw["inventoried"], f"{location}.inventoried")
        parity = _ownership_boolean(raw["parity_verified"], f"{location}.parity_verified")
        delegation = _ownership_boolean(
            raw["delegation_integrated"], f"{location}.delegation_integrated"
        )
        exercised = _ownership_boolean(
            raw["operation_exercised"], f"{location}.operation_exercised"
        )
        evidence = _ownership_evidence(raw["evidence"], f"{location}.evidence")
        if production != inventory.scopes[name].production_apply:
            _ownership_fail(
                f"{location}.production",
                "does not match the inventory scope's production_apply",
            )
        if parity and not inventoried:
            _ownership_fail(f"{location}.parity_verified", "parity requires inventoried")
        if delegation and not parity:
            _ownership_fail(
                f"{location}.delegation_integrated", "delegation requires parity"
            )
        if exercised and not delegation:
            _ownership_fail(
                f"{location}.operation_exercised", "an exercised operation requires delegation"
            )
        if inventoried and not any(item.startswith("inventory:") for item in evidence):
            _ownership_fail(
                f"{location}.evidence", "inventoried requires an inventory: reference"
            )
        if parity and not any(
            item.startswith((NO_CHANGE, "render:", "deployment:")) for item in evidence
        ):
            _ownership_fail(
                f"{location}.evidence",
                "parity requires a receipt:no-change:, render: or deployment: reference",
            )
        if delegation and not any(item.startswith("sibling:") for item in evidence):
            _ownership_fail(
                f"{location}.evidence", "delegation requires a sibling: reference"
            )
        if exercised and not production:
            _ownership_fail(
                f"{location}.operation_exercised",
                "a non-production scope cannot claim an exercised operation",
            )
        if exercised and any(item.startswith(NO_CHANGE) for item in evidence):
            _ownership_fail(
                f"{location}.operation_exercised",
                "a no-change receipt cannot set operation_exercised",
            )
        if exercised and not any(item.startswith("deployment:") for item in evidence):
            _ownership_fail(
                f"{location}.evidence", "an exercised operation requires deployment: evidence"
            )
        scopes.append(
            OwnershipScope(
                id=name,
                production=production,
                inventoried=inventoried,
                parity_verified=parity,
                delegation_integrated=delegation,
                operation_exercised=exercised,
                evidence=evidence,
            )
        )

    operations: list[OwnershipOperation] = []
    for name in sorted(raw_operations):
        location = f"operations.{name}"
        raw = raw_operations[name]
        if not isinstance(raw, dict):
            _ownership_fail(location, "expected a table")
        for key in OWNERSHIP_OPERATION_KEYS:
            _ownership_required(raw, key, location)
        _ownership_known(raw, OWNERSHIP_OPERATION_KEYS, location)
        scope = _ownership_required(raw, "scope", location)
        if not isinstance(scope, str) or not scope:
            _ownership_fail(f"{location}.scope", "expected a non-empty scope id")
        if scope not in inventory.scopes:
            _ownership_fail(f"{location}.scope", f"unknown scope {scope!r}")
        production = _ownership_boolean(raw["production"], f"{location}.production")
        exercised = _ownership_boolean(raw["exercised"], f"{location}.exercised")
        evidence = _ownership_evidence(raw["evidence"], f"{location}.evidence")
        if exercised and not any(item.startswith("deployment:") for item in evidence):
            _ownership_fail(
                f"{location}.evidence", "an exercised operation requires deployment: evidence"
            )
        if exercised and not any(item.startswith("recovery:") for item in evidence):
            _ownership_fail(
                f"{location}.evidence", "an exercised operation requires recovery: evidence"
            )
        if any(item.startswith(NO_CHANGE) for item in evidence):
            _ownership_fail(
                f"{location}.evidence", "a no-change receipt cannot exercise an operation"
            )
        operations.append(
            OwnershipOperation(
                id=name,
                scope=scope,
                production=production,
                exercised=exercised,
                evidence=evidence,
            )
        )

    return Ownership(scopes=tuple(scopes), operations=tuple(operations))


def load_ownership(root: Path | str, inventory: Inventory) -> Ownership:
    path = Path(root) / OWNERSHIP
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        _ownership_fail("file", "missing")
    except UnicodeDecodeError:
        _ownership_fail("file", "not UTF-8")
    except OSError as error:
        _ownership_fail("file", error.strerror or str(error))
    try:
        document = tomllib.loads(text)
    except tomllib.TOMLDecodeError as error:
        line = getattr(error, "lineno", None)
        column = getattr(error, "colno", None)
        if isinstance(line, int) and isinstance(column, int):
            _ownership_fail(
                f"line {line}, column {column}", f"invalid TOML: {error.msg}"
            )
        _ownership_fail("invalid TOML", str(error))
    if not isinstance(document, dict):
        _ownership_fail("document", "expected a table")
    return _read_ownership(document, inventory)


def _evidence(resource: Resource) -> tuple[str, str, str]:
    parts = resource.evidence.split(":", 3)
    if len(parts) != 4 or parts[0] != "obs":
        raise ObservationError(resource.id, "evidence", "expected obs:HOST:KIND:NAME")
    return parts[1], parts[2], parts[3]


TRANSIENT = "inventory/transient.toml"
TRANSIENT_KEYS = {"schema", "classes"}
TRANSIENT_CLASS_KEYS = {"id", "hosts", "names", "docker_generated_names", "owner", "reason"}
DOCKER_GENERATED = re.compile(r"^[a-z]+_[a-z]+[0-9]*$")
GLOB_PREFIX = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]")


@dataclass(frozen=True)
class TransientClass:
    """Unrecorded containers that are known to be short-lived builds or probes, never deployed workloads."""

    id: str
    hosts: tuple[str, ...]
    names: tuple[str, ...]
    docker_generated_names: bool
    owner: str
    reason: str

    def matches(self, host: str, container: dict[str, object]) -> bool:
        if host not in self.hosts or container.get("ports"):
            return False
        name = str(container.get("name", ""))
        if self.docker_generated_names and DOCKER_GENERATED.fullmatch(name):
            return True
        return any(fnmatch.fnmatchcase(name, pattern) for pattern in self.names)


def load_transient(root: Path, inventory: Inventory) -> tuple[TransientClass, ...]:
    path = root / TRANSIENT
    try:
        document = tomllib.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return ()
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as error:
        raise ObservationError(TRANSIENT, "document", str(error)) from error

    def fail(location: str, message: str) -> None:
        raise ObservationError(TRANSIENT, location, message)

    schema = document.get("schema")
    if set(document) - TRANSIENT_KEYS or type(schema) is not int or schema != 1 or not isinstance(document.get("classes"), list):
        fail("document", "expected schema = 1 and a [[classes]] array")
    classes: list[TransientClass] = []
    for index, raw in enumerate(document["classes"]):
        location = f"classes[{index}]"
        if not isinstance(raw, dict) or set(raw) != TRANSIENT_CLASS_KEYS:
            fail(location, f"expected exactly the keys {', '.join(sorted(TRANSIENT_CLASS_KEYS))}")
        hosts, names = raw["hosts"], raw["names"]
        if not isinstance(hosts, list) or not hosts or any(not isinstance(host, str) or host not in inventory.hosts for host in hosts):
            fail(f"{location}.hosts", "expected inventory host ids")
        if not isinstance(names, list) or any(not isinstance(item, str) or not GLOB_PREFIX.match(item) for item in names):
            fail(f"{location}.names", "expected name globs that start with at least two literal characters")
        if not isinstance(raw["docker_generated_names"], bool):
            fail(f"{location}.docker_generated_names", "expected a boolean")
        for key in ("id", "owner", "reason"):
            if not isinstance(raw[key], str) or not raw[key].strip():
                fail(f"{location}.{key}", "expected a non-empty string")
        classes.append(
            TransientClass(
                id=raw["id"], hosts=tuple(hosts), names=tuple(names),
                docker_generated_names=raw["docker_generated_names"], owner=raw["owner"], reason=raw["reason"],
            )
        )
    return tuple(classes)


def _workload_containers(root: Path, inventory: Inventory, errors: list[str]) -> set[tuple[str, str, str]]:
    owned: set[tuple[str, str, str]] = set()
    for path in sorted((root / "inventory" / "workloads").glob("*.toml")):
        try:
            for environment in workload_environments(root, path.stem):
                desired = load_workload(root, path.stem, environment, inventory)
                if isinstance(desired, ContainerDesired):
                    owned.add((desired.target.host, "container", desired.container))
        except DeployError as error:
            errors.append(str(error))
    return owned


def ledger(inventory: Inventory, ownership: Ownership | None = None) -> Report:
    resources = tuple(inventory.resources[name] for name in sorted(inventory.resources))
    legacy = tuple(resource for resource in resources if resource.legacy_writer)
    return Report(
        resources=resources,
        legacy=legacy,
        exclusions=(),
        errors=(),
        ownership=ownership,
    )


def inspect(
    inventory: Inventory,
    observations: Path,
    ownership: Ownership | None = None,
) -> Report:
    errors: list[str] = []
    exclusions: list[Exclusion] = []
    resources = tuple(inventory.resources[name] for name in sorted(inventory.resources))
    legacy = tuple(resource for resource in resources if resource.legacy_writer)
    recorded: set[tuple[str, str, str]] = _workload_containers(inventory.root, inventory, errors)
    try:
        transient = load_transient(inventory.root, inventory)
    except ObservationError as error:
        errors.append(str(error))
        transient = ()
    for resource in resources:
        try:
            host, kind, name = _evidence(resource)
        except ObservationError as error:
            errors.append(str(error))
            continue
        if (host, kind, name) != (resource.host, resource.kind, resource.name):
            errors.append(f"{resource.id}: evidence {resource.evidence!r} does not match the record")
        recorded.add((resource.host, resource.kind, resource.name))

    snapshots: dict[str, dict[str, object]] = {}
    for name in sorted({resource.host for resource in resources} | set(inventory.hosts)):
        host = inventory.hosts[name]
        if not host.managed:
            continue
        path = observations / f"{name}.json"
        try:
            snapshots[name] = read(path)
        except ObservationError as error:
            errors.append(str(error))
    for host, document in snapshots.items():
        services = document["services"]
        containers = document["containers"]
        if not isinstance(services, list) or not isinstance(containers, list):
            errors.append(f"{host}: snapshot services or containers is not an array")
            continue
        names: dict[str, set[str]] = {"service": set(), "container": set()}
        for service in services:
            if not isinstance(service, dict) or "name" not in service:
                errors.append(f"{host}: malformed service record")
                continue
            names["service"].add(str(service["name"]))
        for container in containers:
            if not isinstance(container, dict) or "name" not in container:
                errors.append(f"{host}: malformed container record")
                continue
            names["container"].add(str(container["name"]))
        for resource in resources:
            if resource.host != host:
                continue
            try:
                _, kind, name = _evidence(resource)
            except ObservationError:
                continue
            if name not in names.get(kind, set()):
                errors.append(f"{resource.id}: {kind} {name!r} is absent from the {host} snapshot")
        for service_name in names["service"]:
            if service_name in BASE_SERVICES:
                continue
            if (host, "service", service_name) not in recorded:
                errors.append(f"{host}: service {service_name!r} has no ledger entry")
        for container in containers:
            if not isinstance(container, dict) or "name" not in container:
                continue
            container_name = str(container["name"])
            if (host, "container", container_name) in recorded:
                continue
            matched = next((item for item in transient if item.matches(host, container)), None)
            if matched is not None:
                exclusions.append(
                    Exclusion(host=host, container=container_name, reason=f"transient {matched.id} ({matched.owner}): {matched.reason}")
                )
                continue
            errors.append(f"{host}: container {container_name!r} has no ledger entry")

    return Report(
        resources=resources,
        legacy=legacy,
        exclusions=tuple(exclusions),
        errors=tuple(errors),
        ownership=ownership,
    )
