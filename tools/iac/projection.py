from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path
from typing import Any

from .adapters import AdapterError, render_scope
from .inventory import Inventory
from .status import Ownership, load_ownership

SCHEMA = 1
KIND = "usr-projection"
SCOPE = "usr"


class ProjectionError(Exception):
    pass


def load(inventory: Inventory, ownership: Ownership | None = None) -> Ownership:
    if ownership is not None:
        return ownership
    return load_ownership(inventory.root, inventory)


def build(inventory: Inventory, scope: str, ownership: Ownership | None = None) -> dict[str, Any]:
    if scope != SCOPE:
        raise ProjectionError(f"project supports only the {SCOPE} scope")
    if scope not in inventory.scopes:
        raise ProjectionError(f"unknown scope {scope!r}")
    state = load(inventory, ownership).scope(scope)
    if state is None:
        raise ProjectionError(f"{scope}: ownership record is missing")
    try:
        rendered = render_scope(scope, inventory.root, inventory)
    except AdapterError as error:
        raise ProjectionError(str(error)) from error
    files = [
        {
            "host": item.host,
            "path": item.path,
            "source": item.source,
            "mode": f"{item.mode:04o}",
            "owner": item.owner,
            "group": item.group,
            "sha256": item.sha256,
        }
        for item in sorted(rendered, key=lambda item: (item.host, item.path))
    ]
    return {
        "schema": SCHEMA,
        "kind": KIND,
        "scope": inventory.scopes[scope].to_json(),
        "hosts": dict(sorted(inventory.host_map().items())),
        "files": files,
        "ownership": state.to_json(),
    }


def render_json(projection: dict[str, Any]) -> str:
    return json.dumps(projection, indent=2, sort_keys=True) + "\n"


def write(path: Path, projection: dict[str, Any]) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(
        prefix=f".{path.name}.", dir=path.parent
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(render_json(projection))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
        raise
    return path
