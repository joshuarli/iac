from __future__ import annotations

import contextlib
import hashlib
import hmac
import json
import os
import secrets
import shlex
import shutil
import signal
import sqlite3
import subprocess
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from enum import StrEnum
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

from .adapters.discover import CA_CERTIFICATE, Contract, Mode, load_contract
from .artifacts import ArtifactError, load as load_artifacts
from .identity import (
    IdentityError,
    _artifacts_digest,
    _configuration,
    _inventory_digest,
    current_revision,
    tools_digest,
)
from .inventory import Host, Inventory
from .plan import atomic_json

SCHEMA = 1
EVIDENCE_SCHEMA = 1
EVIDENCE_KIND = "iac-recovery-evidence"
ADOPTED = ("edge", "stats", "stuff", "discover", "usr")
REAL_INPUTS: dict[str, tuple[str, ...]] = {
    "discover": ("discover-release", "discover-image"),
    "stuff": ("stuff-release", "stuff-image"),
}
DISCOVER_MODE = "production"
DISCOVER_IMAGE = "docker.io/library/debian@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e"
STUFF_IMAGE = "docker.io/versity/versitygw@sha256:8319a530d08d537426e2f855bae5280709795dc73a3f0c347973ef915d6343c5"
DISCOVER_RELEASE = "784137fa5640"
DISCOVER_PATH = f"/opt/discover-workerd/releases/{DISCOVER_MODE}-{DISCOVER_RELEASE}"
DISCOVER_DIGEST = "485b494cf37d47045217c8658d671295a0646553f56f6c5f10d4ed27659794de"
STUFF_RELEASE = "db5c4ad01313"
STUFF_PATH = f"/opt/stuff-native/releases/{STUFF_RELEASE}"
STUFF_DIGEST = "db5c4ad013138adb4bb666884f63c68a3f6eac518b66bb21a7a331b29552f8b6"
SYNTHETIC_OBJECT = b"iac-drill synthetic object\n"
SYNTHETIC_OBJECT_KEY = "drill/canary.txt"
DOCKER_TIMEOUT = 300
HTTP_TIMEOUT = 10
LIVE_MARKERS = (
    "lisa",
    "threadripper",
    "stuff-primary",
    "stats-recovery-vm",
    "17166969.xyz",
    "100.68.104.43",
    "100.98.145.91",
    "100.67.125.73",
)
LOCAL_HOSTS = {"127.0.0.1", "localhost", "::1"}


class DrillError(Exception):
    pass


class SelfDependentRecovery(DrillError):
    pass


class UndocumentedInput(DrillError):
    pass


class UnavailableInput(DrillError):
    pass


class InvalidInput(DrillError):
    pass


_interrupted: int | None = None


def interrupted_signal() -> int | None:
    return _interrupted


@contextlib.contextmanager
def interrupts() -> Any:
    global _interrupted
    _interrupted = None
    previous: dict[int, Any] = {}

    def stop(signum: int, _frame: Any) -> None:
        global _interrupted
        _interrupted = signum
        raise KeyboardInterrupt

    for number in (signal.SIGINT, signal.SIGTERM):
        previous[number] = signal.getsignal(number)
        signal.signal(number, stop)
    try:
        yield
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


@dataclass(frozen=True)
class Input:
    id: str
    kind: str
    location: str
    documented_by: str
    effect: str = ""


class InputStatus(StrEnum):
    VERIFIED = "verified"
    SYNTHETIC = "synthetic"
    MISSING = "missing"
    INVALID = "invalid"
    NOT_EXERCISED = "not-exercised"


class ReconstructMode(StrEnum):
    CONTAINER = "container"
    SYNTHETIC = "synthetic"
    INVALID = "invalid"
    MISSING = "missing"
    NONE = "none"


@dataclass(frozen=True)
class InputState:
    input: Input
    status: InputStatus
    detail: str = ""
    expected_sha256: str | None = None
    observed_sha256: str | None = None

    @property
    def available(self) -> bool:
        return self.status is InputStatus.VERIFIED

    def to_json(self) -> dict[str, Any]:
        return {
            "id": self.input.id,
            "kind": self.input.kind,
            "location": self.input.location,
            "documented_by": self.input.documented_by,
            "state": self.status.value,
            "available": self.available,
            "detail": self.detail,
            "expected_sha256": self.expected_sha256,
            "observed_sha256": self.observed_sha256,
            "effect": self.input.effect,
        }


INPUTS = (
    Input(
        "discover-contract",
        "repo",
        "render/discover/contract.json",
        "render/discover/contract.json: modes.production",
    ),
    Input(
        "discover-artifact",
        "repo",
        "inventory/artifacts/discover.toml: discover/production",
        "inventory/artifacts/discover.toml",
    ),
    Input(
        "discover-release",
        "host",
        f"lisa:{DISCOVER_PATH}",
        "render/discover/contract.json: modes.production.release_path",
        effect="the real workerd bundle and release tree digest would not be exercised; the contract health fixture would stand in",
    ),
    Input(
        "discover-image",
        "image",
        DISCOVER_IMAGE,
        "render/discover/contract.json: modes.production.image",
        effect="the real workerd binary would not run; the contract health fixture would stand in",
    ),
    Input(
        "discover-ca",
        "host",
        f"lisa:{CA_CERTIFICATE}",
        "tools/iac/adapters/discover.py: CA_CERTIFICATE mount",
        effect="the drill would use the local system CA bundle instead",
    ),
    Input(
        "stuff-artifact",
        "repo",
        "inventory/artifacts/stuff.toml: stuff/native-release",
        "inventory/artifacts/stuff.toml",
    ),
    Input(
        "stuff-release",
        "host",
        f"stuff-primary:{STUFF_PATH}",
        "inventory/artifacts/stuff.toml: stuff/native-release path",
        effect="the reader rollback fixture would use a synthetic release directory",
    ),
    Input(
        "stuff-image",
        "image",
        STUFF_IMAGE,
        "units/stuff/lisa/store.openrc: image",
        effect="the scratch store could not be reconstructed",
    ),
    Input(
        "discover-serve",
        "omitted",
        "lisa:/etc/discover-workerd/production/serve-784137fa5640.capnp",
        "render/discover/contract.json: modes.production.serve",
        effect="generated at deploy and may hold the Stats ingest token; the drill runs the release with the descriptor entrypoint instead",
    ),
    Input(
        "stuff-node-runtime",
        "omitted",
        "stuff-primary:/opt/stuff-native/node-v26.13.1-linux-x64-musl",
        "units/stuff/stuff-primary/native.openrc: command",
        effect="the Node reader and publisher are not started; the documented reader withdraw, drain, restart and restore sequence runs against a local control fixture",
    ),
    Input(
        "edge-runtime",
        "omitted",
        "lisa:stuff-native/caddy:2.11.9-cf0.2.4, stuff-native/identity:1",
        "laputa-systems/stuff/deploy/native/edge/README.md: images",
        effect="Caddy and the identity sidecar are not started; the drill restores the committed bytes and checks the configuration structure",
    ),
    Input(
        "stats-guest-release",
        "omitted",
        "stats-recovery-vm:/opt/stats-node/releases/2d848e680d70",
        "stats/docs/operations.md: Production in the Threadripper guest",
        effect="the guest release fixture is synthetic; the release selection and restart path are exercised without the live guest",
    ),
    Input(
        "usr-live-apply",
        "omitted",
        "work:make -C tailscale apply, sh host/setup-deploy",
        "usr/tailscale/Makefile, usr/host/setup-deploy",
        effect="the live Tailscale policy and setup Worker apply stay owner-run; the drill restores the committed bytes only",
    ),
    Input(
        "edge-rendered",
        "repo",
        "render/edge, units/edge",
        "tools/iac/adapters/edge.py: UNITS and CONFIGS",
    ),
    Input(
        "stats-rendered",
        "repo",
        "units/stats, render/stats",
        "tools/iac/adapters/stats.py: UNITS and GUEST_CONF",
    ),
    Input(
        "usr-rendered",
        "repo",
        "render/tailscale",
        "inventory/shared/tailscale.toml: files",
    ),
)


@dataclass(frozen=True)
class RecoveryPath:
    scope: str
    kind: str
    name: str
    restores: tuple[str, ...]
    consumes: tuple[str, ...]
    live: tuple[str, ...] = ()


PATHS = (
    RecoveryPath("edge", "application", "edge-config", ("edge",), ("edge-rendered",)),
    RecoveryPath("stats", "application", "stats-agent", ("stats-agent",), ("stats-rendered",)),
    RecoveryPath("stats", "application", "stats-guest", ("stats-guest",), ("stats-rendered",)),
    RecoveryPath("stats", "state", "stats-sqlite", ("stats-store",), ("stats-state-backup",)),
    RecoveryPath("stuff", "application", "stuff-reader", ("stuff-reader",), ("stuff-release", "stuff-store")),
    RecoveryPath("stuff", "state", "stuff-store-data", ("stuff-store",), ("stuff-state-backup",)),
    RecoveryPath("discover", "application", "discover-container", ("discover",), ("discover-release", "discover-image")),
    RecoveryPath("discover", "state", "discover-do", ("discover-state",), ("discover-state-backup",)),
    RecoveryPath("usr", "application", "usr-files", ("usr",), ("usr-rendered",)),
)


def validate_paths(paths: tuple[RecoveryPath, ...] = PATHS) -> tuple[str, ...]:
    errors: list[str] = []
    for path in paths:
        for endpoint in path.live:
            parsed = urllib.parse.urlsplit(endpoint)
            origin = parsed.hostname or endpoint
            for service in path.restores:
                if service == origin or origin.endswith("." + service) or service in origin.split("."):
                    errors.append(
                        f"{path.scope} {path.kind} {path.name}: recovery calls {origin}, which owns {service}"
                    )
    return tuple(errors)


def _digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _reference_digest(reference: str) -> str | None:
    _, separator, digest = reference.partition("@")
    return digest if separator and digest else None


def _tail(text: str, limit: int = 400) -> str:
    lines = [line for line in text.strip().splitlines() if line.strip()]
    if not lines:
        return ""
    return lines[-1][:limit]


def _now() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _expand(value: str) -> str:
    return str(Path(os.path.expanduser(value)))


def _ssh_command(host: Host) -> list[str]:
    base = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=10",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=2",
    ]
    if host.transport == "ssh" and host.ssh:
        return [*base, "--", host.ssh]
    if host.transport == "ssh_config" and host.ssh_config and host.ssh_host:
        return [*base, "-F", _expand(host.ssh_config), "--", host.ssh_host]
    raise UnavailableInput(f"{host.id}: transport {host.transport!r} cannot copy a drill input")


def _path_digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def tree_digest(root: Path) -> str:
    lines = []
    for path in sorted(root.rglob("*")):
        if path.is_file():
            relative = path.relative_to(root).as_posix()
            lines.append(f"{_path_digest(path)}  ./{relative}")
    canonical = "".join(f"{line}\n" for line in sorted(lines))
    return _digest(canonical.encode())


@dataclass
class PathResult:
    scope: str
    kind: str
    name: str
    ok: bool
    detail: str

    def to_json(self) -> dict[str, Any]:
        return {
            "scope": self.scope,
            "kind": self.kind,
            "name": self.name,
            "ok": self.ok,
            "detail": self.detail,
        }


@dataclass
class ReconstructResult:
    target: str
    ok: bool
    detail: str
    mode: ReconstructMode = ReconstructMode.NONE
    expected_sha256: str | None = None
    observed_sha256: str | None = None
    identity: dict[str, Any] = field(default_factory=dict)

    def to_json(self) -> dict[str, Any]:
        return {
            "target": self.target,
            "ok": self.ok,
            "mode": self.mode.value,
            "detail": self.detail,
            "expected_sha256": self.expected_sha256,
            "observed_sha256": self.observed_sha256,
            "identity": self.identity,
        }


class Sandbox:
    def __init__(
        self,
        root: Path,
        inventory: Inventory,
        work: Path,
        *,
        offline: bool = False,
        keep: bool = False,
        require_real: bool = False,
    ) -> None:
        self.root = root.resolve()
        self.inventory = inventory
        self.work = work.resolve()
        self.offline = offline
        self.keep = keep
        self.require_real = require_real
        self.recorded: dict[str, InputState] = {}
        self.nonce = secrets.token_hex(4)
        self.session = self.work / self.nonce
        self.inputs = self.work / "inputs"
        self.containers: list[str] = []
        self.servers: list[ThreadingHTTPServer] = []
        self.threads: list[threading.Thread] = []
        self.images: dict[str, bool] = {}
        self.session.mkdir(parents=True, mode=0o700)
        self.inputs.mkdir(parents=True, mode=0o700, exist_ok=True)

    def record(self, state: InputState) -> InputState:
        self.recorded[state.input.id] = state
        return state

    def path(self, *parts: str) -> Path:
        candidate = self.session.joinpath(*parts)
        resolved = candidate.resolve()
        if resolved != self.session and self.session not in resolved.parents:
            raise DrillError(f"{candidate}: escapes the drill session")
        return candidate

    def input_path(self, *parts: str) -> Path:
        candidate = self.inputs.joinpath(*parts)
        resolved = candidate.resolve()
        if resolved != self.inputs and self.inputs not in resolved.parents:
            raise DrillError(f"{candidate}: escapes the drill inputs")
        return candidate

    def read(self, path: Path | str) -> bytes:
        resolved = Path(path).resolve()
        allowed = (self.root, self.work)
        if not any(resolved == item or item in resolved.parents for item in allowed):
            raise UndocumentedInput(f"{resolved}: not a repository file, cached input, or drill file")
        try:
            return resolved.read_bytes()
        except OSError as error:
            raise DrillError(f"{resolved}: {error.strerror or error}") from error

    def write(self, path: Path, data: bytes | str, *, mode: int = 0o644) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(data, str):
            data = data.encode()
        path.write_bytes(data)
        path.chmod(mode)
        return path

    def command(self, argv: list[str], *, cwd: Path | None = None, timeout: int = 120) -> subprocess.CompletedProcess[str]:
        for argument in argv:
            origin = argument
            if "://" in argument:
                origin = urllib.parse.urlsplit(argument).hostname or ""
            elif "@" in argument:
                origin = argument.rsplit("@", 1)[1]
            for marker in LIVE_MARKERS:
                labels = origin.split(".")
                if origin == marker or origin.endswith("." + marker) or marker in labels or origin.startswith(marker + ":"):
                    raise SelfDependentRecovery(f"{argv[0]}: recovery command names {marker!r}")
        if Path(argv[0]).name in {"ssh", "scp"}:
            raise SelfDependentRecovery(f"{argv[0]}: recovery commands run locally")
        try:
            completed = subprocess.run(
                argv,
                cwd=cwd,
                text=True,
                capture_output=True,
                timeout=timeout,
                check=False,
            )
        except FileNotFoundError as error:
            raise DrillError(f"missing command {error.filename!r}") from error
        except subprocess.TimeoutExpired as error:
            raise DrillError(f"{argv[0]}: timed out after {timeout}s") from error
        if completed.returncode != 0:
            detail = _tail(completed.stderr) or _tail(completed.stdout)
            suffix = f": {detail}" if detail else ""
            raise DrillError(f"{argv[0]}: exited {completed.returncode}{suffix}")
        return completed

    def docker(self, *args: str, timeout: int = DOCKER_TIMEOUT) -> str:
        return self.command(["docker", *args], timeout=timeout).stdout

    def docker_json(self, *args: str) -> Any:
        return json.loads(self.docker(*args))

    def docker_ok(self, *args: str) -> bool:
        try:
            self.docker(*args, timeout=30)
        except DrillError:
            return False
        return True

    def image_available(self, reference: str) -> bool:
        if reference not in self.images:
            if not self.offline:
                try:
                    self.docker("pull", "--platform", "linux/amd64", reference, timeout=DOCKER_TIMEOUT)
                except DrillError:
                    pass
            self.images[reference] = self.docker_ok("image", "inspect", reference)
        return self.images[reference]

    def image_present(self, reference: str) -> bool:
        if reference in self.images:
            return self.images[reference]
        return self.docker_ok("image", "inspect", reference)

    def start_existing(self, name: str, args: list[str], *, timeout: int = DOCKER_TIMEOUT) -> None:
        status = self.container_status(name)
        if status == "running":
            return
        if status in {"created", "exited", "dead"}:
            self.docker("start", name, timeout=timeout)
            return
        self.run_container(name, args, timeout=timeout)

    def run_container(self, name: str, argv: list[str], *, timeout: int = DOCKER_TIMEOUT) -> None:
        if name not in self.containers:
            self.containers.append(name)
        self.docker("run", "-d", "--name", name, *argv, timeout=timeout)

    def create_container(self, name: str, argv: list[str]) -> None:
        if name not in self.containers:
            self.containers.append(name)
        self.docker("create", "--name", name, *argv)

    def remove_container(self, name: str) -> None:
        try:
            self.docker("rm", "-f", name, timeout=60)
        except DrillError:
            pass
        if name in self.containers:
            self.containers.remove(name)

    def container_port(self, name: str, port: str) -> int:
        value = self.docker(
            "inspect",
            "--format",
            f'{{{{(index (index .NetworkSettings.Ports "{port}") 0).HostPort}}}}',
            name,
            timeout=60,
        ).strip()
        if not value.isdigit():
            raise DrillError(f"{name}: no published port {port}")
        return int(value)

    def container_status(self, name: str) -> str:
        try:
            document = self.docker_json("inspect", name)
        except (DrillError, ValueError):
            return "missing"
        if not isinstance(document, list) or not document:
            return "missing"
        state = document[0].get("State") if isinstance(document[0], dict) else None
        return str(state.get("Status")) if isinstance(state, dict) else "unknown"

    def container_logs(self, name: str) -> str:
        try:
            return self.docker("logs", name, timeout=30)
        except DrillError:
            return ""

    def local_http(self, url: str, *, headers: dict[str, str] | None = None, method: str = "GET", body: bytes | None = None) -> tuple[int, bytes]:
        parsed = urllib.parse.urlsplit(url)
        if parsed.hostname not in LOCAL_HOSTS:
            raise SelfDependentRecovery(f"{url}: recovery requests stay on loopback")
        request = urllib.request.Request(url, method=method, headers=headers or {}, data=body)
        try:
            with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.read()
        except (urllib.error.URLError, OSError) as error:
            raise DrillError(f"{url}: {getattr(error, 'reason', error)}") from error

    def wait_http(self, url: str, predicate: Callable[[int, bytes], bool], *, name: str = "", timeout: float = 60.0, headers: dict[str, str] | None = None) -> bytes:
        deadline = time.monotonic() + timeout
        last = "no response"
        while time.monotonic() < deadline:
            if name and self.container_status(name) in {"exited", "dead", "missing"}:
                logs = self.container_logs(name)
                raise DrillError(f"{name}: exited before becoming ready: {_tail(logs)}")
            try:
                status, body = self.local_http(url, headers=headers)
            except DrillError as error:
                last = str(error)
            else:
                if predicate(status, body):
                    return body
                last = f"HTTP {status}: {body[:200].decode('utf-8', 'replace')}"
            time.sleep(0.5)
        raise DrillError(f"{url}: not ready after {timeout:.0f}s ({last})")

    def start_server(self, handler: type[BaseHTTPRequestHandler]) -> ThreadingHTTPServer:
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.servers.append(server)
        self.threads.append(thread)
        return server

    def stop_server(self, server: ThreadingHTTPServer) -> None:
        server.shutdown()
        server.server_close()
        if server in self.servers:
            self.servers.remove(server)

    def cleanup(self) -> None:
        for server in self.servers:
            server.shutdown()
            server.server_close()
        self.servers.clear()
        for thread in self.threads:
            thread.join(timeout=5)
        self.threads.clear()
        if self.keep:
            return
        for name in list(self.containers):
            self.remove_container(name)
        try:
            shutil.rmtree(self.session)
        except FileNotFoundError:
            pass


def _host(sandbox: Sandbox, name: str) -> Host:
    host = sandbox.inventory.hosts.get(name)
    if host is None:
        raise UnavailableInput(f"{name}: host is not in the inventory")
    return host


def _fetch_tree(sandbox: Sandbox, host_name: str, remote: str, destination: Path) -> None:
    if destination.is_dir() and any(destination.iterdir()):
        return
    if sandbox.offline:
        raise UnavailableInput(f"{host_name}:{remote}: offline")
    host = _host(sandbox, host_name)
    script = f"cd {shlex.quote(remote)} && tar -cf - ."
    try:
        completed = subprocess.run(
            [*_ssh_command(host), script],
            capture_output=True,
            timeout=600,
            check=False,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired) as error:
        raise UnavailableInput(f"{host_name}:{remote}: {error}") from error
    if completed.returncode != 0:
        raise UnavailableInput(f"{host_name}:{remote}: {_tail(completed.stderr.decode('utf-8', 'replace'))}")
    destination.mkdir(parents=True, exist_ok=True)
    import io
    import tarfile

    try:
        with tarfile.open(fileobj=io.BytesIO(completed.stdout), mode="r:") as archive:
            archive.extractall(destination, filter="data")
    except tarfile.TarError as error:
        raise UnavailableInput(f"{host_name}:{remote}: invalid archive: {error}") from error


def _fetch_file(sandbox: Sandbox, host_name: str, remote: str, destination: Path) -> None:
    if destination.is_file():
        return
    if sandbox.offline:
        raise UnavailableInput(f"{host_name}:{remote}: offline")
    host = _host(sandbox, host_name)
    try:
        completed = subprocess.run(
            [*_ssh_command(host), f"cat {shlex.quote(remote)}"],
            capture_output=True,
            timeout=120,
            check=False,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired) as error:
        raise UnavailableInput(f"{host_name}:{remote}: {error}") from error
    if completed.returncode != 0:
        raise UnavailableInput(f"{host_name}:{remote}: {_tail(completed.stderr.decode('utf-8', 'replace'))}")
    sandbox.write(destination, completed.stdout, mode=0o600)


def _verify_discover_tree(destination: Path) -> tuple[InputStatus, str, str | None]:
    if not (destination / "workerd").is_file() or not (destination / "worker" / "bundle" / "index.js").is_file():
        return InputStatus.INVALID, f"{destination}: release tree is incomplete", None
    try:
        observed = tree_digest(destination)
    except OSError as error:
        return InputStatus.INVALID, f"{destination}: {error.strerror or error}", None
    if observed != DISCOVER_DIGEST:
        return InputStatus.INVALID, f"{destination}: tree {observed}, expected {DISCOVER_DIGEST}", observed
    return InputStatus.VERIFIED, observed, observed


def _verify_stuff_artifact(destination: Path) -> tuple[InputStatus, str, str | None]:
    artifact = destination / "native" / "artifact.json"
    if not artifact.is_file():
        return InputStatus.INVALID, f"{destination}: native/artifact.json is missing", None
    try:
        observed = _digest(artifact.read_bytes())
    except OSError as error:
        return InputStatus.INVALID, f"{artifact}: {error.strerror or error}", None
    if observed != STUFF_DIGEST:
        return InputStatus.INVALID, f"{artifact}: {observed}, expected {STUFF_DIGEST}", observed
    return InputStatus.VERIFIED, observed, observed


def _input_state(sandbox: Sandbox, item: Input) -> InputState:
    recorded = sandbox.recorded.get(item.id)
    if recorded is not None:
        return recorded
    if item.kind == "repo":
        first = item.location.split(",")[0].split(":")[0].strip()
        path = sandbox.root / first
        status = InputStatus.VERIFIED if path.exists() else InputStatus.MISSING
        return sandbox.record(InputState(item, status, str(path)))
    if item.kind == "image":
        expected = _reference_digest(item.location)
        available = sandbox.image_present(item.location)
        return sandbox.record(
            InputState(
                item,
                InputStatus.VERIFIED if available else InputStatus.MISSING,
                item.location,
                expected_sha256=expected,
                observed_sha256=expected if available else None,
            )
        )
    if item.kind == "omitted":
        return sandbox.record(InputState(item, InputStatus.NOT_EXERCISED, "not used by the local drill"))
    if item.kind == "host":
        cached = {
            "discover-release": sandbox.input_path(f"discover-{DISCOVER_MODE}-{DISCOVER_RELEASE}"),
            "discover-ca": sandbox.input_path("ca-certificates.crt"),
            "stuff-release": sandbox.input_path(f"stuff-native-{STUFF_RELEASE}"),
        }.get(item.id)
        if cached is None or not cached.exists():
            return sandbox.record(InputState(item, InputStatus.MISSING, item.location))
        if item.id == "discover-release":
            status, detail, observed = _verify_discover_tree(cached)
            return sandbox.record(
                InputState(item, status, detail, expected_sha256=DISCOVER_DIGEST, observed_sha256=observed)
            )
        if item.id == "stuff-release":
            status, detail, observed = _verify_stuff_artifact(cached)
            return sandbox.record(
                InputState(item, status, detail, expected_sha256=STUFF_DIGEST, observed_sha256=observed)
            )
        return sandbox.record(InputState(item, InputStatus.VERIFIED, str(cached)))
    return sandbox.record(InputState(item, InputStatus.MISSING, item.location))


def collect_inputs(sandbox: Sandbox) -> tuple[InputState, ...]:
    return tuple(_input_state(sandbox, item) for item in INPUTS)


def _discover_release(sandbox: Sandbox) -> tuple[Path, InputState]:
    destination = sandbox.input_path(f"discover-{DISCOVER_MODE}-{DISCOVER_RELEASE}")
    item = next(entry for entry in INPUTS if entry.id == "discover-release")
    try:
        _fetch_tree(sandbox, "lisa", DISCOVER_PATH, destination)
    except UnavailableInput as error:
        return destination, sandbox.record(
            InputState(item, InputStatus.MISSING, str(error), expected_sha256=DISCOVER_DIGEST)
        )
    status, detail, observed = _verify_discover_tree(destination)
    return destination, sandbox.record(
        InputState(item, status, detail, expected_sha256=DISCOVER_DIGEST, observed_sha256=observed)
    )


def _stuff_release(sandbox: Sandbox) -> tuple[Path, InputState]:
    destination = sandbox.input_path(f"stuff-native-{STUFF_RELEASE}")
    item = next(entry for entry in INPUTS if entry.id == "stuff-release")
    try:
        _fetch_tree(sandbox, "stuff-primary", STUFF_PATH, destination)
    except UnavailableInput as error:
        return destination, sandbox.record(
            InputState(item, InputStatus.MISSING, str(error), expected_sha256=STUFF_DIGEST)
        )
    status, detail, observed = _verify_stuff_artifact(destination)
    return destination, sandbox.record(
        InputState(item, status, detail, expected_sha256=STUFF_DIGEST, observed_sha256=observed)
    )


def _ca_bundle(sandbox: Sandbox) -> Path:
    destination = sandbox.input_path("ca-certificates.crt")
    try:
        _fetch_file(sandbox, "lisa", CA_CERTIFICATE, destination)
    except UnavailableInput:
        for candidate in ("/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt"):
            path = Path(candidate)
            if path.is_file():
                shutil.copyfile(path, destination)
                break
        else:
            raise UnavailableInput("no CA bundle is available for the Discover container")
    return destination


def _descriptor(contract: Contract, mode: Mode, sandbox: Sandbox, *, broken: bool = False) -> dict[str, Any]:
    descriptor = json.loads(json.dumps(mode.descriptor))
    descriptor["vars"]["SPACE_NAME"] = f"replacement-workerd-drill-{sandbox.nonce}"
    if broken:
        descriptor["main"] = "./worker/bundle/missing.js"
    return descriptor


def _stage_discover(sandbox: Sandbox, release: Path, descriptor: dict[str, Any], name: str) -> Path:
    stage = sandbox.path("discover", name)
    if stage.exists():
        shutil.rmtree(stage)
    shutil.copytree(release, stage)
    sandbox.write(stage / "wrangler.json", json.dumps(descriptor, sort_keys=True))
    return stage


def _workerd_args(stage: Path, ca: Path, state: Path) -> list[str]:
    return [
        "--platform",
        "linux/amd64",
        "--user",
        "65532:65532",
        "--read-only",
        "--cap-drop",
        "ALL",
        "--security-opt",
        "no-new-privileges",
        "--tmpfs",
        "/tmp:rw,noexec,nosuid,nodev",
        "--publish",
        "127.0.0.1::8080",
        "--mount",
        f"type=bind,src={stage},dst=/app,readonly",
        "--mount",
        f"type=bind,src={state},dst=/state",
        "--mount",
        f"type=bind,src={ca},dst={CA_CERTIFICATE},readonly",
        DISCOVER_IMAGE,
        "/app/workerd",
        "serve",
        "--experimental",
        "--data-dir",
        "/state",
        "-s",
        "http=0.0.0.0:8080",
        "/app/wrangler.json",
    ]


class DiscoverInstance:
    def __init__(self, sandbox: Sandbox, stage: Path, release: str, host_header: str, name: str, state: Path) -> None:
        self.sandbox = sandbox
        self.stage = stage
        self.release = release
        self.host_header = host_header
        self.name = name
        self.state = state
        self.started = False

    def create(self) -> None:
        ca = _ca_bundle(self.sandbox)
        self.state.mkdir(parents=True, exist_ok=True)
        self.state.chmod(0o777)
        self.sandbox.create_container(self.name, _workerd_args(self.stage, ca, self.state))

    def start(self) -> None:
        ca = _ca_bundle(self.sandbox)
        self.state.mkdir(parents=True, exist_ok=True)
        self.state.chmod(0o777)
        self.sandbox.start_existing(self.name, _workerd_args(self.stage, ca, self.state))
        self.started = True
        self.wait()

    def stop(self) -> None:
        if not self.started:
            return
        try:
            self.sandbox.docker("stop", "--time", "10", self.name, timeout=60)
        except DrillError:
            pass
        self.started = False

    def rename(self, name: str) -> None:
        self.sandbox.docker("rename", self.name, name)
        if self.name in self.sandbox.containers:
            self.sandbox.containers.remove(self.name)
        self.sandbox.containers.append(name)
        self.name = name

    def wait(self, timeout: float = 60.0) -> dict[str, Any]:
        port = self.sandbox.container_port(self.name, "8080/tcp")
        body = self.sandbox.wait_http(
            f"http://127.0.0.1:{port}/healthz",
            lambda status, payload: status == 200 and json.loads(payload).get("ok") is True,
            name=self.name,
            timeout=timeout,
        )
        health = json.loads(body)
        if health.get("release") != self.release:
            raise DrillError(
                f"{self.name}: health release {health.get('release')!r}, expected {self.release!r}"
            )
        return health


def _prepare_discover(sandbox: Sandbox, contract: Contract, name: str, *, broken: bool = False) -> DiscoverInstance:
    release, state = _discover_release(sandbox)
    if state.status is InputStatus.INVALID:
        raise InvalidInput(f"discover release integrity failure: {state.detail}")
    if not state.available:
        raise UnavailableInput(str(state.detail))
    mode = contract.modes[DISCOVER_MODE]
    descriptor = _descriptor(contract, mode, sandbox, broken=broken)
    stage = _stage_discover(sandbox, release, descriptor, name)
    return DiscoverInstance(
        sandbox,
        stage,
        mode.release,
        mode.descriptor["vars"]["HQ_HOST"],
        name,
        sandbox.path("discover", f"{name}-state"),
    )


def _start_discover(sandbox: Sandbox, contract: Contract, name: str, *, broken: bool = False) -> DiscoverInstance:
    instance = _prepare_discover(sandbox, contract, name, broken=broken)
    instance.start()
    return instance


def reconstruct_discover(sandbox: Sandbox, state: InputState | None = None) -> ReconstructResult:
    contract = load_contract(sandbox.root)
    mode = contract.modes[DISCOVER_MODE]
    if state is None:
        _, state = _discover_release(sandbox)
    if state.status is InputStatus.INVALID:
        return ReconstructResult(
            "discover",
            False,
            f"integrity failure: {state.detail}",
            mode=ReconstructMode.INVALID,
            expected_sha256=DISCOVER_DIGEST,
            observed_sha256=state.observed_sha256,
        )
    image_available = sandbox.image_available(DISCOVER_IMAGE)
    if sandbox.require_real and (state.status is not InputStatus.VERIFIED or not image_available):
        reason = state.detail if state.status is not InputStatus.VERIFIED else f"{DISCOVER_IMAGE} is unavailable"
        return ReconstructResult(
            "discover",
            False,
            f"real recovery requires the verified release tree and runtime image; {reason}",
            mode=ReconstructMode.MISSING,
            expected_sha256=DISCOVER_DIGEST,
            observed_sha256=state.observed_sha256,
        )
    if state.status is not InputStatus.VERIFIED or not image_available:
        synthetic = _SyntheticInstance(sandbox, mode.release, mode.descriptor["vars"]["HQ_HOST"], f"{sandbox.nonce}-discover-synthetic")
        synthetic.start()
        reason = state.detail if state.status is not InputStatus.VERIFIED else f"{DISCOVER_IMAGE} is unavailable"
        if state.status is not InputStatus.VERIFIED:
            sandbox.record(
                InputState(
                    state.input,
                    InputStatus.SYNTHETIC,
                    f"synthetic contract fixture stood in; {reason}",
                    expected_sha256=DISCOVER_DIGEST,
                    observed_sha256=None,
                )
            )
        return ReconstructResult(
            "discover",
            True,
            f"synthetic contract fixture for {mode.release}; {reason}",
            mode=ReconstructMode.SYNTHETIC,
            expected_sha256=DISCOVER_DIGEST,
            observed_sha256=None,
            identity={"release": mode.release},
        )
    observed = state.observed_sha256
    if observed is None:
        return ReconstructResult(
            "discover",
            False,
            "verified release has no observed digest",
            mode=ReconstructMode.INVALID,
            expected_sha256=DISCOVER_DIGEST,
        )
    name = f"{sandbox.nonce}-discover-reconstruct"
    instance = _start_discover(sandbox, contract, name)
    try:
        port = sandbox.container_port(name, "8080/tcp")
        identity = {"release": mode.release, "port": port}
        return ReconstructResult(
            "discover",
            True,
            f"production workerd {mode.release} serves /healthz from the copied release tree {observed[:12]}",
            mode=ReconstructMode.CONTAINER,
            expected_sha256=DISCOVER_DIGEST,
            observed_sha256=observed,
            identity=identity,
        )
    finally:
        instance.stop()
        sandbox.remove_container(name)


def drill_discover(sandbox: Sandbox) -> tuple[list[PathResult], list[ReconstructResult]]:
    contract = load_contract(sandbox.root)
    mode = contract.modes[DISCOVER_MODE]
    release, state = _discover_release(sandbox)
    results: list[PathResult] = []
    reconstruction: list[ReconstructResult] = []
    rebuilt = reconstruct_discover(sandbox, state)
    reconstruction.append(rebuilt)
    if not rebuilt.ok:
        return results, reconstruction
    old_name = f"{sandbox.nonce}-discover"
    pending = f"{sandbox.nonce}-discover-pending"
    previous = f"{sandbox.nonce}-discover-before"
    try:
        if state.available and sandbox.image_available(DISCOVER_IMAGE):
            previous_instance = _start_discover(sandbox, contract, old_name)
            candidate_instance = _prepare_discover(sandbox, contract, pending, broken=True)
            candidate_instance.create()
        else:
            previous_instance = _SyntheticInstance(sandbox, mode.release, mode.descriptor["vars"]["HQ_HOST"], old_name)
            previous_instance.start()
            candidate_instance = _SyntheticInstance(sandbox, "000000000000", mode.descriptor["vars"]["HQ_HOST"], pending, broken=True)
        previous_instance.stop()
        previous_instance.rename(previous)
        candidate_instance.rename(old_name)
        try:
            candidate_instance.start()
        except DrillError:
            pass
        else:
            raise DrillError("discover: a broken candidate release started")
        candidate_instance.stop()
        sandbox.remove_container(candidate_instance.name)
        previous_instance.rename(old_name)
        previous_instance.start()
        health = previous_instance.wait()
        results.append(
            PathResult(
                "discover",
                "application",
                "discover-container",
                True,
                f"broken candidate rolled back; {old_name} serves release {health['release']}",
            )
        )
        state_ok = _discover_state_rollback(sandbox, previous_instance)
        results.append(
            PathResult(
                "discover",
                "state",
                "discover-do",
                state_ok,
                "Durable Object state restored from a local snapshot; the release was not changed",
            )
        )
        previous_instance.stop()
    finally:
        for name in (pending, previous, old_name, f"{old_name}-state"):
            sandbox.remove_container(name)
    return results, reconstruction


class _SyntheticInstance:
    def __init__(self, sandbox: Sandbox, release: str, host_header: str, name: str, *, broken: bool = False) -> None:
        self.sandbox = sandbox
        self.release = release
        self.host_header = host_header
        self.name = name
        self.broken = broken
        self.server: ThreadingHTTPServer | None = None
        self.healthy = False

    def start(self) -> None:
        if self.broken:
            raise DrillError(f"{self.name}: broken candidate")
        release = self.release
        host = self.host_header

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                if self.headers.get("Host") != host or self.path != "/healthz":
                    self.send_error(404)
                    return
                body = json.dumps({"ok": True, "release": release}).encode()
                self.send_response(200)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args: Any) -> None:
                return

        self.server = self.sandbox.start_server(Handler)
        self.healthy = True
        self.wait()

    def stop(self) -> None:
        if self.server is not None:
            self.sandbox.stop_server(self.server)
            self.server = None
        self.healthy = False

    def rename(self, name: str) -> None:
        self.name = name

    def wait(self, timeout: float = 60.0) -> dict[str, Any]:
        if not self.healthy or self.server is None:
            raise DrillError(f"{self.name}: not running")
        port = self.server.server_address[1]
        body = self.sandbox.wait_http(
            f"http://127.0.0.1:{port}/healthz",
            lambda status, payload: status == 200 and json.loads(payload).get("ok") is True,
            headers={"Host": self.host_header},
            timeout=timeout,
        )
        health = json.loads(body)
        if health.get("release") != self.release:
            raise DrillError(f"{self.name}: health release {health.get('release')!r}, expected {self.release!r}")
        return health


def _discover_state_rollback(sandbox: Sandbox, instance: DiscoverInstance | _SyntheticInstance) -> bool:
    state = instance.state if isinstance(instance, DiscoverInstance) else sandbox.path("discover", "synthetic-state")
    state.mkdir(parents=True, exist_ok=True)
    (state / "do-state.txt").write_text("generation-1\n", encoding="utf-8")
    backup = sandbox.path("discover", "state-backup")
    if backup.exists():
        shutil.rmtree(backup)
    shutil.copytree(state, backup)
    instance.stop()
    if isinstance(instance, DiscoverInstance):
        instance.name = f"{instance.name}-state"
    (state / "do-state.txt").write_text("generation-2\n", encoding="utf-8")
    _restore_tree(backup, state)
    time.sleep(1)
    instance.start()
    restored = (state / "do-state.txt").read_text(encoding="utf-8") if (state / "do-state.txt").is_file() else ""
    return restored == "generation-1\n"


class SigV4:
    def __init__(self, endpoint: str, access: str, secret: str, region: str = "us-east-1") -> None:
        parsed = urllib.parse.urlsplit(endpoint)
        self.scheme = parsed.scheme
        self.host = parsed.netloc
        self.access = access
        self.secret = secret
        self.region = region

    def request(self, method: str, path: str, body: bytes = b"") -> tuple[int, bytes]:
        now = datetime.now(timezone.utc)
        stamp = now.strftime("%Y%m%dT%H%M%SZ")
        day = now.strftime("%Y%m%d")
        payload = _digest(body)
        canonical = "\n".join(
            [
                method,
                path,
                "",
                f"host:{self.host}\nx-amz-content-sha256:{payload}\nx-amz-date:{stamp}\n",
                "host;x-amz-content-sha256;x-amz-date",
                payload,
            ]
        )
        scope = f"{day}/{self.region}/s3/aws4_request"
        signing = "\n".join(
            ["AWS4-HMAC-SHA256", stamp, scope, _digest(canonical.encode())]
        )
        key = ("AWS4" + self.secret).encode()
        for part in (day, self.region, "s3", "aws4_request"):
            key = hmac.new(key, part.encode(), hashlib.sha256).digest()
        signature = hmac.new(key, signing.encode(), hashlib.sha256).hexdigest()
        headers = {
            "Authorization": (
                f"AWS4-HMAC-SHA256 Credential={self.access}/{scope}, "
                "SignedHeaders=host;x-amz-content-sha256;x-amz-date, "
                f"Signature={signature}"
            ),
            "x-amz-content-sha256": payload,
            "x-amz-date": stamp,
        }
        url = f"{self.scheme}://{self.host}{path}"
        request = urllib.request.Request(url, data=body, method=method, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.read()


def _store_args(state: Path, env_file: Path) -> list[str]:
    return [
        "--platform",
        "linux/amd64",
        "--user",
        "10001:10001",
        "--read-only",
        "--cap-drop",
        "ALL",
        "--security-opt",
        "no-new-privileges",
        "--tmpfs",
        "/tmp:rw,noexec,nosuid,nodev",
        "--publish",
        "127.0.0.1::7070",
        "--env-file",
        str(env_file),
        "--mount",
        f"type=bind,src={state / 'data'},dst=/data",
        "--mount",
        f"type=bind,src={state / 'versions'},dst=/versions",
        "--mount",
        f"type=bind,src={state / 'iam'},dst=/iam",
        STUFF_IMAGE,
        "--port",
        ":7070",
        "--region",
        "us-east-1",
        "--iam-dir",
        "/iam",
        "--health",
        "/health",
        "--quiet",
        "posix",
        "--fsync",
        "--versioning-dir",
        "/versions",
        "/data",
    ]


class ScratchStore:
    def __init__(self, sandbox: Sandbox, name: str) -> None:
        self.sandbox = sandbox
        self.name = name
        self.state = sandbox.path("stuff", "store")
        self.access = f"iac-drill-{sandbox.nonce}"
        self.secret = secrets.token_urlsafe(24)
        self.port = 0
        self.client: SigV4 | None = None
        self.bucket = "iac-drill"

    def start(self) -> None:
        for part in ("data", "versions", "iam"):
            directory = self.state / part
            directory.mkdir(parents=True, exist_ok=True)
            directory.chmod(0o777)
        env_file = self.sandbox.write(
            self.state.parent / f"{self.name}.env",
            f"ROOT_ACCESS_KEY={self.access}\nROOT_SECRET_KEY={self.secret}\n",
            mode=0o600,
        )
        self.sandbox.start_existing(self.name, _store_args(self.state, env_file))
        self.port = self.sandbox.container_port(self.name, "7070/tcp")
        self.client = SigV4(f"http://127.0.0.1:{self.port}", self.access, self.secret)
        self.sandbox.wait_http(
            f"http://127.0.0.1:{self.port}/health",
            lambda status, payload: status == 200,
            name=self.name,
            timeout=90,
        )

    def stop(self) -> None:
        try:
            self.sandbox.docker("stop", "--time", "10", self.name, timeout=60)
        except DrillError:
            pass

    def remove(self) -> None:
        self.sandbox.remove_container(self.name)

    def _client(self) -> SigV4:
        if self.client is None:
            raise DrillError("scratch store: client is not started")
        return self.client

    def create_bucket(self) -> None:
        status, body = self._client().request("PUT", f"/{self.bucket}")
        if status not in {200, 409}:
            raise DrillError(f"scratch store: bucket create answered {status}: {_tail(body.decode('utf-8', 'replace'))}")

    def put(self, key: str, data: bytes) -> None:
        status, body = self._client().request("PUT", f"/{self.bucket}/{key}", data)
        if status != 200:
            raise DrillError(f"scratch store: put answered {status}: {_tail(body.decode('utf-8', 'replace'))}")

    def get(self, key: str) -> tuple[int, bytes]:
        return self._client().request("GET", f"/{self.bucket}/{key}")

    def object(self, key: str) -> bytes:
        status, body = self.get(key)
        if status != 200:
            raise DrillError(f"scratch store: get {key} answered {status}")
        return body


def reconstruct_stuff(sandbox: Sandbox) -> tuple[ReconstructResult, ScratchStore | None]:
    expected = _reference_digest(STUFF_IMAGE)
    if not sandbox.image_available(STUFF_IMAGE):
        return (
            ReconstructResult(
                "stuff",
                False,
                f"{STUFF_IMAGE} is unavailable; the scratch store cannot be reconstructed",
                mode=ReconstructMode.MISSING,
                expected_sha256=expected,
            ),
            None,
        )
    store = ScratchStore(sandbox, f"{sandbox.nonce}-stuff-store")
    try:
        store.start()
        store.create_bucket()
        store.put(SYNTHETIC_OBJECT_KEY, SYNTHETIC_OBJECT)
        before = _digest(store.object(SYNTHETIC_OBJECT_KEY))
        store.stop()
        store.remove()
        store.name = f"{store.name}-restart"
        store.start()
        after = _digest(store.object(SYNTHETIC_OBJECT_KEY))
        if before != after:
            raise DrillError("scratch store: the synthetic object changed across a restart")
        image = sandbox.docker(
            "inspect",
            "--format",
            "{{json .RepoDigests}}",
            STUFF_IMAGE,
            timeout=60,
        ).strip()
        return (
            ReconstructResult(
                "stuff",
                True,
                f"versitygw scratch store kept {SYNTHETIC_OBJECT_KEY} across a restart ({before[:12]})",
                mode=ReconstructMode.CONTAINER,
                expected_sha256=expected,
                observed_sha256=expected,
                identity={"image": image, "bucket": store.bucket, "object": SYNTHETIC_OBJECT_KEY, "object_sha256": before},
            ),
            store,
        )
    except DrillError:
        store.remove()
        raise


class _ReaderState:
    def __init__(self, release: str) -> None:
        self.release = release
        self.withdrawn = False
        self.active = 0


def _reader_server(sandbox: Sandbox, state: _ReaderState) -> ThreadingHTTPServer:
    class Handler(BaseHTTPRequestHandler):
        def _body(self, status: int, body: bytes, content_type: str = "application/json") -> None:
            self.send_response(status)
            self.send_header("content-type", content_type)
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            if self.path == "/ready":
                self._body(200 if not state.withdrawn else 503, b"ok", "text/plain")
            elif self.path == "/metrics":
                self._body(200, json.dumps({"activeRequests": 0}).encode())
            elif self.path == "/identity":
                self._body(200, json.dumps({"role": "reader", "release": state.release}).encode())
            else:
                self._body(404, b"missing", "text/plain")

        def do_POST(self) -> None:
            if self.path == "/withdraw":
                state.withdrawn = True
                self._body(200, b"ok", "text/plain")
            elif self.path == "/restore":
                state.withdrawn = False
                self._body(200, b"ok", "text/plain")
            else:
                self._body(404, b"missing", "text/plain")

        def log_message(self, format: str, *args: Any) -> None:
            return

    return sandbox.start_server(Handler)


def _reader_get(server: ThreadingHTTPServer, path: str, *, method: str = "GET") -> tuple[int, bytes]:
    port = server.server_address[1]
    request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=b"" if method == "POST" else None)
    try:
        with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as error:
        with error:
            return error.code, error.read()


def _reader_release(conf: Path) -> str:
    for line in conf.read_text(encoding="utf-8").splitlines():
        if line.startswith("stuff_release="):
            return line.split("=", 1)[1].strip()
    raise DrillError(f"{conf}: missing stuff_release")


def _reader_restart(conf: Path, releases: Path, state: _ReaderState) -> None:
    release = _reader_release(conf)
    artifact = releases / release / "native" / "artifact.json"
    if not artifact.is_file():
        raise DrillError(f"{release}: release artifact is missing")
    state.release = release


def _rollout_reader(conf: Path, releases: Path, target: _ReaderState, other: ThreadingHTTPServer, target_server: ThreadingHTTPServer) -> None:
    status, _ = _reader_get(other, "/ready")
    if status != 200:
        raise DrillError("rollout-reader: the other reader is not ready; refusing")
    status, _ = _reader_get(target_server, "/withdraw", method="POST")
    if status != 200:
        raise DrillError("rollout-reader: withdraw failed")
    try:
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            status, body = _reader_get(target_server, "/metrics")
            if status == 200 and json.loads(body).get("activeRequests") == 0:
                break
            time.sleep(0.2)
        else:
            raise DrillError("rollout-reader: requests did not drain")
        _reader_restart(conf, releases, target)
        status, _ = _reader_get(target_server, "/restore", method="POST")
        if status != 200:
            raise DrillError("rollout-reader: restore failed")
    finally:
        if target.withdrawn:
            _reader_get(target_server, "/restore", method="POST")


def drill_stuff(sandbox: Sandbox, store: ScratchStore | None) -> list[PathResult]:
    if store is None:
        raise DrillError("stuff: the scratch store is unavailable")
    release, state = _stuff_release(sandbox)
    if state.status is InputStatus.INVALID:
        raise InvalidInput(f"stuff release integrity failure: {state.detail}")
    if state.status is not InputStatus.VERIFIED and sandbox.require_real:
        raise DrillError(
            f"stuff: real recovery requires the verified release artifact; {state.status.value}: {state.detail}"
        )
    previous_dir = release if state.status is InputStatus.VERIFIED else None
    releases = sandbox.path("stuff", "releases")
    if previous_dir is not None:
        shutil.copytree(previous_dir, releases / STUFF_RELEASE)
    else:
        sandbox.record(
            InputState(
                state.input,
                InputStatus.SYNTHETIC,
                f"synthetic release directory stood in; {state.detail}",
                expected_sha256=STUFF_DIGEST,
                observed_sha256=None,
            )
        )
        synthetic = releases / STUFF_RELEASE
        (synthetic / "native").mkdir(parents=True)
        sandbox.write(synthetic / "native" / "artifact.json", json.dumps({"synthetic": True}), mode=0o644)
    candidate = releases / "candidate"
    (candidate / "native").mkdir(parents=True)
    original_state = _ReaderState(STUFF_RELEASE)
    candidate_state = _ReaderState("candidate")
    original_server = _reader_server(sandbox, original_state)
    candidate_server = _reader_server(sandbox, candidate_state)
    conf = sandbox.path("stuff", "reader-a.conf")
    sandbox.write(conf, f"stuff_release={STUFF_RELEASE}\n", mode=0o640)
    results: list[PathResult] = []
    try:
        _reader_restart(conf, releases, original_state)
        sandbox.write(conf, "stuff_release=candidate\n", mode=0o640)
        try:
            _rollout_reader(conf, releases, candidate_state, original_server, candidate_server)
        except DrillError:
            pass
        else:
            raise DrillError("stuff: a candidate release with no artifact was accepted")
        sandbox.write(conf, f"stuff_release={STUFF_RELEASE}\n", mode=0o640)
        _rollout_reader(conf, releases, original_state, candidate_server, original_server)
        status, body = _reader_get(original_server, "/identity")
        identity = json.loads(body) if status == 200 else {}
        if identity.get("release") != STUFF_RELEASE:
            raise DrillError(f"stuff: reader identity {identity.get('release')!r}, expected {STUFF_RELEASE!r}")
        results.append(
            PathResult(
                "stuff",
                "application",
                "stuff-reader",
                True,
                f"reader rolled back to {STUFF_RELEASE} after a failed candidate; withdraw, drain and restore ran",
            )
        )
    finally:
        for server in (original_server, candidate_server):
            sandbox.stop_server(server)

    backup = sandbox.path("stuff", "state-backup")
    store.put("drill/generation-2.txt", b"second generation\n")
    store.stop()
    if backup.exists():
        shutil.rmtree(backup)
    shutil.copytree(store.state, backup)
    store.start()
    store.put("drill/later.txt", b"written after the snapshot\n")
    store.stop()
    _restore_tree(backup, store.state)
    store.name = f"{store.name}-restored"
    # ctrs can attach a new container to a bind mount the previous one has not released yet.
    time.sleep(1)
    store.start()
    restored = store.object(SYNTHETIC_OBJECT_KEY)
    status, _ = store.get("drill/later.txt")
    if restored != SYNTHETIC_OBJECT or status == 200:
        raise DrillError("stuff: the scratch store state rollback did not restore the snapshot")
    results.append(
        PathResult(
            "stuff",
            "state",
            "stuff-store-data",
            True,
            "store data, versions and IAM restored from a local snapshot; the later object is gone",
        )
    )
    return results


def _render_files(root: Path, scope: str) -> dict[str, bytes]:
    from .adapters import render_scope

    inventory = Inventory.load(root)
    return {item.path: item.content for item in render_scope(scope, root, inventory)}


def _edge_valid(files: dict[str, bytes]) -> bool:
    caddy = files["/etc/stuff-native/edge/Caddyfile"].decode("utf-8", "replace")
    core = files["/etc/stuff-native/edge/Corefile"].decode("utf-8", "replace")
    if "iac-drill-invalid" in caddy or "iac-drill-invalid" in core:
        return False
    if caddy.count("{") != caddy.count("}"):
        return False
    if ".:53" not in core:
        return False
    for path, content in files.items():
        if path.startswith("/etc/init.d/") and not content.startswith(b"#!/sbin/openrc-run"):
            return False
    return True


def _install(target: Path, files: dict[str, bytes]) -> None:
    for path, content in files.items():
        destination = target / path.lstrip("/")
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(content)


def _snapshot(source: Path, destination: Path) -> None:
    if destination.exists():
        shutil.rmtree(destination)
    shutil.copytree(source, destination)


def _restore_tree(source: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    for child in destination.iterdir():
        if child.is_dir():
            shutil.rmtree(child)
        else:
            child.unlink()
    for child in source.iterdir():
        if child.is_dir():
            shutil.copytree(child, destination / child.name)
        else:
            shutil.copy2(child, destination / child.name)
    for current, directories, files in os.walk(destination):
        os.chmod(current, 0o777)
        for name in directories:
            os.chmod(Path(current) / name, 0o777)
        for name in files:
            os.chmod(Path(current) / name, 0o666)


def drill_edge(sandbox: Sandbox) -> tuple[list[PathResult], list[ReconstructResult]]:
    files = _render_files(sandbox.root, "edge")
    target = sandbox.path("edge", "target")
    previous = sandbox.path("edge", "previous")
    _install(target, files)
    _snapshot(target, previous)
    candidate = dict(files)
    candidate["/etc/stuff-native/edge/Caddyfile"] = files["/etc/stuff-native/edge/Caddyfile"] + b"\niac-drill-invalid\n"
    _install(target, candidate)
    if _edge_valid({path: (target / path.lstrip("/")).read_bytes() for path in files}):
        raise DrillError("edge: the candidate configuration unexpectedly validated")
    _snapshot(previous, target)
    actual = {path: (target / path.lstrip("/")).read_bytes() for path in files}
    if actual != files:
        raise DrillError("edge: rollback did not restore the committed bytes")
    return (
        [
            PathResult("edge", "application", "edge-config", True, f"restored {len(files)} files after a failed candidate"),
            PathResult("edge", "state", "edge-stateless", True, "no persistent edge state is restored by this path"),
        ],
        [],
    )


def _stats_service(root: Path) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    script = root / "rc-service"
    script.write_text(
        "#!/bin/sh\n"
        "set -eu\n"
        "name=$1\n"
        "action=$2\n"
        "state=$3\n"
        "case \"$name:$action\" in\n"
        "  stats:restart)\n"
        "    binary=$(cat \"$state/usr/local/bin/stats\")\n"
        "    case \"$binary\" in *broken*) echo 'agent health failed' >&2; exit 1 ;; esac\n"
        "    printf '%s\\n' \"$binary\" > \"$state/run/service\"\n"
        "    ;;\n"
        "  stats-node.main:restart)\n"
        "    . \"$state/etc/conf.d/stats-node.main\"\n"
        "    test -f \"$state/opt/stats-node/releases/$stats_release/cloudflare/src/node/main.mjs\" || { echo 'guest health failed' >&2; exit 1; }\n"
        "    printf '%s\\n' \"$stats_release\" > \"$state/run/service\"\n"
        "    ;;\n"
        "  *) exit 2 ;;\n"
        "esac\n",
        encoding="utf-8",
    )
    script.chmod(0o755)
    return script


def drill_stats(sandbox: Sandbox) -> tuple[list[PathResult], list[ReconstructResult]]:
    target = sandbox.path("stats", "target")
    service = _stats_service(target)
    (target / "usr/local/bin").mkdir(parents=True)
    (target / "run").mkdir(parents=True)
    (target / "usr/local/bin/stats.prev").write_bytes(b"good-agent\n")
    (target / "usr/local/bin/stats").write_bytes(b"broken-agent\n")
    try:
        sandbox.command(["sh", str(service), "stats", "restart", str(target)])
    except DrillError:
        pass
    else:
        raise DrillError("stats: the broken agent was accepted")
    (target / "usr/local/bin/stats.new").write_bytes((target / "usr/local/bin/stats.prev").read_bytes())
    shutil.move(target / "usr/local/bin/stats.new", target / "usr/local/bin/stats")
    sandbox.command(["sh", str(service), "stats", "restart", str(target)])
    if (target / "usr/local/bin/stats").read_bytes() != b"good-agent\n":
        raise DrillError("stats: the previous agent binary was not restored")

    (target / "etc/conf.d").mkdir(parents=True)
    for release in ("aaaa11112222", "bbbb33334444"):
        directory = target / "opt/stats-node/releases" / release / "cloudflare/src/node"
        directory.mkdir(parents=True)
        if release.startswith("aaaa"):
            (directory / "main.mjs").write_text("main\n", encoding="utf-8")
    conf = target / "etc/conf.d/stats-node.main"
    conf.write_text("stats_release=bbbb33334444\nstats_data=/var/lib/stats-node/main\nstats_listen=127.0.0.1:8080\n", encoding="utf-8")
    try:
        sandbox.command(["sh", str(service), "stats-node.main", "restart", str(target)])
    except DrillError:
        pass
    else:
        raise DrillError("stats: the broken guest release was accepted")
    conf.write_text("stats_release=aaaa11112222\nstats_data=/var/lib/stats-node/main\nstats_listen=127.0.0.1:8080\n", encoding="utf-8")
    sandbox.command(["sh", str(service), "stats-node.main", "restart", str(target)])
    if (target / "run/service").read_text(encoding="utf-8") != "aaaa11112222\n":
        raise DrillError("stats: the previous guest release was not restored")

    database = target / "var/lib/stats-node/main/stats.sqlite"
    database.parent.mkdir(parents=True)
    connection = sqlite3.connect(database)
    try:
        connection.execute("create table hosts (id text primary key)")
        connection.execute("insert into hosts values ('lisa')")
        connection.commit()
    finally:
        connection.close()
    backup = target / "var/lib/stats-node/backup.sqlite"
    shutil.copyfile(database, backup)
    connection = sqlite3.connect(database)
    try:
        connection.execute("delete from hosts")
        connection.commit()
    finally:
        connection.close()
    shutil.copyfile(backup, database)
    connection = sqlite3.connect(database)
    try:
        rows = connection.execute("select id from hosts").fetchall()
    finally:
        connection.close()
    if rows != [("lisa",)]:
        raise DrillError("stats: the SQLite restore did not return the snapshot rows")
    return (
        [
            PathResult("stats", "application", "stats-agent", True, "stats.prev restored and the service restarted healthy"),
            PathResult("stats", "application", "stats-guest", True, "previous stats-node release restored and restarted healthy"),
            PathResult("stats", "state", "stats-sqlite", True, "SQLite rows restored from a local file copy, separate from the release"),
        ],
        [],
    )


def drill_usr(sandbox: Sandbox) -> tuple[list[PathResult], list[ReconstructResult]]:
    files = _render_files(sandbox.root, "usr")
    target = sandbox.path("usr", "target")
    previous = sandbox.path("usr", "previous")
    for path, content in files.items():
        destination = target / path.lstrip("/")
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(content)
    _snapshot(target, previous)
    policy = json.loads(files["/usr/tailscale/policy.json"])
    policy["hosts"]["lisa"] = "100.0.0.1"
    candidate = dict(files)
    candidate["/usr/tailscale/policy.json"] = json.dumps(policy, indent=2).encode()
    for path, content in candidate.items():
        destination = target / path.lstrip("/")
        destination.write_bytes(content)
    inventory = Inventory.load(sandbox.root)
    live = json.loads((target / "usr/tailscale/policy.json").read_bytes())
    if live.get("hosts") == inventory.host_map():
        raise DrillError("usr: the candidate policy unexpectedly matched the inventory")
    _snapshot(previous, target)
    for path, content in files.items():
        if (target / path.lstrip("/")).read_bytes() != content:
            raise DrillError(f"usr: {path} did not return to the committed bytes")
    return (
        [
            PathResult("usr", "application", "usr-files", True, "policy and setup config restored byte-identical"),
            PathResult("usr", "state", "usr-stateless", True, "live Tailscale and Cloudflare apply remain owner-run"),
        ],
        [],
    )


def real_gate_errors(
    inputs: tuple[InputState, ...],
    reconstruction: tuple[ReconstructResult, ...],
    scopes: tuple[str, ...] = ADOPTED,
) -> tuple[str, ...]:
    errors: list[str] = []
    by_id = {item.input.id: item for item in inputs}
    for scope in scopes:
        for name in REAL_INPUTS.get(scope, ()):
            item = by_id.get(name)
            if item is None:
                errors.append(f"{name}: real recovery requires this input; it was not reported")
            elif item.status is not InputStatus.VERIFIED:
                errors.append(
                    f"{name}: real recovery requires a verified input; state {item.status.value}: {item.detail}"
                )
    for result in reconstruction:
        if result.ok and result.mode is not ReconstructMode.CONTAINER:
            errors.append(
                f"{result.target}: real recovery requires the real artifact to run; reconstruction was {result.mode}"
            )
    return tuple(errors)


@dataclass
class Report:
    ok: bool
    elapsed_s: float
    started_at: str
    inputs: tuple[InputState, ...]
    reconstruction: tuple[ReconstructResult, ...]
    paths: tuple[PathResult, ...]
    errors: tuple[str, ...]
    probes: tuple[str, ...]
    work: str
    require_real: bool = False

    def synthetic_inputs(self) -> tuple[str, ...]:
        return tuple(item.input.id for item in self.inputs if item.status is InputStatus.SYNTHETIC)

    def coverage_omitted(self) -> tuple[str, ...]:
        lines = []
        for result in self.reconstruction:
            if result.mode is ReconstructMode.SYNTHETIC:
                lines.append(f"{result.target}: synthetic reconstruction; {result.detail}")
        for item in self.inputs:
            if item.status in {InputStatus.SYNTHETIC, InputStatus.NOT_EXERCISED}:
                lines.append(f"{item.input.id}: {item.status.value}; {item.input.effect or item.detail}")
        return tuple(lines)

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "ok": self.ok,
            "require_real": self.require_real,
            "work": self.work,
            "started_at": self.started_at,
            "elapsed_s": self.elapsed_s,
            "inputs": [item.to_json() for item in self.inputs],
            "synthetic_inputs": list(self.synthetic_inputs()),
            "coverage_omitted": list(self.coverage_omitted()),
            "reconstruction": [item.to_json() for item in self.reconstruction],
            "paths": [item.to_json() for item in self.paths],
            "probes": list(self.probes),
            "errors": list(self.errors),
        }

    def render_text(self) -> str:
        lines = []
        for item in self.reconstruction:
            state = "ok" if item.ok else "FAIL"
            lines.append(
                f"{item.target:<10} reconstruct {state:<4} {item.mode:<9} "
                f"expected {item.expected_sha256 or '-'} observed {item.observed_sha256 or '-'}"
            )
            lines.append(f"{'':<10} {item.detail}")
        for item in self.paths:
            state = "ok" if item.ok else "FAIL"
            lines.append(f"{item.scope:<10} {item.kind:<11} {state:<4} {item.detail}")
        if self.synthetic_inputs():
            lines.append("")
            lines.append(f"synthetic inputs: {', '.join(self.synthetic_inputs())}")
        if self.coverage_omitted():
            lines.append("coverage omitted:")
            for line in self.coverage_omitted():
                lines.append(f"  {line}")
        unavailable = [
            item
            for item in self.inputs
            if item.status in {InputStatus.MISSING, InputStatus.INVALID}
        ]
        if unavailable:
            lines.append("")
            for item in unavailable:
                lines.append(
                    f"{item.status.value}: {item.input.id}: {item.detail}; "
                    f"expected {item.expected_sha256 or '-'} observed {item.observed_sha256 or '-'}"
                )
        lines.append("")
        for probe in self.probes:
            lines.append(f"probe: {probe}")
        for error in self.errors:
            lines.append(f"error: {error}")
        lines.append("")
        lines.append(
            f"drill: {'ok' if self.ok else 'failed'} in {self.elapsed_s:.1f}s at {self.work}"
        )
        gate = "not required (local drill)"
        if self.require_real:
            gate = "required, passed" if self.ok else "required, FAILED"
        lines.append(f"real gate: {gate}")
        return "\n".join(lines)


def default_evidence_path() -> Path:
    configured = os.environ.get("IAC_STATE_DIR")
    directory = (
        Path(configured).resolve()
        if configured
        else Path.home() / ".local" / "state" / "iac"
    )
    return directory / "drills" / "latest.json"


def _evidence_error(source: str, location: str, message: str) -> DrillError:
    return DrillError(f"{source}: {location}: {message}")


def _field(document: dict[str, Any], key: str, location: str, source: str) -> Any:
    if key not in document:
        raise _evidence_error(source, f"{location}.{key}", "is missing")
    return document[key]


def _evidence_text(value: Any, location: str, source: str) -> str:
    if not isinstance(value, str) or not value:
        raise _evidence_error(source, location, "expected a non-empty string")
    return value


def _evidence_bool(value: Any, location: str, source: str) -> bool:
    if not isinstance(value, bool):
        raise _evidence_error(source, location, "expected a boolean")
    return value


def _evidence_array(value: Any, location: str, source: str) -> list[Any]:
    if not isinstance(value, list):
        raise _evidence_error(source, location, "expected an array")
    return value


def _evidence_timestamp(value: Any, location: str, source: str) -> str:
    text = _evidence_text(value, location, source)
    if not text.endswith("Z"):
        raise _evidence_error(source, location, "is not a UTC timestamp")
    try:
        moment = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError as error:
        raise _evidence_error(source, location, "is not a UTC timestamp") from error
    if moment.utcoffset() != timezone.utc.utcoffset(None):
        raise _evidence_error(source, location, "is not a UTC timestamp")
    return text


@dataclass(frozen=True)
class ArtifactRef:
    id: str
    name: str
    path: str
    sha256: str

    def to_json(self) -> dict[str, Any]:
        return asdict(self)

    @classmethod
    def from_json(cls, document: Any, location: str, source: str) -> ArtifactRef:
        if not isinstance(document, dict):
            raise _evidence_error(source, location, "expected an object")
        return cls(
            _evidence_text(_field(document, "id", location, source), f"{location}.id", source),
            _evidence_text(_field(document, "name", location, source), f"{location}.name", source),
            _evidence_text(_field(document, "path", location, source), f"{location}.path", source),
            _evidence_text(_field(document, "sha256", location, source), f"{location}.sha256", source),
        )


@dataclass(frozen=True)
class ScopeIdentity:
    scope: str
    inventory_sha256: str
    renderer: str
    configuration_sha256: str
    artifacts_sha256: str
    artifacts: tuple[ArtifactRef, ...]

    def to_json(self) -> dict[str, Any]:
        return {
            "scope": self.scope,
            "inventory_sha256": self.inventory_sha256,
            "renderer": self.renderer,
            "configuration_sha256": self.configuration_sha256,
            "artifacts_sha256": self.artifacts_sha256,
            "artifacts": [artifact.to_json() for artifact in self.artifacts],
        }

    @classmethod
    def from_json(cls, document: Any, location: str, source: str) -> ScopeIdentity:
        if not isinstance(document, dict):
            raise _evidence_error(source, location, "expected an object")
        artifacts = tuple(
            ArtifactRef.from_json(item, f"{location}.artifacts[{index}]", source)
            for index, item in enumerate(
                _evidence_array(
                    _field(document, "artifacts", location, source),
                    f"{location}.artifacts",
                    source,
                )
            )
        )
        return cls(
            scope=_evidence_text(_field(document, "scope", location, source), f"{location}.scope", source),
            inventory_sha256=_evidence_text(
                _field(document, "inventory_sha256", location, source),
                f"{location}.inventory_sha256",
                source,
            ),
            renderer=_evidence_text(
                _field(document, "renderer", location, source), f"{location}.renderer", source
            ),
            configuration_sha256=_evidence_text(
                _field(document, "configuration_sha256", location, source),
                f"{location}.configuration_sha256",
                source,
            ),
            artifacts_sha256=_evidence_text(
                _field(document, "artifacts_sha256", location, source),
                f"{location}.artifacts_sha256",
                source,
            ),
            artifacts=artifacts,
        )


def scope_identity(inventory: Inventory, scope: str) -> ScopeIdentity:
    try:
        if scope not in inventory.scopes:
            raise DrillError(f"{scope}: unknown scope")
        resources = tuple(
            sorted(
                (
                    resource
                    for resource in inventory.resources.values()
                    if resource.scope == scope
                ),
                key=lambda resource: resource.id,
            )
        )
        artifacts = load_artifacts(inventory.root, inventory.hosts)
        renderer, _, configuration = _configuration(scope, inventory)
        owners = {resource.owner for resource in resources}
        selected = tuple(
            ArtifactRef(
                id=artifacts[name].id,
                name=artifacts[name].name,
                path=artifacts[name].path,
                sha256=artifacts[name].sha256,
            )
            for name in sorted(artifacts)
            if artifacts[name].owner in owners
        )
        return ScopeIdentity(
            scope=scope,
            inventory_sha256=_inventory_digest(inventory, scope, resources),
            renderer=renderer,
            configuration_sha256=configuration,
            artifacts_sha256=_artifacts_digest(inventory, resources),
            artifacts=selected,
        )
    except IdentityError as error:
        raise DrillError(f"{error.location}: {error.message}") from error
    except ArtifactError as error:
        raise DrillError(str(error)) from error


def _record(
    document: dict[str, Any], location: str, source: str, fields: dict[str, Any]
) -> dict[str, Any]:
    record = {}
    for key, kind in fields.items():
        value = _field(document, key, location, source)
        if kind is bool:
            record[key] = _evidence_bool(value, f"{location}.{key}", source)
        elif kind is str:
            record[key] = _evidence_text(value, f"{location}.{key}", source)
        elif kind == "text":
            if not isinstance(value, str):
                raise _evidence_error(source, f"{location}.{key}", "expected a string")
            record[key] = value
        elif kind is dict:
            if not isinstance(value, dict):
                raise _evidence_error(source, f"{location}.{key}", "expected an object")
            record[key] = dict(value)
        elif value is not None:
            record[key] = _evidence_text(value, f"{location}.{key}", source)
        else:
            record[key] = None
    return record


@dataclass(frozen=True)
class Evidence:
    schema: int
    produced_at: str
    complete: bool
    revision: str
    tools_sha256: str
    require_real: bool
    offline: bool
    real_gate: str
    ok: bool
    scopes: tuple[str, ...]
    identities: tuple[ScopeIdentity, ...]
    results: tuple[dict[str, Any], ...]
    reconstruction: tuple[dict[str, Any], ...]
    inputs: tuple[dict[str, Any], ...]
    omissions: tuple[str, ...]
    errors: tuple[str, ...]

    def identity(self, scope: str) -> ScopeIdentity | None:
        return next((item for item in self.identities if item.scope == scope), None)

    def scope_results(self, scope: str) -> tuple[dict[str, Any], ...]:
        return tuple(item for item in self.results if item["scope"] == scope)

    def scope_reconstruction(self, scope: str) -> tuple[dict[str, Any], ...]:
        return tuple(item for item in self.reconstruction if item["target"] == scope)

    def input_states(self) -> dict[str, str]:
        return {str(item["id"]): str(item["state"]) for item in self.inputs}

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": EVIDENCE_SCHEMA,
            "kind": EVIDENCE_KIND,
            "produced_at": self.produced_at,
            "complete": self.complete,
            "implementation": {
                "revision": self.revision,
                "tools_sha256": self.tools_sha256,
            },
            "mode": {
                "require_real": self.require_real,
                "offline": self.offline,
                "real_gate": self.real_gate,
            },
            "ok": self.ok,
            "scopes": list(self.scopes),
            "identities": {
                identity.scope: identity.to_json() for identity in self.identities
            },
            "results": [dict(item) for item in self.results],
            "reconstruction": [dict(item) for item in self.reconstruction],
            "inputs": [dict(item) for item in self.inputs],
            "omissions": list(self.omissions),
            "errors": list(self.errors),
        }

    @classmethod
    def from_json(cls, document: Any, source: str) -> Evidence:
        if not isinstance(document, dict):
            raise _evidence_error(source, "document", "expected an object")
        if document.get("schema") != EVIDENCE_SCHEMA:
            raise _evidence_error(source, "schema", f"unsupported schema {document.get('schema')!r}")
        if document.get("kind") != EVIDENCE_KIND:
            raise _evidence_error(source, "kind", f"expected {EVIDENCE_KIND!r}")
        implementation = _field(document, "implementation", "document", source)
        mode = _field(document, "mode", "document", source)
        identities = _field(document, "identities", "document", source)
        for name, value in (
            ("implementation", implementation),
            ("mode", mode),
            ("identities", identities),
        ):
            if not isinstance(value, dict):
                raise _evidence_error(source, name, "expected an object")
        real_gate = _evidence_text(
            _field(mode, "real_gate", "mode", source), "mode.real_gate", source
        )
        if real_gate not in {"passed", "failed", "not-required"}:
            raise _evidence_error(source, "mode.real_gate", f"unsupported mode {real_gate!r}")
        scopes = tuple(
            _evidence_text(item, f"scopes[{index}]", source)
            for index, item in enumerate(
                _evidence_array(
                    _field(document, "scopes", "document", source), "scopes", source
                )
            )
        )
        if len(set(scopes)) != len(scopes):
            raise _evidence_error(source, "scopes", "contains a duplicate scope")
        parsed_identities = []
        for name in sorted(identities):
            identity = ScopeIdentity.from_json(
                identities[name], f"identities.{name}", source
            )
            if identity.scope != name:
                raise _evidence_error(
                    source, f"identities.{name}.scope", f"is {identity.scope!r}"
                )
            parsed_identities.append(identity)
        results = []
        for index, item in enumerate(
            _evidence_array(_field(document, "results", "document", source), "results", source)
        ):
            if not isinstance(item, dict):
                raise _evidence_error(source, f"results[{index}]", "expected an object")
            results.append(
                _record(
                    item,
                    f"results[{index}]",
                    source,
                    {"scope": str, "kind": str, "name": str, "ok": bool, "detail": str},
                )
            )
        reconstruction = []
        for index, item in enumerate(
            _evidence_array(
                _field(document, "reconstruction", "document", source),
                "reconstruction",
                source,
            )
        ):
            if not isinstance(item, dict):
                raise _evidence_error(source, f"reconstruction[{index}]", "expected an object")
            reconstruction.append(
                _record(
                    item,
                    f"reconstruction[{index}]",
                    source,
                    {
                        "target": str,
                        "ok": bool,
                        "mode": str,
                        "detail": "text",
                        "expected_sha256": str | None,
                        "observed_sha256": str | None,
                        "identity": dict,
                    },
                )
            )
        inputs = []
        for index, item in enumerate(
            _evidence_array(_field(document, "inputs", "document", source), "inputs", source)
        ):
            if not isinstance(item, dict):
                raise _evidence_error(source, f"inputs[{index}]", "expected an object")
            record = _record(
                item,
                f"inputs[{index}]",
                source,
                {
                    "id": str,
                    "kind": str,
                    "location": str,
                    "documented_by": str,
                    "state": str,
                    "available": bool,
                    "detail": "text",
                    "expected_sha256": str | None,
                    "observed_sha256": str | None,
                    "effect": "text",
                },
            )
            if record["state"] not in {status.value for status in InputStatus}:
                raise _evidence_error(
                    source,
                    f"inputs[{index}].state",
                    f"unsupported state {record['state']!r}",
                )
            if any(existing["id"] == record["id"] for existing in inputs):
                raise _evidence_error(
                    source, f"inputs[{index}].id", f"duplicate input {record['id']!r}"
                )
            inputs.append(record)
        omissions = tuple(
            _evidence_text(item, f"omissions[{index}]", source)
            for index, item in enumerate(
                _evidence_array(
                    _field(document, "omissions", "document", source),
                    "omissions",
                    source,
                )
            )
        )
        errors = tuple(
            _evidence_text(item, f"errors[{index}]", source)
            for index, item in enumerate(
                _evidence_array(
                    _field(document, "errors", "document", source), "errors", source
                )
            )
        )
        return cls(
            schema=EVIDENCE_SCHEMA,
            produced_at=_evidence_timestamp(
                _field(document, "produced_at", "document", source), "produced_at", source
            ),
            complete=_evidence_bool(
                _field(document, "complete", "document", source), "complete", source
            ),
            revision=_evidence_text(
                _field(implementation, "revision", "implementation", source),
                "implementation.revision",
                source,
            ),
            tools_sha256=_evidence_text(
                _field(implementation, "tools_sha256", "implementation", source),
                "implementation.tools_sha256",
                source,
            ),
            require_real=_evidence_bool(
                _field(mode, "require_real", "mode", source), "mode.require_real", source
            ),
            offline=_evidence_bool(
                _field(mode, "offline", "mode", source), "mode.offline", source
            ),
            real_gate=real_gate,
            ok=_evidence_bool(_field(document, "ok", "document", source), "ok", source),
            scopes=scopes,
            identities=tuple(parsed_identities),
            results=tuple(results),
            reconstruction=tuple(reconstruction),
            inputs=tuple(inputs),
            omissions=omissions,
            errors=errors,
        )


def evidence_omissions(report: Report) -> tuple[str, ...]:
    lines = list(report.coverage_omitted())
    for item in report.inputs:
        if item.status in {InputStatus.MISSING, InputStatus.INVALID}:
            lines.append(f"{item.input.id}: {item.status.value}; {item.input.effect or item.detail}")
    return tuple(dict.fromkeys(lines))


def build_evidence(
    report: Report,
    inventory: Inventory,
    scopes: tuple[str, ...],
    *,
    require_real: bool,
    offline: bool,
) -> Evidence:
    try:
        tools = tools_digest()
    except IdentityError as error:
        raise DrillError(f"{error.location}: {error.message}") from error
    return Evidence(
        schema=EVIDENCE_SCHEMA,
        produced_at=_now(),
        complete=True,
        revision=current_revision(),
        tools_sha256=tools,
        require_real=require_real,
        offline=offline,
        real_gate=(
            "passed"
            if require_real and report.ok
            else "failed"
            if require_real
            else "not-required"
        ),
        ok=report.ok,
        scopes=tuple(scopes),
        identities=tuple(scope_identity(inventory, scope) for scope in scopes),
        results=tuple(item.to_json() for item in report.paths),
        reconstruction=tuple(item.to_json() for item in report.reconstruction),
        inputs=tuple(item.to_json() for item in report.inputs),
        omissions=evidence_omissions(report),
        errors=tuple(report.errors),
    )


def write_evidence(path: Path, evidence: Evidence) -> Path:
    return atomic_json(path.parent, path.name, evidence.to_json())


def _probe_guard(sandbox: Sandbox) -> tuple[str, ...]:
    probes = []
    bad = RecoveryPath("stuff", "state", "probe", ("stuff",), (), ("https://stuff.17166969.xyz/healthz",))
    errors = validate_paths((bad,))
    if not errors:
        raise DrillError("self-dependence probe was not rejected")
    probes.append(f"rejected a recovery path that called {bad.live[0]}")
    try:
        sandbox.command(["ssh", "josh@lisa", "true"])
    except SelfDependentRecovery:
        probes.append("rejected a recovery command that named a production host")
    else:
        raise DrillError("live-command probe was not rejected")
    try:
        sandbox.local_http("https://stuff.17166969.xyz/healthz")
    except SelfDependentRecovery:
        probes.append("rejected a recovery HTTP request outside loopback")
    else:
        raise DrillError("loopback probe was not rejected")
    return tuple(probes)


def run(
    inventory: Inventory,
    root: Path,
    work: Path,
    *,
    scopes: tuple[str, ...] = ADOPTED,
    offline: bool = False,
    keep: bool = False,
    require_real: bool = False,
) -> Report:
    unknown = [scope for scope in scopes if scope not in inventory.scopes]
    if unknown:
        raise DrillError(f"{unknown[0]}: unknown scope")
    root = root.resolve()
    work = work.resolve()
    if work != root and root not in work.parents:
        raise DrillError(f"{work}: drill work must stay inside {root}")
    started = time.monotonic()
    started_at = _now()
    sandbox = Sandbox(root, inventory, work, offline=offline, keep=keep, require_real=require_real)
    paths: list[PathResult] = []
    reconstruction: list[ReconstructResult] = []
    errors: list[str] = []
    probes: tuple[str, ...] = ()
    available: tuple[InputState, ...] = ()
    try:
        try:
            probes = _probe_guard(sandbox)
        except DrillError as error:
            errors.append(f"self-dependence probe: {error}")
        for path in PATHS:
            if path.scope in scopes:
                errors.extend(f"{error}" for error in validate_paths((path,)))
        for scope in scopes:
            try:
                if scope == "edge":
                    results, rebuilt = drill_edge(sandbox)
                elif scope == "stats":
                    results, rebuilt = drill_stats(sandbox)
                elif scope == "usr":
                    results, rebuilt = drill_usr(sandbox)
                elif scope == "stuff":
                    rebuilt_store, store = reconstruct_stuff(sandbox)
                    rebuilt = [rebuilt_store]
                    results = drill_stuff(sandbox, store)
                elif scope == "discover":
                    results, rebuilt = drill_discover(sandbox)
                else:
                    raise DrillError(f"{scope}: no drill")
                paths.extend(results)
                reconstruction.extend(rebuilt)
            except Exception as error:
                prefix = "" if isinstance(error, DrillError) else f"{type(error).__name__}: "
                errors.append(f"{scope}: {prefix}{error}")
        try:
            available = collect_inputs(sandbox)
        except Exception as error:
            errors.append(f"inputs: {type(error).__name__}: {error}")
        for result in reconstruction:
            if not result.ok:
                errors.append(f"{result.target}: reconstruction failed: {result.detail}")
        for scope in scopes:
            if not any(item.scope == scope and item.kind == "application" for item in paths):
                errors.append(f"{scope}: no application rollback ran")
        if require_real:
            errors.extend(real_gate_errors(available, tuple(reconstruction), scopes))
    finally:
        try:
            sandbox.cleanup()
        except Exception as error:
            errors.append(f"cleanup: {type(error).__name__}: {error}")
    elapsed = time.monotonic() - started
    report = Report(
        ok=not errors and all(item.ok for item in paths) and all(item.ok for item in reconstruction),
        elapsed_s=elapsed,
        started_at=started_at,
        inputs=available,
        reconstruction=tuple(reconstruction),
        paths=tuple(paths),
        errors=tuple(errors),
        probes=probes,
        work=str(sandbox.session),
        require_real=require_real,
    )
    return report
