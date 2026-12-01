from __future__ import annotations

import os
import shlex
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO

from .inventory import Host

CONNECT_TIMEOUT = 10
COMMAND_TIMEOUT = 120


class TransportError(Exception):
    def __init__(self, host: str, message: str) -> None:
        self.host = host
        super().__init__(f"{host}: {message}")


@dataclass(frozen=True)
class CommandResult:
    stdout: str
    stderr: str


def _expand(path: str) -> str:
    return str(Path(os.path.expanduser(path)))


def _remote_path(reference: str) -> str:
    if reference.startswith("~/"):
        return '"$HOME"/' + shlex.quote(reference[2:])
    if reference.startswith("$HOME/"):
        return '"$HOME"/' + shlex.quote(reference[6:])
    return shlex.quote(reference)


class Transport:
    def __init__(self, hosts: dict[str, Host]) -> None:
        self.hosts = hosts

    def run(
        self,
        host: Host,
        script: str,
        *,
        timeout: int = COMMAND_TIMEOUT,
        stdin: str | None = None,
    ) -> CommandResult:
        if host.transport == "guest_ssh":
            return self._invoke(host.id, self._guest_ssh(host, script), timeout, stdin)
        if host.transport == "ssh":
            command = self._ssh(host)
        elif host.transport == "ssh_config":
            command = self._ssh_config(host)
        elif host.transport == "local":
            command = ["sh", "-c", script]
            return self._invoke(host.id, command, timeout, stdin)
        else:
            raise TransportError(host.id, f"transport {host.transport!r} cannot run commands")
        return self._invoke(
            host.id, command + [self._elevated(host, script)], timeout, stdin
        )

    def upload(
        self, host: Host, source: Path, destination: str, *, timeout: int = COMMAND_TIMEOUT
    ) -> CommandResult:
        if not destination.startswith("/"):
            raise TransportError(host.id, "upload destination must be absolute")
        if host.transport == "local":
            try:
                shutil.copyfile(source, Path(destination))
            except OSError as error:
                raise TransportError(host.id, f"upload failed: {error.strerror or error}") from error
            return CommandResult(stdout="", stderr="")
        command = self.upload_command(host, destination)
        try:
            stream: BinaryIO = source.open("rb")
        except OSError as error:
            raise TransportError(host.id, f"cannot read {source}: {error.strerror or error}") from error
        with stream:
            try:
                completed = subprocess.run(
                    command,
                    stdin=stream,
                    text=True,
                    capture_output=True,
                    timeout=timeout,
                    check=False,
                )
            except FileNotFoundError as error:
                raise TransportError(host.id, f"missing command {error.filename!r}") from error
            except subprocess.TimeoutExpired as error:
                raise TransportError(host.id, f"timed out after {timeout}s") from error
        if completed.returncode != 0:
            detail = completed.stderr.strip().splitlines()
            suffix = f": {detail[-1][:200]}" if detail else ""
            raise TransportError(host.id, f"command exited {completed.returncode}{suffix}")
        return CommandResult(stdout=completed.stdout, stderr=completed.stderr)

    def upload_command(self, host: Host, destination: str) -> list[str]:
        if not destination.startswith("/"):
            raise TransportError(host.id, "upload destination must be absolute")
        if host.transport == "ssh":
            command = self._ssh(host)
        elif host.transport == "ssh_config":
            command = self._ssh_config(host)
        else:
            raise TransportError(host.id, f"transport {host.transport!r} cannot upload")
        return command + [self._elevated(host, "umask 077; cat > " + shlex.quote(destination))]

    def _invoke(
        self, host_id: str, command: list[str], timeout: int, stdin: str | None = None
    ) -> CommandResult:
        try:
            completed = subprocess.run(
                command,
                input=stdin,
                text=True,
                capture_output=True,
                timeout=timeout,
                check=False,
            )
        except FileNotFoundError as error:
            raise TransportError(host_id, f"missing command {error.filename!r}") from error
        except subprocess.TimeoutExpired as error:
            raise TransportError(host_id, f"timed out after {timeout}s") from error
        if completed.returncode != 0:
            detail = completed.stderr.strip().splitlines()
            suffix = f": {detail[-1][:200]}" if detail else ""
            raise TransportError(host_id, f"command exited {completed.returncode}{suffix}")
        return CommandResult(stdout=completed.stdout, stderr=completed.stderr)

    def _base(self) -> list[str]:
        return [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            f"ConnectTimeout={CONNECT_TIMEOUT}",
            "-o",
            "ServerAliveInterval=15",
            "-o",
            "ServerAliveCountMax=2",
        ]

    def _ssh(self, host: Host) -> list[str]:
        if host.ssh is None:
            raise TransportError(host.id, "missing ssh target")
        return [*self._base(), "--", host.ssh]

    def _ssh_config(self, host: Host) -> list[str]:
        if host.ssh_config is None or host.ssh_host is None:
            raise TransportError(host.id, "missing ssh config facts")
        return [*self._base(), "-F", _expand(host.ssh_config), "--", host.ssh_host]

    def _guest_ssh(self, host: Host, script: str) -> list[str]:
        for field in ("runner", "jump", "port", "key_reference", "known_hosts_reference"):
            if getattr(host, field) is None:
                raise TransportError(host.id, f"missing {field}")
        runner = self.hosts.get(host.runner or "")
        if runner is None or runner.transport != "ssh" or runner.ssh is None:
            raise TransportError(host.id, f"guest runner {host.runner!r} is not a direct ssh host")
        if host.jump not in self.hosts:
            raise TransportError(host.id, f"unknown jump host {host.jump!r}")
        inner = " ".join(
            [
                "ssh",
                "-o",
                "BatchMode=yes",
                "-o",
                f"ConnectTimeout={CONNECT_TIMEOUT}",
                "-J",
                shlex.quote(host.jump),
                "-i",
                _remote_path(host.key_reference or ""),
                "-o",
                "IdentitiesOnly=yes",
                "-o",
                "StrictHostKeyChecking=yes",
                "-o",
                "HostKeyAlias=" + shlex.quote(host.host_key_alias or host.id),
                "-o",
                "UserKnownHostsFile=" + _remote_path(host.known_hosts_reference or ""),
                "-p",
                shlex.quote(str(host.port)),
                shlex.quote("root@127.0.0.1"),
                shlex.quote(self._elevated(host, script)),
            ]
        )
        return [*self._base(), "--", runner.ssh, inner]

    def _elevated(self, host: Host, script: str) -> str:
        if host.elevate == "doas":
            return shlex.join(["doas", "-n", "sh", "-c", script])
        if host.elevate == "sudo":
            return shlex.join(["sudo", "-n", "sh", "-c", script])
        if host.elevate in {"root", "none", "unknown"}:
            return shlex.join(["sh", "-c", script])
        raise TransportError(host.id, f"unsupported elevation {host.elevate!r}")
