import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

from tools.iac import lifecycle, operate, package
from tools.iac import cli
from tools.iac.cli import EXAMPLES, FOOTER, main
from tools.iac.transport import Transport
from tools.iac.inventory import Inventory, InventoryError, toml_error

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "valid"
PACKAGED = mock.Mock(label="tansu:production#589dbf20d3cb", descriptor_path=Path("artifact.json"), archive_sha256="f" * 64, files=())
BACKED_UP = lifecycle.BackupRecord(target="tansu:production@lisa", run="run-1", digest="e" * 64, release="d" * 12, path=Path("backup"))
OPERATED = lifecycle.Receipt(
    target="tansu:production@lisa", run="run-1", release="d" * 12, result="deployed",
    previous=None, restarted=(), marker=None, errors=(),
)

class NoContact(Transport):
    """A CLI example must never reach a host; any command, upload or download fails the test."""

    def run(self, host, script, **options):
        raise AssertionError(f"an example contacted {host.id}")

    def upload(self, host, source, destination, **options):
        raise AssertionError(f"an example contacted {host.id}")

    def download(self, host, source, destination, **options):
        raise AssertionError(f"an example contacted {host.id}")


CASES = [
    ("bad-schema", "hosts.toml", "schema = 1", "schema = 2", "inventory/hosts.toml", "schema"),
    ("missing-transport", "hosts.toml", 'transport = "ssh"\n', "", "inventory/hosts.toml", "hosts.alpha.transport"),
    (
        "unknown-transport",
        "hosts.toml",
        'transport = "ssh"',
        'transport = "carrier-pigeon"',
        "inventory/hosts.toml",
        "hosts.alpha.transport",
    ),
    (
        "managed-unknown",
        "hosts.toml",
        'transport = "ssh"',
        'transport = "unknown"',
        "inventory/hosts.toml",
        "hosts.alpha.transport",
    ),
    (
        "bad-tailnet",
        "hosts.toml",
        'tailnet = "100.64.0.1"',
        'tailnet = "not-an-ip"',
        "inventory/hosts.toml",
        "hosts.alpha.tailnet",
    ),
    (
        "bad-placement",
        "hosts.toml",
        'placement = "alpha"',
        'placement = "ghost"',
        "inventory/hosts.toml",
        "hosts.beta.placement",
    ),
    (
        "unknown-runner",
        "hosts.toml",
        'runner = "alpha"',
        'runner = "ghost"',
        "inventory/hosts.toml",
        "hosts.beta.runner",
    ),
    (
        "missing-jump",
        "hosts.toml",
        'runner = "alpha"\njump = "alpha"\n',
        'runner = "beta"\n',
        "inventory/hosts.toml",
        "hosts.beta.jump",
    ),
    (
        "unknown-key",
        "hosts.toml",
        "[hosts.alpha]\n",
        '[hosts.alpha]\ncolour = "blue"\n',
        "inventory/hosts.toml",
        "hosts.alpha.colour",
    ),
    ("bad-toml", "hosts.toml", "schema = 1", "schema =", "inventory/hosts.toml", "line "),
    (
        "scope-unknown-host",
        "scopes.toml",
        'hosts = ["alpha", "beta"]',
        'hosts = ["alpha", "ghost"]',
        "inventory/scopes.toml",
        "scopes.core.hosts",
    ),
    (
        "duplicate-scope-host",
        "scopes.toml",
        'hosts = ["alpha", "beta"]',
        'hosts = ["alpha", "alpha"]',
        "inventory/scopes.toml",
        "scopes.core.hosts",
    ),
    (
        "bad-scope-kind",
        "scopes.toml",
        'kind = "deployment"',
        'kind = "drift"',
        "inventory/scopes.toml",
        "scopes.core.kind",
    ),
    (
        "control-apply",
        "scopes.toml",
        'kind = "deployment"',
        'kind = "control"',
        "inventory/scopes.toml",
        "scopes.core.production_apply",
    ),
]


class Tty(io.StringIO):
    def isatty(self) -> bool:
        return True


class TomlErrorTests(unittest.TestCase):
    def test_older_interpreter_without_location_attributes(self) -> None:
        class LegacyTomlError(ValueError):
            pass

        self.assertEqual(
            toml_error(LegacyTomlError("bad TOML")),
            ("invalid TOML", "bad TOML"),
        )

    def test_location_attributes_when_present(self) -> None:
        class LocatedTomlError(ValueError):
            lineno = 2
            colno = 7
            msg = "bad value"

        self.assertEqual(
            toml_error(LocatedTomlError()),
            ("line 2, column 7", "invalid TOML: bad value"),
        )


class InventoryTests(unittest.TestCase):
    def mutate(self, file: str, old: str, new: str) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / "inventory"
        directory.mkdir()
        for name in ("hosts.toml", "scopes.toml"):
            shutil.copyfile(VALID / "inventory" / name, directory / name)
        path = directory / file
        text = path.read_text(encoding="utf-8")
        self.assertIn(old, text)
        path.write_text(text.replace(old, new, 1), encoding="utf-8")
        return root

    def run_cli(self, *arguments: str, cwd: Path = ROOT) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        return subprocess.run(
            [sys.executable, "-m", "tools.iac", *arguments],
            cwd=cwd,
            env=environment,
            text=True,
            capture_output=True,
            timeout=30,
        )

    def test_committed_inventory(self) -> None:
        inventory = Inventory.load(ROOT)
        self.assertEqual(
            sorted(inventory.hosts),
            ["lisa", "m1-max", "stats-recovery-vm", "stuff-primary", "threadripper", "work"],
        )
        self.assertEqual(
            sorted(inventory.scopes),
            ["discover", "edge", "inventory", "stats", "stuff", "usr"],
        )
        self.assertEqual(inventory.hosts["lisa"].transport, "ssh")
        self.assertEqual(inventory.hosts["stats-recovery-vm"].placement, "threadripper")
        self.assertEqual(inventory.hosts["stats-recovery-vm"].runner, "threadripper")
        self.assertIsNone(inventory.hosts["stats-recovery-vm"].jump)
        self.assertFalse(inventory.scopes["usr"].production_apply)

    def test_valid_fixture(self) -> None:
        inventory = Inventory.load(VALID)
        self.assertEqual(sorted(inventory.hosts), ["alpha", "beta"])
        self.assertEqual(sorted(inventory.scopes), ["core"])
        self.assertEqual(inventory.hosts["beta"].placement, "alpha")
        self.assertEqual(inventory.hosts["beta"].runner, "alpha")

    def test_guest_runner_on_placement_can_omit_jump(self) -> None:
        root = self.mutate("hosts.toml", 'jump = "alpha"\n', "")
        guest = Inventory.load(root).hosts["beta"]
        self.assertIsNone(guest.jump)
        self.assertEqual(guest.runner, guest.placement)

    def test_docker_host_loads_a_container(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / "inventory"
        directory.mkdir()
        (directory / "hosts.toml").write_text(
            "schema = 1\n"
            '\n[hosts.work]\nkind = "external"\nmanaged = true\ntransport = "docker"\n'
            'container = "alpha-work"\ninit = "openrc"\nelevate = "none"\n'
            'provisioner = { profile = "server", revision = "2137ac89ba0a3c4478c0b3c20f03c809185e8fd5" }\n'
        )
        (directory / "scopes.toml").write_text(
            "schema = 1\n"
            '\n[scopes.core]\nkind = "deployment"\ndescription = "Fixture scope"\n'
            'hosts = ["work"]\nproduction_apply = true\n'
        )
        host = Inventory.load(root).hosts["work"]
        self.assertEqual(host.transport, "docker")
        self.assertEqual(host.container, "alpha-work")
        self.assertEqual(host.transport_detail(), "docker alpha-work")

    def test_docker_host_requires_a_container(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / "inventory"
        directory.mkdir()
        (directory / "hosts.toml").write_text(
            "schema = 1\n"
            '\n[hosts.work]\nkind = "external"\nmanaged = true\ntransport = "docker"\n'
            'init = "openrc"\nelevate = "none"\n'
            'provisioner = { profile = "server", revision = "2137ac89ba0a3c4478c0b3c20f03c809185e8fd5" }\n'
        )
        (directory / "scopes.toml").write_text(
            "schema = 1\n"
            '\n[scopes.core]\nkind = "deployment"\ndescription = "Fixture scope"\n'
            'hosts = ["work"]\nproduction_apply = true\n'
        )
        with self.assertRaises(InventoryError) as caught:
            Inventory.load(root)
        self.assertIn("hosts.work.container", str(caught.exception))

    def test_container_key_is_refused_on_ssh(self) -> None:
        root = self.mutate("hosts.toml", 'ssh = "josh@alpha"\n', 'ssh = "josh@alpha"\ncontainer = "alpha-work"\n')
        with self.assertRaises(InventoryError) as caught:
            Inventory.load(root)
        self.assertIn("not valid for transport", str(caught.exception))

    def test_invalid_cases(self) -> None:
        for name, file, old, new, path_fragment, location in CASES:
            with self.subTest(name):
                root = self.mutate(file, old, new)
                with self.assertRaises(InventoryError) as caught:
                    Inventory.load(root)
                message = str(caught.exception)
                self.assertIn(path_fragment, message)
                self.assertIn(location, message)

    def test_json_shape(self) -> None:
        data = Inventory.load(ROOT).to_json()
        self.assertEqual(data["schema"], 1)
        self.assertEqual(len(data["hosts"]), 6)
        self.assertEqual(len(data["scopes"]), 6)
        self.assertEqual(data["hosts"][0]["id"], "lisa")
        self.assertIn("provisioner_revision", data["hosts"][0])

    def test_help(self) -> None:
        result = self.run_cli()
        self.assertEqual(result.returncode, 0, result.stderr)
        for text in (
            "usage:",
            "inventory",
            "validate",
            "observe",
            "artifacts",
            "hosts",
            "render",
            "accept",
            "iac inventory",
            "iac validate",
            "Maintained by Joshua Li",
        ):
            self.assertIn(text, result.stdout)

    def test_command_help(self) -> None:
        for command in ("inventory", "hosts", "validate", "observe", "status", "artifacts", "render", "accept", "deploy", "stats-guest"):
            for flag in ("-h", "--help"):
                with self.subTest(command=command, flag=flag):
                    result = self.run_cli(command, flag)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("usage:", result.stdout)
                    self.assertIn("--root", result.stdout)
                    self.assertIn("--version", result.stdout)

    def test_examples(self) -> None:
        self.assertTrue(any(example.startswith("iac observe") for example in EXAMPLES))
        for example in EXAMPLES:
            if example.startswith(("iac observe", "iac stats-guest")) or example in {"iac status --check", "iac artifacts --verify", "iac plan --scope edge", "iac apply --plan plan.json", "iac render --scope edge", "iac accept --scope edge"}:
                continue
            with self.subTest(example):
                out = io.StringIO()
                err = io.StringIO()
                args = shlex.split(example)[1:]
                with ExitStack() as stack:
                    stack.enter_context(redirect_stdout(out))
                    stack.enter_context(redirect_stderr(err))
                    stack.enter_context(mock.patch.object(cli, "Transport", NoContact))
                    if args[0] in {"deploy", "rollback", "settle", "backup", "restore"} or (args[0] == "status" and len(args) > 1 and not args[1].startswith("-")):
                        outcome = operate.Outcome(OPERATED, (), frozenset({OPERATED.result}))
                        for name in ("deploy", "rollback"):
                            stack.enter_context(mock.patch.object(operate, name, return_value=outcome))
                        stack.enter_context(mock.patch.object(operate, "status", return_value={"target": "tansu"}))
                        stack.enter_context(mock.patch.object(operate, "render_status", return_value="tansu"))
                        stack.enter_context(mock.patch.object(operate, "backup", return_value=BACKED_UP))
                        stack.enter_context(mock.patch.object(operate, "restore", return_value="d" * 12))
                        stack.enter_context(mock.patch.object(operate, "settle", return_value=operate.Settled(None, None)))
                    if args[0] == "package":
                        stack.enter_context(mock.patch.object(package, "package", return_value=PACKAGED))
                    code = main(args)
                self.assertEqual(code, 0, err.getvalue())

    def test_version(self) -> None:
        result = self.run_cli("--version")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout.strip(), r"^iac 0\.1\.0 \(git (?:[0-9a-f]{12}|unknown)\)$")
        self.assertNotIn(FOOTER, result.stdout)

    def test_version_footer_on_tty(self) -> None:
        buffer = Tty()
        with redirect_stdout(buffer):
            code = main(["--version"])
        self.assertEqual(code, 0)
        self.assertIn("Maintained by Joshua Li", buffer.getvalue())

    def test_usage_error(self) -> None:
        result = self.run_cli("bogus")
        self.assertEqual(result.returncode, 2)
        self.assertIn("usage:", result.stderr)
        self.assertIn("invalid choice", result.stderr)
        self.assertIn("Run 'iac -h' for usage.", result.stderr)

    def test_observe_flags_require_observe(self) -> None:
        for flag in (("--check",), ("--host", "lisa"), ("--out", "x")):
            with self.subTest(flag):
                result = self.run_cli("inventory", *flag)
                self.assertEqual(result.returncode, 2)
                self.assertIn("only valid with observe", result.stderr)

    def test_cli_inventory_json(self) -> None:
        result = self.run_cli("inventory", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(len(data["hosts"]), 6)
        self.assertEqual(len(data["scopes"]), 6)

    def test_cli_validate_json(self) -> None:
        result = self.run_cli("validate", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(data["ok"], True)
        self.assertEqual(data["hosts"], 6)
        self.assertEqual(data["scopes"], 6)
        self.assertGreaterEqual(data["resources"], 41)
        self.assertGreaterEqual(data["artifacts"], 4)

    def test_cli_validate_invalid(self) -> None:
        root = self.mutate("hosts.toml", 'transport = "ssh"', 'transport = "carrier-pigeon"')
        result = self.run_cli("validate", "--root", str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("inventory/hosts.toml", result.stderr)
        self.assertIn("hosts.alpha.transport", result.stderr)

    def test_cli_io_error(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / "inventory"
        directory.mkdir()
        (directory / "hosts.toml").mkdir()
        shutil.copyfile(VALID / "inventory" / "scopes.toml", directory / "scopes.toml")
        result = self.run_cli("validate", "--root", str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("inventory/hosts.toml", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_invalid_utf8_inventory(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / "inventory"
        directory.mkdir()
        (directory / "hosts.toml").write_bytes(b"\xff\xfe")
        shutil.copyfile(VALID / "inventory" / "scopes.toml", directory / "scopes.toml")
        with self.assertRaises(InventoryError) as caught:
            Inventory.load(root)
        self.assertIn("inventory/hosts.toml", str(caught.exception))
        self.assertIn("not UTF-8", str(caught.exception))

    def test_bin_iac(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                [sys.executable, str(ROOT / "bin" / "iac"), "inventory", "--json"],
                cwd=directory,
                text=True,
                capture_output=True,
                timeout=30,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(json.loads(result.stdout)["hosts"]), 6)
