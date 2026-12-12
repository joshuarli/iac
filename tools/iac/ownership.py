from __future__ import annotations

import hashlib
import io
import json
import os
import re
import secrets
import shlex
import tarfile
import tomllib
from dataclasses import dataclass, replace
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .inventory import Host, Inventory, toml_error
from .plan import atomic_json
from .transport import Transport, TransportError

SCHEMA = 1
DISPOSABLE_MODE = "iac-preview"
PRODUCTION_MODES = {"production", "preview", "wine"}
REQUIRED_RELEASE_FILES = ("activate.mjs", "serve-config.mjs", "wrangler.json", "workerd")
WORKER_PREFIX = "worker"
CONTAINER_USER = "65532:65532"
CA_PATH = "/etc/ssl/certs/ca-certificates.crt"
HEALTH_TIMEOUT_S = 300
DEPLOY_TIMEOUT_S = 600

SHA256 = re.compile(r"^[0-9a-f]{64}$")
REVISION = re.compile(r"^[0-9a-f]{40}$")
RELEASE = re.compile(r"^[0-9a-f]{12}$")
MODE = re.compile(r"^[0-7]{4}$")
VARIABLE = re.compile(r"^[A-Z][A-Z0-9_]*$")
SECRET_NAME = re.compile(r"(?:^|_)(?:SECRET|TOKEN|PASSWORD|CREDENTIAL|PRIVATE_KEY)(?:_|$)")
DISPOSABLE_ROOT = re.compile(r"^/home/[a-z][a-z0-9_-]*/\.work/[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*$")
STAGING_ROOT = re.compile(r"^/home/[a-z][a-z0-9_-]*/\.cache/[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*$")
HOSTNAME = re.compile(
    r"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*$"
)

DEPLOYMENT_KEYS = {
    "id",
    "scope",
    "host",
    "mode",
    "container",
    "port",
    "installed_root",
    "staging_root",
    "worker_name",
    "health_host",
    "image",
    "user",
    "disposable",
}
FILE_KEYS = {"path", "mode", "sha256", "bytes"}
ARTIFACT_KEYS = {"path", "sha256", "bytes"}
ENVIRONMENT_KEYS = {"vars", "secrets"}
DESCRIPTOR_KEYS = {
    "schema",
    "scope",
    "mode",
    "host",
    "container",
    "port",
    "root",
    "source_revision",
    "release",
    "artifact",
    "tree_sha256",
    "files",
    "worker_prefix",
    "activator_sha256",
    "descriptor_sha256",
    "runtime_sha256",
    "environment",
    "built_at",
}


class OwnershipError(Exception):
    def __init__(self, source: str | Path, location: str, message: str) -> None:
        self.source = str(source)
        self.location = location
        self.message = message
        super().__init__(f"{self.source}: {location}: {message}")


class DeploymentFailed(Exception):
    def __init__(self, receipt: "Receipt") -> None:
        self.receipt = receipt
        detail = "; ".join(receipt.errors) or "no verification evidence"
        super().__init__(f"{receipt.scope}: deployment {receipt.result}: {detail}")


def _fail(source: str | Path, location: str, message: str) -> None:
    raise OwnershipError(source, location, message)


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
class Deployment:
    id: str
    scope: str
    host: str
    mode: str
    container: str
    port: int
    installed_root: str
    staging_root: str
    worker_name: str
    health_host: str
    image: str
    user: str
    disposable: bool

    def to_json(self) -> dict[str, Any]:
        return {
            "id": self.id,
            "scope": self.scope,
            "host": self.host,
            "mode": self.mode,
            "container": self.container,
            "port": self.port,
            "installed_root": self.installed_root,
            "staging_root": self.staging_root,
            "worker_name": self.worker_name,
            "health_host": self.health_host,
            "image": self.image,
            "user": self.user,
            "disposable": self.disposable,
        }

    @property
    def release_root(self) -> str:
        return f"{self.installed_root}/releases"

    @property
    def config_root(self) -> str:
        return f"{self.installed_root}/config/{self.mode}"

    @property
    def state_root(self) -> str:
        return f"{self.installed_root}/state"

    def release_label(self, release: str) -> str:
        return f"{self.mode}-{release}"

    def release_path(self, release: str) -> str:
        return f"{self.release_root}/{self.release_label(release)}"

    def config_path(self, release: str) -> str:
        return f"{self.config_root}/wrangler-{release}.json"


@dataclass(frozen=True)
class ArtifactFile:
    path: str
    mode: str
    sha256: str
    bytes: int


@dataclass(frozen=True)
class Artifact:
    descriptor_path: Path
    archive_path: Path
    archive_relative: str
    scope: str
    mode: str
    host: str
    container: str
    port: int
    root: str
    source_revision: str
    release: str
    sha256: str
    bytes: int
    tree_sha256: str
    files: tuple[ArtifactFile, ...]
    worker_prefix: str
    activator_sha256: str
    descriptor_sha256: str
    runtime_sha256: str
    research_host: str
    worker_name: str
    main: str
    built_at: str

    def to_json(self) -> dict[str, Any]:
        return {
            "path": self.archive_relative,
            "sha256": self.sha256,
            "bytes": self.bytes,
            "tree_sha256": self.tree_sha256,
        }


def _deployment(source: Path, location: str, raw: Any, inventory: Inventory) -> Deployment:
    record = _table(raw, location, source)
    _known(record, DEPLOYMENT_KEYS, location, source)
    for key in DEPLOYMENT_KEYS:
        _required(record, key, location, source)
    ident = _text(record["id"], f"{location}.id", source)
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*", ident):
        _fail(source, f"{location}.id", "deployment id must be scope/name")
    scope = _text(record["scope"], f"{location}.scope", source)
    host = _text(record["host"], f"{location}.host", source)
    mode = _text(record["mode"], f"{location}.mode", source)
    container = _text(record["container"], f"{location}.container", source)
    port = _integer(record["port"], f"{location}.port", source, minimum=1)
    if port > 65535:
        _fail(source, f"{location}.port", "expected a port between 1 and 65535")
    installed_root = _text(record["installed_root"], f"{location}.installed_root", source)
    staging_root = _text(record["staging_root"], f"{location}.staging_root", source)
    worker_name = _text(record["worker_name"], f"{location}.worker_name", source)
    health_host = _text(record["health_host"], f"{location}.health_host", source)
    image = _text(record["image"], f"{location}.image", source)
    user = _text(record["user"], f"{location}.user", source)
    disposable = _boolean(record["disposable"], f"{location}.disposable", source)

    if not ident.startswith(f"{scope}/"):
        _fail(source, f"{location}.id", f"deployment id must start with {scope!r}")
    if scope not in inventory.scopes:
        _fail(source, f"{location}.scope", f"unknown scope {scope!r}")
    if host not in inventory.hosts:
        _fail(source, f"{location}.host", f"unknown host {host!r}")
    if host not in inventory.scopes[scope].hosts:
        _fail(source, f"{location}.host", f"host {host!r} is not in scope {scope!r}")
    if not inventory.hosts[host].managed:
        _fail(source, f"{location}.host", f"host {host!r} is not managed")
    if not disposable:
        _fail(source, f"{location}.disposable", "a deployment target must be explicitly disposable")
    if mode in PRODUCTION_MODES:
        _fail(source, f"{location}.mode", f"{mode!r} is a production mode")
    if mode != DISPOSABLE_MODE:
        _fail(source, f"{location}.mode", f"only {DISPOSABLE_MODE!r} is accepted")
    if not DISPOSABLE_ROOT.fullmatch(installed_root):
        _fail(source, f"{location}.installed_root", "expected an absolute path under /home/<user>/.work")
    if not STAGING_ROOT.fullmatch(staging_root):
        _fail(source, f"{location}.staging_root", "expected an absolute path under /home/<user>/.cache")
    if installed_root.split("/")[2] != staging_root.split("/")[2]:
        _fail(source, f"{location}.staging_root", "staging and installed roots must share one home directory")
    if installed_root == staging_root:
        _fail(source, f"{location}.staging_root", "staging root must differ from the installed root")
    protected = {resource.name for resource in inventory.resources.values() if resource.apply}
    if container in protected:
        _fail(source, f"{location}.container", f"{container!r} is an inventory resource with apply = true")
    if user != CONTAINER_USER:
        _fail(source, f"{location}.user", f"expected {CONTAINER_USER!r}")
    if not re.fullmatch(r"[a-z][a-z0-9.-]*", health_host):
        _fail(source, f"{location}.health_host", "expected a host name")

    return Deployment(
        id=ident,
        scope=scope,
        host=host,
        mode=mode,
        container=container,
        port=port,
        installed_root=installed_root.rstrip("/"),
        staging_root=staging_root.rstrip("/"),
        worker_name=worker_name,
        health_host=health_host,
        image=image,
        user=user,
        disposable=disposable,
    )


def load_deployments(root: Path, inventory: Inventory) -> dict[str, Deployment]:
    directory = root / "inventory" / "deployments"
    if not directory.is_dir():
        return {}
    deployments: dict[str, Deployment] = {}
    for path in sorted(directory.glob("*.toml")):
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
            location, detail = toml_error(error)
            _fail(path, location, detail)
        document = _table(data, "document", path)
        _known(document, {"schema", "deployments"}, "document", path)
        schema = _required(document, "schema", "document", path)
        if schema != SCHEMA:
            _fail(path, "schema", f"unsupported schema {schema!r}")
        records = _array(_required(document, "deployments", "document", path), "deployments", path)
        for index, raw in enumerate(records):
            deployment = _deployment(path, f"deployments[{index}]", raw, inventory)
            if deployment.id in deployments:
                _fail(path, f"deployments[{index}].id", f"duplicate deployment {deployment.id!r}")
            deployments[deployment.id] = deployment
    return deployments


def load_deployment(root: Path, inventory: Inventory, deployment_id: str) -> Deployment:
    deployments = load_deployments(root, inventory)
    if deployment_id not in deployments:
        raise OwnershipError(root / "inventory" / "deployments", "id", f"unknown deployment {deployment_id!r}")
    return deployments[deployment_id]


def refusal_errors(deployment: Deployment, inventory: Inventory) -> tuple[str, ...]:
    errors: list[str] = []
    scope = inventory.scopes.get(deployment.scope)
    host = inventory.hosts.get(deployment.host)
    if scope is None:
        errors.append(f"{deployment.scope}: unknown scope")
    elif deployment.host not in scope.hosts:
        errors.append(f"{deployment.host}: host is not in scope {deployment.scope!r}")
    if host is None:
        errors.append(f"{deployment.host}: unknown host")
    elif not host.managed:
        errors.append(f"{deployment.host}: host is not managed")
    if deployment.disposable is not True:
        errors.append(f"{deployment.id}: target is not explicitly disposable")
    if deployment.mode in PRODUCTION_MODES or deployment.mode != DISPOSABLE_MODE:
        errors.append(f"{deployment.id}: mode {deployment.mode!r} is not a disposable mode")
    if not DISPOSABLE_ROOT.fullmatch(deployment.installed_root):
        errors.append(f"{deployment.id}: installed root {deployment.installed_root!r} is not under .work")
    if not STAGING_ROOT.fullmatch(deployment.staging_root):
        errors.append(f"{deployment.id}: staging root {deployment.staging_root!r} is not under .cache")
    protected = {resource.name for resource in inventory.resources.values() if resource.apply}
    if deployment.container in protected:
        errors.append(f"{deployment.id}: container {deployment.container!r} is an apply resource")
    if not deployment.container:
        errors.append(f"{deployment.id}: container is empty")
    if not 1 <= deployment.port <= 65535:
        errors.append(f"{deployment.id}: port {deployment.port!r} is not a TCP port")
    return tuple(errors)


def _descriptor_document(path: Path) -> dict[str, Any]:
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


def load_artifact(descriptor_path: Path, deployment: Deployment) -> Artifact:
    path = Path(descriptor_path)
    document = _descriptor_document(path)
    _known(document, DESCRIPTOR_KEYS, "document", path)
    for key in DESCRIPTOR_KEYS:
        _required(document, key, "document", path)
    if document["schema"] != SCHEMA:
        _fail(path, "schema", f"unsupported schema {document['schema']!r}")

    scope = _text(document["scope"], "scope", path)
    mode = _text(document["mode"], "mode", path)
    host = _text(document["host"], "host", path)
    container = _text(document["container"], "container", path)
    port = _integer(document["port"], "port", path, minimum=1)
    root = _text(document["root"], "root", path)
    source_revision = _text(document["source_revision"], "source_revision", path)
    if not REVISION.fullmatch(source_revision):
        _fail(path, "source_revision", "expected a 40-hex revision")
    release = _text(document["release"], "release", path)
    if not RELEASE.fullmatch(release):
        _fail(path, "release", "expected a 12-hex release")
    if source_revision[:12] != release:
        _fail(path, "release", "release must be the source revision prefix")

    artifact = _table(document["artifact"], "artifact", path)
    _known(artifact, ARTIFACT_KEYS, "artifact", path)
    for key in ARTIFACT_KEYS:
        _required(artifact, key, "artifact", path)
    archive_relative = _relative_path(artifact["path"], "artifact.path", path)
    archive_sha256 = _text(artifact["sha256"], "artifact.sha256", path)
    if not SHA256.fullmatch(archive_sha256):
        _fail(path, "artifact.sha256", "expected a 64-hex digest")
    archive_bytes = _integer(artifact["bytes"], "artifact.bytes", path, minimum=1)

    tree_sha256 = _text(document["tree_sha256"], "tree_sha256", path)
    if not SHA256.fullmatch(tree_sha256):
        _fail(path, "tree_sha256", "expected a 64-hex digest")
    activator_sha256 = _text(document["activator_sha256"], "activator_sha256", path)
    descriptor_sha256 = _text(document["descriptor_sha256"], "descriptor_sha256", path)
    runtime_sha256 = _text(document["runtime_sha256"], "runtime_sha256", path)
    for key, digest in (
        ("activator_sha256", activator_sha256),
        ("descriptor_sha256", descriptor_sha256),
        ("runtime_sha256", runtime_sha256),
    ):
        if not SHA256.fullmatch(digest):
            _fail(path, key, "expected a 64-hex digest")

    files: list[ArtifactFile] = []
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
            ArtifactFile(
                path=file_path,
                mode=file_mode,
                sha256=file_digest,
                bytes=_integer(entry["bytes"], f"{location}.bytes", path),
            )
        )
    if not files:
        _fail(path, "files", "at least one file is required")

    declared_prefix = _text(document["worker_prefix"], "worker_prefix", path)
    worker_prefix = declared_prefix.rstrip("/")
    if worker_prefix != WORKER_PREFIX:
        _fail(path, "worker_prefix", f"expected {WORKER_PREFIX!r}")
    for required in REQUIRED_RELEASE_FILES:
        if required not in seen:
            _fail(path, "files", f"missing required file {required!r}")
    if not any(item.path.startswith(f"{worker_prefix}/") for item in files):
        _fail(path, "worker_prefix", "no file is under the worker prefix")

    environment = _table(document["environment"], "environment", path)
    _known(environment, ENVIRONMENT_KEYS, "environment", path)
    for key in ENVIRONMENT_KEYS:
        _required(environment, key, "environment", path)
    variables_raw = _table(environment["vars"], "environment.vars", path)
    variables: dict[str, str] = {}
    for name, value in variables_raw.items():
        if not isinstance(name, str) or not VARIABLE.fullmatch(name):
            _fail(path, f"environment.vars.{name}", "expected an upper-case variable name")
        if not isinstance(value, str):
            _fail(path, f"environment.vars.{name}", "expected a string")
        variables[name] = value
    secrets_raw = _array(environment["secrets"], "environment.secrets", path)
    secrets: list[str] = []
    for index, value in enumerate(secrets_raw):
        name = _text(value, f"environment.secrets[{index}]", path)
        if name in secrets:
            _fail(path, f"environment.secrets[{index}]", f"duplicate secret name {name!r}")
        if name not in {"GATEWAY_SECRET", "OPERATOR_BOOTSTRAP_SHA256"}:
            _fail(path, f"environment.secrets[{index}]", f"{name!r} is not a disposable secret name")
        if name in variables:
            _fail(path, f"environment.vars.{name}", "must not carry a secret value")
        secrets.append(name)
    if not secrets:
        _fail(path, "environment.secrets", "at least one secret name is required")
    for name in variables:
        if SECRET_NAME.search(name):
            _fail(path, f"environment.vars.{name}", "must not carry a secret value")
    for name, expected in (
        ("RUNTIME", "workerd"),
        ("ENVIRONMENT", "preview"),
        ("SPACE_NAME", "iac-preview"),
        ("RELEASE", release),
        ("HQ_HOST", deployment.health_host),
    ):
        if variables.get(name) != expected:
            _fail(path, f"environment.vars.{name}", f"expected {expected!r}")
    for name in ("RESEARCH_HOST", "HQ_ADMIN_HOST"):
        if name not in variables:
            _fail(path, f"environment.vars.{name}", "missing required field")
    research_host = variables["RESEARCH_HOST"]
    if not HOSTNAME.fullmatch(research_host):
        _fail(path, "environment.vars.RESEARCH_HOST", "expected a host name")

    built_at = _text(document["built_at"], "built_at", path)
    try:
        datetime.fromisoformat(built_at.replace("Z", "+00:00"))
    except ValueError:
        _fail(path, "built_at", "expected an ISO timestamp")

    for key, expected in (
        ("scope", deployment.scope),
        ("mode", deployment.mode),
        ("host", deployment.host),
        ("container", deployment.container),
        ("port", deployment.port),
        ("root", deployment.installed_root),
    ):
        actual = document[key]
        if actual != expected:
            _fail(path, key, f"{actual!r} does not match the deployment target {expected!r}")

    archive_path = path.parent / archive_relative
    return Artifact(
        descriptor_path=path,
        archive_path=archive_path,
        archive_relative=archive_relative,
        scope=scope,
        mode=mode,
        host=host,
        container=container,
        port=port,
        root=root,
        source_revision=source_revision,
        release=release,
        sha256=archive_sha256,
        bytes=archive_bytes,
        tree_sha256=tree_sha256,
        files=tuple(files),
        worker_prefix=worker_prefix,
        activator_sha256=activator_sha256,
        descriptor_sha256=descriptor_sha256,
        runtime_sha256=runtime_sha256,
        research_host=research_host,
        worker_name=deployment.worker_name,
        main="",
        built_at=built_at,
    )


def tree_sha256(files: tuple[ArtifactFile, ...]) -> str:
    lines = []
    for item in sorted(files, key=lambda item: item.path):
        link = getattr(item, "link", None)
        if link is not None:
            lines.append(f"l {link} {item.path}\n")
        else:
            lines.append(f"{item.mode} {item.bytes} {item.sha256} {item.path}\n")
    return hashlib.sha256("".join(lines).encode()).hexdigest()


def _normalized_member(name: str) -> str:
    text = name
    while text.startswith("./"):
        text = text[2:]
    return text


def verify_artifact(artifact: Artifact) -> Artifact:
    path = artifact.archive_path
    try:
        data = path.read_bytes()
    except FileNotFoundError:
        _fail(path, "file", "missing")
    except OSError as error:
        _fail(path, "file", error.strerror or str(error))
    if len(data) != artifact.bytes:
        _fail(path, "bytes", f"observed {len(data)}, expected {artifact.bytes}")
    digest = hashlib.sha256(data).hexdigest()
    if digest != artifact.sha256:
        _fail(path, "sha256", f"observed {digest}, expected {artifact.sha256}")

    manifest = {item.path: item for item in artifact.files}
    observed: dict[str, bytes] = {}
    modes: dict[str, int] = {}
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            for member in archive.getmembers():
                name = _normalized_member(member.name)
                if member.isdir():
                    if name in {"", ".", "./"}:
                        continue
                    if any(part in {"", ".", ".."} for part in name.split("/")):
                        _fail(path, name, "unsafe directory path")
                    continue
                if member.issym() or member.islnk():
                    _fail(path, name, "links are not allowed")
                if not member.isfile():
                    _fail(path, name, "non-regular entry is not allowed")
                if not name or name.startswith("/") or any(part in {"", ".", ".."} for part in name.split("/")):
                    _fail(path, name or "<empty>", "unsafe member path")
                if name in observed:
                    _fail(path, name, "duplicate tar member")
                handle = archive.extractfile(member)
                if handle is None:
                    _fail(path, name, "unreadable tar member")
                observed[name] = handle.read()
                modes[name] = member.mode & 0o777
    except tarfile.TarError as error:
        _fail(path, "tar", str(error))

    extra = sorted(set(observed) - set(manifest))
    missing = sorted(set(manifest) - set(observed))
    if missing:
        _fail(path, missing[0], "manifest file is missing from the archive")
    if extra:
        _fail(path, extra[0], "archive member is not in the manifest")

    for name in sorted(manifest):
        entry = manifest[name]
        content = observed[name]
        if len(content) != entry.bytes:
            _fail(path, name, f"observed {len(content)} bytes, expected {entry.bytes}")
        observed_digest = hashlib.sha256(content).hexdigest()
        if observed_digest != entry.sha256:
            _fail(path, name, f"observed sha256 {observed_digest}, expected {entry.sha256}")
        observed_mode = f"{modes[name]:04o}"
        if observed_mode != entry.mode:
            _fail(path, name, f"observed mode {observed_mode}, expected {entry.mode}")

    observed_tree = tree_sha256(
        tuple(
            ArtifactFile(path=name, mode=f"{modes[name]:04o}", sha256=manifest[name].sha256, bytes=manifest[name].bytes)
            for name in manifest
        )
    )
    if observed_tree != artifact.tree_sha256:
        _fail(path, "tree_sha256", f"observed {observed_tree}, expected {artifact.tree_sha256}")

    for name, expected in (
        ("activate.mjs", artifact.activator_sha256),
        ("wrangler.json", artifact.descriptor_sha256),
        ("workerd", artifact.runtime_sha256),
    ):
        observed_digest = hashlib.sha256(observed[name]).hexdigest()
        if observed_digest != expected:
            _fail(path, name, f"observed sha256 {observed_digest}, expected {expected}")

    try:
        descriptor = json.loads(observed["wrangler.json"].decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        _fail(path, "wrangler.json", "not valid UTF-8 JSON")
    if not isinstance(descriptor, dict):
        _fail(path, "wrangler.json", "expected an object")
    worker_name = descriptor.get("name")
    if worker_name != artifact.worker_name:
        _fail(path, "wrangler.json.name", f"{worker_name!r} does not match the target {artifact.worker_name!r}")
    main = descriptor.get("main")
    if not isinstance(main, str) or not main:
        _fail(path, "wrangler.json.main", "expected a non-empty string")
    main_path = main[2:] if main.startswith("./") else main
    if main_path not in manifest or not main_path.startswith(f"{artifact.worker_prefix}/"):
        _fail(path, "wrangler.json.main", f"{main!r} is not a worker file in the manifest")
    variables = descriptor.get("vars")
    if not isinstance(variables, dict):
        _fail(path, "wrangler.json.vars", "expected an object")
    if variables.get("RELEASE") != artifact.release:
        _fail(path, "wrangler.json.vars.RELEASE", "does not match the artifact release")
    if variables.get("RUNTIME") != "workerd":
        _fail(path, "wrangler.json.vars.RUNTIME", "expected 'workerd'")
    if variables.get("SPACE_NAME") != "iac-preview":
        _fail(path, "wrangler.json.vars.SPACE_NAME", "expected 'iac-preview'")
    return replace(artifact, main=main_path)


def _installed_mode(mode: str) -> str:
    value = int(mode, 8)
    value |= 0o444
    if value & 0o111:
        value |= 0o111
    return f"{value:04o}"


def expected_worker_tree(artifact: Artifact) -> tuple[int, str]:
    prefix = f"{artifact.worker_prefix}/"
    worker = tuple(
        ArtifactFile(
            path=item.path,
            mode=_installed_mode(item.mode),
            sha256=item.sha256,
            bytes=item.bytes,
        )
        for item in artifact.files
        if item.path.startswith(prefix)
    )
    return len(worker), tree_sha256(worker)


INSPECT_SCRIPT = """set -eu
command -v docker >/dev/null 2>&1 || { printf 'docker is not installed\\n' >&2; exit 1; }
if docker inspect @CONTAINER@ >/dev/null 2>&1; then
  docker inspect @CONTAINER@
else
  printf 'null\\n'
fi
"""

CONFIG_SCRIPT = """python3 - @CONFIG@ <<'IAC_OWNERSHIP_CONFIG'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    document = json.load(stream)
values = document.get("vars") or {}
print(json.dumps({
    "name": document.get("name"),
    "release": values.get("RELEASE"),
    "runtime": values.get("RUNTIME"),
    "environment": values.get("ENVIRONMENT"),
    "space_name": values.get("SPACE_NAME"),
}, sort_keys=True))
IAC_OWNERSHIP_CONFIG
"""

ARCHIVE_DIGEST_SCRIPT = """set -eu
sha256sum @ARCHIVE@
wc -c < @ARCHIVE@
"""

TREE_SCRIPT = """set -eu
archive=@ARCHIVE@
stage=@STAGE@
test ! -e "$stage"
mkdir "$stage"
tar -xf "$archive" -C "$stage"
python3 - "$stage" <<'IAC_OWNERSHIP_TREE'
import hashlib
import json
import os
import stat
import sys

root = os.path.abspath(sys.argv[1])
paths = []
for directory, names, filenames in os.walk(root):
    for name in filenames:
        path = os.path.join(directory, name)
        if os.path.islink(path) or not os.path.isfile(path):
            raise SystemExit("a non-file entry was extracted")
        paths.append(path)
lines = []
digests = {}
for path in sorted(paths):
    with open(path, "rb") as stream:
        data = stream.read()
    relative = os.path.relpath(path, root).replace(os.sep, "/")
    mode = stat.S_IMODE(os.stat(path).st_mode)
    digest = hashlib.sha256(data).hexdigest()
    lines.append(f"{mode:04o} {len(data)} {digest} {relative}")
    if relative in ("activate.mjs", "serve-config.mjs", "wrangler.json", "workerd"):
        digests[relative] = digest
canonical = "".join(line + "\\n" for line in lines)
print(json.dumps({
    "files": len(lines),
    "tree_sha256": hashlib.sha256(canonical.encode()).hexdigest(),
    "digests": digests,
}, sort_keys=True))
IAC_OWNERSHIP_TREE
"""

INSTALLED_SCRIPT = """set -eu
python3 - @ROOT@ @CONFIG@ @CA@ <<'IAC_OWNERSHIP_INSTALLED'
import hashlib
import json
import os
import stat
import sys

release, config, ca = sys.argv[1:4]
worker = os.path.join(release, "worker")
lines = []
for directory, names, filenames in os.walk(worker):
    for name in filenames:
        path = os.path.join(directory, name)
        if os.path.islink(path) or not os.path.isfile(path):
            raise SystemExit("a non-file entry is installed in the worker directory")
        with open(path, "rb") as stream:
            data = stream.read()
        relative = os.path.relpath(path, worker).replace(os.sep, "/")
        mode = stat.S_IMODE(os.stat(path).st_mode)
        lines.append((relative, f"{mode:04o} {len(data)} {hashlib.sha256(data).hexdigest()} worker/{relative}"))
canonical = "".join(line + "\\n" for _, line in sorted(lines))
runtime = os.path.join(release, "workerd")
with open(runtime, "rb") as stream:
    runtime_data = stream.read()
with open(os.path.join(release, "wrangler.json"), "rb") as stream:
    placeholder = stream.read()
with open(config, "rb") as stream:
    config_data = stream.read()
with open(ca, "rb") as stream:
    ca_data = stream.read()
print(json.dumps({
    "worker_files": len(lines),
    "worker_tree_sha256": hashlib.sha256(canonical.encode()).hexdigest(),
    "runtime": {
        "sha256": hashlib.sha256(runtime_data).hexdigest(),
        "bytes": len(runtime_data),
        "mode": f"{stat.S_IMODE(os.stat(runtime).st_mode):04o}",
    },
    "release_wrangler_bytes": len(placeholder),
    "config_sha256": hashlib.sha256(config_data).hexdigest(),
    "ca_sha256": hashlib.sha256(ca_data).hexdigest(),
}, sort_keys=True))
IAC_OWNERSHIP_INSTALLED
"""

HEALTH_SCRIPT = """set -eu
attempt=0
while [ "$attempt" -lt 15 ]; do
  if body=$(curl -fsS --max-time 5 -H @HEADER@ @URL@ 2>/dev/null); then
    printf '%s\\n' "$body"
    exit 0
  fi
  attempt=$((attempt + 1))
  sleep 1
done
exit 1
"""


def _json_result(stdout: str, source: str, location: str) -> Any:
    try:
        return json.loads(stdout)
    except json.JSONDecodeError:
        _fail(source, location, "returned invalid JSON")


def _container_facts(document: Any, source: str) -> dict[str, Any]:
    if not isinstance(document, list) or len(document) != 1 or not isinstance(document[0], dict):
        _fail(source, "docker inspect", "returned an unexpected document")
    entry = document[0]
    config = entry.get("Config") if isinstance(entry.get("Config"), dict) else {}
    host_config = entry.get("HostConfig") if isinstance(entry.get("HostConfig"), dict) else {}
    state = entry.get("State") if isinstance(entry.get("State"), dict) else {}
    mounts = {}
    for item in entry.get("Mounts") or ():
        if isinstance(item, dict):
            mounts[str(item.get("Destination"))] = {
                "source": str(item.get("Source") or ""),
                "rw": bool(item.get("RW")),
            }
    ports = {}
    for key, value in (host_config.get("PortBindings") or {}).items():
        if isinstance(value, list):
            ports[str(key)] = [
                {"host_ip": str(item.get("HostIp")), "host_port": str(item.get("HostPort"))}
                for item in value
                if isinstance(item, dict)
            ]
    labels = config.get("Labels") if isinstance(config.get("Labels"), dict) else {}
    restart = host_config.get("RestartPolicy") if isinstance(host_config.get("RestartPolicy"), dict) else {}
    return {
        "name": str(entry.get("Name") or "").lstrip("/"),
        "image": config.get("Image"),
        "user": config.get("User"),
        "running": bool(state.get("Running")),
        "state": state.get("Status"),
        "started_at": state.get("StartedAt"),
        "restart": restart.get("Name"),
        "mounts": mounts,
        "ports": ports,
        "release_label": labels.get("discover.release"),
    }


def _container(host: Host, transport: Transport, deployment: Deployment) -> dict[str, Any] | None:
    script = INSPECT_SCRIPT.replace("@CONTAINER@", shlex.quote(deployment.container))
    result = transport.run(host, script)
    text = result.stdout.strip()
    if text == "null":
        return None
    return _container_facts(_json_result(text, deployment.container, "docker inspect"), deployment.container)


def _config_summary(host: Host, transport: Transport, path: str) -> dict[str, Any]:
    result = transport.run(host, CONFIG_SCRIPT.replace("@CONFIG@", shlex.quote(path)))
    document = _json_result(result.stdout.strip(), path, "config")
    if not isinstance(document, dict):
        _fail(path, "config", "expected an object")
    return document


def _before(host: Host, transport: Transport, deployment: Deployment) -> dict[str, Any]:
    container = _container(host, transport, deployment)
    if container is None:
        return {"present": False}
    config = container["mounts"].get("/app/wrangler.json", {}).get("source")
    if not config:
        _fail(deployment.container, "mounts", "the running container has no /app/wrangler.json mount")
    summary = _config_summary(host, transport, config)
    return {
        "present": True,
        "name": container["name"],
        "image": container["image"],
        "user": container["user"],
        "running": container["running"],
        "state": container["state"],
        "started_at": container["started_at"],
        "release": summary.get("release"),
        "config": config,
    }


def _check_before(before: dict[str, Any], deployment: Deployment) -> tuple[str, ...]:
    if not before["present"]:
        return ()
    errors = []
    if before["image"] != deployment.image:
        errors.append(f"{deployment.container}: image {before['image']!r} is not the pinned image")
    if before["user"] != deployment.user:
        errors.append(f"{deployment.container}: user {before['user']!r} is not {deployment.user!r}")
    if not before["running"]:
        errors.append(f"{deployment.container}: the existing container is not running")
    if not before["release"]:
        errors.append(f"{deployment.container}: the existing container has no release")
    return tuple(errors)


def _verify_installed(
    host: Host,
    transport: Transport,
    deployment: Deployment,
    artifact: Artifact,
    container: dict[str, Any],
) -> tuple[dict[str, Any], tuple[str, ...]]:
    errors: list[str] = []
    expected_release = deployment.release_path(artifact.release)
    expected_config = deployment.config_path(artifact.release)
    mounts = container["mounts"]
    if container["name"] != deployment.container:
        errors.append(f"{deployment.container}: container name is {container['name']!r}")
    if container["image"] != deployment.image:
        errors.append(f"{deployment.container}: image {container['image']!r} is not the pinned image")
    if container["user"] != deployment.user:
        errors.append(f"{deployment.container}: user {container['user']!r} is not {deployment.user!r}")
    if not container["running"]:
        errors.append(f"{deployment.container}: container is not running")
    if container["restart"] != "unless-stopped":
        errors.append(f"{deployment.container}: restart policy is {container['restart']!r}")
    expected_ports = {
        "8080/tcp": [{"host_ip": "127.0.0.1", "host_port": str(deployment.port)}],
    }
    if container["ports"] != expected_ports:
        errors.append(f"{deployment.container}: port bindings {container['ports']!r} do not match the target")
    label = deployment.release_label(artifact.release)
    if container["release_label"] != label:
        errors.append(f"{deployment.container}: release label {container['release_label']!r} is not {label!r}")
    expected_mounts = {
        "/app": {"source": expected_release, "rw": False},
        "/app/wrangler.json": {"source": expected_config, "rw": False},
        "/state": {"source": deployment.state_root, "rw": True},
        CA_PATH: {"source": f"{deployment.config_root}/ca-certificates.crt", "rw": False},
    }
    for destination, expected in expected_mounts.items():
        if mounts.get(destination) != expected:
            errors.append(f"{deployment.container}: mount {destination} {mounts.get(destination)!r} is not {expected!r}")
    for destination in mounts:
        if destination not in expected_mounts and destination != "/tmp":
            errors.append(f"{deployment.container}: unexpected mount {destination}")
    if "/app/serve.capnp" in mounts:
        errors.append(f"{deployment.container}: unexpected mount /app/serve.capnp")

    summary = _config_summary(host, transport, expected_config)
    for key, expected in (
        ("name", deployment.worker_name),
        ("release", artifact.release),
        ("runtime", "workerd"),
        ("environment", "preview"),
        ("space_name", "iac-preview"),
    ):
        if summary.get(key) != expected:
            errors.append(f"{expected_config}: {key} {summary.get(key)!r} is not {expected!r}")

    script = (
        INSTALLED_SCRIPT.replace("@ROOT@", shlex.quote(expected_release))
        .replace("@CONFIG@", shlex.quote(expected_config))
        .replace("@CA@", shlex.quote(f"{deployment.config_root}/ca-certificates.crt"))
    )
    result = transport.run(host, script)
    installed = _json_result(result.stdout, expected_release, "installed release")
    if not isinstance(installed, dict):
        _fail(expected_release, "installed release", "expected an object")
    worker_files, worker_tree = expected_worker_tree(artifact)
    if installed.get("worker_files") != worker_files:
        errors.append(
            f"{expected_release}: installed {installed.get('worker_files')!r} worker files, expected {worker_files}"
        )
    if installed.get("worker_tree_sha256") != worker_tree:
        errors.append(f"{expected_release}: installed worker tree digest does not match the artifact")
    runtime = installed.get("runtime") if isinstance(installed.get("runtime"), dict) else {}
    workerd = next((item for item in artifact.files if item.path == "workerd"), None)
    if workerd is None:
        errors.append(f"{expected_release}: the artifact manifest has no workerd")
    else:
        if runtime.get("sha256") != artifact.runtime_sha256:
            errors.append(f"{expected_release}: installed workerd digest does not match the artifact")
        if runtime.get("bytes") != workerd.bytes:
            errors.append(f"{expected_release}: installed workerd size does not match the artifact")
        if runtime.get("mode") != "0755":
            errors.append(f"{expected_release}: installed workerd mode is {runtime.get('mode')!r}")
    if installed.get("release_wrangler_bytes") != 0:
        errors.append(f"{expected_release}: release wrangler.json is not the empty placeholder")
    certificate = next(
        (item for item in artifact.files if item.path == "ca-certificates.crt"), None
    )
    if certificate is None:
        errors.append(f"{expected_release}: the artifact manifest has no CA bundle")
    elif installed.get("ca_sha256") != certificate.sha256:
        errors.append(f"{expected_release}: installed CA bundle digest does not match the artifact")
    return installed, tuple(errors)


def _health(host: Host, transport: Transport, deployment: Deployment, artifact: Artifact) -> dict[str, Any]:
    script = HEALTH_SCRIPT.replace("@HEADER@", shlex.quote(f"Host: {deployment.health_host}")).replace(
        "@URL@", shlex.quote(f"http://127.0.0.1:{deployment.port}/healthz")
    )
    result = transport.run(host, script, timeout=HEALTH_TIMEOUT_S)
    document = _json_result(result.stdout.strip(), "healthz", "response")
    if not isinstance(document, dict):
        _fail("healthz", "response", "expected an object")
    return document


def _verify_health(document: dict[str, Any], deployment: Deployment, artifact: Artifact) -> tuple[str, ...]:
    errors = []
    if document.get("ok") is not True:
        errors.append(f"healthz: ok {document.get('ok')!r} is not true")
    if document.get("release") != artifact.release:
        errors.append(f"healthz: release {document.get('release')!r} is not {artifact.release!r}")
    if "name" in document and document.get("name") != deployment.worker_name:
        errors.append(f"healthz: name {document.get('name')!r} is not {deployment.worker_name!r}")
    return tuple(errors)


@dataclass(frozen=True)
class Receipt:
    path: Path
    scope: str
    host: str
    target: dict[str, Any]
    source_revision: str | None
    release: str | None
    artifact: dict[str, Any] | None
    activator_sha256: str | None
    before: dict[str, Any]
    after: dict[str, Any] | None
    health: dict[str, Any] | None
    installed: dict[str, Any] | None
    cleanup: dict[str, Any] | None
    command: tuple[str, ...] | None
    elevate: str
    started_at: str
    finished_at: str
    result: str
    errors: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return self.result == "deployed" and not self.errors

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "scope": self.scope,
            "host": self.host,
            "target": self.target,
            "source_revision": self.source_revision,
            "release": self.release,
            "artifact": self.artifact,
            "activator_sha256": self.activator_sha256,
            "before": self.before,
            "after": self.after,
            "health": self.health,
            "installed": self.installed,
            "cleanup": self.cleanup,
            "command": list(self.command) if self.command is not None else None,
            "elevate": self.elevate,
            "started_at": self.started_at,
            "finished_at": self.finished_at,
            "result": self.result,
            "errors": list(self.errors),
        }


def _timestamp(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def state_directory() -> Path:
    return Path(os.path.expanduser("~/.local/state/iac"))


def _write(receipt: Receipt, state_dir: Path) -> Receipt:
    name = f"{receipt.started_at.replace('-', '').replace(':', '').replace('.', '')}-{receipt.scope}.json"
    path = atomic_json(state_dir / "deployments", name, receipt.to_json())
    return replace(receipt, path=path)


def _activation_failure(before: dict[str, Any], after: dict[str, Any] | None) -> str:
    if after is None or before.get("present") is not True or before.get("running") is not True:
        return "failed"
    started_before = before.get("started_at")
    started_after = after.get("started_at")
    if (
        after.get("running") is True
        and after.get("release") == before.get("release")
        and isinstance(started_before, str)
        and started_before
        and isinstance(started_after, str)
        and started_after
        and started_after != started_before
    ):
        return "rolled-back"
    return "failed"


def deploy(
    inventory: Inventory,
    deployment_id: str,
    descriptor_path: Path,
    transport: Transport,
    *,
    state_dir: Path | None = None,
    now: datetime | None = None,
) -> Receipt:
    moment = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    deployment = load_deployment(inventory.root, inventory, deployment_id)
    host = inventory.hosts[deployment.host]
    receipt = Receipt(
        path=Path(),
        scope=deployment.scope,
        host=deployment.host,
        target=deployment.to_json(),
        source_revision=None,
        release=None,
        artifact=None,
        activator_sha256=None,
        before={},
        after=None,
        health=None,
        installed=None,
        cleanup=None,
        command=None,
        elevate=host.elevate,
        started_at=_timestamp(moment),
        finished_at=_timestamp(moment),
        result="failed",
        errors=(),
    )
    errors: list[str] = []
    before: dict[str, Any] = {}
    after: dict[str, Any] | None = None
    invoked = False
    staging: str | None = None
    artifact: Artifact | None = None
    try:
        refusals = refusal_errors(deployment, inventory)
        if refusals:
            _fail(deployment.id, "target", "; ".join(refusals))
        artifact = load_artifact(Path(descriptor_path), deployment)
        receipt = replace(
            receipt,
            artifact=artifact.to_json(),
            source_revision=artifact.source_revision,
            release=artifact.release,
            activator_sha256=artifact.activator_sha256,
        )
        verify_artifact(artifact)
        before = _before(host, transport, deployment)
        problems = _check_before(before, deployment)
        if problems:
            raise OwnershipError(deployment.container, "before", "; ".join(problems))

        nonce = secrets.token_hex(6)
        run_root = f"{deployment.staging_root}/runs/{nonce}"
        archive = f"{run_root}/{artifact.archive_relative}"
        stage = f"{run_root}/stage"
        staging = run_root
        transport.run(host, f"set -eu\nmkdir -p {shlex.quote(deployment.staging_root)}/runs\nmkdir {shlex.quote(run_root)}")
        transport.upload(host, artifact.archive_path, archive)

        digest = transport.run(host, ARCHIVE_DIGEST_SCRIPT.replace("@ARCHIVE@", shlex.quote(archive)))
        lines = [line for line in digest.stdout.splitlines() if line]
        observed_sha = lines[0].split()[0] if lines else ""
        observed_bytes = lines[1].strip() if len(lines) > 1 else ""
        if observed_sha != artifact.sha256:
            _fail(archive, "sha256", f"observed {observed_sha}, expected {artifact.sha256}")
        if observed_bytes != str(artifact.bytes):
            _fail(archive, "bytes", f"observed {observed_bytes}, expected {artifact.bytes}")

        tree = transport.run(
            host,
            TREE_SCRIPT.replace("@ARCHIVE@", shlex.quote(archive)).replace("@STAGE@", shlex.quote(stage)),
        )
        tree_document = _json_result(tree.stdout.strip(), stage, "staged release")
        if not isinstance(tree_document, dict):
            _fail(stage, "staged release", "expected an object")
        if tree_document.get("files") != len(artifact.files):
            _fail(stage, "files", f"observed {tree_document.get('files')!r}, expected {len(artifact.files)}")
        if tree_document.get("tree_sha256") != artifact.tree_sha256:
            _fail(stage, "tree_sha256", "the extracted release does not match the artifact")
        digests = tree_document.get("digests") if isinstance(tree_document.get("digests"), dict) else {}
        for name, expected in (
            ("activate.mjs", artifact.activator_sha256),
            ("serve-config.mjs", next(item.sha256 for item in artifact.files if item.path == "serve-config.mjs")),
            ("wrangler.json", artifact.descriptor_sha256),
            ("workerd", artifact.runtime_sha256),
        ):
            if digests.get(name) != expected:
                _fail(stage, name, "the extracted file digest does not match the artifact")

        command = ("node", f"{stage}/activate.mjs", deployment.mode, artifact.release, stage)
        receipt = replace(receipt, command=command, source_revision=artifact.source_revision, release=artifact.release)
        invoked = True
        transport.run(
            host,
            "set -eu\nexec node "
            + " ".join(
                shlex.quote(value)
                for value in (f"{stage}/activate.mjs", deployment.mode, artifact.release, stage)
            ),
            timeout=DEPLOY_TIMEOUT_S,
        )

        container = _container(host, transport, deployment)
        if container is None:
            _fail(deployment.container, "docker inspect", "the target container is absent after activation")
        after = {
            "present": True,
            "name": container["name"],
            "image": container["image"],
            "user": container["user"],
            "running": container["running"],
            "state": container["state"],
            "started_at": container["started_at"],
            "release": None,
        }
        installed, problems = _verify_installed(host, transport, deployment, artifact, container)
        health = _health(host, transport, deployment, artifact)
        problems = problems + _verify_health(health, deployment, artifact)
        summary = _config_summary(host, transport, deployment.config_path(artifact.release))
        after["release"] = summary.get("release")
        after["release_path"] = deployment.release_path(artifact.release)
        after["config"] = deployment.config_path(artifact.release)
        if problems:
            raise OwnershipError(deployment.container, "installed", "; ".join(problems))
        receipt = replace(
            receipt,
            result="deployed",
            after=after,
            health={"ok": health.get("ok"), "release": health.get("release"), "name": health.get("name")},
            installed={
                "release_path": deployment.release_path(artifact.release),
                "config": deployment.config_path(artifact.release),
                "worker_files": installed.get("worker_files"),
                "worker_tree_sha256": installed.get("worker_tree_sha256"),
                "runtime_sha256": (installed.get("runtime") or {}).get("sha256"),
                "config_sha256": installed.get("config_sha256"),
            },
            activator_sha256=artifact.activator_sha256,
            artifact=artifact.to_json(),
        )
    except Exception as error:
        errors.append(str(error) if isinstance(error, OwnershipError) else f"{type(error).__name__}: {error}")
    finally:
        if invoked and artifact is not None and receipt.result != "deployed":
            try:
                container = _container(host, transport, deployment)
                if container is not None:
                    config = container["mounts"].get("/app/wrangler.json", {}).get("source")
                    summary = _config_summary(host, transport, config) if config else {}
                    after = {
                        "present": True,
                        "name": container["name"],
                        "image": container["image"],
                        "user": container["user"],
                        "running": container["running"],
                        "state": container["state"],
                        "started_at": container["started_at"],
                        "release": summary.get("release"),
                    }
            except Exception as error:
                errors.append(f"after state: {type(error).__name__}: {error}")
        cleanup = None
        if staging is not None:
            cleanup = {"staging": staging, "removed": False}
            try:
                transport.run(host, f"set -eu\nrm -rf {shlex.quote(staging)}")
                cleanup["removed"] = True
            except Exception as error:
                cleanup["error"] = f"{type(error).__name__}: {error}"[:400]
        error_text: list[str] = []
        for item in errors:
            text = str(item)
            error_text.append(text[:400])
        result = receipt.result
        if result != "deployed":
            result = _activation_failure(before, after) if invoked else "failed"
        finished = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
        receipt = replace(
            receipt,
            before=before,
            after=after,
            cleanup=cleanup,
            result=result,
            errors=tuple(error_text),
            finished_at=_timestamp(finished),
        )
        receipt = _write(receipt, state_dir or state_directory())
    if not receipt.ok:
        raise DeploymentFailed(receipt)
    return receipt


@dataclass(frozen=True)
class Verification:
    ok: bool
    errors: tuple[str, ...]
    facts: dict[str, Any]

    def to_json(self) -> dict[str, Any]:
        return {"ok": self.ok, "errors": list(self.errors), "facts": self.facts}


def verify(
    inventory: Inventory,
    deployment_id: str,
    descriptor_path: Path,
    transport: Transport,
) -> Verification:
    deployment = load_deployment(inventory.root, inventory, deployment_id)
    errors: list[str] = []
    facts: dict[str, Any] = {}
    try:
        refusals = refusal_errors(deployment, inventory)
        if refusals:
            return Verification(False, refusals, facts)
        artifact = verify_artifact(load_artifact(Path(descriptor_path), deployment))
        facts["artifact"] = artifact.to_json()
        facts["source_revision"] = artifact.source_revision
        facts["release"] = artifact.release
        host = inventory.hosts[deployment.host]
        container = _container(host, transport, deployment)
        if container is None:
            return Verification(False, (f"{deployment.container}: container is absent",), facts)
        installed, problems = _verify_installed(host, transport, deployment, artifact, container)
        health = _health(host, transport, deployment, artifact)
        problems = problems + _verify_health(health, deployment, artifact)
        facts["container"] = {
            "name": container["name"],
            "image": container["image"],
            "user": container["user"],
            "running": container["running"],
            "started_at": container["started_at"],
            "release_label": container["release_label"],
        }
        facts["health"] = {"ok": health.get("ok"), "release": health.get("release"), "name": health.get("name")}
        facts["installed"] = installed
        errors.extend(problems)
    except Exception as error:
        errors.append(str(error) if isinstance(error, OwnershipError) else f"{type(error).__name__}: {error}")
    return Verification(not errors, tuple(errors), facts)
