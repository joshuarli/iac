from __future__ import annotations

import importlib
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from types import ModuleType

from ..inventory import HOST_ID, Inventory


class AdapterError(Exception):
    pass


@dataclass(frozen=True)
class RenderedFile:
    host: str
    path: str
    source: str
    mode: int
    owner: str
    group: str
    content: bytes

    @property
    def sha256(self) -> str:
        return sha256(self.content).hexdigest()


def adapter_for(scope: str) -> ModuleType:
    if not HOST_ID.fullmatch(scope):
        raise AdapterError(f"{scope!r}: invalid scope name")
    module = f".{scope.replace('-', '_')}"
    try:
        return importlib.import_module(module, __name__)
    except ModuleNotFoundError as error:
        if error.name == f"{__name__}{module}":
            raise AdapterError(f"{scope}: no renderer for this scope") from None
        raise AdapterError(f"{scope}: adapter import failed: {error}") from error
    except ImportError as error:
        raise AdapterError(f"{scope}: adapter import failed: {error}") from error


def render_scope(scope: str, root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    return adapter_for(scope).render(root, inventory)
