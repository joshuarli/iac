from __future__ import annotations

import fcntl
import os
from pathlib import Path


class LockError(Exception):
    def __init__(self, scope: str) -> None:
        self.scope = scope
        super().__init__(f"{scope}: another apply or plan holds this scope's lock")


class ScopeLock:
    def __init__(self, state_dir: Path, scope: str) -> None:
        self.directory = state_dir / "locks"
        self.scope = scope
        self.path = self.directory / f"{scope}.lock"
        self.descriptor: int | None = None

    def __enter__(self) -> ScopeLock:
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.descriptor = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(self.descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            os.close(self.descriptor)
            self.descriptor = None
            raise LockError(self.scope) from error
        os.ftruncate(self.descriptor, 0)
        os.write(self.descriptor, f"{os.getpid()}\n".encode())
        return self

    def __exit__(self, exc_type, exc, traceback) -> None:
        if self.descriptor is None:
            return
        try:
            fcntl.flock(self.descriptor, fcntl.LOCK_UN)
        finally:
            os.close(self.descriptor)
            self.descriptor = None
