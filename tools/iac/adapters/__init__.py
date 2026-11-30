from __future__ import annotations

import importlib
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from types import ModuleType

from ..inventory import Inventory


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
    try:
        return importlib.import_module(f".{scope}", __name__)
    except ModuleNotFoundError as error:
        if error.name == f"{__name__}.{scope}":
            raise AdapterError(f"{scope}: no renderer for this scope") from None
        raise


def render_scope(scope: str, root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    return adapter_for(scope).render(root, inventory)
