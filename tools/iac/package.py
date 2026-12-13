"""Build a schema 2 artifact (archive and descriptor) from a release tree."""

from __future__ import annotations

import gzip
import hashlib
import io
import json
import os
import shutil
import stat
import tarfile
import tempfile
from datetime import UTC, datetime
from pathlib import Path

from . import deploy as contract
from .deploy import CONTAINER, NATIVE, ContainerDesired, Descriptor, DescriptorFile, Desired
from .plan import atomic_bytes


class PackageError(Exception):
    pass


def _entries(tree: Path) -> list[tuple[str, Path, os.stat_result]]:
    if not tree.is_dir() or tree.is_symlink():
        raise PackageError(f"{tree}: the release tree must be a directory")
    found: list[tuple[str, Path, os.stat_result]] = []
    for directory, names, files in os.walk(tree, followlinks=False):
        for name in sorted(names + files):
            path = Path(directory) / name
            info = path.lstat()
            relative = path.relative_to(tree).as_posix()
            try:
                relative.encode()
            except UnicodeEncodeError:
                raise PackageError(f"{path!r}: file names must be UTF-8") from None
            if stat.S_ISDIR(info.st_mode):
                continue
            if not (stat.S_ISREG(info.st_mode) or stat.S_ISLNK(info.st_mode)):
                raise PackageError(f"{path}: only regular files and links can be packaged")
            found.append((relative, path, info))
    if not found:
        raise PackageError(f"{tree}: the release tree is empty")
    return sorted(found, key=lambda item: item[0])


def _archive(entries: list[tuple[str, Path, os.stat_result]]) -> tuple[bytes, list[DescriptorFile]]:
    files: list[DescriptorFile] = []
    raw = io.BytesIO()
    with gzip.GzipFile(fileobj=raw, mode="wb", mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode="w", format=tarfile.PAX_FORMAT) as tar:
            for relative, path, info in entries:
                member = tarfile.TarInfo(relative)
                member.mtime = 0
                member.uid = member.gid = 0
                member.uname = member.gname = ""
                if stat.S_ISLNK(info.st_mode):
                    target = os.readlink(path)
                    member.type = tarfile.SYMTYPE
                    member.linkname = target
                    member.mode = 0o777
                    tar.addfile(member)
                    encoded = target.encode()
                    files.append(DescriptorFile(relative, "0777", hashlib.sha256(encoded).hexdigest(), len(encoded), target))
                    continue
                mode = stat.S_IMODE(info.st_mode)
                if mode & ~0o777:
                    raise PackageError(f"{path}: setuid, setgid and sticky bits cannot be packaged")
                content = path.read_bytes()
                member.size = len(content)
                member.mode = mode
                tar.addfile(member, io.BytesIO(content))
                files.append(DescriptorFile(relative, f"{mode:04o}", hashlib.sha256(content).hexdigest(), len(content)))
    return raw.getvalue(), files


def _values(pairs: tuple[str, ...], secrets: tuple[str, ...]) -> dict[str, object]:
    variables: dict[str, str] = {}
    for pair in pairs:
        name, separator, value = pair.partition("=")
        if not separator:
            raise PackageError(f"--var {pair!r}: expected NAME=VALUE")
        if name in variables:
            raise PackageError(f"--var {name}: given twice")
        variables[name] = value
    return {"vars": variables, "secrets": list(secrets)}


def package(
    desired: Desired | ContainerDesired,
    tree: Path,
    out: Path,
    *,
    revision: str,
    executable: str | None = None,
    image: str | None = None,
    user: str | None = None,
    variables: tuple[str, ...] = (),
    secrets: tuple[str, ...] = (),
    built_at: datetime | None = None,
) -> Descriptor:
    """Write <release>.tar.gz and artifact.json for desired's target into out; return the verified descriptor."""
    target = desired.target
    kind = CONTAINER if isinstance(desired, ContainerDesired) else NATIVE
    if kind == NATIVE and (executable is None or image is not None or user is not None):
        raise PackageError(f"{target.label} is native: pass --executable and no --image or --user")
    if kind == CONTAINER and (image is None or user is None or executable is not None):
        raise PackageError(f"{target.label} is a container: pass --image and --user and no --executable")
    if not contract.REVISION.fullmatch(revision):
        raise PackageError("--revision must be the full 40-hex source revision")
    data, files = _archive(_entries(tree))
    release = revision[:12]
    name = f"{target.workload}-{target.environment}-{release}.tar.gz"
    document = {
        "schema": contract.SCHEMA,
        "workload": target.workload,
        "environment": target.environment,
        "kind": kind,
        "source_revision": revision,
        "release": release,
        "archive": {"path": name, "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)},
        "tree_sha256": contract.tree_sha256(tuple(files)),
        "files": [
            {"path": item.path, "link": item.link}
            if item.link is not None
            else {"path": item.path, "mode": item.mode, "sha256": item.sha256, "bytes": item.bytes}
            for item in files
        ],
        "entry": {"executable": executable} if kind == NATIVE else {"image": image, "user": user},
        "values": _values(variables, secrets),
        "built_at": (built_at or datetime.now(UTC)).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    out.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".package-", dir=out))
    try:
        atomic_bytes(staging, name, data)
        atomic_bytes(staging, "artifact.json", (json.dumps(document, indent=2, sort_keys=True) + "\n").encode())
        try:
            descriptor = contract.load_descriptor(staging / "artifact.json")
            contract.bind(descriptor, target)
            contract.verify_archive(descriptor, hashlib.sha256(data).hexdigest(), len(data))
        except contract.DeployError as error:
            raise PackageError(str(error)) from error
        os.replace(staging / name, out / name)
        os.replace(staging / "artifact.json", out / "artifact.json")
    finally:
        shutil.rmtree(staging, ignore_errors=True)
    return contract.load_descriptor(out / "artifact.json")
