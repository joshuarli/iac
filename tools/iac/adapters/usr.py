from __future__ import annotations

import json
import os
import tomllib
from pathlib import Path
from typing import Any

from ..inventory import Inventory
from . import AdapterError, RenderedFile

CONFIG = "inventory/shared/tailscale.toml"
SCHEMA = 1
KEYS = {"schema", "usr_root", "files"}
FILE_KEYS = {"policy", "worker_config", "usr_policy", "usr_worker_config"}


def _config(root: Path) -> dict[str, Any]:
    path = root / CONFIG
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise AdapterError(f"{CONFIG}: missing") from None
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as error:
        raise AdapterError(f"{CONFIG}: {error}") from error
    if not isinstance(data, dict):
        raise AdapterError(f"{CONFIG}: expected a table")
    if set(data) != KEYS:
        raise AdapterError(f"{CONFIG}: expected {', '.join(sorted(KEYS))}")
    if data["schema"] != SCHEMA:
        raise AdapterError(f"{CONFIG}: unsupported schema {data['schema']!r}")
    if not isinstance(data["usr_root"], str) or not data["usr_root"]:
        raise AdapterError(f"{CONFIG}: usr_root must be a non-empty string")
    files = data["files"]
    if not isinstance(files, dict) or set(files) != FILE_KEYS:
        raise AdapterError(f"{CONFIG}: files must name {', '.join(sorted(FILE_KEYS))}")
    for key, value in files.items():
        if not isinstance(value, str) or not value:
            raise AdapterError(f"{CONFIG}: files.{key} must be a non-empty string")
        if Path(value).is_absolute() or ".." in Path(value).parts:
            raise AdapterError(f"{CONFIG}: files.{key} must stay inside its root")
    return data


def _read(root: Path, relative: str) -> bytes:
    path = root / relative
    try:
        if not path.is_file():
            raise AdapterError(f"{relative}: missing")
        return path.read_bytes()
    except OSError as error:
        raise AdapterError(f"{relative}: {error.strerror or error}") from error


def render(root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    config = _config(root)
    files = config["files"]
    return (
        RenderedFile(
            host="work",
            path="/usr/tailscale/policy.json",
            source=files["policy"],
            mode=0o644,
            owner="josh",
            group="staff",
            content=_read(root, files["policy"]),
        ),
        RenderedFile(
            host="work",
            path="/usr/host/workers/setup/worker.config.json",
            source=files["worker_config"],
            mode=0o644,
            owner="josh",
            group="staff",
            content=_read(root, files["worker_config"]),
        ),
    )


def _usr_root(inventory: Inventory, config: dict[str, Any]) -> Path:
    configured = os.environ.get("IAC_USR_ROOT")
    return Path(configured or config["usr_root"]).expanduser().resolve()


def verify(inventory: Inventory, transport: object) -> tuple[str, ...]:
    del transport
    errors: list[str] = []
    config = _config(inventory.root)
    files = config["files"]
    root = _usr_root(inventory, config)
    for key, source in (("policy", "usr_policy"), ("worker_config", "usr_worker_config")):
        expected = _read(inventory.root, files[key])
        actual = root / files[source]
        try:
            if not actual.is_file():
                errors.append(f"{actual}: missing")
                continue
            if actual.read_bytes() != expected:
                errors.append(f"{actual}: differs from {files[key]}")
        except OSError as error:
            errors.append(f"{actual}: {error.strerror or error}")
    try:
        policy = json.loads(_read(inventory.root, files["policy"]))
    except json.JSONDecodeError as error:
        errors.append(f"{files['policy']}: invalid JSON: {error.msg}")
    else:
        hosts = policy.get("hosts") if isinstance(policy, dict) else None
        if not isinstance(hosts, dict):
            errors.append(f"{files['policy']}: hosts must be an object")
        elif hosts != inventory.host_map():
            errors.append(f"{files['policy']}: hosts do not match inventory/hosts.toml")
    return tuple(errors)
