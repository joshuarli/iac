import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from tools.iac.observe import ObservationError, Summary, parse, read, validate, work_directory, write
from tools.iac.observe_linux import SCRIPT

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "obs" / "valid.json"
DIGEST = "a" * 64
IMAGE = "sha256:" + "b" * 64
OBSERVED_AT = "2026-11-30T00:00:00Z"


def records() -> str:
    return "\n".join(
        [
            "\t".join(("S", "hostname", "alpha")),
            "\t".join(("S", "kernel", "6.18.0")),
            "\t".join(("S", "os", "Alpine Linux v3.24")),
            "\t".join(("S", "init", "openrc")),
            "\t".join(("S", "boot_id", "00000000-0000-0000-0000-000000000000")),
            "\t".join(("S", "uptime_seconds", "120")),
            "\t".join(("S", "uid", "0")),
            "\t".join(("V", "sshd", "default", "started")),
            "\t".join(("F", "/etc/init.d/sshd", "755", "root", "root", "1024", DIGEST)),
            "\t".join(("E", "/etc/alpha.env", "600", "root", "root")),
            "\t".join(("e", "/etc/alpha.env", "ALPHA_TOKEN")),
            f"C|/alpha|example/alpha:1|{IMAGE}|running|2026-11-29T23:00:00Z|",
            "M|/alpha|/srv/alpha|/data|true",
            "N|/alpha|ALPHA_TOKEN",
            "P|alpha|127.0.0.1:8080->8080/tcp",
        ]
    )


def document() -> dict:
    return json.loads(VALID.read_text(encoding="utf-8"))


class ObserveTests(unittest.TestCase):
    def test_parse_records(self) -> None:
        snapshot = parse("alpha", "ssh", records(), OBSERVED_AT, "doas")
        self.assertEqual(snapshot["system"]["hostname"], "alpha")
        self.assertEqual(snapshot["system"]["uptime_seconds"], 120)
        self.assertEqual(snapshot["services"][0]["name"], "sshd")
        self.assertEqual(snapshot["files"][0]["mode"], "0755")
        self.assertEqual(snapshot["secret_files"][0]["names"], ["ALPHA_TOKEN"])
        self.assertEqual(snapshot["containers"][0]["name"], "alpha")
        self.assertEqual(snapshot["containers"][0]["mounts"][0]["destination"], "/data")
        self.assertEqual(snapshot["containers"][0]["ports"], ["127.0.0.1:8080->8080/tcp"])
        self.assertEqual(Summary.of(snapshot).to_json()["containers"], 1)

    def test_linux_script_uses_portable_metadata(self) -> None:
        self.assertIn("os.stat", SCRIPT)
        self.assertNotIn("stat -c", SCRIPT)
        self.assertNotIn("stat -f", SCRIPT)

    def test_env_value_is_rejected(self) -> None:
        leaked = records().replace(
            "\t".join(("e", "/etc/alpha.env", "ALPHA_TOKEN")),
            "\t".join(("e", "/etc/alpha.env", "ALPHA_TOKEN=canary-value")),
        )
        with self.assertRaises(ObservationError) as caught:
            parse("alpha", "ssh", leaked, OBSERVED_AT, "doas")
        self.assertNotIn("canary-value", str(caught.exception))

    def test_unknown_record_is_rejected(self) -> None:
        for line in ("Z\tALPHA_TOKEN=canary-value", "ALPHA_TOKEN=canary-value"):
            with self.subTest(line):
                leaked = records() + "\n" + line
                with self.assertRaises(ObservationError) as caught:
                    parse("alpha", "ssh", leaked, OBSERVED_AT, "doas")
                self.assertNotIn("canary-value", str(caught.exception))

    def test_valid_fixture(self) -> None:
        snapshot = read(VALID)
        self.assertEqual(snapshot["host"], "alpha")
        self.assertEqual(snapshot["secret_files"][0]["names"], ["ALPHA_TOKEN"])

    def test_invalid_utf8(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bad.json"
            path.write_bytes(b"\xff\xfe")
            with self.assertRaises(ObservationError) as caught:
                read(path)
            self.assertIn("not UTF-8", str(caught.exception))

    def test_invalid_documents(self) -> None:
        cases = [
            ("schema", lambda value: value.update(schema=2), "schema"),
            (
                "secret-value",
                lambda value: value["secret_files"][0].update(value="canary-value"),
                "secret_files[0].value",
            ),
            ("digest", lambda value: value["files"][0].update(sha256="abc"), "files[0].sha256"),
            (
                "env-value",
                lambda value: value["secret_files"][0].update(names=["ALPHA_TOKEN=canary-value"]),
                "secret_files[0].names[0]",
            ),
            ("image-id", lambda value: value["containers"][0].update(image_id="sha256:abc"), "containers[0].image_id"),
            ("missing-kernel", lambda value: value["system"].pop("kernel"), "system.kernel"),
        ]
        for name, mutate, location in cases:
            with self.subTest(name):
                value = copy.deepcopy(document())
                mutate(value)
                with self.assertRaises(ObservationError) as caught:
                    validate(value, name)
                self.assertIn(location, str(caught.exception))
                self.assertNotIn("canary-value", str(caught.exception))

    def test_write_stays_under_work(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".work").mkdir()
            path = write(root, root / ".work" / "obs", document())
            self.assertEqual(read(path)["host"], "alpha")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(ObservationError):
                write(root, root / "obs", document())
            with self.assertRaises(ObservationError):
                work_directory(root, root / ".work-escape" / "obs")

    def test_check_cli(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copytree(ROOT / "tests" / "fixtures" / "valid" / "inventory", root / "inventory")
            (root / ".work" / "obs").mkdir(parents=True)
            for host in ("alpha", "beta"):
                value = copy.deepcopy(document())
                value["host"] = host
                value["transport"] = "guest_ssh" if host == "beta" else "ssh"
                write(root, root / ".work" / "obs", value)
            result = self.run_cli(root, "observe", "--check", "--json")
            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads(result.stdout)
            self.assertEqual([item["host"] for item in data["snapshots"]], ["alpha", "beta"])

            (root / ".work" / "obs" / "beta.json").unlink()
            missing = self.run_cli(root, "observe", "--check")
            self.assertEqual(missing.returncode, 1)
            self.assertIn("missing snapshot", missing.stderr)

            outside = self.run_cli(root, "observe", "--check", "--out", str(root / "obs"))
            self.assertEqual(outside.returncode, 1)
            self.assertIn("must stay under .work/", outside.stderr)

    def test_unknown_host(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copytree(ROOT / "tests" / "fixtures" / "valid" / "inventory", root / "inventory")
            result = self.run_cli(root, "observe", "--check", "--host", "ghost")
            self.assertEqual(result.returncode, 2)
            self.assertIn("unknown host", result.stderr)

    def test_unmanaged_host(self) -> None:
        result = self.run_cli(ROOT, "observe", "--check", "--host", "work")
        self.assertEqual(result.returncode, 2)
        self.assertIn("not managed", result.stderr)

    def run_cli(self, root: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        return subprocess.run(
            [sys.executable, "-m", "tools.iac", "--root", str(root), *arguments],
            cwd=ROOT,
            env=environment,
            text=True,
            capture_output=True,
            timeout=30,
        )
