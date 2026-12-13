import hashlib
import tempfile
import unittest
from pathlib import Path

from tools.iac.accept import AcceptError, verify, verify_files, write
from tools.iac.adapters import RenderedFile, render_scope
from tools.iac.deploy import load_workload, workload_environments
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, TransportError

ROOT = Path(__file__).resolve().parents[1]
LIVE = {
    "/etc/init.d/stuff-caddy": "a25f480937444cac25fcd488e892a35dc94b2665bc1a857b54af9370653d2b3d",
    "/etc/init.d/stuff-identity": "117fd7b0b01e723a4beffcb7bd2554a0f3fb48214e84fe8817d84ae37fe3ec21",
    "/etc/stuff-native/edge/Caddyfile": "4fd128c05f14969fcd2d815891ce33562b4eb3d819eb723e0ef19171a5ffc193",
}


class FakeTransport:
    def __init__(self, files: dict[str, tuple[int, str, str]], digest: dict[str, str] | None = None) -> None:
        self.files = files
        self.digest = digest or {}

    def run(self, host, script):
        for path, (mode, owner, group) in self.files.items():
            if path in script:
                value = self.digest.get(path, hashlib.sha256(b"").hexdigest())
                return CommandResult(stdout=f"{mode:o} {owner} {group}\n{value}  {path}\n", stderr="")
        raise TransportError(host.id, "command exited 1: missing")


class EdgeTests(unittest.TestCase):
    def render(self):
        inventory = Inventory.load(ROOT)
        return inventory, render_scope("edge", ROOT, inventory)

    def test_rendered_hashes(self) -> None:
        inventory, files = self.render()
        self.assertEqual({item.host for item in files}, {"lisa"})
        self.assertEqual({item.path for item in files}, set(LIVE))
        for item in files:
            self.assertEqual(item.sha256, LIVE[item.path], item.path)
            self.assertTrue(item.content, item.path)
            self.assertIn(item.source, {"units/edge/" + item.source.rsplit("/", 1)[-1], item.source})
        self.assertTrue(inventory.hosts["lisa"].managed)

    def test_workload_record_owns_its_paths(self) -> None:
        inventory, files = self.render()
        owned = {
            (desired.target.host, item.path)
            for environment in workload_environments(ROOT, "edge")
            for desired in (load_workload(ROOT, "edge", environment, inventory),)
            for item in desired.config
        }
        self.assertIn(("lisa", "/etc/stuff-native/edge/Corefile"), owned)
        self.assertIn(("lisa", "/etc/init.d/stuff-tunnel"), owned)
        self.assertEqual(owned & {(item.host, item.path) for item in files}, set())

    def test_byte_identical(self) -> None:
        _, files = self.render()
        transport = FakeTransport(
            {
                item.path: (item.mode, item.owner, item.group)
                for item in files
            },
            {item.path: item.sha256 for item in files},
        )
        inventory = Inventory.load(ROOT)
        self.assertEqual(verify_files(files, inventory.hosts, transport), ())

    def test_negative_fixture_per_file(self) -> None:
        inventory, files = self.render()
        for item in files:
            with self.subTest(item.path):
                changed = item.content[:-1] + bytes([item.content[-1] ^ 1])
                transport = FakeTransport(
                    {entry.path: (entry.mode, entry.owner, entry.group) for entry in files},
                    {
                        entry.path: (
                            hashlib.sha256(changed).hexdigest()
                            if entry.path == item.path
                            else entry.sha256
                        )
                        for entry in files
                    },
                )
                errors = verify_files(files, inventory.hosts, transport)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(item.path, errors[0])
                self.assertIn("digest", errors[0])

    def test_missing_file(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {item.path: (item.mode, item.owner, item.group) for item in files[:-1]},
            {item.path: item.sha256 for item in files},
        )
        errors = verify_files(files, inventory.hosts, transport)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(files[-1].path, errors[0])
        self.assertIn("missing or unreadable", errors[0])

    def test_mode_mismatch(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(
            {
                item.path: (
                    0o644 if item.path.startswith("/etc/init.d/") else item.mode,
                    item.owner,
                    item.group,
                )
                for item in files
            },
            {item.path: item.sha256 for item in files},
        )
        errors = verify_files(files, inventory.hosts, transport)
        self.assertEqual(len(errors), 2, errors)
        for error in errors:
            self.assertIn("mode 644, expected 755", error)

    def test_unknown_scope(self) -> None:
        inventory = Inventory.load(ROOT)
        with self.assertRaises(AcceptError):
            verify(inventory, ROOT, "ghost", ROOT / ".work" / "obs", FakeTransport({}), "abc123")

    def test_write_rejects_escape(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        item = RenderedFile(
            host="lisa",
            path="/../../escape",
            source="units/edge/caddy.openrc",
            mode=0o644,
            owner="root",
            group="root",
            content=b"x",
        )
        with self.assertRaises(AcceptError):
            write(root, root / ".work" / "render", (item,))
        self.assertFalse((root / "escape").exists())

    def test_write_rejects_symlinked_parent(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        outside = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / ".work" / "render"
        (directory / "lisa").mkdir(parents=True)
        (directory / "lisa" / "etc").symlink_to(outside)
        item = RenderedFile(
            host="lisa",
            path="/etc/stuff",
            source="units/edge/caddy.openrc",
            mode=0o644,
            owner="root",
            group="root",
            content=b"x",
        )
        with self.assertRaises(AcceptError):
            write(root, directory, (item,))
        self.assertFalse((outside / "stuff").exists())

    def test_write_separates_hosts(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        inventory = Inventory.load(ROOT)
        files = render_scope("edge", ROOT, inventory)
        first, second = files[0], files[1]
        shared = RenderedFile(
            host="threadripper",
            path=first.path,
            source=first.source,
            mode=first.mode,
            owner=first.owner,
            group=first.group,
            content=second.content,
        )
        written = write(root, root / ".work" / "render" / "edge", (first, shared))
        self.assertEqual(len(set(written)), 2)
        self.assertEqual(written[0].read_bytes(), first.content)
        self.assertEqual(written[1].read_bytes(), second.content)

    def test_write(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        inventory = Inventory.load(ROOT)
        files = render_scope("edge", ROOT, inventory)
        written = write(root, root / ".work" / "render" / "edge", files)
        self.assertEqual(len(written), len(files))
        for item, path in zip(files, written):
            self.assertEqual(path.read_bytes(), item.content)
            self.assertEqual(path.stat().st_mode & 0o777, item.mode)
