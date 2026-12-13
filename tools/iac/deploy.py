from __future__ import annotations

import hashlib
import json
import re
import tomllib
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

from .inventory import Inventory

SCHEMA = 2
LEGACY_SCHEMA = 1

NATIVE = "native"
CONTAINER = "container"

WORKLOAD = re.compile(r"^[a-z][a-z0-9-]*$")
ENVIRONMENT = re.compile(r"^[a-z][a-z0-9-]*$")
PRODUCTION = "production"
SHA256 = re.compile(r"^[0-9a-f]{64}$")
REVISION = re.compile(r"^[0-9a-f]{40}$")
RELEASE = re.compile(r"^[0-9a-f]{12}$")
SERVICE = re.compile(r"^[a-z0-9][a-z0-9_-]*(?:\.[a-z0-9][a-z0-9_-]*)?$")
MODE = re.compile(r"^[0-7]{4}$")
VARIABLE = re.compile(r"^[A-Z][A-Z0-9_]*$")
SECRET_NAME = re.compile(r"(?:^|_)(?:SECRET|TOKEN|PASSWORD|CREDENTIAL|PRIVATE_KEY)(?:_|$)")
IMAGE = re.compile(r"^[a-z0-9]+(?:[._/-][a-z0-9]+)*@sha256:[0-9a-f]{64}$")
CONTAINER_NAME = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]*$")
ACCOUNT = re.compile(r"^[a-z_][a-z0-9_-]{0,31}$")
SAFE_PATH = re.compile(r"^/[A-Za-z0-9._/-]+$")

TARGET_KEYS = {"workload", "environment", "host", "disposable"}
WORKLOAD_KEYS = {"schema", "workload", "environments"}
WORKLOAD_ENV_COMMON_KEYS = {"name", "host", "disposable", "kind", "probe", "artifact", "marker", "backup"}
WORKLOAD_ENV_OPTIONAL_KEYS = {"artifact", "marker", "backup", "restart", "restart_on_release", "account", "secret"}
ACCOUNT_KEYS = {"name", "home"}
SECRET_KEYS = {"path", "owner", "mode"}
SELECTED_KEYS = {"release", "sha256", "descriptor"}
MARKER_KEYS = {"service"}
WORKLOAD_ENV_NATIVE_KEYS = WORKLOAD_ENV_COMMON_KEYS | {
    "root", "services", "retain", "config", "restart", "restart_on_release", "account", "secret",
}
WORKLOAD_ENV_CONTAINER_KEYS = WORKLOAD_ENV_COMMON_KEYS | {
    "mode",
    "container",
    "port",
    "health_host",
    "install_root",
    "staging_root",
    "activator",
    "mounts",
}
ACTIVATOR_VALUES = {"mode", "release", "stage", "image", "image_id"}
PROBE_VALUES = {"port", "health_host", "release"}
PLACEHOLDER = re.compile(r"\{([a-z_]+)\}")
JSON_KEY = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
WORKLOAD_CONFIG_KEYS = {"path", "mode", "content"}
WORKLOAD_PROBE_KEYS = {"command", "expect", "timeout", "release_field"}
BACKUP_KEYS = {"path", "export", "restore", "timeout"}
BACKUP_OPTIONAL_KEYS = {"settle"}
RESTART_KEYS = {"command", "timeout"}
RESTART_TIMEOUT_MAX = 3600
DESCRIPTOR_KEYS = {
    "schema",
    "workload",
    "environment",
    "kind",
    "source_revision",
    "release",
    "archive",
    "tree_sha256",
    "files",
    "entry",
    "values",
    "built_at",
}
ARCHIVE_KEYS = {"path", "sha256", "bytes"}
FILE_KEYS = {"path", "mode", "sha256", "bytes"}
LINK_KEYS = {"path", "link"}
ENTRY_KEYS = {"executable", "image", "user"}
ENVIRONMENT_KEYS = {"vars", "secrets"}


class DeployError(Exception):
    def __init__(self, source: str | Path, location: str, message: str) -> None:
        self.source = str(source)
        self.location = location
        self.message = message
        super().__init__(f"{self.source}: {location}: {message}")


def _fail(source: str | Path, location: str, message: str) -> None:
    raise DeployError(source, location, message)


def _table(value: Any, location: str, source: str | Path) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(source, location, "expected a table")
    return value


def _array(value: Any, location: str, source: str | Path) -> list[Any]:
    if not isinstance(value, list):
        _fail(source, location, "expected an array")
    return value


def _text(value: Any, location: str, source: str | Path) -> str:
    if not isinstance(value, str) or not value:
        _fail(source, location, "expected a non-empty string")
    return value


def _integer(value: Any, location: str, source: str | Path, *, minimum: int = 0) -> int:
    if not isinstance(value, int) or isinstance(value, bool) or value < minimum:
        _fail(source, location, f"expected an integer of at least {minimum}")
    return value


def _boolean(value: Any, location: str, source: str | Path) -> bool:
    if not isinstance(value, bool):
        _fail(source, location, "expected a boolean")
    return value


def _known(table: dict[str, Any], allowed: set[str], location: str, source: str | Path) -> None:
    for key in table:
        if key not in allowed:
            _fail(source, f"{location}.{key}", "unknown key")


def _required(table: dict[str, Any], key: str, location: str, source: str | Path) -> Any:
    if key not in table:
        _fail(source, f"{location}.{key}", "missing required field")
    return table[key]


def _relative_path(value: Any, location: str, source: str | Path) -> str:
    text = _text(value, location, source)
    if text.startswith("/"):
        _fail(source, location, "expected a relative path")
    parts = text.split("/")
    if any(part in {"", ".", ".."} for part in parts):
        _fail(source, location, "path contains an empty, current or parent component")
    if "\\" in text or "\t" in text or "\n" in text:
        _fail(source, location, "path contains a control or separator character")
    return text


def _relative_link(value: Any, location: str, source: str | Path) -> str:
    text = _text(value, location, source)
    if text.startswith("/"):
        _fail(source, location, "expected a relative path")
    parts = text.split("/")
    if any(part in {"", "."} for part in parts):
        _fail(source, location, "path contains an empty or current component")
    if "\\" in text or "\t" in text or "\n" in text:
        _fail(source, location, "path contains a control or separator character")
    return text


def _resolve(path: str, target: str) -> str:
    base = path.rpartition("/")[0]
    parts: list[str] = []
    for part in (base + "/" + target).split("/"):
        if part in ("", "."):
            continue
        if part == "..":
            if not parts:
                return "\0outside"
            parts.pop()
        else:
            parts.append(part)
    return "/".join(parts)


@dataclass(frozen=True)
class Target:
    workload: str
    environment: str
    host: str
    disposable: bool

    @property
    def label(self) -> str:
        return f"{self.workload}:{self.environment}@{self.host}"

    def to_json(self) -> dict[str, Any]:
        return {
            "workload": self.workload,
            "environment": self.environment,
            "host": self.host,
            "disposable": self.disposable,
        }


def resolve_target(
    workload: str,
    environment: str,
    host: str,
    disposable: bool,
    inventory: Inventory,
    source: str | Path = "target",
) -> Target:
    if not WORKLOAD.fullmatch(workload):
        _fail(source, "workload", "expected a lower-case workload id")
    if not ENVIRONMENT.fullmatch(environment):
        _fail(source, "environment", "expected a lower-case environment id")
    if environment == PRODUCTION and disposable:
        _fail(source, "disposable", "a production target must not be disposable")
    if host not in inventory.hosts:
        _fail(source, "host", f"unknown host {host!r}")
    if not inventory.hosts[host].managed:
        _fail(source, "host", f"host {host!r} is not managed")
    scope_names = {name for name in inventory.scopes if name == workload}
    owner_names = {resource.owner for resource in inventory.resources.values() if resource.owner == workload}
    if not scope_names and not owner_names:
        _fail(source, "workload", f"unknown workload {workload!r}")
    if scope_names and owner_names:
        scoped = {resource.id for resource in inventory.resources.values() if resource.scope == workload}
        owned = {resource.id for resource in inventory.resources.values() if resource.owner == workload}
        if scoped != owned:
            _fail(source, "workload", f"workload {workload!r} names both a scope and an owner")
    served = any(
        resource.host == host and (resource.scope == workload or resource.owner == workload)
        for resource in inventory.resources.values()
    )
    if not served:
        _fail(source, "host", f"host {host!r} serves no {workload!r} resource")
    return Target(workload=workload, environment=environment, host=host, disposable=disposable)


def load_target(record: dict[str, Any], inventory: Inventory, source: str | Path = "target") -> Target:
    table = _table(record, "target", source)
    _known(table, TARGET_KEYS, "target", source)
    for key in TARGET_KEYS:
        _required(table, key, "target", source)
    return resolve_target(
        _text(table["workload"], "target.workload", source),
        _text(table["environment"], "target.environment", source),
        _text(table["host"], "target.host", source),
        _boolean(table["disposable"], "target.disposable", source),
        inventory,
        source,
    )


@dataclass(frozen=True)
class DescriptorFile:
    path: str
    mode: str
    sha256: str
    bytes: int
    link: str | None = None


def tree_sha256(files: tuple[DescriptorFile, ...]) -> str:
    """Digest of a release tree: one line per entry, sorted by path."""
    lines = []
    for item in sorted(files, key=lambda item: item.path):
        if item.link is not None:
            lines.append(f"l {item.link} {item.path}\n")
        else:
            lines.append(f"{item.mode} {item.bytes} {item.sha256} {item.path}\n")
    return hashlib.sha256("".join(lines).encode()).hexdigest()


@dataclass(frozen=True)
class Descriptor:
    descriptor_path: Path
    workload: str
    environment: str
    kind: str
    source_revision: str
    release: str
    archive_path: str
    archive_sha256: str
    archive_bytes: int
    tree_sha256: str
    files: tuple[DescriptorFile, ...]
    executable: str | None
    image: str | None
    user: str | None
    variables: dict[str, str]
    secrets: tuple[str, ...]
    built_at: str

    @property
    def label(self) -> str:
        return f"{self.workload}:{self.environment}#{self.release}"

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "workload": self.workload,
            "environment": self.environment,
            "kind": self.kind,
            "source_revision": self.source_revision,
            "release": self.release,
            "archive_sha256": self.archive_sha256,
        }


def _document(path: Path) -> dict[str, Any]:
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        _fail(path, "file", "missing")
    except UnicodeDecodeError:
        _fail(path, "file", "not UTF-8")
    except OSError as error:
        _fail(path, "file", error.strerror or str(error))
    try:
        document = json.loads(text)
    except json.JSONDecodeError as error:
        _fail(path, f"line {error.lineno}, column {error.colno}", f"invalid JSON: {error.msg}")
    return _table(document, "document", path)


def load_descriptor(descriptor_path: str | Path) -> Descriptor:
    path = Path(descriptor_path)
    document = _document(path)
    _known(document, DESCRIPTOR_KEYS, "document", path)
    schema = _required(document, "schema", "document", path)
    if schema == LEGACY_SCHEMA:
        _fail(path, "schema", "schema 1 is the legacy workerd contract; use the canonical schema 2 descriptor")
    if schema != SCHEMA:
        _fail(path, "schema", f"unsupported schema {schema!r}")
    for key in DESCRIPTOR_KEYS:
        _required(document, key, "document", path)

    workload = _text(document["workload"], "workload", path)
    if not WORKLOAD.fullmatch(workload):
        _fail(path, "workload", "expected a lower-case workload id")
    environment = _text(document["environment"], "environment", path)
    if not ENVIRONMENT.fullmatch(environment):
        _fail(path, "environment", "expected a lower-case environment id")
    kind = _text(document["kind"], "kind", path)
    if kind not in (NATIVE, CONTAINER):
        _fail(path, "kind", f"expected {NATIVE!r} or {CONTAINER!r}")

    source_revision = _text(document["source_revision"], "source_revision", path)
    if not REVISION.fullmatch(source_revision):
        _fail(path, "source_revision", "expected a 40-hex revision")
    release = _text(document["release"], "release", path)
    if not RELEASE.fullmatch(release):
        _fail(path, "release", "expected a 12-hex release")
    if source_revision[:12] != release:
        _fail(path, "release", "release must be the source revision prefix")

    archive = _table(document["archive"], "archive", path)
    _known(archive, ARCHIVE_KEYS, "archive", path)
    for key in ARCHIVE_KEYS:
        _required(archive, key, "archive", path)
    archive_path = _relative_path(archive["path"], "archive.path", path)
    archive_sha256 = _text(archive["sha256"], "archive.sha256", path)
    if not SHA256.fullmatch(archive_sha256):
        _fail(path, "archive.sha256", "expected a 64-hex digest")
    archive_bytes = _integer(archive["bytes"], "archive.bytes", path, minimum=1)

    tree_digest = _text(document["tree_sha256"], "tree_sha256", path)
    if not SHA256.fullmatch(tree_digest):
        _fail(path, "tree_sha256", "expected a 64-hex digest")

    files: list[DescriptorFile] = []
    seen: set[str] = set()
    for index, raw in enumerate(_array(document["files"], "files", path)):
        location = f"files[{index}]"
        entry = _table(raw, location, path)
        if "link" in entry:
            _known(entry, LINK_KEYS, location, path)
            for key in LINK_KEYS:
                _required(entry, key, location, path)
            file_path = _relative_path(entry["path"], f"{location}.path", path)
            if file_path in seen:
                _fail(path, f"{location}.path", f"duplicate file {file_path!r}")
            seen.add(file_path)
            target = _relative_link(entry["link"], f"{location}.link", path)
            encoded = target.encode()
            files.append(
                DescriptorFile(
                    path=file_path,
                    mode="0777",
                    sha256=hashlib.sha256(encoded).hexdigest(),
                    bytes=len(encoded),
                    link=target,
                )
            )
            continue
        _known(entry, FILE_KEYS, location, path)
        for key in FILE_KEYS:
            _required(entry, key, location, path)
        file_path = _relative_path(entry["path"], f"{location}.path", path)
        if file_path in seen:
            _fail(path, f"{location}.path", f"duplicate file {file_path!r}")
        seen.add(file_path)
        file_mode = _text(entry["mode"], f"{location}.mode", path)
        if not MODE.fullmatch(file_mode):
            _fail(path, f"{location}.mode", "expected a four-digit octal mode")
        file_digest = _text(entry["sha256"], f"{location}.sha256", path)
        if not SHA256.fullmatch(file_digest):
            _fail(path, f"{location}.sha256", "expected a 64-hex digest")
        files.append(
            DescriptorFile(
                path=file_path,
                mode=file_mode,
                sha256=file_digest,
                bytes=_integer(entry["bytes"], f"{location}.bytes", path),
            )
        )
    inside: set[str] = set(seen)
    for entry_path in seen:
        parent = entry_path.rpartition("/")[0]
        while parent:
            inside.add(parent)
            parent = parent.rpartition("/")[0]
    for item in files:
        if item.link is not None and _resolve(item.path, item.link) not in inside:
            _fail(path, "files", f"link {item.path!r} points outside the listed tree")
    if kind == NATIVE and not files:
        _fail(path, "files", "a native artifact carries at least one file")
    if tree_sha256(tuple(files)) != tree_digest:
        _fail(path, "tree_sha256", "tree digest does not match the listed files")

    entry = _table(document["entry"], "entry", path)
    _known(entry, ENTRY_KEYS, "entry", path)
    executable: str | None = None
    image: str | None = None
    user: str | None = None
    if kind == NATIVE:
        if "image" in entry or "user" in entry:
            _fail(path, "entry", "a native artifact names an executable, not an image")
        executable = _relative_path(_required(entry, "executable", "entry", path), "entry.executable", path)
        if executable not in seen:
            _fail(path, "entry.executable", f"{executable!r} is not in files")
        candidate = next(item for item in files if item.path == executable)
        if candidate.link is not None:
            _fail(path, "entry.executable", f"{executable!r} is a link, not a file")
        if int(candidate.mode, 8) & 0o100 == 0:
            _fail(path, "entry.executable", f"{executable!r} is not executable")
    else:
        if "executable" in entry:
            _fail(path, "entry", "a container artifact names an image, not an executable")
        image = _text(_required(entry, "image", "entry", path), "entry.image", path)
        if not IMAGE.fullmatch(image):
            _fail(path, "entry.image", "expected a digest-pinned image")
        user = _text(_required(entry, "user", "entry", path), "entry.user", path)

    values_table = _table(document["values"], "values", path)
    _known(values_table, ENVIRONMENT_KEYS, "values", path)
    for key in ENVIRONMENT_KEYS:
        _required(values_table, key, "values", path)
    variables_raw = _table(values_table["vars"], "values.vars", path)
    variables: dict[str, str] = {}
    for name, value in variables_raw.items():
        if not isinstance(name, str) or not VARIABLE.fullmatch(name):
            _fail(path, f"values.vars.{name}", "expected an upper-case variable name")
        if not isinstance(value, str):
            _fail(path, f"values.vars.{name}", "expected a string")
        variables[name] = value
    secrets_raw = _array(values_table["secrets"], "values.secrets", path)
    secrets: list[str] = []
    for index, value in enumerate(secrets_raw):
        name = _text(value, f"values.secrets[{index}]", path)
        if name in secrets:
            _fail(path, f"values.secrets[{index}]", f"duplicate secret name {name!r}")
        if name in variables:
            _fail(path, f"values.vars.{name}", "must not carry a secret value")
        secrets.append(name)
    for name in variables:
        if SECRET_NAME.search(name):
            _fail(path, f"values.vars.{name}", "must not carry a secret value")

    built_at = _text(document["built_at"], "built_at", path)
    try:
        datetime.fromisoformat(built_at.replace("Z", "+00:00"))
    except ValueError:
        _fail(path, "built_at", "expected an ISO timestamp")

    return Descriptor(
        descriptor_path=path,
        workload=workload,
        environment=environment,
        kind=kind,
        source_revision=source_revision,
        release=release,
        archive_path=archive_path,
        archive_sha256=archive_sha256,
        archive_bytes=archive_bytes,
        tree_sha256=tree_digest,
        files=tuple(files),
        executable=executable,
        image=image,
        user=user,
        variables=variables,
        secrets=tuple(secrets),
        built_at=built_at,
    )


def bind(descriptor: Descriptor, target: Target) -> None:
    if descriptor.workload != target.workload:
        _fail(
            descriptor.descriptor_path,
            "workload",
            f"{descriptor.workload!r} does not match the deployment target {target.workload!r}",
        )
    if descriptor.environment != target.environment:
        _fail(
            descriptor.descriptor_path,
            "environment",
            f"{descriptor.environment!r} does not match the deployment target {target.environment!r}",
        )


@dataclass(frozen=True)
class Probe:
    command: str
    expect: str
    timeout: int
    release_field: str | None = None


@dataclass(frozen=True)
class ConfigFile:
    path: str
    content: str
    mode: str = "0644"


@dataclass(frozen=True)
class Backup:
    """Application-state backup: `export` writes `path` on the target and `restore` reads it back.

    `settle` runs only after the restored release passes its probe, so a restore can keep the state it replaced until then.
    """

    path: str
    export: str
    restore: str
    timeout: int
    settle: str | None = None


@dataclass(frozen=True)
class Restart:
    """Replaces `rc-service SERVICE restart`: `command` runs with `{service}` set to the quoted service name, bounded by `timeout` seconds."""

    command: str
    timeout: int


@dataclass(frozen=True)
class Account:
    """A system user and group of the same name the services run as; created without a login shell or home directory."""

    name: str
    home: str


@dataclass(frozen=True)
class SecretFile:
    """A file the host operator provides; the record names its path, owner and mode, never its content."""

    path: str
    owner: str
    mode: str


@dataclass(frozen=True)
class Selected:
    """The committed artifact choice for one environment: its release, archive digest and descriptor digest."""

    release: str
    sha256: str
    descriptor: str


@dataclass(frozen=True)
class Desired:
    target: Target
    root: str
    services: tuple[str, ...]
    config: tuple[ConfigFile, ...]
    probe: Probe | None
    retain: int
    selected: Selected | None = None
    marker_service: str | None = None
    backup: Backup | None = None
    restart: Restart | None = None
    restart_on_release: bool = True
    account: Account | None = None
    secrets: tuple[SecretFile, ...] = ()

    @property
    def kind(self) -> str:
        return NATIVE

    @property
    def label(self) -> str:
        return self.target.label


@dataclass(frozen=True)
class ContainerDesired:
    target: Target
    mode: str
    container: str
    port: int
    health_host: str
    install_root: str
    staging_root: str
    activator: tuple[str, ...]
    mounts: tuple[str, ...]
    probe: Probe
    selected: Selected | None = None
    marker_service: str | None = None
    backup: Backup | None = None

    @property
    def kind(self) -> str:
        return CONTAINER

    @property
    def label(self) -> str:
        return self.target.label


def _absolute(value: Any, location: str, source: str | Path, *, below: bool = False) -> str:
    text = _text(value, location, source)
    if not text.startswith("/") or "//" in text:
        _fail(source, location, "expected an absolute path without empty components")
    parts = [part for part in text.split("/") if part]
    if any(part in {".", ".."} for part in parts):
        _fail(source, location, "path must not contain dot components")
    if below and len(parts) < 2:
        _fail(source, location, "path must name a directory below a base")
    return text


def _placeholders(text: str, allowed: set[str], location: str, source: str | Path) -> str:
    for name in PLACEHOLDER.findall(text):
        if name not in allowed:
            _fail(source, location, f"unknown placeholder {{{name}}}")
    if "{" in PLACEHOLDER.sub("", text) or "}" in PLACEHOLDER.sub("", text):
        _fail(source, location, "unbalanced placeholder braces")
    return text


def _activator(raw: Any, location: str, source: str | Path) -> tuple[str, ...]:
    items = _array(raw, location, source)
    if not items:
        _fail(source, location, "activator must name at least one argument")
    return tuple(
        _placeholders(_text(item, f"{location}[{index}]", source), ACTIVATOR_VALUES, f"{location}[{index}]", source)
        for index, item in enumerate(items)
    )


def _mounts(raw: Any, location: str, source: str | Path) -> tuple[str, ...]:
    items = _array(raw, location, source)
    if not items:
        _fail(source, location, "mounts must name at least one destination")
    mounts: list[str] = []
    for index, item in enumerate(items):
        path = _absolute(item, f"{location}[{index}]", source)
        if path in mounts:
            _fail(source, f"{location}[{index}]", f"duplicate mount {path!r}")
        mounts.append(path)
    return tuple(mounts)


def check_container(desired: ContainerDesired, source: str | Path = "workload") -> None:
    if not WORKLOAD.fullmatch(desired.mode):
        _fail(source, "mode", f"mode {desired.mode!r} is not a valid lower-case id")
    if not CONTAINER_NAME.fullmatch(desired.container):
        _fail(source, "container", f"container {desired.container!r} is not a valid container name")
    if not 1 <= desired.port <= 65535:
        _fail(source, "port", "port must be a TCP port")
    if desired.install_root == desired.staging_root:
        _fail(source, "staging_root", "staging root must differ from the install root")
    _absolute(desired.install_root, "install_root", source, below=True)
    _absolute(desired.staging_root, "staging_root", source, below=True)
    for mount in desired.mounts:
        _absolute(mount, "mounts", source)


def _reads_release_tree(root: str, content: str) -> bool:
    return re.search(re.escape(root.rstrip("/")) + r"/current(?![A-Za-z0-9._-])", content) is not None


def check_desired(desired: Desired, source: str | Path = "workload") -> None:
    root = desired.root
    if not root.startswith("/") or "//" in root:
        _fail(source, "root", "root must be an absolute path without empty components")
    parts = [part for part in root.split("/") if part]
    if any(part in {".", ".."} for part in parts):
        _fail(source, "root", "root must not contain dot components")
    if len(parts) < 2:
        _fail(source, "root", "root must name a workload directory below a base")
    for service in desired.services:
        if not SERVICE.fullmatch(service):
            _fail(source, "services", f"service {service!r} is not a valid service name")
    for entry in desired.config:
        if not entry.path.startswith("/"):
            _fail(source, "config.path", f"config {entry.path!r} must be absolute")
        if any(part in {".", ".."} for part in entry.path.split("/")):
            _fail(source, "config.path", f"config {entry.path!r} contains an empty or parent component")
        inside = entry.path == root or entry.path.startswith(root.rstrip("/") + "/")
        if inside:
            _fail(source, "config.path", f"config {entry.path!r} must live outside the release root")
        if not MODE.fullmatch(entry.mode):
            _fail(source, "config.mode", f"config {entry.path!r} needs a four-digit octal mode")
        if not desired.restart_on_release and _reads_release_tree(root, entry.content):
            _fail(
                source,
                "restart_on_release",
                f"config {entry.path!r} runs from {root.rstrip('/')}/current, so a release change must restart "
                "its services; remove restart_on_release = false",
            )
    if desired.retain < 1:
        _fail(source, "retain", "retain must keep at least the current release")
    if desired.restart is not None:
        if "{service}" not in desired.restart.command:
            _fail(source, "restart.command", "restart command must contain {service}")
        if not 1 <= desired.restart.timeout <= RESTART_TIMEOUT_MAX:
            _fail(source, "restart.timeout", f"restart timeout must be 1 to {RESTART_TIMEOUT_MAX} seconds")


def _workload_probe(
    raw: Any, location: str, source: str | Path, *, placeholders: set[str] | None = None
) -> Probe:
    table = _table(raw, location, source)
    _known(table, WORKLOAD_PROBE_KEYS, location, source)
    for key in WORKLOAD_PROBE_KEYS - {"release_field"}:
        _required(table, key, location, source)
    command = _text(table["command"], f"{location}.command", source)
    if placeholders is not None:
        command = _placeholders(command, placeholders, f"{location}.command", source)
    expect = _text(table["expect"], f"{location}.expect", source)
    timeout = _integer(table["timeout"], f"{location}.timeout", source, minimum=1)
    release_field = table.get("release_field")
    if release_field is not None:
        release_field = _text(release_field, f"{location}.release_field", source)
        if not JSON_KEY.fullmatch(release_field):
            _fail(source, f"{location}.release_field", "release field must be a JSON key")
    return Probe(command=command, expect=expect, timeout=timeout, release_field=release_field)


def _workload_config(raw: Any, location: str, source: str | Path) -> ConfigFile:
    table = _table(raw, location, source)
    _known(table, WORKLOAD_CONFIG_KEYS, location, source)
    for key in WORKLOAD_CONFIG_KEYS:
        _required(table, key, location, source)
    path = _text(table["path"], f"{location}.path", source)
    if not path.startswith("/"):
        _fail(source, f"{location}.path", "config path must be absolute")
    mode = _text(table["mode"], f"{location}.mode", source)
    if not MODE.fullmatch(mode):
        _fail(source, f"{location}.mode", "expected a four-digit octal mode")
    content = table["content"]
    if not isinstance(content, str):
        _fail(source, f"{location}.content", "expected a string")
    return ConfigFile(path=path, content=content, mode=mode)


def _backup(raw: Any, location: str, source: str | Path) -> Backup | None:
    if raw is None:
        return None
    table = _table(raw, location, source)
    _known(table, BACKUP_KEYS | BACKUP_OPTIONAL_KEYS, location, source)
    for key in BACKUP_KEYS:
        _required(table, key, location, source)
    path = _text(table["path"], f"{location}.path", source)
    if not path.startswith("/") or "'" in path or any(part in {"", ".", ".."} for part in path[1:].split("/")):
        _fail(source, f"{location}.path", "expected an absolute path without quotes or empty, current or parent components")
    return Backup(
        path=path,
        export=_text(table["export"], f"{location}.export", source),
        restore=_text(table["restore"], f"{location}.restore", source),
        timeout=_integer(table["timeout"], f"{location}.timeout", source, minimum=1),
        settle=_text(table["settle"], f"{location}.settle", source) if "settle" in table else None,
    )

def _restart(raw: Any, location: str, source: str | Path) -> Restart | None:
    if raw is None:
        return None
    table = _table(raw, location, source)
    _known(table, RESTART_KEYS, location, source)
    for key in RESTART_KEYS:
        _required(table, key, location, source)
    command = _placeholders(_text(table["command"], f"{location}.command", source), {"service"}, f"{location}.command", source)
    if "{service}" not in command:
        _fail(source, f"{location}.command", "restart command must contain {service}")
    timeout = _integer(table["timeout"], f"{location}.timeout", source, minimum=1)
    if timeout > RESTART_TIMEOUT_MAX:
        _fail(source, f"{location}.timeout", f"expected an integer of at most {RESTART_TIMEOUT_MAX}")
    return Restart(command=command, timeout=timeout)


def _account(raw: Any, location: str, source: str | Path) -> Account | None:
    if raw is None:
        return None
    table = _table(raw, location, source)
    _known(table, ACCOUNT_KEYS, location, source)
    name = _text(_required(table, "name", location, source), f"{location}.name", source)
    if not ACCOUNT.fullmatch(name):
        _fail(source, f"{location}.name", "expected a lower-case account name of at most 32 characters")
    home = _absolute(_required(table, "home", location, source), f"{location}.home", source)
    if not SAFE_PATH.fullmatch(home):
        _fail(source, f"{location}.home", "expected letters, digits, '.', '_', '-' and '/' only")
    return Account(name=name, home=home)


def _secrets(raw: Any, location: str, source: str | Path) -> tuple[SecretFile, ...]:
    if raw is None:
        return ()
    secrets: list[SecretFile] = []
    for index, item in enumerate(_array(raw, location, source)):
        where = f"{location}[{index}]"
        table = _table(item, where, source)
        _known(table, SECRET_KEYS, where, source)
        path = _absolute(_required(table, "path", where, source), f"{where}.path", source, below=True)
        if not SAFE_PATH.fullmatch(path):
            _fail(source, f"{where}.path", "expected letters, digits, '.', '_', '-' and '/' only")
        owner = _text(_required(table, "owner", where, source), f"{where}.owner", source)
        user, _, group = owner.partition(":")
        if not (ACCOUNT.fullmatch(user) and ACCOUNT.fullmatch(group)):
            _fail(source, f"{where}.owner", "expected USER:GROUP")
        mode = _text(_required(table, "mode", where, source), f"{where}.mode", source)
        if not MODE.fullmatch(mode) or int(mode, 8) & 0o007:
            _fail(source, f"{where}.mode", "expected a four-digit octal mode with no access for others")
        secrets.append(SecretFile(path=path, owner=owner, mode=mode))
    if len({secret.path for secret in secrets}) != len(secrets):
        _fail(source, location, "each secret path appears once")
    return tuple(secrets)


def _selected(raw: Any, location: str, source: str | Path) -> Selected | None:
    if raw is None:
        return None
    table = _table(raw, location, source)
    _known(table, SELECTED_KEYS, location, source)
    release = _text(_required(table, "release", location, source), f"{location}.release", source)
    digest = _text(_required(table, "sha256", location, source), f"{location}.sha256", source)
    descriptor = _text(_required(table, "descriptor", location, source), f"{location}.descriptor", source)
    if not RELEASE.fullmatch(release):
        _fail(source, f"{location}.release", "expected a 12-hex release")
    if not SHA256.fullmatch(digest):
        _fail(source, f"{location}.sha256", "expected the archive's 64-hex digest")
    if not SHA256.fullmatch(descriptor):
        _fail(source, f"{location}.descriptor", "expected the 64-hex digest of artifact.json")
    return Selected(release=release, sha256=digest, descriptor=descriptor)


def _marker_service(raw: Any, location: str, source: str | Path) -> str | None:
    if raw is None:
        return None
    table = _table(raw, location, source)
    _known(table, MARKER_KEYS, location, source)
    service = _text(_required(table, "service", location, source), f"{location}.service", source)
    if not WORKLOAD.fullmatch(service):
        _fail(source, f"{location}.service", "expected a lower-case Stats service name")
    return service


def _workload_document(root: Path, name: str) -> tuple[Path, dict[str, Any]]:
    path = root / "inventory" / "workloads" / f"{name}.toml"
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        _fail(path, "file", "missing")
    except UnicodeDecodeError:
        _fail(path, "file", "not UTF-8")
    except OSError as error:
        _fail(path, "file", error.strerror or str(error))
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as error:
        _fail(path, "document", f"invalid TOML: {error}")
    document = _table(data, "document", path)
    _known(document, WORKLOAD_KEYS, "document", path)
    for key in WORKLOAD_KEYS:
        _required(document, key, "document", path)
    if document["schema"] != SCHEMA:
        _fail(path, "schema", f"unsupported schema {document['schema']!r}")
    workload = _text(document["workload"], "workload", path)
    if workload != name:
        _fail(path, "workload", f"workload {workload!r} does not match file {name!r}")
    return path, document


def workload_environments(root: Path, name: str) -> tuple[str, ...]:
    path, document = _workload_document(root, name)
    environments = _array(document["environments"], "environments", path)
    return tuple(str(raw.get("name")) for raw in environments if isinstance(raw, dict))


def load_workload(root: Path, name: str, environment: str, inventory: Inventory) -> Desired | ContainerDesired:
    path, document = _workload_document(root, name)
    workload = name
    environments = _array(document["environments"], "environments", path)
    matches = [raw for raw in environments if isinstance(raw, dict) and raw.get("name") == environment]
    if len(matches) != 1:
        _fail(path, "environments", f"expected exactly one {environment!r} environment")
    record = matches[0]
    location = "environments"
    kind = _text(_required(record, "kind", location, path), f"{location}.kind", path)
    if kind == NATIVE:
        allowed = WORKLOAD_ENV_NATIVE_KEYS
        required = WORKLOAD_ENV_NATIVE_KEYS
    elif kind == CONTAINER:
        allowed = WORKLOAD_ENV_CONTAINER_KEYS
        required = WORKLOAD_ENV_CONTAINER_KEYS
    else:
        _fail(path, f"{location}.kind", f"expected {NATIVE!r} or {CONTAINER!r}")
    _known(record, allowed, location, path)
    for key in required - WORKLOAD_ENV_OPTIONAL_KEYS:
        _required(record, key, location, path)
    selected = _selected(record.get("artifact"), f"{location}.artifact", path)
    marker_service = _marker_service(record.get("marker"), f"{location}.marker", path)
    backup = _backup(record.get("backup"), f"{location}.backup", path)
    target = resolve_target(
        workload,
        _text(record["name"], f"{location}.name", path),
        _text(record["host"], f"{location}.host", path),
        _boolean(record["disposable"], f"{location}.disposable", path),
        inventory,
        path,
    )
    if kind == NATIVE:
        probe = _workload_probe(record["probe"], f"{location}.probe", path)
        services = tuple(
            _text(item, f"{location}.services[{index}]", path)
            for index, item in enumerate(_array(record["services"], f"{location}.services", path))
        )
        config = tuple(
            _workload_config(item, f"{location}.config[{index}]", path)
            for index, item in enumerate(_array(record["config"], f"{location}.config", path))
        )
        desired = Desired(
            target=target,
            root=_text(record["root"], f"{location}.root", path),
            services=services,
            config=config,
            probe=probe,
            retain=_integer(record["retain"], f"{location}.retain", path, minimum=1),
            selected=selected,
            marker_service=marker_service,
            backup=backup,
            restart=_restart(record.get("restart"), f"{location}.restart", path),
            restart_on_release=_boolean(record.get("restart_on_release", True), f"{location}.restart_on_release", path),
            account=_account(record.get("account"), f"{location}.account", path),
            secrets=_secrets(record.get("secret"), f"{location}.secret", path),
        )
        configured = {entry.path for entry in config}
        for index, secret in enumerate(desired.secrets):
            if secret.path in configured:
                _fail(path, f"{location}.secret[{index}].path", "a secret cannot also be a rendered config file")
        check_desired(desired, path)
        return desired
    port = _integer(record["port"], f"{location}.port", path, minimum=1)
    health_host = _text(record["health_host"], f"{location}.health_host", path)
    probe = _workload_probe(
        record["probe"], f"{location}.probe", path, placeholders=PROBE_VALUES
    )
    probe = Probe(
        command=probe.command.replace("{port}", str(port)).replace("{health_host}", health_host),
        expect=probe.expect,
        timeout=probe.timeout,
        release_field=probe.release_field,
    )
    desired = ContainerDesired(
        target=target,
        mode=_text(record["mode"], f"{location}.mode", path),
        container=_text(record["container"], f"{location}.container", path),
        port=port,
        health_host=health_host,
        install_root=_absolute(record["install_root"], f"{location}.install_root", path, below=True),
        staging_root=_absolute(record["staging_root"], f"{location}.staging_root", path, below=True),
        activator=_activator(record["activator"], f"{location}.activator", path),
        mounts=_mounts(record["mounts"], f"{location}.mounts", path),
        probe=probe,
        selected=selected,
        marker_service=marker_service,
        backup=backup,
    )
    check_container(desired, path)
    return desired


def verify_archive(descriptor: Descriptor, digest: str, nbytes: int) -> None:
    if digest != descriptor.archive_sha256:
        _fail(descriptor.descriptor_path, "archive.sha256", "archive digest does not match the descriptor")
    if nbytes != descriptor.archive_bytes:
        _fail(descriptor.descriptor_path, "archive.bytes", "archive size does not match the descriptor")



def read_toml_target(path: str | Path, inventory: Inventory) -> Target:
    target_path = Path(path)
    try:
        text = target_path.read_text(encoding="utf-8")
    except FileNotFoundError:
        _fail(target_path, "file", "missing")
    except UnicodeDecodeError:
        _fail(target_path, "file", "not UTF-8")
    except OSError as error:
        _fail(target_path, "file", error.strerror or str(error))
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as error:
        _fail(target_path, "document", f"invalid TOML: {error}")
    return load_target(data, inventory, target_path)
