from __future__ import annotations

import json
import re
import tomllib
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .identity import freshness_errors
from .inventory import Inventory
from .ownership import tree_sha256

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
MODE = re.compile(r"^[0-7]{4}$")
VARIABLE = re.compile(r"^[A-Z][A-Z0-9_]*$")
SECRET_NAME = re.compile(r"(?:^|_)(?:SECRET|TOKEN|PASSWORD|CREDENTIAL|PRIVATE_KEY)(?:_|$)")
IMAGE = re.compile(r"^[a-z0-9]+(?:[._/-][a-z0-9]+)*@sha256:[0-9a-f]{64}$")

TARGET_KEYS = {"workload", "environment", "host", "disposable"}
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
        mode = next(item.mode for item in files if item.path == executable)
        if int(mode, 8) & 0o100 == 0:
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


def verify_archive(descriptor: Descriptor, digest: str, nbytes: int) -> None:
    if digest != descriptor.archive_sha256:
        _fail(descriptor.descriptor_path, "archive.sha256", "archive digest does not match the descriptor")
    if nbytes != descriptor.archive_bytes:
        _fail(descriptor.descriptor_path, "archive.bytes", "archive size does not match the descriptor")


def observation_errors(observed_at: str, now: datetime, max_age: int) -> tuple[str, ...]:
    document = {"observed_at": observed_at}
    if now.tzinfo is None:
        now = now.replace(tzinfo=timezone.utc)
    return freshness_errors(document, now, max_age)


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
