from __future__ import annotations

import json
import shlex
import tomllib
from pathlib import Path

from ..artifacts import ArtifactError, load as load_artifacts, verify as verify_artifacts
from ..inventory import Inventory
from ..transport import Transport, TransportError
from . import AdapterError, RenderedFile

AGENT_PATH = "/usr/local/bin/stats"
AGENT_HOSTS = ("lisa", "threadripper", "stuff-primary", "stats-recovery-vm")
GUEST = "stats-recovery-vm"
GUEST_CONF = "render/stats/stats-node.main.conf"
OBSERVER_HOST = "threadripper"
OBSERVER_SOURCE = "render/stats/stats-observer.openrc"
OBSERVER_HTTP = (
    "niceforge=https://niceforge.17166969.xyz/api/forge/v1/health",
    "crates=https://crates.17166969.xyz/current/registry/config.json",
    "npm=https://npm.17166969.xyz/current/",
    "pypi=https://pypi.17166969.xyz/current/simple/",
    "mirror=https://mirror.17166969.xyz/current/SHA256SUMS",
)
OBSERVER_TCP = ("niceforge-ssh=100.98.145.91:12222",)
GUEST_CHECK = r"""
set -eu
. /etc/conf.d/stats-node.main
printf 'release=%s\n' "$stats_release"
printf 'data=%s\n' "$stats_data"
printf 'listen=%s\n' "$stats_listen"
printf 'main=%s\n' "$(readlink /etc/init.d/stats-node.main)"
printf 'manifest=%s\n' "$(wc -c < "/opt/stats-node/releases/$stats_release/MANIFEST.sha256")"
stat -c 'data_meta=%a %U %G' "$stats_data"
wget -q -O - "http://${stats_listen}/health"
"""
UNITS = (
    ("lisa", "/etc/init.d/stats", "units/stats/stats-legacy.openrc", 0o755),
    ("lisa", "/etc/local.d/stats-producer-egress.start", "render/edge/stats-producer-egress.start", 0o755),
    ("threadripper", "/etc/init.d/stats", "units/stats/stats-legacy.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-edge", "units/stats/stats-edge.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-edge-identity", "units/stats/stats-edge-identity.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-local-tunnel", "units/stats/stats-local-tunnel.openrc", 0o755),
    ("threadripper", "/etc/stats-edge/Caddyfile", "render/stats/stats-edge.Caddyfile", 0o644),
    ("threadripper", "/etc/init.d/stats-observer", "render/stats/stats-observer.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-recovery-vm", "units/stats/stats-recovery-vm.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-recovery-vm-watchdog", "units/stats/stats-recovery-vm-watchdog.openrc", 0o755),
    ("threadripper", "/etc/conf.d/stats-recovery-vm", "render/stats/stats-recovery-vm.conf", 0o600),
    ("stuff-primary", "/etc/init.d/stats", "units/stats/stats.openrc", 0o755),
    ("stats-recovery-vm", "/etc/init.d/stats", "units/stats/stats.openrc", 0o755),
    ("stats-recovery-vm", "/etc/init.d/stats-node", "units/stats/stats-node.openrc", 0o755),
    ("stats-recovery-vm", "/etc/conf.d/stats-node.main", GUEST_CONF, 0o644),
)


def _read(root: Path, relative: str) -> bytes:
    path = root / relative
    try:
        if not path.is_file():
            raise AdapterError(f"{relative}: missing")
        return path.read_bytes()
    except OSError as error:
        raise AdapterError(f"{relative}: {error.strerror or error}") from error


def _conf(content: bytes) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in content.decode("utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip()
    return values


def _observer_targets(content: bytes) -> tuple[tuple[str, ...], tuple[str, ...]]:
    line = next(
        (line for line in content.decode("utf-8").splitlines() if line.startswith("command_args=")),
        None,
    )
    if line is None:
        raise ValueError("missing command_args")
    outer = shlex.split(line.split("=", 1)[1])
    if len(outer) != 1:
        raise ValueError("command_args is not a single shell word")
    tokens = shlex.split(outer[0])
    http: list[str] = []
    tcp: list[str] = []
    for index, token in enumerate(tokens[:-1]):
        if token == "--http":
            http.extend(tokens[index + 1].split(","))
        elif token == "--tcp":
            tcp.extend(tokens[index + 1].split(","))
    return tuple(http), tuple(tcp)


def render(root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    for host in {item[0] for item in UNITS}:
        if host not in inventory.hosts:
            raise AdapterError(f"{host}: host is not in the inventory")
        if not inventory.hosts[host].managed:
            raise AdapterError(f"{host}: host is not managed")
    return tuple(
        RenderedFile(
            host=host,
            path=path,
            source=source,
            mode=mode,
            owner="root",
            group="root",
            content=_read(root, source),
        )
        for host, path, source, mode in UNITS
    )


def _agent(inventory: Inventory, transport: Transport) -> tuple[str, ...]:
    try:
        artifacts = load_artifacts(inventory.root, inventory.hosts)
    except ArtifactError as error:
        return (f"stats agent: {error}",)
    selected = {
        name: artifact
        for name, artifact in artifacts.items()
        if artifact.owner == "stats" and artifact.path == AGENT_PATH and artifact.host in AGENT_HOSTS
    }
    covered = {artifact.host for artifact in selected.values()}
    missing = tuple(host for host in AGENT_HOSTS if host not in covered)
    if missing:
        return (f"stats agent: no artifact for {', '.join(missing)}",)
    return verify_artifacts(selected, inventory.hosts, transport).errors


def _guest(inventory: Inventory, transport: Transport) -> tuple[str, ...]:
    host = inventory.hosts.get(GUEST)
    if host is None:
        return (f"{GUEST}: host is not in the inventory",)
    expected = _conf(_read(inventory.root, GUEST_CONF))
    try:
        result = transport.run(host, GUEST_CHECK)
    except TransportError as error:
        return (f"{GUEST}: {error}",)
    lines = result.stdout.splitlines()
    values = dict(line.split("=", 1) for line in lines if "=" in line and not line.startswith("{"))
    errors: list[str] = []
    release = values.get("release", "")
    if not release:
        errors.append(f"{GUEST}: stats_node_main reports no release")
    if release != expected.get("stats_release"):
        errors.append(f"{GUEST}: release {release or '<missing>'}, expected {expected.get('stats_release')}")
    if values.get("data") != expected.get("stats_data"):
        errors.append(f"{GUEST}: data {values.get('data', '<missing>')}, expected {expected.get('stats_data')}")
    if values.get("main") != "stats-node":
        errors.append(f"{GUEST}: stats-node.main points to {values.get('main', '<missing>')}")
    manifest = values.get("manifest", "0")
    if not manifest.isdigit() or int(manifest) <= 0:
        errors.append(f"{GUEST}: release manifest is missing")
    if values.get("data_meta") != "700 stats-node stats-node":
        errors.append(f"{GUEST}: data directory is {values.get('data_meta', '<missing>')}")
    try:
        document = json.loads(lines[-1])
    except (IndexError, json.JSONDecodeError):
        errors.append(f"{GUEST}: health response is not JSON")
    else:
        if document.get("service") != "stats":
            errors.append(f"{GUEST}: health service is {document.get('service')!r}")
        if document.get("status") not in {"ok", "degraded"}:
            errors.append(f"{GUEST}: health status is {document.get('status')!r}")
        if document.get("release") != f"stats-node-{release}":
            errors.append(f"{GUEST}: health release is {document.get('release')!r}")
    return tuple(errors)


def _observer(inventory: Inventory, transport: Transport) -> tuple[str, ...]:
    host = inventory.hosts.get(OBSERVER_HOST)
    if host is None:
        return (f"{OBSERVER_HOST}: host is not in the inventory",)
    errors: list[str] = []
    try:
        http, tcp = _observer_targets(_read(inventory.root, OBSERVER_SOURCE))
    except (AdapterError, ValueError) as error:
        errors.append(f"{OBSERVER_SOURCE}: {error}")
    else:
        if http != OBSERVER_HTTP:
            errors.append(f"{OBSERVER_SOURCE}: http targets are {http}, expected {OBSERVER_HTTP}")
        if tcp != OBSERVER_TCP:
            errors.append(f"{OBSERVER_SOURCE}: tcp targets are {tcp}, expected {OBSERVER_TCP}")
    try:
        transport.run(host, "rc-service stats-observer status")
    except TransportError as error:
        errors.append(f"stats-observer: {error}")
    return tuple(errors)


def _dns(inventory: Inventory, transport: Transport) -> tuple[str, ...]:
    try:
        desired = tomllib.loads(_read(inventory.root, "render/stats/dns.toml").decode())
        cloudflare = tomllib.loads(_read(inventory.root, "inventory/shared/cloudflare.toml").decode())
        zone_id = cloudflare["zone"]["id"]
        if desired["zone"] != cloudflare["zone"]["name"]:
            return ("Stats DNS record belongs to a different Cloudflare zone",)
        expected = {key: desired[key] for key in ("name", "type", "content", "proxied", "ttl")}
        host = inventory.hosts[GUEST]
        if host.placement is None or inventory.hosts[host.placement].tailnet != expected["content"]:
            return ("Stats DNS does not select the receiver placement's tailnet address",)
        url = f"https://api.cloudflare.com/client/v4/zones/{zone_id}/dns_records?name={expected['name']}"
        response = transport.run(
            inventory.hosts[host.placement],
            ". /etc/stats-edge/ingress.env\n"
            "printf 'header = \"Authorization: Bearer %s\"\\n' \"$CF_API_TOKEN\" | "
            f"curl -fsS --config - --max-time 10 {shlex.quote(url)}",
        )
        document = json.loads(response.stdout)
        if document.get("success") is True and len(document["result"]) == 1:
            actual = document["result"][0]
            if all(actual.get(key) == value for key, value in expected.items()):
                return ()
        return ("Stats has no matching DNS-only Cloudflare record",)
    except (AdapterError, TransportError, ValueError, KeyError, TypeError, AttributeError) as error:
        return (f"Stats DNS verification: {error}",)


def verify(inventory: Inventory, transport: Transport) -> tuple[str, ...]:
    errors: list[str] = []
    errors.extend(_agent(inventory, transport))
    errors.extend(_guest(inventory, transport))
    errors.extend(_observer(inventory, transport))
    errors.extend(_dns(inventory, transport))
    return tuple(errors)
