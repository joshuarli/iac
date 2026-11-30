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
    DISCOVER_MODE,
    DISCOVER_PATH,
    DISCOVER_RELEASE,
    INPUTS,
    PATHS,
    STUFF_DIGEST,
    STUFF_PATH,
    STUFF_RELEASE,
    InputState,
    InputStatus,
    ReconstructMode,
    ReconstructResult,
    RecoveryPath,
    Sandbox,
    SelfDependentRecovery,
    UndocumentedInput,
    _SyntheticInstance,
    _discover_release,
    _stuff_release,
    collect_inputs,
    drill_discover,
    drill_edge,
    drill_stats,
    drill_usr,
    real_gate_errors,
    reconstruct_discover,
    run,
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


class IntegrityFixtureTests(unittest.TestCase):
    def sandbox(self) -> tuple[Sandbox, tempfile.TemporaryDirectory[str]]:
        workspace = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        inventory = Inventory.load(ROOT)
        return Sandbox(ROOT, inventory, workspace, offline=True), workspace

    def corrupt_discover_tree(self, sandbox: Sandbox) -> Path:
        destination = sandbox.input_path(f"discover-{DISCOVER_MODE}-{DISCOVER_RELEASE}")
        (destination / "worker" / "bundle").mkdir(parents=True)
        (destination / "workerd").write_bytes(b"not the selected workerd binary\n")
        (destination / "worker" / "bundle" / "index.js").write_bytes(b"not the selected bundle\n")
        return destination

    def test_complete_looking_corrupt_tree_is_invalid(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            self.corrupt_discover_tree(sandbox)
            _, state = _discover_release(sandbox)
            self.assertIs(state.status, InputStatus.INVALID)
            self.assertEqual(state.expected_sha256, DISCOVER_DIGEST)
            self.assertIsNotNone(state.observed_sha256)
            self.assertNotEqual(state.observed_sha256, DISCOVER_DIGEST)

            results, rebuilt = drill_discover(sandbox)
            self.assertEqual(results, [])
            self.assertEqual(len(rebuilt), 1)
            self.assertFalse(rebuilt[0].ok)
            self.assertEqual(rebuilt[0].mode, "invalid")
            self.assertEqual(rebuilt[0].expected_sha256, DISCOVER_DIGEST)
            self.assertEqual(rebuilt[0].observed_sha256, state.observed_sha256)

            inputs = {item.input.id: item for item in collect_inputs(sandbox)}
            self.assertIs(inputs["discover-release"].status, InputStatus.INVALID)
            self.assertFalse(inputs["discover-release"].available)
        finally:
            sandbox.cleanup()

    def test_corrupt_stuff_artifact_is_invalid(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            destination = sandbox.input_path(f"stuff-native-{STUFF_RELEASE}")
            (destination / "native").mkdir(parents=True)
            (destination / "native" / "artifact.json").write_text("{}\n", encoding="utf-8")
            _, state = _stuff_release(sandbox)
            self.assertIs(state.status, InputStatus.INVALID)
            self.assertEqual(state.expected_sha256, STUFF_DIGEST)
            self.assertIsNotNone(state.observed_sha256)
            self.assertNotEqual(state.observed_sha256, STUFF_DIGEST)
        finally:
            sandbox.cleanup()

    def test_missing_and_invalid_inputs_stay_distinct(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            _, missing = _discover_release(sandbox)
            self.assertIs(missing.status, InputStatus.MISSING)
            self.assertEqual(missing.expected_sha256, DISCOVER_DIGEST)
            self.assertIsNone(missing.observed_sha256)

            self.corrupt_discover_tree(sandbox)
            _, invalid = _discover_release(sandbox)
            self.assertIs(invalid.status, InputStatus.INVALID)
            self.assertIsNotNone(invalid.observed_sha256)
            self.assertFalse(invalid.available)

            inputs = {item.input.id: item for item in collect_inputs(sandbox)}
            self.assertIs(inputs["discover-release"].status, InputStatus.INVALID)
        finally:
            sandbox.cleanup()

    def test_synthetic_result_keeps_expected_and_observed_separate(self) -> None:
        sandbox, _ = self.sandbox()
        try:
            _, state = _discover_release(sandbox)
            self.assertIs(state.status, InputStatus.MISSING)
            result = reconstruct_discover(sandbox, state)
            self.assertTrue(result.ok)
            self.assertIs(result.mode, ReconstructMode.SYNTHETIC)
            self.assertEqual(result.expected_sha256, DISCOVER_DIGEST)
            self.assertIsNone(result.observed_sha256)
            payload = result.to_json()
            self.assertEqual(payload["expected_sha256"], DISCOVER_DIGEST)
            self.assertIsNone(payload["observed_sha256"])

            inputs = {item.input.id: item for item in collect_inputs(sandbox)}
            self.assertIs(inputs["discover-release"].status, InputStatus.SYNTHETIC)
            self.assertIsNone(inputs["discover-release"].observed_sha256)
        finally:
            sandbox.cleanup()


class RealGateTests(unittest.TestCase):
    def spike(self, name: str, status: InputStatus, observed: str | None = None) -> InputState:
        item = next(entry for entry in INPUTS if entry.id == name)
        return InputState(
            item,
            status,
            f"{name} {status.value}",
            expected_sha256=DISCOVER_DIGEST if name.startswith("discover") else STUFF_DIGEST,
            observed_sha256=observed,
        )

    def verified_inputs(self) -> tuple[InputState, ...]:
        return tuple(
            self.spike(
                name,
                InputStatus.VERIFIED,
                DISCOVER_DIGEST if name.startswith("discover") else STUFF_DIGEST,
            )
            for name in ("discover-release", "discover-image", "stuff-release", "stuff-image")
        )

    def reconstruction(self, mode: ReconstructMode = ReconstructMode.CONTAINER) -> tuple[ReconstructResult, ...]:
        return (
            ReconstructResult("discover", True, "", mode, DISCOVER_DIGEST, DISCOVER_DIGEST),
            ReconstructResult("stuff", True, "", mode, STUFF_DIGEST, STUFF_DIGEST),
        )

    def test_verified_real_reconstruction_passes(self) -> None:
        self.assertEqual(
            real_gate_errors(self.verified_inputs(), self.reconstruction(), ("discover", "stuff")),
            (),
        )

    def test_every_unverified_state_fails_the_real_gate(self) -> None:
        for status in (InputStatus.SYNTHETIC, InputStatus.MISSING, InputStatus.INVALID):
            inputs = (
                self.spike("discover-release", status),
                self.spike("discover-image", InputStatus.VERIFIED, DISCOVER_DIGEST),
                self.spike("stuff-release", InputStatus.VERIFIED, STUFF_DIGEST),
                self.spike("stuff-image", InputStatus.VERIFIED, STUFF_DIGEST),
            )
            errors = real_gate_errors(inputs, self.reconstruction(), ("discover", "stuff"))
            self.assertTrue(any("discover-release" in error for error in errors), (status, errors))

    def test_synthetic_reconstruction_fails_the_real_gate(self) -> None:
        errors = real_gate_errors(
            self.verified_inputs(), self.reconstruction(ReconstructMode.SYNTHETIC), ("discover", "stuff")
        )
        self.assertTrue(any("real artifact" in error for error in errors), errors)

    def test_synthetic_success_does_not_satisfy_the_real_gate(self) -> None:
        inventory = Inventory.load(ROOT)
        local = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        report = run(inventory, ROOT, local, scopes=("discover",), offline=True)
        self.assertTrue(report.ok, report.errors)
        self.assertFalse(report.require_real)
        self.assertIn("discover-release", report.synthetic_inputs())
        self.assertTrue(any("discover" in line for line in report.coverage_omitted()))
        payload = report.to_json()
        self.assertEqual(payload["synthetic_inputs"], ["discover-release"])
        self.assertTrue(payload["coverage_omitted"])

        strict = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        gated = run(inventory, ROOT, strict, scopes=("discover",), offline=True, require_real=True)
        self.assertFalse(gated.ok)
        self.assertTrue(gated.require_real)
        self.assertTrue(any("real recovery requires" in error for error in gated.errors), gated.errors)


if __name__ == "__main__":
    unittest.main()
