import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from tools.iac.artifacts import load as load_artifacts
from tools.iac.inventory import Inventory
from tools.iac.recover import (
    ADOPTED,
    DISCOVER_DIGEST,
    DISCOVER_PATH,
    DISCOVER_RELEASE,
    INPUTS,
    PATHS,
    STUFF_DIGEST,
    STUFF_PATH,
    STUFF_RELEASE,
    RecoveryPath,
    Sandbox,
    SelfDependentRecovery,
    UndocumentedInput,
    _SyntheticInstance,
    drill_discover,
    drill_edge,
    drill_stats,
    drill_usr,
    tree_digest,
    validate_paths,
)

ROOT = Path(__file__).resolve().parents[2]
TEMP = ROOT / ".work" / "tmp"
TEMP.mkdir(parents=True, exist_ok=True)


class GuardTests(unittest.TestCase):
    def test_self_dependent_path_is_rejected(self) -> None:
        bad = RecoveryPath("stuff", "state", "bad", ("stuff",), (), ("https://stuff.17166969.xyz/healthz",))
        errors = validate_paths((bad,))
        self.assertEqual(len(errors), 1)
        self.assertIn("stuff.17166969.xyz", errors[0])

    def test_recovery_paths_do_not_call_a_live_endpoint(self) -> None:
        self.assertEqual(validate_paths(PATHS), ())

    def test_every_adopted_scope_has_an_application_path(self) -> None:
        for scope in ADOPTED:
            self.assertTrue(
                any(path.scope == scope and path.kind == "application" for path in PATHS),
                scope,
            )

    def test_state_paths_restore_a_snapshot(self) -> None:
        for path in PATHS:
            self.assertIn(path.kind, {"application", "state"})
            if path.kind == "state":
                self.assertTrue(any("backup" in item for item in path.consumes), path.name)
            else:
                self.assertFalse(any("backup" in item for item in path.consumes), path.name)


class SandboxTests(unittest.TestCase):
    def sandbox(self) -> tuple[Sandbox, tempfile.TemporaryDirectory[str]]:
        workspace = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        inventory = Inventory.load(ROOT)
        return Sandbox(ROOT, inventory, workspace, offline=True), workspace

    def test_command_rejects_a_production_host(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            with self.assertRaises(SelfDependentRecovery):
                sandbox.command(["ssh", "josh@lisa", "true"])
        finally:
            sandbox.cleanup()

    def test_http_stays_on_loopback(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            with self.assertRaises(SelfDependentRecovery):
                sandbox.local_http("https://stuff.17166969.xyz/healthz")
        finally:
            sandbox.cleanup()

    def test_read_rejects_an_undocumented_path(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            with self.assertRaises(UndocumentedInput):
                sandbox.read("/etc/hosts")
        finally:
            sandbox.cleanup()


class TreeDigestTests(unittest.TestCase):
    def test_tree_digest_matches_sha256sum_lines(self) -> None:
        workspace = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        (workspace / "a").write_bytes(b"one\n")
        (workspace / "b").write_bytes(b"two\n")
        first = hashlib.sha256(b"one\n").hexdigest()
        second = hashlib.sha256(b"two\n").hexdigest()
        lines = sorted([f"{first}  ./a", f"{second}  ./b"])
        expected = hashlib.sha256("".join(f"{line}\n" for line in lines).encode()).hexdigest()
        self.assertEqual(tree_digest(workspace), expected)


class RepositoryInputTests(unittest.TestCase):
    def test_repository_inputs_exist(self) -> None:
        for item in INPUTS:
            if item.kind != "repo":
                continue
            path = item.location.split(",")[0].split(":")[0].strip()
            self.assertTrue((ROOT / path).exists(), item.id)


class ArtifactIdentityTests(unittest.TestCase):
    def test_selected_artifacts_match_the_drill_constants(self) -> None:
        inventory = Inventory.load(ROOT)
        artifacts = load_artifacts(ROOT, inventory.hosts)
        discover = artifacts["discover/production"]
        stuff = artifacts["stuff/native-release"]
        self.assertEqual(discover.name, DISCOVER_RELEASE)
        self.assertEqual(discover.path, DISCOVER_PATH)
        self.assertEqual(discover.sha256, DISCOVER_DIGEST)
        self.assertEqual(stuff.name, f"native-{STUFF_RELEASE}")
        self.assertEqual(stuff.path, f"{STUFF_PATH}/native/artifact.json")
        self.assertEqual(stuff.sha256, STUFF_DIGEST)


class LocalDrillTests(unittest.TestCase):
    def sandbox(self) -> tuple[Sandbox, tempfile.TemporaryDirectory[str]]:
        workspace = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        inventory = Inventory.load(ROOT)
        return Sandbox(ROOT, inventory, workspace, offline=True), workspace

    def test_edge_rollback_restores_committed_bytes(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            results, _ = drill_edge(sandbox)
        finally:
            sandbox.cleanup()
        self.assertTrue(all(item.ok for item in results))
        self.assertEqual([item.kind for item in results], ["application", "state"])

    def test_stats_rollback_restores_binary_guest_and_state(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            results, _ = drill_stats(sandbox)
        finally:
            sandbox.cleanup()
        self.assertEqual([item.name for item in results], ["stats-agent", "stats-guest", "stats-sqlite"])

    def test_usr_rollback_restores_committed_files(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            results, _ = drill_usr(sandbox)
        finally:
            sandbox.cleanup()
        self.assertTrue(all(item.ok for item in results))
        policy = json.loads((sandbox.root / "render" / "tailscale" / "policy.json").read_text(encoding="utf-8"))
        self.assertIn("hosts", policy)

    def test_synthetic_discover_fixture_serves_its_release(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            instance = _SyntheticInstance(sandbox, DISCOVER_RELEASE, "discover.test", "synthetic")
            instance.start()
            self.assertEqual(instance.wait()["release"], DISCOVER_RELEASE)
        finally:
            sandbox.cleanup()

    def test_discover_fallback_rolls_back_a_broken_candidate(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            results, rebuilt = drill_discover(sandbox)
            self.assertTrue(rebuilt[0].ok)
            self.assertTrue(all(item.ok for item in results))
        finally:
            sandbox.cleanup()


if __name__ == "__main__":
    unittest.main()
