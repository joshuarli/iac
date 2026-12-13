import shlex
import tempfile
import types
import unittest
from dataclasses import replace
from pathlib import Path
from unittest import mock

from tools.iac.inventory import Inventory
from tools.iac.transport import Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]


class Run(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = Inventory.load(ROOT)
        cls.transport = Transport(cls.inventory.hosts)

    def test_run_pipes_stdin_without_arguments(self) -> None:
        captured: dict[str, object] = {}

        def fake_run(command, **kwargs):
            captured["command"] = command
            captured["input"] = kwargs["input"]
            return types.SimpleNamespace(returncode=0, stdout="ok\n", stderr="")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            result = self.transport.run(
                self.inventory.hosts["lisa"], "cat", stdin="synthetic-token"
            )
        self.assertEqual(captured["input"], "synthetic-token")
        self.assertNotIn("synthetic-token", " ".join(captured["command"]))
        self.assertEqual(result.stdout, "ok\n")

    def test_guest_ssh_uses_placement_loopback_without_proxy(self) -> None:
        guest = self.inventory.hosts["stats-recovery-vm"]
        direct = replace(guest, runner=guest.placement, jump=None)
        with mock.patch("tools.iac.transport.subprocess.run") as runner:
            runner.return_value = types.SimpleNamespace(returncode=0, stdout="ok\n", stderr="")
            self.transport.run(direct, "hostname")
        command = runner.call_args.args[0]
        self.assertEqual(command[command.index("--") + 1], "josh@threadripper")
        inner = shlex.split(command[-1])
        self.assertIn("ProxyCommand=none", inner)
        self.assertIn("StrictHostKeyChecking=yes", inner)
        self.assertIn("root@127.0.0.1", inner)
        self.assertNotIn("-J", inner)


class Upload(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = Inventory.load(ROOT)
        cls.transport = Transport(cls.inventory.hosts)

    def test_ssh_upload_streams_into_an_elevated_cat(self) -> None:
        host = self.inventory.hosts["lisa"]
        command = self.transport.upload_command(host, "/home/josh/.cache/ownership/release.tar")
        self.assertEqual(command[0], "ssh")
        self.assertEqual(command[command.index("--") + 1], "josh@lisa")
        self.assertEqual(
            command[-1],
            "doas -n sh -c 'umask 077; cat > /home/josh/.cache/ownership/release.tar'",
        )

    def test_ssh_config_upload_keeps_the_transport_facts(self) -> None:
        host = self.inventory.hosts["stuff-primary"]
        command = self.transport.upload_command(host, "/tmp/release.tar")
        self.assertIn("-F", command)
        self.assertEqual(command[command.index("-F") + 1], str(Path(host.ssh_config).expanduser()))
        self.assertEqual(command[command.index("--") + 1], "stuff-primary")
        self.assertEqual(command[-1], "sh -c 'umask 077; cat > /tmp/release.tar'")

    def test_guest_ssh_upload_keeps_the_pinned_guest_transport(self) -> None:
        host = self.inventory.hosts["stats-recovery-vm"]
        command = self.transport.upload_command(host, "/home/josh/.cache/release.tar")
        inner = shlex.split(command[-1])
        self.assertIn("StrictHostKeyChecking=yes", inner)
        self.assertIn("root@127.0.0.1", inner)
        self.assertEqual(shlex.split(inner[-1])[-1], "umask 077; cat > /home/josh/.cache/release.tar")

    def test_relative_destination_is_refused(self) -> None:
        with self.assertRaisesRegex(TransportError, "absolute"):
            self.transport.upload_command(self.inventory.hosts["lisa"], "release.tar")

    def test_local_upload_copies_the_file(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = root / "release.tar"
        source.write_bytes(b"artifact bytes")
        destination = root / "copy.tar"
        host = replace(self.inventory.hosts["lisa"], transport="local", ssh=None, elevate="none")
        Transport({**self.inventory.hosts, "lisa": host}).upload(host, source, str(destination))
        self.assertEqual(destination.read_bytes(), b"artifact bytes")

    def test_upload_feeds_the_archive_to_the_command(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = root / "release.tar"
        source.write_bytes(b"streamed artifact")
        host = self.inventory.hosts["lisa"]
        captured: dict[str, object] = {}

        def fake_run(command, **kwargs):
            captured["command"] = command
            captured["data"] = kwargs["stdin"].read()
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            result = self.transport.upload(host, source, "/home/josh/.cache/release.tar")
        self.assertEqual(result.stdout, "")
        self.assertEqual(captured["data"], b"streamed artifact")
        self.assertEqual(captured["command"], self.transport.upload_command(host, "/home/josh/.cache/release.tar"))

    def test_upload_failure_is_a_transport_error(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = root / "release.tar"
        source.write_bytes(b"artifact")
        host = self.inventory.hosts["lisa"]

        def fake_run(command, **kwargs):
            return types.SimpleNamespace(returncode=1, stdout="", stderr="cat: no space left\n")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            with self.assertRaisesRegex(TransportError, "no space left"):
                self.transport.upload(host, source, "/home/josh/.cache/release.tar")


class Download(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = Inventory.load(ROOT)
        cls.transport = Transport(cls.inventory.hosts)

    def test_ssh_download_streams_an_elevated_cat_to_the_file(self) -> None:
        destination = Path(self.enterContext(tempfile.TemporaryDirectory())) / "backup"
        captured: dict[str, object] = {}

        def fake_run(command, **kwargs):
            captured["command"] = command
            kwargs["stdout"].write(b"\x00binary\xff")
            return types.SimpleNamespace(returncode=0, stderr=b"")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            self.transport.download(self.inventory.hosts["lisa"], "/var/lib/app/backup.tar", destination)
        self.assertEqual(destination.read_bytes(), b"\x00binary\xff")
        self.assertIn("cat -- /var/lib/app/backup.tar", captured["command"][-1])

    def test_a_failed_download_leaves_no_file(self) -> None:
        destination = Path(self.enterContext(tempfile.TemporaryDirectory())) / "backup"

        def fake_run(command, **kwargs):
            kwargs["stdout"].write(b"partial")
            return types.SimpleNamespace(returncode=1, stderr=b"cat: no such file\n")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            with self.assertRaisesRegex(TransportError, "no such file"):
                self.transport.download(self.inventory.hosts["lisa"], "/var/lib/app/backup.tar", destination)
        self.assertFalse(destination.exists())

    def test_relative_source_is_refused(self) -> None:
        with self.assertRaisesRegex(TransportError, "absolute"):
            self.transport.download(self.inventory.hosts["lisa"], "backup.tar", Path("unused"))


class Docker(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.inventory = Inventory.load(ROOT)
        cls.transport = Transport(cls.inventory.hosts)

    def docker_host(self):
        return replace(
            self.inventory.hosts["lisa"],
            transport="docker",
            ssh=None,
            elevate="none",
            container="proof",
        )

    def test_run_executes_inside_the_container(self) -> None:
        host = self.docker_host()
        captured: dict[str, object] = {}

        def fake_run(command, **kwargs):
            captured["command"] = command
            captured["input"] = kwargs["input"]
            return types.SimpleNamespace(returncode=0, stdout="ok\n", stderr="")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            result = self.transport.run(host, "hostname")
        self.assertEqual(captured["command"], ["docker", "exec", "-i", "proof", "sh", "-s"])
        self.assertEqual(captured["input"], "hostname")
        self.assertEqual(result.stdout, "ok\n")

    def test_run_without_a_container_is_refused(self) -> None:
        host = replace(self.docker_host(), container=None)
        with self.assertRaisesRegex(TransportError, "missing container"):
            self.transport.run(host, "hostname")

    def test_upload_copies_into_the_container(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = root / "release.tar"
        source.write_bytes(b"artifact")
        host = self.docker_host()
        captured: dict[str, object] = {}

        def fake_run(command, **kwargs):
            captured["command"] = command
            return types.SimpleNamespace(returncode=0, stdout="", stderr="")

        with mock.patch("tools.iac.transport.subprocess.run", fake_run):
            self.transport.upload(host, source, "/opt/synth/staging/run/archive.tar.gz")
        self.assertEqual(
            captured["command"],
            ["docker", "cp", str(source), "proof:/opt/synth/staging/run/archive.tar.gz"],
        )

    def test_upload_without_a_container_is_refused(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = root / "release.tar"
        source.write_bytes(b"artifact")
        host = replace(self.docker_host(), container=None)
        with self.assertRaisesRegex(TransportError, "missing container"):
            self.transport.upload(host, source, "/opt/synth/archive.tar.gz")
