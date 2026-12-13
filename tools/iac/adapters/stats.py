from __future__ import annotations

import json
import shlex
import tomllib
from pathlib import Path

from ..inventory import Inventory
from ..transport import Transport, TransportError
from . import AdapterError, RenderedFile

GUEST = "stats-recovery-vm"
UNITS = (
    ("lisa", "/etc/local.d/stats-producer-egress.start", "render/edge/stats-producer-egress.start", 0o755),
    ("threadripper", "/etc/init.d/stats-edge", "units/stats/stats-edge.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-edge-identity", "units/stats/stats-edge-identity.openrc", 0o755),
    ("threadripper", "/etc/init.d/stats-local-tunnel", "units/stats/stats-local-tunnel.openrc", 0o755),
    ("threadripper", "/etc/stats-edge/Caddyfile", "render/stats/stats-edge.Caddyfile", 0o644),
    ("threadripper", "/etc/conf.d/stats-recovery-vm", "render/stats/stats-recovery-vm.conf", 0o600),
)


def _read(root: Path, relative: str) -> bytes:
    path = root / relative
    try:
        if not path.is_file():
            raise AdapterError(f"{relative}: missing")
        return path.read_bytes()
    except OSError as error:
        raise AdapterError(f"{relative}: {error.strerror or error}") from error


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
    errors.extend(_dns(inventory, transport))
    return tuple(errors)
