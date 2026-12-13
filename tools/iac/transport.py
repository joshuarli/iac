from __future__ import annotations

import os
import shlex
import shutil
import socket
import subprocess
import time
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


class Tunnel:
    def __init__(self, command: list[str], host: str, port: int) -> None:
        self.command = list(command)
        self.host = host
        self.port = port
        self._process: subprocess.Popen | None = None

    def start(self) -> None:
        if self._process is not None:
            raise TransportError(self.host, "tunnel is already started")
        try:
            self._process = subprocess.Popen(
                self.command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
        except FileNotFoundError as error:
            raise TransportError(self.host, f"missing command {error.filename!r}") from error

    def wait(self, *, timeout: float = 30.0) -> None:
        process = self._process
        if process is None:
            raise TransportError(self.host, "tunnel is not started")
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise TransportError(self.host, f"tunnel exited {process.returncode}{self._stderr_tail()}")
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.5):
                    return
            except OSError:
                time.sleep(0.1)
        raise TransportError(
            self.host, f"tunnel did not accept a connection on 127.0.0.1:{self.port} within {timeout:g}s"
        )

    def stop(self) -> None:
        process = self._process
        self._process = None
        if process is None or process.poll() is not None:
            return
        process.terminate()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()

    def _stderr_tail(self) -> str:
        process = self._process
        if process is None or process.stderr is None:
            return ""
        try:
            data = process.stderr.read()
        except (OSError, ValueError):
            return ""
        text = data.decode("utf-8", "replace").strip()
        if not text:
            return ""
        return f": {text.splitlines()[-1][:200]}"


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
            return self._invoke(host.id, self.guest_command(host, script), timeout, stdin)
        if host.transport == "ssh":
            command = self._ssh(host)
        elif host.transport == "ssh_config":
            command = self._ssh_config(host)
        elif host.transport == "local":
            command = ["sh", "-c", script]
            return self._invoke(host.id, command, timeout, stdin)
        elif host.transport == "docker":
            if host.container is None:
                raise TransportError(host.id, "missing container name")
            if stdin is not None:
                return self._invoke(host.id, ["docker", "exec", "-i", host.container, "sh", "-c", script], timeout, stdin)
            return self._invoke(
                host.id, ["docker", "exec", "-i", host.container, "sh", "-s"], timeout, script
            )
        else:
            raise TransportError(host.id, f"transport {host.transport!r} cannot run commands")
        return self._invoke(
            host.id, command + [self._elevated(host, script)], timeout, stdin
        )

    def tunnel(self, host: Host, *, local_port: int, remote_port: int) -> Tunnel:
        for port in (local_port, remote_port):
            if not 1 <= port <= 65535:
                raise TransportError(host.id, f"port {port} is not a TCP port")
        forward = f"127.0.0.1:{local_port}:127.0.0.1:{remote_port}"
        options = ["-N", "-o", "ExitOnForwardFailure=yes", "-L", forward]
        if host.transport == "ssh":
            if host.ssh is None:
                raise TransportError(host.id, "missing ssh target")
            command = [*self._base(), *options, "--", host.ssh]
        elif host.transport == "ssh_config":
            if host.ssh_config is None or host.ssh_host is None:
                raise TransportError(host.id, "missing ssh config facts")
            command = [*self._base(), "-F", _expand(host.ssh_config), *options, "--", host.ssh_host]
        else:
            raise TransportError(host.id, f"transport {host.transport!r} cannot tunnel")
        return Tunnel(command, host.id, local_port)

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
        if host.transport == "docker":
            if host.container is None:
                raise TransportError(host.id, "missing container name")
            try:
                completed = subprocess.run(
                    ["docker", "cp", str(source), f"{host.container}:{destination}"],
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

    def download(
        self, host: Host, source: str, destination: Path, *, timeout: int = COMMAND_TIMEOUT
    ) -> None:
        """Copy the target file `source` byte for byte to the local `destination`."""
        if not source.startswith("/"):
            raise TransportError(host.id, "download source must be absolute")
        if host.transport == "local":
            try:
                with Path(source).open("rb") as reader, destination.open("wb") as writer:
                    shutil.copyfileobj(reader, writer)
                    writer.flush()
                    os.fsync(writer.fileno())
            except OSError as error:
                destination.unlink(missing_ok=True)
                raise TransportError(host.id, f"download failed: {error.strerror or error}") from error
            return
        if host.transport == "docker":
            if host.container is None:
                raise TransportError(host.id, "missing container name")
            command = ["docker", "exec", host.container, "cat", "--", source]
        else:
            script = "cat -- " + shlex.quote(source)
            if host.transport == "guest_ssh":
                command = self.guest_command(host, script)
            elif host.transport == "ssh":
                command = self._ssh(host) + [self._elevated(host, script)]
            elif host.transport == "ssh_config":
                command = self._ssh_config(host) + [self._elevated(host, script)]
            else:
                raise TransportError(host.id, f"transport {host.transport!r} cannot download")
        try:
            stream = destination.open("wb")
        except OSError as error:
            raise TransportError(host.id, f"cannot write {destination}: {error.strerror or error}") from error
        try:
            with stream:
                completed = subprocess.run(command, stdout=stream, stderr=subprocess.PIPE, timeout=timeout, check=False)
                stream.flush()
                os.fsync(stream.fileno())
        except FileNotFoundError as error:
            destination.unlink(missing_ok=True)
            raise TransportError(host.id, f"missing command {error.filename!r}") from error
        except subprocess.TimeoutExpired as error:
            destination.unlink(missing_ok=True)
            raise TransportError(host.id, f"timed out after {timeout}s") from error
        except OSError as error:
            destination.unlink(missing_ok=True)
            raise TransportError(host.id, f"cannot write {destination}: {error.strerror or error}") from error
        if completed.returncode != 0:
            destination.unlink(missing_ok=True)
            detail = completed.stderr.decode("utf-8", "replace").strip().splitlines()
            suffix = f": {detail[-1][:200]}" if detail else ""
            raise TransportError(host.id, f"command exited {completed.returncode}{suffix}")

    def upload_command(self, host: Host, destination: str) -> list[str]:
        if not destination.startswith("/"):
            raise TransportError(host.id, "upload destination must be absolute")
        script = "umask 077; cat > " + shlex.quote(destination)
        if host.transport == "guest_ssh":
            return self.guest_command(host, script)
        if host.transport == "ssh":
            command = self._ssh(host)
        elif host.transport == "ssh_config":
            command = self._ssh_config(host)
        else:
            raise TransportError(host.id, f"transport {host.transport!r} cannot upload")
        return command + [self._elevated(host, script)]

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

    def guest_command(self, host: Host, script: str) -> list[str]:
        if host.transport != "guest_ssh":
            raise TransportError(host.id, "host does not use guest SSH")
        for field in ("runner", "port", "key_reference", "known_hosts_reference"):
            if getattr(host, field) is None:
                raise TransportError(host.id, f"missing {field}")
        runner = self.hosts.get(host.runner or "")
        if runner is None or runner.transport != "ssh" or runner.ssh is None:
            raise TransportError(host.id, f"guest runner {host.runner!r} is not a direct ssh host")
        if host.jump is None:
            if host.runner != host.placement:
                raise TransportError(host.id, "missing jump for a runner outside placement")
            jump_args = ["-o", "ProxyCommand=none"]
        elif host.jump not in self.hosts:
            raise TransportError(host.id, f"unknown jump host {host.jump!r}")
        else:
            jump_args = ["-J", shlex.quote(host.jump)]
        inner = " ".join(
            [
                "ssh",
                "-o",
                "BatchMode=yes",
                "-o",
                f"ConnectTimeout={CONNECT_TIMEOUT}",
                *jump_args,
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
