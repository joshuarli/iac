from __future__ import annotations

import json
import os
import re
import secrets
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .inventory import HOST_ID, Host
from .observe_linux import SCRIPT
from .transport import Transport, TransportError

SCHEMA = 1
SHA256 = re.compile(r"^[0-9a-f]{64}$")
MODE = re.compile(r"^[0-7]{4}$")
ENV_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
TIMESTAMP = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
IMAGE_ID = re.compile(r"^sha256:[0-9a-f]{64}$")
STATES = {"started", "stopped", "crashed", "starting", "stopping", "inactive", "unknown"}

TOP_KEYS = {"schema", "host", "transport", "observed_at", "system", "services", "files", "secret_files", "containers"}
SYSTEM_KEYS = {"hostname", "kernel", "os", "init", "boot_id", "uptime_seconds", "uid", "elevation"}
SERVICE_KEYS = {"name", "runlevel", "state"}
FILE_KEYS = {"path", "sha256", "mode", "owner", "group", "size"}
SECRET_KEYS = {"path", "mode", "owner", "group", "names"}
CONTAINER_KEYS = {"name", "image", "image_id", "state", "started_at", "user", "ports", "mounts", "env_names"}
MOUNT_KEYS = {"source", "destination", "rw"}
ROOTS = (
    "/etc/init.d",
    "/etc/conf.d",
    "/etc/stuff-native",
    "/etc/stats",
    "/etc/stats-native",
    "/etc/stats-node-agent",
    "/etc/stats-observer",
    "/etc/discover-workerd",
    "/etc/tailscale",
    "/etc/unbound",
    "/etc/caddy",
    "/etc/cloudflare",
    "/etc/agentctl",
    "/etc/tansu",
    "/etc/nanoshop",
    "/etc/agent-mail-hub",
)


class ObservationError(Exception):
    def __init__(self, source: str, location: str, message: str) -> None:
        self.source = source
        self.location = location
        self.message = message
        super().__init__(f"{source}: {location}: {message}")


def _fail(source: str, location: str, message: str) -> None:
    raise ObservationError(source, location, message)


def _table(value: Any, location: str, source: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(source, location, "expected a table")
    return value


def _list(value: Any, location: str, source: str) -> list[Any]:
    if not isinstance(value, list):
        _fail(source, location, "expected an array")
    return value


def _text(value: Any, location: str, source: str) -> str:
    if not isinstance(value, str) or not value:
        _fail(source, location, "expected a non-empty string")
    return value


def _int(value: Any, location: str, source: str) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value < 0:
        _fail(source, location, "expected a non-negative integer")
    return value


def _bool(value: Any, location: str, source: str) -> bool:
    if not isinstance(value, bool):
        _fail(source, location, "expected a boolean")
    return value


def _known(table: dict[str, Any], allowed: set[str], location: str, source: str) -> None:
    for key in table:
        if key not in allowed:
            _fail(source, f"{location}.{key}", "unknown key")


def _required(table: dict[str, Any], key: str, location: str, source: str) -> Any:
    if key not in table:
        _fail(source, f"{location}.{key}", "missing required field")
    return table[key]


def _timestamp(value: Any, location: str, source: str) -> str:
    text = _text(value, location, source)
    if not TIMESTAMP.fullmatch(text):
        _fail(source, location, "expected a UTC timestamp like 2026-11-30T12:00:00Z")
    try:
        datetime.strptime(text, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        _fail(source, location, "invalid timestamp")
    return text


def _path(value: Any, location: str, source: str, *, absolute: bool) -> str:
    text = _text(value, location, source)
    if absolute and not text.startswith("/"):
        _fail(source, location, "expected an absolute path")
    if "\t" in text or "\n" in text:
        _fail(source, location, "path contains a control character")
    return text


def _env_names(value: Any, location: str, source: str) -> list[str]:
    names: list[str] = []
    seen: set[str] = set()
    for index, item in enumerate(_list(value, location, source)):
        name = _text(item, f"{location}[{index}]", source)
        if not ENV_NAME.fullmatch(name):
            _fail(source, f"{location}[{index}]", "expected an environment variable name")
        if name in seen:
            _fail(source, f"{location}[{index}]", f"duplicate name {name!r}")
        seen.add(name)
        names.append(name)
    return names


def validate(document: Any, source: str) -> None:
    data = _table(document, "document", source)
    _known(data, TOP_KEYS, "document", source)
    for key in TOP_KEYS:
        _required(data, key, "document", source)
    schema = data["schema"]
    if not isinstance(schema, int) or isinstance(schema, bool):
        _fail(source, "schema", "expected an integer")
    if schema != SCHEMA:
        _fail(source, "schema", f"unsupported schema {schema}")
    host = _text(data["host"], "host", source)
    if not HOST_ID.fullmatch(host):
        _fail(source, "host", "expected a host id")
    transport = _text(data["transport"], "transport", source)
    if transport not in {"ssh", "ssh_config", "guest_ssh", "local"}:
        _fail(source, "transport", f"unsupported transport {transport!r}")
    _timestamp(data["observed_at"], "observed_at", source)

    system = _table(data["system"], "system", source)
    _known(system, SYSTEM_KEYS, "system", source)
    for key in SYSTEM_KEYS:
        _required(system, key, "system", source)
    for key in ("hostname", "kernel", "os", "init", "boot_id", "elevation"):
        _text(system[key], f"system.{key}", source)
    _int(system["uptime_seconds"], "system.uptime_seconds", source)
    _int(system["uid"], "system.uid", source)

    services = _list(data["services"], "services", source)
    seen_services: set[tuple[str, str]] = set()
    for index, item in enumerate(services):
        location = f"services[{index}]"
        service = _table(item, location, source)
        _known(service, SERVICE_KEYS, location, source)
        for key in SERVICE_KEYS:
            _required(service, key, location, source)
        name = _text(service["name"], f"{location}.name", source)
        runlevel = _text(service["runlevel"], f"{location}.runlevel", source)
        state = _text(service["state"], f"{location}.state", source)
        if state not in STATES:
            _fail(source, f"{location}.state", f"unsupported state {state!r}")
        pair = (name, runlevel)
        if pair in seen_services:
            _fail(source, location, f"duplicate service {name!r} in {runlevel!r}")
        seen_services.add(pair)

    files = _list(data["files"], "files", source)
    seen_paths: set[str] = set()
    for index, item in enumerate(files):
        location = f"files[{index}]"
        entry = _table(item, location, source)
        _known(entry, FILE_KEYS, location, source)
        for key in FILE_KEYS:
            _required(entry, key, location, source)
        path = _path(entry["path"], f"{location}.path", source, absolute=True)
        if path in seen_paths:
            _fail(source, location, f"duplicate path {path!r}")
        seen_paths.add(path)
        digest = _text(entry["sha256"], f"{location}.sha256", source)
        if not SHA256.fullmatch(digest):
            _fail(source, f"{location}.sha256", "expected a 64-hex digest")
        mode = _text(entry["mode"], f"{location}.mode", source)
        if not MODE.fullmatch(mode):
            _fail(source, f"{location}.mode", "expected a four-digit octal mode")
        _text(entry["owner"], f"{location}.owner", source)
        _text(entry["group"], f"{location}.group", source)
        _int(entry["size"], f"{location}.size", source)

    secrets = _list(data["secret_files"], "secret_files", source)
    for index, item in enumerate(secrets):
        location = f"secret_files[{index}]"
        entry = _table(item, location, source)
        _known(entry, SECRET_KEYS, location, source)
        for key in SECRET_KEYS:
            _required(entry, key, location, source)
        path = _path(entry["path"], f"{location}.path", source, absolute=True)
        if path in seen_paths:
            _fail(source, location, f"duplicate path {path!r}")
        seen_paths.add(path)
        mode = _text(entry["mode"], f"{location}.mode", source)
        if not MODE.fullmatch(mode):
            _fail(source, f"{location}.mode", "expected a four-digit octal mode")
        _text(entry["owner"], f"{location}.owner", source)
        _text(entry["group"], f"{location}.group", source)
        _env_names(entry["names"], f"{location}.names", source)

    containers = _list(data["containers"], "containers", source)
    seen_containers: set[str] = set()
    for index, item in enumerate(containers):
        location = f"containers[{index}]"
        entry = _table(item, location, source)
        _known(entry, CONTAINER_KEYS, location, source)
        for key in CONTAINER_KEYS:
            _required(entry, key, location, source)
        name = _text(entry["name"], f"{location}.name", source)
        if name in seen_containers:
            _fail(source, location, f"duplicate container {name!r}")
        seen_containers.add(name)
        _text(entry["image"], f"{location}.image", source)
        image_id = _text(entry["image_id"], f"{location}.image_id", source)
        if not IMAGE_ID.fullmatch(image_id):
            _fail(source, f"{location}.image_id", "expected a sha256 image id")
        _text(entry["state"], f"{location}.state", source)
        _text(entry["started_at"], f"{location}.started_at", source)
        if not isinstance(entry["user"], str):
            _fail(source, f"{location}.user", "expected a string")
        ports = _list(entry["ports"], f"{location}.ports", source)
        for port_index, port in enumerate(ports):
            _text(port, f"{location}.ports[{port_index}]", source)
        mounts = _list(entry["mounts"], f"{location}.mounts", source)
        for mount_index, mount in enumerate(mounts):
            mount_location = f"{location}.mounts[{mount_index}]"
            record = _table(mount, mount_location, source)
            _known(record, MOUNT_KEYS, mount_location, source)
            for key in MOUNT_KEYS:
                _required(record, key, mount_location, source)
            _text(record["source"], f"{mount_location}.source", source)
            _text(record["destination"], f"{mount_location}.destination", source)
            _bool(record["rw"], f"{mount_location}.rw", source)
        _env_names(entry["env_names"], f"{location}.env_names", source)


def script() -> str:
    return SCRIPT


def _record(
    source: str,
    fields: list[str],
    count: int,
    location: str,
) -> list[str]:
    if len(fields) != count:
        _fail(source, location, f"malformed observation record ({len(fields)} fields)")
    return fields


def parse(
    host_id: str, transport_name: str, stdout: str, observed_at: str, elevation: str = "unknown"
) -> dict[str, Any]:
    source = host_id
    system: dict[str, Any] = {}
    services: dict[tuple[str, str], dict[str, Any]] = {}
    files: dict[str, dict[str, Any]] = {}
    secret_meta: dict[str, dict[str, Any]] = {}
    secret_names: dict[str, list[str]] = {}
    containers: dict[str, dict[str, Any]] = {}
    ports: dict[str, list[str]] = {}

    for line in stdout.splitlines():
        if not line:
            continue
        if line[:2] in {"C|", "M|", "N|", "P|"}:
            fields = line.split("|")
        else:
            fields = line.split("\t")
        tag = fields[0]
        if tag == "S":
            _, key, value = _record(source, fields, 3, "system")
            if key in system:
                _fail(source, "system", f"duplicate {key}")
            system[key] = value
        elif tag == "V":
            _, name, runlevel, state = _record(source, fields, 4, f"service {fields[1] if len(fields) > 1 else '?'}")
            services[(name, runlevel)] = {"name": name, "runlevel": runlevel, "state": state}
        elif tag == "F":
            _, path, mode, owner, group, size, digest = _record(source, fields, 7, "file")
            try:
                length = int(size)
            except ValueError:
                _fail(source, "file", "invalid file size")
            files[path] = {
                "path": path,
                "sha256": digest,
                "mode": mode.zfill(4),
                "owner": owner,
                "group": group,
                "size": length,
            }
        elif tag in {"E", "X"}:
            _, path, mode, owner, group = _record(source, fields, 5, "secret file")
            if path in secret_meta:
                _fail(source, "secret file", f"duplicate path {path!r}")
            secret_meta[path] = {"path": path, "mode": mode.zfill(4), "owner": owner, "group": group}
            secret_names.setdefault(path, [])
        elif tag == "e":
            _, path, name = _record(source, fields, 3, "secret name")
            secret_names.setdefault(path, []).append(name)
        elif tag == "C":
            _, name, image, image_id, state, started_at, user = _record(source, fields, 7, "container")
            name = name.lstrip("/")
            containers[name] = {
                "name": name,
                "image": image,
                "image_id": image_id,
                "state": state,
                "started_at": started_at,
                "user": user,
                "ports": [],
                "mounts": [],
                "env_names": [],
            }
        elif tag == "M":
            _, name, source_path, destination, rw = _record(source, fields, 5, "mount")
            container = containers.get(name.lstrip("/"))
            if container is None:
                _fail(source, "mount", f"unknown container {name!r}")
            if not source_path or not destination:
                continue
            if rw not in {"true", "false"}:
                _fail(source, "mount", "invalid mount rw flag")
            container["mounts"].append({"source": source_path, "destination": destination, "rw": rw == "true"})
        elif tag == "N":
            _, name, env_name = _record(source, fields, 3, "container environment")
            container = containers.get(name.lstrip("/"))
            if container is None:
                _fail(source, "environment", f"unknown container {name!r}")
            if env_name not in container["env_names"]:
                container["env_names"].append(env_name)
        elif tag == "P":
            _, name, mapping = _record(source, fields, 3, "container ports")
            if mapping:
                ports.setdefault(name.lstrip("/"), []).append(mapping)
        else:
            label = tag if re.fullmatch(r"[A-Za-z]{1,3}", tag) else "<redacted>"
            _fail(source, "record", f"unknown record type {label!r}")

    for name, mapping in ports.items():
        if name not in containers:
            _fail(source, "ports", f"unknown container {name!r}")
        containers[name]["ports"] = mapping

    for path in secret_names:
        if path not in secret_meta:
            _fail(source, "secret name", f"no secret file record for {path!r}")
    for path in secret_meta:
        secret_meta[path]["names"] = sorted(secret_names.get(path, []))

    system["elevation"] = elevation
    for key in ("uptime_seconds", "uid"):
        try:
            system[key] = int(system[key])
        except KeyError:
            _fail(source, "system", f"missing {key}")
        except ValueError:
            _fail(source, "system", f"{key} is not an integer")
    document = {
        "schema": SCHEMA,
        "host": host_id,
        "transport": transport_name,
        "observed_at": observed_at,
        "system": system,
        "services": sorted(services.values(), key=lambda item: (item["name"], item["runlevel"])),
        "files": [files[path] for path in sorted(files)],
        "secret_files": [secret_meta[path] for path in sorted(secret_meta)],
        "containers": [containers[name] for name in sorted(containers)],
    }
    validate(document, source)
    return document


def collect(host: Host, transport: Transport, *, now: datetime | None = None) -> dict[str, Any]:
    moment = now or datetime.now(timezone.utc)
    observed_at = moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    try:
        result = transport.run(host, script())
    except (TransportError, OSError) as error:
        raise ObservationError(host.id, "transport", str(error)) from error
    return parse(host.id, host.transport, result.stdout, observed_at, host.elevate)


def work_directory(root: Path, out: Path) -> Path:
    work = (root / ".work").resolve()
    resolved = out.resolve()
    if resolved != work and work not in resolved.parents:
        raise ObservationError(str(out), "out", "snapshots must stay under .work/")
    return resolved


def write(root: Path, out: Path, document: dict[str, Any]) -> Path:
    validate(document, document.get("host", "snapshot"))
    directory = work_directory(root, out)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = work_directory(root, directory)
    host = document["host"]
    temporary = f".{host}.{os.getpid()}.{secrets.token_hex(8)}.json.tmp"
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
            os.replace(temporary, f"{host}.json", src_dir_fd=descriptor, dst_dir_fd=descriptor)
            os.fsync(descriptor)
        except BaseException:
            try:
                os.unlink(temporary, dir_fd=descriptor)
            except OSError:
                pass
            raise
    finally:
        os.close(descriptor)
    return directory / f"{host}.json"


def read(path: Path) -> dict[str, Any]:
    try:
        document = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ObservationError(str(path), "file", "missing snapshot") from None
    except UnicodeDecodeError as error:
        raise ObservationError(str(path), "file", "snapshot is not UTF-8") from error
    except OSError as error:
        raise ObservationError(str(path), "file", error.strerror or str(error)) from error
    except json.JSONDecodeError as error:
        raise ObservationError(
            str(path), f"line {error.lineno}, column {error.colno}", f"invalid JSON: {error.msg}"
        ) from error
    validate(document, str(path))
    return document


@dataclass(frozen=True)
class Summary:
    host: str
    services: int
    files: int
    secret_files: int
    containers: int

    @classmethod
    def of(cls, document: dict[str, Any]) -> Summary:
        return cls(
            host=document["host"],
            services=len(document["services"]),
            files=len(document["files"]),
            secret_files=len(document["secret_files"]),
            containers=len(document["containers"]),
        )

    def to_json(self) -> dict[str, Any]:
        return {
            "host": self.host,
            "services": self.services,
            "files": self.files,
            "secret_files": self.secret_files,
            "containers": self.containers,
        }
