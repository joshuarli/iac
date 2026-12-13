import hashlib
import json
import os
import tempfile
import unittest
from datetime import UTC, datetime
from pathlib import Path

from tools.iac import deploy
from tools.iac.package import PackageError, package

REVISION = "0123456789ab" + "c" * 28
WHEN = datetime(2026, 12, 13, tzinfo=UTC)
NATIVE = deploy.Desired(
    target=deploy.Target("tansu", "production", "lisa", False),
    root="/opt/tansu", services=("tansu",), config=(), probe=None, retain=3,
)
CONTAINER = deploy.ContainerDesired(
    target=deploy.Target("discover", "preview", "lisa", False),
    mode="preview", container="discover-preview-workerd", port=18461, health_host="hq-preview.example",
    install_root="/opt/discover-workerd", staging_root="/home/josh/.cache/discover-preview",
    activator=("node", "{stage}/activate.mjs"), mounts=("/app",),
    probe=deploy.Probe(command="true", expect="ok", timeout=5),
)
IMAGE = "debian@sha256:" + "e" * 64


class PackageTest(unittest.TestCase):
    def setUp(self) -> None:
        Path(".work").mkdir(exist_ok=True)
        self.work = Path(tempfile.mkdtemp(dir=".work"))
        self.addCleanup(lambda: __import__("shutil").rmtree(self.work))
        self.tree = self.work / "tree"
        (self.tree / "bin").mkdir(parents=True)
        (self.tree / "bin" / "tansu").write_bytes(b"\x7fELF binary")
        (self.tree / "bin" / "tansu").chmod(0o755)
        (self.tree / "README").write_text("hello\n")
        (self.tree / "README").chmod(0o644)
        os.symlink("bin/tansu", self.tree / "tansu")

    def test_native_package_round_trips_through_the_contract(self) -> None:
        descriptor = package(NATIVE, self.tree, self.work / "out", revision=REVISION, executable="bin/tansu",
                             variables=("PORT=3001",), secrets=("TANSU_TOKEN",), built_at=WHEN)
        loaded = deploy.load_descriptor(self.work / "out" / "artifact.json")
        self.assertEqual(loaded, descriptor)
        self.assertEqual(loaded.release, "0123456789ab")
        self.assertEqual(loaded.executable, "bin/tansu")
        self.assertEqual({item.path: item.link for item in loaded.files}, {"README": None, "bin/tansu": None, "tansu": "bin/tansu"})
        self.assertEqual(next(item for item in loaded.files if item.path == "bin/tansu").mode, "0755")
        self.assertEqual(loaded.variables, {"PORT": "3001"})
        archive = (self.work / "out" / loaded.archive_path).read_bytes()
        self.assertEqual(hashlib.sha256(archive).hexdigest(), loaded.archive_sha256)

    def test_a_refused_package_leaves_the_previous_artifact(self) -> None:
        out = self.work / "out"
        package(NATIVE, self.tree, out, revision=REVISION, executable="bin/tansu", built_at=WHEN)
        before = {path.name: path.read_bytes() for path in out.iterdir()}
        (self.tree / "README").write_text("changed\n")
        with self.assertRaises(PackageError):
            package(NATIVE, self.tree, out, revision=REVISION, executable="bin/tansu", variables=("lower=1",))
        self.assertEqual({path.name: path.read_bytes() for path in out.iterdir()}, before)

    def test_the_archive_is_reproducible(self) -> None:
        first = package(NATIVE, self.tree, self.work / "a", revision=REVISION, executable="bin/tansu", built_at=WHEN)
        (self.tree / "README").touch()
        second = package(NATIVE, self.tree, self.work / "b", revision=REVISION, executable="bin/tansu", built_at=WHEN)
        self.assertEqual(first.archive_sha256, second.archive_sha256)

    def test_container_package_records_image_and_user(self) -> None:
        descriptor = package(CONTAINER, self.tree, self.work / "out", revision=REVISION, image=IMAGE, user="65532:65532")
        self.assertEqual((descriptor.kind, descriptor.image, descriptor.user), ("container", IMAGE, "65532:65532"))

    def test_kind_mismatches_are_refused(self) -> None:
        cases = [
            (NATIVE, {"image": IMAGE, "user": "0:0"}),
            (NATIVE, {}),
            (CONTAINER, {"executable": "bin/tansu"}),
            (CONTAINER, {"image": IMAGE}),
        ]
        for desired, options in cases:
            with self.subTest(desired.target.workload, options=options), self.assertRaises(PackageError):
                package(desired, self.tree, self.work / "out", revision=REVISION, **options)

    def test_invalid_inputs_are_refused(self) -> None:
        with self.assertRaisesRegex(PackageError, "40-hex"):
            package(NATIVE, self.tree, self.work / "out", revision="abc", executable="bin/tansu")
        with self.assertRaisesRegex(PackageError, "NAME=VALUE"):
            package(NATIVE, self.tree, self.work / "out", revision=REVISION, executable="bin/tansu", variables=("PORT",))
        with self.assertRaisesRegex(PackageError, "secret value"):
            package(NATIVE, self.tree, self.work / "out", revision=REVISION, executable="bin/tansu", variables=("API_TOKEN=x",))
        with self.assertRaisesRegex(PackageError, "not in files"):
            package(NATIVE, self.tree, self.work / "out", revision=REVISION, executable="missing")
        os.symlink("../../outside", self.tree / "escape")
        with self.assertRaisesRegex(PackageError, "outside"):
            package(NATIVE, self.tree, self.work / "out", revision=REVISION, executable="bin/tansu")

    def test_special_files_and_empty_trees_are_refused(self) -> None:
        os.mkfifo(self.tree / "pipe")
        with self.assertRaisesRegex(PackageError, "regular files and links"):
            package(NATIVE, self.tree, self.work / "out", revision=REVISION, executable="bin/tansu")
        empty = self.work / "empty"
        empty.mkdir()
        with self.assertRaisesRegex(PackageError, "empty"):
            package(NATIVE, empty, self.work / "out", revision=REVISION, executable="bin/tansu")


if __name__ == "__main__":
    unittest.main()
