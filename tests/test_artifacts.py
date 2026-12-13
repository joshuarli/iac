import json
import shutil
import tempfile
import unittest
from pathlib import Path

from tools.iac.artifacts import ArtifactError, load, verify
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "valid"
DIGEST = "e" * 64


class FakeTransport:
    def __init__(self, digests: dict[str, str]) -> None:
        self.digests = digests

    def run(self, host, script):
        for marker, digest in self.digests.items():
            if marker in script:
                return CommandResult(stdout=digest + "\n", stderr="")
        return CommandResult(stdout="", stderr="")


class ArtifactTests(unittest.TestCase):
    def fixture_root(self) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        shutil.copytree(VALID / "inventory", root / "inventory")
        return root

    def test_committed_artifacts(self) -> None:
        inventory = Inventory.load(ROOT)
        artifacts = load(ROOT, inventory.hosts)
        self.assertEqual(len(artifacts), 4)
        self.assertEqual(artifacts["stuff/native-release"].state, "active")
        self.assertFalse([name for name in artifacts if name.startswith("stats/")])
        self.assertEqual(artifacts["discover/wine"].kind, "tree")

    def test_fixture(self) -> None:
        inventory = Inventory.load(VALID)
        artifacts = load(VALID, inventory.hosts)
        self.assertEqual(sorted(artifacts), ["alpha/tool"])

    def test_invalid_artifacts(self) -> None:
        cases = [
            ("digest", 'sha256 = "' + DIGEST + '"', 'sha256 = "abc"', "artifacts[0].sha256"),
            (
                "unknown-active",
                'state = "unverified"',
                'state = "active"',
                "artifacts[0].state",
            ),
            (
                "verified-unknown",
                'provenance = "observed"',
                'provenance = "verified"',
                "artifacts[0].source_revision",
            ),
            ("host", 'host = "alpha"', 'host = "ghost"', "artifacts[0].host"),
            ("path", 'path = "/usr/local/bin/tool"', 'path = "bin/tool"', "artifacts[0].path"),
            ("id", 'id = "alpha/tool"', 'id = "tool"', "artifacts[0].id"),
        ]
        for name, old, new, location in cases:
            with self.subTest(name):
                root = self.fixture_root()
                path = root / "inventory" / "artifacts" / "core.toml"
                text = path.read_text(encoding="utf-8")
                self.assertIn(old, text)
                path.write_text(text.replace(old, new, 1), encoding="utf-8")
                inventory = Inventory.load(root)
                with self.assertRaises(ArtifactError) as caught:
                    load(root, inventory.hosts)
                self.assertIn(location, str(caught.exception))

    def test_duplicate_path(self) -> None:
        root = self.fixture_root()
        path = root / "inventory" / "artifacts" / "core.toml"
        text = path.read_text(encoding="utf-8")
        block = text[text.index("[[artifacts]]") :]
        second = block.replace('id = "alpha/tool"', 'id = "alpha/other"', 1)
        path.write_text(text + "\n" + second, encoding="utf-8")
        inventory = Inventory.load(root)
        with self.assertRaises(ArtifactError) as caught:
            load(root, inventory.hosts)
        self.assertIn("duplicate artifact path", str(caught.exception))

    def test_verify(self) -> None:
        inventory = Inventory.load(VALID)
        artifacts = load(VALID, inventory.hosts)
        good = verify(artifacts, inventory.hosts, FakeTransport({"/usr/local/bin/tool": DIGEST}))
        self.assertTrue(good.ok, good.errors)
        bad = verify(artifacts, inventory.hosts, FakeTransport({"/usr/local/bin/tool": "f" * 64}))
        self.assertFalse(bad.ok)
        self.assertIn("expected", bad.errors[0])
        self.assertEqual(json.loads(json.dumps(bad.to_json()))["ok"], False)
