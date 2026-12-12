from __future__ import annotations

import hashlib
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import time
import tomllib
import urllib.request
from pathlib import Path
from typing import Any, Callable, Iterable

SCOPES = ("stats", "stuff", "discover", "usr")
REVISION = re.compile(r"^[0-9a-f]{40}$")
JAQ_ASSETS = {
    "x86_64": ("jaq-x86_64-unknown-linux-musl.tar.xz", "JAQ_SHA256_X86_64"),
    "aarch64": ("jaq-aarch64-unknown-linux-musl.tar.xz", "JAQ_SHA256_AARCH64"),
}
USAGE = "usage: python -m tools.iac.workflow jaq|siblings|versions"


class WorkflowError(Exception):
    pass


def machine_key(machine: str) -> str:
    key = machine.strip().lower()
    if key in ("x86_64", "amd64"):
        return "x86_64"
    if key in ("aarch64", "arm64"):
        return "aarch64"
    raise WorkflowError(f"no pinned jaq asset for {machine}")


def jaq_asset(machine: str) -> tuple[str, str]:
    return JAQ_ASSETS[machine_key(machine)]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def append_env(path: Path, values: Iterable[tuple[str, str]]) -> None:
    lines = "".join(f"{name}={value}\n" for name, value in values)
    with path.open("a", encoding="utf-8") as target:
        target.write(lines)


def append_path(path: Path, value: str) -> None:
    with path.open("a", encoding="utf-8") as target:
        target.write(f"{value}\n")


def _require(name: str) -> str:
    value = os.environ.get(name, "")
    if not value:
        raise WorkflowError(f"{name} is not set")
    return value


def _extract_runtime(archive: Path, stem: str, destination: Path) -> Path:
    with tarfile.open(archive, "r:xz") as tar:
        members = [
            member
            for member in tar.getmembers()
            if Path(member.name).name == stem and member.isfile()
        ]
        if len(members) != 1:
            raise WorkflowError(f"{archive} does not contain one regular {stem}")
        source = tar.extractfile(members[0])
        if source is None:
            raise WorkflowError(f"{archive}: cannot read {stem}")
        target = destination / "jaq"
        with source, target.open("wb") as result:
            shutil.copyfileobj(source, result)
    target.chmod(0o755)
    return target


def _download(
    url: str,
    target: Path,
    opener: Callable[..., Any],
    attempts: int = 3,
) -> None:
    for attempt in range(attempts):
        try:
            with opener(url, timeout=60) as response, target.open("wb") as result:
                shutil.copyfileobj(response, result)
            return
        except OSError:
            if attempt + 1 == attempts:
                raise
            time.sleep(0.5 * (2**attempt))


def install_jaq(
    destination: Path,
    machine: str | None = None,
    opener: Callable[..., Any] = urllib.request.urlopen,
) -> Path:
    version = _require("JAQ_VERSION")
    release = _require("JAQ_RELEASE")
    asset, checksum_name = jaq_asset(machine or platform.machine())
    expected = _require(checksum_name)
    url = f"https://github.com/laputa-systems/jaq/releases/download/{release}/{asset}"
    destination.mkdir(parents=True, exist_ok=True)
    archive = destination / asset
    _download(url, archive, opener)
    observed = sha256_file(archive)
    if observed != expected:
        raise WorkflowError(f"{asset}: {observed}, expected {expected}")
    binary_dir = destination / "bin"
    binary_dir.mkdir(parents=True, exist_ok=True)
    binary = _extract_runtime(archive, asset.removesuffix(".tar.xz"), binary_dir)
    result = subprocess.run(
        [str(binary), "--version"], text=True, capture_output=True, check=False
    )
    output = result.stdout.strip()
    if result.returncode != 0 or not output.startswith(f"jaq {version}"):
        detail = output or result.stderr.strip() or "no version output"
        raise WorkflowError(f"jaq reported {detail!r}, expected jaq {version}")
    return binary


def sibling_commands(
    scope: str, checkout: Path, remote: str, revision: str
) -> tuple[tuple[str, ...], ...]:
    return (
        ("git", "init", "--quiet", str(checkout)),
        ("git", "-C", str(checkout), "remote", "add", "origin", remote),
        ("git", "-C", str(checkout), "fetch", "--quiet", "--depth", "1", "origin", revision),
        ("git", "-C", str(checkout), "checkout", "--quiet", "--detach", "FETCH_HEAD"),
    )


def load_contract(path: Path) -> dict[str, dict[str, str]]:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    if data.get("schema") != 1:
        raise WorkflowError(f"{path}: schema is not 1")
    scopes = data.get("scopes")
    if not isinstance(scopes, dict) or set(scopes) != set(SCOPES):
        raise WorkflowError(f"{path}: scopes must name {', '.join(SCOPES)}")
    contracts: dict[str, dict[str, str]] = {}
    for scope in SCOPES:
        entry = scopes[scope]
        if not isinstance(entry, dict):
            raise WorkflowError(f"{path}: scopes.{scope} must be a table")
        for key in ("repository", "remote", "revision"):
            value = entry.get(key)
            if not isinstance(value, str) or not value:
                raise WorkflowError(f"{path}: scopes.{scope}.{key} is missing")
        if REVISION.match(entry["revision"]) is None:
            raise WorkflowError(f"{path}: scopes.{scope}.revision is not a full revision")
        contracts[scope] = {
            "repository": entry["repository"],
            "remote": entry["remote"],
            "revision": entry["revision"],
        }
    return contracts


def checkout_siblings(
    fixture: Path,
    destination: Path,
    runner: Callable[..., Any] = subprocess.run,
    *,
    public_only: bool = False,
) -> dict[str, str]:
    contracts = load_contract(fixture)
    exported: dict[str, str] = {}
    for scope, contract in contracts.items():
        if public_only and scope == "discover":
            continue
        checkout = destination / contract["repository"]
        checkout.parent.mkdir(parents=True, exist_ok=True)
        for command in sibling_commands(
            scope, checkout, contract["remote"], contract["revision"]
        ):
            runner(command, check=True, text=True, capture_output=True)
        result = runner(
            ("git", "-C", str(checkout), "rev-parse", "HEAD"),
            check=True,
            text=True,
            capture_output=True,
        )
        head = result.stdout.strip()
        if head != contract["revision"]:
            raise WorkflowError(
                f"{scope}: {checkout} is at {head}, expected {contract['revision']}"
            )
        exported[f"IAC_SIBLING_{scope.upper()}"] = str(checkout)
    return exported


def report_versions(runner: Callable[..., Any] = subprocess.run) -> list[str]:
    def output(command: tuple[str, ...]) -> str:
        result = runner(command, text=True, capture_output=True, check=True)
        return result.stdout.strip()

    lines = [
        f"python: {platform.python_version()}",
        f"jaq: {output(('jaq', '--version'))}",
        f"git: {output(('git', 'rev-parse', 'HEAD'))}",
        f"machine: {platform.machine()}",
    ]
    return lines


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if len(arguments) != 1 or arguments[0] not in ("jaq", "siblings", "versions"):
        print(USAGE, file=sys.stderr)
        return 2
    command = arguments[0]
    try:
        if command == "jaq":
            runner_temp = Path(_require("RUNNER_TEMP"))
            binary = install_jaq(runner_temp)
            append_path(Path(_require("GITHUB_PATH")), str(binary.parent))
            print(f"jaq: {binary}")
        elif command == "siblings":
            runner_temp = Path(_require("RUNNER_TEMP"))
            fixture = Path("tests/fixtures/delegation/integration.toml")
            public_only = os.environ.get("IAC_HOSTED_PUBLIC_ONLY") == "1"
            exported = checkout_siblings(
                fixture, runner_temp / "siblings", public_only=public_only
            )
            if public_only:
                print("::notice::Private Discover checkout not available to the hosted gate")
            append_env(Path(_require("GITHUB_ENV")), exported.items())
            for name, path in exported.items():
                print(f"{name}: {path}")
        else:
            for line in report_versions():
                print(line)
    except (WorkflowError, OSError, subprocess.CalledProcessError) as error:
        print(f"prepare: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
