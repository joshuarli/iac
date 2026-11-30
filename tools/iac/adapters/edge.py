from __future__ import annotations

from pathlib import Path

from ..inventory import Inventory
from . import AdapterError, RenderedFile

HOST = "lisa"
UNITS = ("caddy", "dns", "identity", "tunnel")
CONFIGS = ("Caddyfile", "Corefile")


def _read(root: Path, relative: str) -> bytes:
    path = root / relative
    try:
        if not path.is_file():
            raise AdapterError(f"{relative}: missing")
        return path.read_bytes()
    except OSError as error:
        raise AdapterError(f"{relative}: {error.strerror or error}") from error


def render(root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    if HOST not in inventory.hosts:
        raise AdapterError(f"{HOST}: host is not in the inventory")
    if not inventory.hosts[HOST].managed:
        raise AdapterError(f"{HOST}: host is not managed")
    files = []
    for unit in UNITS:
        relative = f"units/edge/{unit}.openrc"
        files.append(
            RenderedFile(
                host=HOST,
                path=f"/etc/init.d/stuff-{unit}",
                source=relative,
                mode=0o755,
                owner="root",
                group="root",
                content=_read(root, relative),
            )
        )
    for config in CONFIGS:
        relative = f"render/edge/{config}"
        files.append(
            RenderedFile(
                host=HOST,
                path=f"/etc/stuff-native/edge/{config}",
                source=relative,
                mode=0o644,
                owner="root",
                group="root",
                content=_read(root, relative),
            )
        )
    return tuple(files)
