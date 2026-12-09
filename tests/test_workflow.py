import io
import hashlib
import os
import tarfile
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from tools.iac.prereqs import (
    PrereqError,
    at_least,
    check_jaq,
    check_python,
    parse_version,
)
from tools.iac.workflow import (
    WorkflowError,
    append_env,
    checkout_siblings,
    install_jaq,
    jaq_asset,
    load_contract,
    sibling_commands,
)

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / "tests" / "fixtures" / "delegation" / "integration.toml"


class PrereqTests(unittest.TestCase):
    def test_parse_version(self) -> None:
        self.assertEqual(parse_version("3.12.0"), (3, 12, 0))
        self.assertEqual(parse_version("3.2.0\n"), (3, 2, 0))
        with self.assertRaises(PrereqError):
            parse_version("jaq")

    def test_at_least_pads_short_versions(self) -> None:
        self.assertTrue(at_least((3, 12), (3, 12)))
        self.assertTrue(at_least((3, 12, 0, 1), (3, 12)))
        self.assertFalse(at_least((3, 11, 9), (3, 12)))
        self.assertTrue(at_least((3, 13), (3, 12)))

    def test_python_floor(self) -> None:
        check_python((3, 12, 0))
        with self.assertRaises(PrereqError) as raised:
            check_python((3, 11, 9))
        self.assertIn("3.12", str(raised.exception))

    def test_jaq_floor(self) -> None:
        check_jaq((3, 0, 0))
        check_jaq((3, 2, 0))
        with self.assertRaises(PrereqError) as raised:
            check_jaq((2, 1, 0))
        self.assertIn("3.0.0", str(raised.exception))


class AssetTests(unittest.TestCase):
    def test_known_machines(self) -> None:
        self.assertEqual(jaq_asset("x86_64")[0], "jaq-x86_64-unknown-linux-musl.tar.xz")
        self.assertEqual(jaq_asset("amd64")[0], jaq_asset("x86_64")[0])
        self.assertEqual(jaq_asset("arm64")[0], jaq_asset("aarch64")[0])

    def test_unknown_machine_fails(self) -> None:
        with self.assertRaises(WorkflowError) as raised:
            jaq_asset("riscv64")
        self.assertIn("riscv64", str(raised.exception))


class SiblingTests(unittest.TestCase):
    def test_fixture_pins_four_scopes(self) -> None:
        contracts = load_contract(FIXTURE)
        self.assertEqual(set(contracts), {"stats", "stuff", "discover", "usr"})
        for scope, contract in contracts.items():
            with self.subTest(scope=scope):
                self.assertRegex(contract["revision"], r"^[0-9a-f]{40}$")
                self.assertTrue(contract["remote"].startswith("https://github.com/"))

    def test_commands_fetch_the_pinned_revision(self) -> None:
        contract = load_contract(FIXTURE)["discover"]
        checkout = Path("/tmp/checkout")
        commands = sibling_commands(
            "discover", checkout, contract["remote"], contract["revision"]
        )
        self.assertEqual(commands[0], ("git", "init", "--quiet", str(checkout)))
        self.assertIn(
            ("git", "-C", str(checkout), "remote", "add", "origin", contract["remote"]),
            commands,
        )
        self.assertIn(contract["revision"], commands[2])
        self.assertEqual(commands[3][-1], "FETCH_HEAD")

    def test_checkout_exports_per_scope_paths(self) -> None:
        calls = []
        heads = {
            scope: contract["revision"]
            for scope, contract in load_contract(FIXTURE).items()
        }

        def runner(command, **kwargs):
            calls.append(command)
            if command[-2:] == ("rev-parse", "HEAD"):
                root = Path(command[2])
                return SimpleNamespace(stdout=f"{heads[root.name]}\n")
            return SimpleNamespace(stdout="")

        with tempfile.TemporaryDirectory() as temporary:
            exported = checkout_siblings(FIXTURE, Path(temporary), runner=runner)
        self.assertEqual(
            set(exported), {"IAC_SIBLING_STATS", "IAC_SIBLING_STUFF", "IAC_SIBLING_DISCOVER", "IAC_SIBLING_USR"}
        )
        self.assertTrue(exported["IAC_SIBLING_STUFF"].endswith("laputa-systems/stuff"))
        self.assertEqual(len(calls), 20)

    def test_wrong_revision_fails(self) -> None:
        def runner(command, **kwargs):
            return SimpleNamespace(stdout="0" * 40 + "\n")

        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaises(WorkflowError) as raised:
                checkout_siblings(FIXTURE, Path(temporary), runner=runner)
        self.assertIn("expected", str(raised.exception))

    def test_public_only_checkout_still_verifies_every_public_revision(self) -> None:
        heads = {scope: contract["revision"] for scope, contract in load_contract(FIXTURE).items()}
        checked = []

        def runner(command, **kwargs):
            self.assertNotEqual(Path(command[2]).name, "discover")
            if command[-2:] == ("rev-parse", "HEAD"):
                scope = Path(command[2]).name
                checked.append(scope)
                return SimpleNamespace(stdout=f"{heads[scope]}\n")
            return SimpleNamespace(stdout="")

        with tempfile.TemporaryDirectory() as temporary:
            exported = checkout_siblings(FIXTURE, Path(temporary), runner=runner, public_only=True)
        self.assertEqual(set(checked), {"stats", "stuff", "usr"})
        self.assertEqual(set(exported), {"IAC_SIBLING_STATS", "IAC_SIBLING_STUFF", "IAC_SIBLING_USR"})

    def test_append_env(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "env"
            append_env(path, (("A", "1"), ("B", "two")))
            self.assertEqual(path.read_text(encoding="utf-8"), "A=1\nB=two\n")


class InstallTests(unittest.TestCase):
    def archive(self, directory: Path, version: str) -> tuple[Path, bytes]:
        stem = "jaq-x86_64-unknown-linux-musl"
        source = directory / stem
        source.write_text(f"#!/bin/sh\nprintf 'jaq {version}\\n'\n", encoding="utf-8")
        archive = directory / f"{stem}.tar.xz"
        with tarfile.open(archive, "w:xz") as tar:
            tar.add(source, arcname=stem)
        return archive, archive.read_bytes()

    def test_install_verifies_digest_and_version(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            _, data = self.archive(directory, "3.2.0")
            digest = hashlib.sha256(data).hexdigest()
            environment = {
                "JAQ_VERSION": "3.2.0",
                "JAQ_RELEASE": "release-test",
                "JAQ_SHA256_X86_64": digest,
            }
            destination = directory / "runner"
            with mock.patch.dict(os.environ, environment, clear=False):
                binary = install_jaq(
                    destination,
                    machine="x86_64",
                    opener=lambda url, timeout: io.BytesIO(data),
                )
            self.assertEqual(binary, destination / "bin" / "jaq")
            self.assertTrue(os.access(binary, os.X_OK))

    def test_install_retries_a_transient_download(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            _, data = self.archive(directory, "3.2.0")
            environment = {
                "JAQ_VERSION": "3.2.0",
                "JAQ_RELEASE": "release-test",
                "JAQ_SHA256_X86_64": hashlib.sha256(data).hexdigest(),
            }
            calls = []

            def opener(url, timeout):
                calls.append(url)
                if len(calls) == 1:
                    raise OSError("transient")
                return io.BytesIO(data)

            with mock.patch.dict(os.environ, environment, clear=False):
                with mock.patch("tools.iac.workflow.time.sleep"):
                    binary = install_jaq(
                        directory / "runner", machine="x86_64", opener=opener
                    )
            self.assertEqual(len(calls), 2)
            self.assertTrue(binary.is_file())

    def test_install_rejects_a_wrong_digest(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            _, data = self.archive(directory, "3.2.0")
            environment = {
                "JAQ_VERSION": "3.2.0",
                "JAQ_RELEASE": "release-test",
                "JAQ_SHA256_X86_64": "0" * 64,
            }
            with mock.patch.dict(os.environ, environment, clear=False):
                with self.assertRaises(WorkflowError) as raised:
                    install_jaq(
                        directory / "runner",
                        machine="x86_64",
                        opener=lambda url, timeout: io.BytesIO(data),
                    )
            self.assertIn("expected", str(raised.exception))

    def test_install_rejects_a_different_version(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            _, data = self.archive(directory, "3.1.0")
            environment = {
                "JAQ_VERSION": "3.2.0",
                "JAQ_RELEASE": "release-test",
                "JAQ_SHA256_X86_64": hashlib.sha256(data).hexdigest(),
            }
            with mock.patch.dict(os.environ, environment, clear=False):
                with self.assertRaises(WorkflowError) as raised:
                    install_jaq(
                        directory / "runner",
                        machine="x86_64",
                        opener=lambda url, timeout: io.BytesIO(data),
                    )
            self.assertIn("expected jaq 3.2.0", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
