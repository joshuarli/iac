from __future__ import annotations

import ipaddress
import re
import tomllib
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

SCHEMA = 1
HOST_ID = re.compile(r"^[a-z][a-z0-9-]*$")
RESOURCE_ID = re.compile(r"^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*$")
REVISION = re.compile(r"^[0-9a-f]{40}$")

HOST_KINDS = {"host", "vm", "workstation", "external"}
TRANSPORTS = {"ssh", "ssh_config", "guest_ssh", "local", "docker", "unknown"}
INITS = {"openrc", "systemd", "launchd", "none", "unknown"}
ELEVATIONS = {"doas", "sudo", "root", "none", "unknown"}
SCOPE_KINDS = {"deployment", "control", "inventory"}
RESOURCE_KINDS = {"service", "container"}
RESOURCE_STATES = {"active", "standby", "parked", "retired", "unverified"}

HOST_KEYS = {
    "kind",
    "managed",
    "transport",
    "init",
    "elevate",
    "tailnet",
    "placement",
    "provisioner",
    "ssh",
    "ssh_config",
    "ssh_host",
    "port",
    "key_reference",
    "known_hosts_reference",
    "host_key_alias",
    "runner",
    "jump",
    "container",
}
PROVISIONER_KEYS = {"profile", "revision"}
SCOPE_KEYS = {"kind", "description", "hosts", "production_apply"}
RESOURCE_KEYS = {
    "id",
    "kind",
    "host",
    "name",
    "owner",
    "writer",
    "legacy_writer",
    "removal_item",
    "state",
    "apply",
    "evidence",
    "protocol",
}

TRANSPORT_FIELDS = {
    "ssh": {"ssh"},
    "ssh_config": {"ssh_config", "ssh_host"},
    "guest_ssh": {"port", "key_reference", "known_hosts_reference", "host_key_alias", "runner", "jump"},
    "local": set(),
    "docker": {"container"},
    "unknown": set(),
}
TRANSPORT_REQUIRED = {
    "ssh": {"ssh"},
    "ssh_config": {"ssh_config", "ssh_host"},
    "guest_ssh": TRANSPORT_FIELDS["guest_ssh"] - {"jump"},
    "local": set(),
    "docker": {"container"},
    "unknown": set(),
}
ALL_TRANSPORT_FIELDS = set().union(*TRANSPORT_FIELDS.values())


class InventoryError(Exception):
    def __init__(self, path: str, location: str, message: str) -> None:
        self.path = path
        self.location = location
        self.message = message
        super().__init__(f"{path}: {location}: {message}")


@dataclass(frozen=True)
class Host:
    id: str
    kind: str
    managed: bool
    transport: str
    init: str
    elevate: str
    tailnet: str | None
    placement: str | None
    provisioner_profile: str
    provisioner_revision: str
    ssh: str | None
    ssh_config: str | None
    ssh_host: str | None
    port: int | None
    key_reference: str | None
    known_hosts_reference: str | None
    host_key_alias: str | None
    runner: str | None
    jump: str | None
    container: str | None = None

    def to_json(self) -> dict[str, Any]:
        data = {"id": self.id, **asdict(self)}
        if data["container"] is None:
            del data["container"]
        return data

    def transport_detail(self) -> str:
        if self.transport == "ssh":
            return f"ssh {self.ssh}"
        if self.transport == "ssh_config":
            return f"ssh -F {self.ssh_config} {self.ssh_host}"
        if self.transport == "guest_ssh":
            if self.jump is None:
                return f"guest-ssh {self.runner} loopback:{self.port}"
            return f"guest-ssh {self.runner} -> {self.jump}:{self.port}"
        if self.transport == "docker":
            return f"docker {self.container}"
        return self.transport


@dataclass(frozen=True)
class Scope:
    id: str
    kind: str
    description: str
    hosts: tuple[str, ...]
    production_apply: bool

    def to_json(self) -> dict[str, Any]:
        return {"id": self.id, **asdict(self)}


@dataclass(frozen=True)
class Resource:
    id: str
    scope: str
    kind: str
    host: str
    name: str
    owner: str
    writer: str
    legacy_writer: str | None
    removal_item: str | None
    state: str
    apply: bool
    evidence: str
    protocol: str | None

    def to_json(self) -> dict[str, Any]:
        data = asdict(self)
        if data["protocol"] is None:
            del data["protocol"]
        return data


@dataclass(frozen=True)
class Inventory:
    root: Path
    hosts: dict[str, Host]
    scopes: dict[str, Scope]
    resources: dict[str, Resource]

    @classmethod
    def load(cls, root: Path | str) -> Inventory:
        root = Path(root).resolve()
        directory = root / "inventory"
        if not directory.is_dir():
            raise InventoryError(_display(directory, root), "directory", "missing inventory directory")
        hosts_path = directory / "hosts.toml"
        scopes_path = directory / "scopes.toml"
        hosts_data = _read_toml(hosts_path, root)
        scopes_data = _read_toml(scopes_path, root)
        hosts = _validate_hosts(hosts_data, hosts_path, root)
        scopes = _validate_scopes(scopes_data, scopes_path, root, hosts)
        resources = _validate_resources(directory, root, hosts, scopes)
        _require_coverage(hosts, scopes, scopes_path, root)
        return cls(root=root, hosts=hosts, scopes=scopes, resources=resources)

    def host_map(self) -> dict[str, str]:
        return {
            name: host.tailnet
            for name, host in self.hosts.items()
            if host.tailnet is not None
        }

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "hosts": [self.hosts[name].to_json() for name in sorted(self.hosts)],
            "scopes": [self.scopes[name].to_json() for name in sorted(self.scopes)],
            "resources": [self.resources[name].to_json() for name in sorted(self.resources)],
        }

    def render_text(self) -> str:
        lines = [f"hosts ({len(self.hosts)}):"]
        for name in sorted(self.hosts):
            host = self.hosts[name]
            managed = "managed" if host.managed else "unmanaged"
            lines.append(f"  {name:<20} {host.kind:<12} {managed:<10} {host.transport_detail()}")
        lines.append("")
        lines.append(f"scopes ({len(self.scopes)}):")
        for name in sorted(self.scopes):
            scope = self.scopes[name]
            apply = "apply" if scope.production_apply else "no-apply"
            hosts = ", ".join(scope.hosts) if scope.hosts else "-"
            lines.append(f"  {name:<20} {scope.kind:<12} {apply:<9} {hosts}")
        lines.append("")
        lines.append(f"resources ({len(self.resources)}):")
        for name in sorted(self.resources):
            resource = self.resources[name]
            legacy = f" legacy {resource.legacy_writer} ({resource.removal_item})" if resource.legacy_writer else ""
            lines.append(
                f"  {name:<36} {resource.scope:<10} {resource.kind:<9} {resource.host:<18} "
                f"{resource.state:<10} {resource.writer}{legacy}"
            )
        return "\n".join(lines)


def _display(path: Path, root: Path) -> str:
    try:
        return str(path.relative_to(root))
    except ValueError:
        return str(path)


def _fail(path: Path, root: Path, location: str, message: str) -> None:
    raise InventoryError(_display(path, root), location, message)


def toml_error(error: BaseException) -> tuple[str, str]:
    line = getattr(error, "lineno", None)
    column = getattr(error, "colno", None)
    message = getattr(error, "msg", None) or str(error)
    if isinstance(line, int) and isinstance(column, int):
        return f"line {line}, column {column}", f"invalid TOML: {message}"
    return "invalid TOML", str(message)


def _read_toml(path: Path, root: Path) -> dict[str, Any]:
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        _fail(path, root, "file", "missing")
    except UnicodeDecodeError:
        _fail(path, root, "file", "not UTF-8")
    except OSError as error:
        _fail(path, root, "file", error.strerror or str(error))
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as error:
        location, detail = toml_error(error)
        _fail(path, root, location, detail)
    if not isinstance(data, dict):
        _fail(path, root, "document", "expected a table")
    return data


def _check_schema(
    data: dict[str, Any], section: str, path: Path, root: Path, extra: tuple[str, ...] = ()
) -> None:
    allowed = {"schema", section, *extra}
    for key in data:
        if key not in allowed:
            _fail(path, root, key, "unknown top-level key")
    if "schema" not in data:
        _fail(path, root, "schema", "missing required field")
    schema = data["schema"]
    if not isinstance(schema, int) or isinstance(schema, bool):
        _fail(path, root, "schema", "expected an integer")
    if schema != SCHEMA:
        _fail(path, root, "schema", f"unsupported schema {schema}")


def _require(table: dict[str, Any], key: str, location: str, path: Path, root: Path) -> Any:
    if key not in table:
        _fail(path, root, f"{location}.{key}", "missing required field")
    return table[key]


def _check_unknown(table: dict[str, Any], allowed: set[str], location: str, path: Path, root: Path) -> None:
    for key in table:
        if key not in allowed:
            _fail(path, root, f"{location}.{key}", "unknown key")


def _string(value: Any, location: str, path: Path, root: Path) -> str:
    if not isinstance(value, str) or not value:
        _fail(path, root, location, "expected a non-empty string")
    return value


def _boolean(value: Any, location: str, path: Path, root: Path) -> bool:
    if not isinstance(value, bool):
        _fail(path, root, location, "expected a boolean")
    return value


def _validate_hosts(data: dict[str, Any], path: Path, root: Path) -> dict[str, Host]:
    _check_schema(data, "hosts", path, root)
    raw_hosts = data.get("hosts")
    if not isinstance(raw_hosts, dict):
        _fail(path, root, "hosts", "expected a table of hosts")
    if not raw_hosts:
        _fail(path, root, "hosts", "at least one host is required")

    hosts: dict[str, Host] = {}
    for name in sorted(raw_hosts):
        location = f"hosts.{name}"
        if not HOST_ID.fullmatch(name):
            _fail(path, root, location, "host id must match ^[a-z][a-z0-9-]*$")
        raw = raw_hosts[name]
        if not isinstance(raw, dict):
            _fail(path, root, location, "expected a table")
        for key in ("kind", "managed", "transport", "init", "elevate", "provisioner"):
            _require(raw, key, location, path, root)
        _check_unknown(raw, HOST_KEYS, location, path, root)

        kind = _string(raw["kind"], f"{location}.kind", path, root)
        if kind not in HOST_KINDS:
            _fail(path, root, f"{location}.kind", f"unsupported kind {kind!r}")
        managed = _boolean(raw["managed"], f"{location}.managed", path, root)
        transport = _string(raw["transport"], f"{location}.transport", path, root)
        if transport not in TRANSPORTS:
            _fail(path, root, f"{location}.transport", f"unsupported transport {transport!r}")
        init = _string(raw["init"], f"{location}.init", path, root)
        if init not in INITS:
            _fail(path, root, f"{location}.init", f"unsupported init {init!r}")
        elevate = _string(raw["elevate"], f"{location}.elevate", path, root)
        if elevate not in ELEVATIONS:
            _fail(path, root, f"{location}.elevate", f"unsupported elevation {elevate!r}")
        if managed:
            for field, value in (("transport", transport), ("init", init), ("elevate", elevate)):
                if value == "unknown":
                    _fail(path, root, f"{location}.{field}", "managed hosts need a known value")

        provisioner = raw["provisioner"]
        if not isinstance(provisioner, dict):
            _fail(path, root, f"{location}.provisioner", "expected a table")
        _check_unknown(provisioner, PROVISIONER_KEYS, f"{location}.provisioner", path, root)
        profile = _string(
            _require(provisioner, "profile", f"{location}.provisioner", path, root),
            f"{location}.provisioner.profile",
            path,
            root,
        )
        revision = _string(
            _require(provisioner, "revision", f"{location}.provisioner", path, root),
            f"{location}.provisioner.revision",
            path,
            root,
        )
        if revision != "unknown" and not REVISION.fullmatch(revision):
            _fail(path, root, f"{location}.provisioner.revision", "expected a full 40-hex revision or 'unknown'")
        if profile != "vm" and revision == "unknown":
            _fail(path, root, f"{location}.provisioner.revision", f"profile {profile!r} needs a pinned revision")

        for field in ALL_TRANSPORT_FIELDS:
            if field in raw and field not in TRANSPORT_FIELDS[transport]:
                _fail(path, root, f"{location}.{field}", f"not valid for transport {transport!r}")
        for field in TRANSPORT_REQUIRED[transport]:
            _require(raw, field, location, path, root)

        ssh = None
        ssh_config = None
        ssh_host = None
        port = None
        key_reference = None
        known_hosts_reference = None
        host_key_alias = None
        runner = None
        jump = None
        container = None
        if transport == "ssh":
            ssh = _string(raw["ssh"], f"{location}.ssh", path, root)
        elif transport == "ssh_config":
            ssh_config = _string(raw["ssh_config"], f"{location}.ssh_config", path, root)
            ssh_host = _string(raw["ssh_host"], f"{location}.ssh_host", path, root)
        elif transport == "guest_ssh":
            port_value = raw["port"]
            if not isinstance(port_value, int) or isinstance(port_value, bool) or not 1 <= port_value <= 65535:
                _fail(path, root, f"{location}.port", "expected a port between 1 and 65535")
            port = port_value
            key_reference = _string(raw["key_reference"], f"{location}.key_reference", path, root)
            known_hosts_reference = _string(
                raw["known_hosts_reference"], f"{location}.known_hosts_reference", path, root
            )
            host_key_alias = _string(raw["host_key_alias"], f"{location}.host_key_alias", path, root)
            runner = _string(raw["runner"], f"{location}.runner", path, root)
            if "jump" in raw:
                jump = _string(raw["jump"], f"{location}.jump", path, root)
        elif transport == "docker":
            container = _string(raw["container"], f"{location}.container", path, root)

        tailnet = None
        if "tailnet" in raw:
            tailnet = _string(raw["tailnet"], f"{location}.tailnet", path, root)
            try:
                ipaddress.IPv4Address(tailnet)
            except ipaddress.AddressValueError:
                _fail(path, root, f"{location}.tailnet", "expected an IPv4 address")
        elif kind in {"host", "workstation"}:
            _fail(path, root, f"{location}.tailnet", "missing required field")

        placement = None
        if "placement" in raw:
            placement = _string(raw["placement"], f"{location}.placement", path, root)
        if transport == "guest_ssh" and placement is None:
            _fail(path, root, f"{location}.placement", "guest_ssh needs a placement host")
        if transport == "guest_ssh" and jump is None and runner != placement:
            _fail(path, root, f"{location}.jump", "required when the runner differs from placement")
        if kind == "vm" and placement is None:
            _fail(path, root, f"{location}.placement", "virtual machines need a placement host")

        hosts[name] = Host(
            id=name,
            kind=kind,
            managed=managed,
            transport=transport,
            init=init,
            elevate=elevate,
            tailnet=tailnet,
            placement=placement,
            provisioner_profile=profile,
            provisioner_revision=revision,
            ssh=ssh,
            ssh_config=ssh_config,
            ssh_host=ssh_host,
            port=port,
            key_reference=key_reference,
            known_hosts_reference=known_hosts_reference,
            host_key_alias=host_key_alias,
            runner=runner,
            jump=jump,
            container=container,
        )

    for name, host in sorted(hosts.items()):
        if host.placement is None:
            continue
        target = hosts.get(host.placement)
        if target is None:
            _fail(path, root, f"hosts.{name}.placement", f"unknown host {host.placement!r}")
        if target.id == host.id:
            _fail(path, root, f"hosts.{name}.placement", "a host cannot be placed on itself")
        if target.kind != "host":
            _fail(path, root, f"hosts.{name}.placement", "placement must reference a host")

    for name, host in sorted(hosts.items()):
        if host.runner is not None:
            runner = hosts.get(host.runner)
            if runner is None:
                _fail(path, root, f"hosts.{name}.runner", f"unknown host {host.runner!r}")
            if runner.id == host.id:
                _fail(path, root, f"hosts.{name}.runner", "a host cannot run itself")
            if runner.transport != "ssh":
                _fail(path, root, f"hosts.{name}.runner", "runner must use direct ssh")
        if host.jump is not None:
            jump = hosts.get(host.jump)
            if jump is None:
                _fail(path, root, f"hosts.{name}.jump", f"unknown host {host.jump!r}")
            if jump.id == host.id:
                _fail(path, root, f"hosts.{name}.jump", "a host cannot jump through itself")
            if jump.kind != "host":
                _fail(path, root, f"hosts.{name}.jump", "jump must reference a host")
    return hosts


def _validate_scopes(data: dict[str, Any], path: Path, root: Path, hosts: dict[str, Host]) -> dict[str, Scope]:
    _check_schema(data, "scopes", path, root)
    raw_scopes = data.get("scopes")
    if not isinstance(raw_scopes, dict):
        _fail(path, root, "scopes", "expected a table of scopes")
    if not raw_scopes:
        _fail(path, root, "scopes", "at least one scope is required")

    scopes: dict[str, Scope] = {}
    for name in sorted(raw_scopes):
        location = f"scopes.{name}"
        if not HOST_ID.fullmatch(name):
            _fail(path, root, location, "scope id must match ^[a-z][a-z0-9-]*$")
        raw = raw_scopes[name]
        if not isinstance(raw, dict):
            _fail(path, root, location, "expected a table")
        for key in ("kind", "description", "hosts", "production_apply"):
            _require(raw, key, location, path, root)
        _check_unknown(raw, SCOPE_KEYS, location, path, root)

        kind = _string(raw["kind"], f"{location}.kind", path, root)
        if kind not in SCOPE_KINDS:
            _fail(path, root, f"{location}.kind", f"unsupported scope kind {kind!r}")
        description = _string(raw["description"], f"{location}.description", path, root)
        production_apply = _boolean(raw["production_apply"], f"{location}.production_apply", path, root)
        if kind == "deployment" and not production_apply:
            _fail(path, root, f"{location}.production_apply", "deployment scopes must allow apply")
        if kind != "deployment" and production_apply:
            _fail(path, root, f"{location}.production_apply", f"{kind} scopes cannot apply")

        raw_hosts = raw["hosts"]
        if not isinstance(raw_hosts, list):
            _fail(path, root, f"{location}.hosts", "expected an array of host ids")
        if kind == "deployment" and not raw_hosts:
            _fail(path, root, f"{location}.hosts", "deployment scopes need at least one host")
        seen: set[str] = set()
        members: list[str] = []
        for index, member in enumerate(raw_hosts):
            if not isinstance(member, str) or not member:
                _fail(path, root, f"{location}.hosts", f"item {index} must be a host id")
            if member in seen:
                _fail(path, root, f"{location}.hosts", f"duplicate host {member!r}")
            seen.add(member)
            if member not in hosts:
                _fail(path, root, f"{location}.hosts", f"unknown host {member!r}")
            if not hosts[member].managed:
                _fail(path, root, f"{location}.hosts", f"unmanaged host {member!r} cannot be in a scope")
            members.append(member)
        scopes[name] = Scope(
            id=name,
            kind=kind,
            description=description,
            hosts=tuple(members),
            production_apply=production_apply,
        )
    return scopes


def _validate_resources(
    directory: Path, root: Path, hosts: dict[str, Host], scopes: dict[str, Scope]
) -> dict[str, Resource]:
    services = directory / "services"
    if not services.is_dir():
        return {}
    resources: dict[str, Resource] = {}
    identities: set[tuple[str, str, str]] = set()
    for path in sorted(services.glob("*.toml")):
        data = _read_toml(path, root)
        _check_schema(data, "resources", path, root, extra=("scope",))
        scope_id = _string(_require(data, "scope", "document", path, root), "scope", path, root)
        if scope_id not in scopes:
            _fail(path, root, "scope", f"unknown scope {scope_id!r}")
        scope = scopes[scope_id]
        raw_resources = data.get("resources")
        if not isinstance(raw_resources, list):
            _fail(path, root, "resources", "expected an array of resources")
        for index, raw in enumerate(raw_resources):
            location = f"resources[{index}]"
            if not isinstance(raw, dict):
                _fail(path, root, location, "expected a table")
            for key in ("id", "kind", "host", "name", "owner", "writer", "state", "apply", "evidence"):
                _require(raw, key, location, path, root)
            _check_unknown(raw, RESOURCE_KEYS, location, path, root)

            resource_id = _string(raw["id"], f"{location}.id", path, root)
            if not RESOURCE_ID.fullmatch(resource_id):
                _fail(path, root, f"{location}.id", "resource id must be scope/name")
            if resource_id in resources:
                _fail(path, root, f"{location}.id", f"duplicate resource id {resource_id!r}")
            if not resource_id.startswith(f"{scope_id}/"):
                _fail(path, root, f"{location}.id", f"resource id must start with {scope_id!r}")

            kind = _string(raw["kind"], f"{location}.kind", path, root)
            if kind not in RESOURCE_KINDS:
                _fail(path, root, f"{location}.kind", f"unsupported resource kind {kind!r}")
            host_id = _string(raw["host"], f"{location}.host", path, root)
            if host_id not in hosts:
                _fail(path, root, f"{location}.host", f"unknown host {host_id!r}")
            if host_id not in scope.hosts:
                _fail(path, root, f"{location}.host", f"host {host_id!r} is not in scope {scope_id!r}")
            name = _string(raw["name"], f"{location}.name", path, root)
            identity = (host_id, kind, name)
            if identity in identities:
                _fail(path, root, f"{location}.name", f"duplicate {kind} {name!r} on {host_id!r}")
            identities.add(identity)
            owner = _string(raw["owner"], f"{location}.owner", path, root)
            writer = _string(raw["writer"], f"{location}.writer", path, root)
            state = _string(raw["state"], f"{location}.state", path, root)
            if state not in RESOURCE_STATES:
                _fail(path, root, f"{location}.state", f"unsupported state {state!r}")
            apply = _boolean(raw["apply"], f"{location}.apply", path, root)
            if scope.kind == "deployment" and state == "active" and not apply:
                _fail(path, root, f"{location}.apply", "active deployment resources must apply")
            if (scope.kind != "deployment" or state != "active") and apply:
                _fail(path, root, f"{location}.apply", f"{state} {scope.kind} resources cannot apply")
            evidence = _string(raw["evidence"], f"{location}.evidence", path, root)
            protocol = None
            if "protocol" in raw:
                protocol = _string(raw["protocol"], f"{location}.protocol", path, root)

            legacy_writer = None
            removal_item = None
            if "legacy_writer" in raw:
                legacy_writer = _string(raw["legacy_writer"], f"{location}.legacy_writer", path, root)
            if "removal_item" in raw:
                removal_item = _string(raw["removal_item"], f"{location}.removal_item", path, root)
            if legacy_writer is None and removal_item is not None:
                _fail(path, root, f"{location}.removal_item", "a removal item needs a legacy writer")
            if legacy_writer is not None and removal_item is None:
                _fail(path, root, f"{location}.removal_item", "a legacy writer needs its removal item")

            resources[resource_id] = Resource(
                id=resource_id,
                scope=scope_id,
                kind=kind,
                host=host_id,
                name=name,
                owner=owner,
                writer=writer,
                legacy_writer=legacy_writer,
                removal_item=removal_item,
                state=state,
                apply=apply,
                evidence=evidence,
                protocol=protocol,
            )
    return resources


def _require_coverage(
    hosts: dict[str, Host], scopes: dict[str, Scope], path: Path, root: Path
) -> None:
    covered = {member for scope in scopes.values() for member in scope.hosts}
    for name, host in sorted(hosts.items()):
        if host.managed and name not in covered:
            _fail(path, root, "scopes", f"managed host {name!r} is in no scope")
