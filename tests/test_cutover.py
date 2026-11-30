import json
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
from datetime import datetime, timezone
from io import StringIO
from pathlib import Path

from tools.iac.apply import apply as apply_plan
from tools.iac.cutover import (
    MAX_OBSERVATION_AGE_S,
    PS_COMMAND,
    CutoverError,
    HostIdentity,
    Process,
    Rule,
    _freshness,
    capture_processes,
    compare_identity,
    evidence_errors,
    filters,
    load_evidence,
    main as cutover_main,
    parse_proc,
    parse_ps,
    parse_unit,
    resolve_revision,
    run,
    _capture_identity,
)
from tools.iac.identity import current_revision, tools_digest
from tools.iac.inventory import Host, Inventory, Resource, Scope
from tools.iac.recover import (
    INPUTS,
    ArtifactRef,
    Evidence,
    InputState,
    InputStatus,
    PathResult,
    ReconstructMode,
    ReconstructResult,
    Report as DrillReport,
    build_evidence,
    scope_identity,
)
from tools.iac.transport import CommandResult, TransportError

ROOT = Path(__file__).resolve().parents[1]
SNAPSHOT = Path(__file__).resolve().parent / "fixtures" / "obs" / "valid.json"
TEMP = ROOT / ".work" / "tmp"
TEMP.mkdir(parents=True, exist_ok=True)
NOW = datetime(2026, 11, 30, 0, 0, 30, tzinfo=timezone.utc)
OBSERVED = "2026-11-30T00:00:00Z"


def host() -> Host:
    return Host(
        id="alpha",
        kind="host",
        managed=True,
        transport="local",
        init="openrc",
        elevate="none",
        tailnet=None,
        placement=None,
        provisioner_profile="server",
        provisioner_revision="a" * 40,
        ssh=None,
        ssh_config=None,
        ssh_host=None,
        port=None,
        key_reference=None,
        known_hosts_reference=None,
        host_key_alias=None,
        runner=None,
        jump=None,
    )


def resource(
    name: str,
    kind: str = "service",
    *,
    legacy_writer: str | None = "legacy:writer",
    removal_item: str | None = "IAC-14",
) -> Resource:
    return Resource(
        id=f"core/alpha-{name}",
        scope="core",
        kind=kind,
        host="alpha",
        name=name,
        owner="owner",
        writer="iac",
        legacy_writer=legacy_writer,
        removal_item=removal_item,
        state="active",
        apply=True,
        evidence=f"obs:alpha:{kind}:{name}",
        protocol=None,
    )


def observation(
    services: list[str],
    containers: list[tuple[str, str]] | None = None,
    *,
    boot_id: str = "00000000-0000-0000-0000-000000000000",
    observed_at: str = OBSERVED,
) -> dict:
    document = json.loads(SNAPSHOT.read_text(encoding="utf-8"))
    document["host"] = "alpha"
    document["transport"] = "ssh"
    document["observed_at"] = observed_at
    document["system"]["boot_id"] = boot_id
    document["services"] = [
        {"name": name, "runlevel": "default", "state": "started"} for name in services
    ]
    template = document["containers"][0]
    document["containers"] = [
        {
            **template,
            "name": name,
            "started_at": started_at,
        }
        for name, started_at in (containers or [])
    ]
    return document


class FakeProbe:
    def __init__(
        self,
        documents: dict[str, list[dict]],
        processes: dict[str, list[tuple[Process, ...]]],
    ) -> None:
        self.documents = documents
        self.process_rounds = processes

    @staticmethod
    def _next(items):
        return items.pop(0) if len(items) > 1 else items[0]

    def observe(self, host: Host) -> dict:
        return self._next(self.documents[host.id])

    def processes(self, host: Host) -> tuple[Process, ...]:
        return self._next(self.process_rounds[host.id])


class FakeTransport:
    def __init__(self, *, ps_error: bool = False, proc: str = "") -> None:
        self.ps_error = ps_error
        self.proc = proc

    def run(self, host: Host, script: str) -> CommandResult:
        if script == PS_COMMAND and self.ps_error:
            raise TransportError(host.id, "ps: bad -o argument 'lstart'")
        if script == PS_COMMAND:
            return CommandResult(stdout="", stderr="")
        return CommandResult(stdout=self.proc, stderr="")


class FixtureRepo:
    def __init__(self, root: Path) -> None:
        self.root = root
        self.git("init")
        self.write("inventory/hosts.toml", "schema = 1\n")
        self.write("inventory/scopes.toml", "schema = 1\n")
        self.write("inventory/services/core.toml", "schema = 1\n")
        self.write(
            "units/core/worker.openrc",
            'command="/usr/local/bin/worker"\n'
            'command_args="--config /etc/worker/config.json --name worker"\n',
        )
        self.write("render/core/worker.txt", "render\n")
        self.write(
            "inventory/artifacts/core.toml",
            "schema = 1\n\n"
            "[[artifacts]]\n"
            'id = "core/worker-release"\n'
            'owner = "owner"\n'
            'kind = "file"\n'
            'host = "alpha"\n'
            'name = "worker-release"\n'
            'path = "/opt/worker/release"\n'
            f'sha256 = "{"a" * 64}"\n'
            f'source_revision = "{"b" * 40}"\n'
            'provenance = "verified"\n'
            'state = "active"\n'
            'evidence = "obs:alpha:file:/opt/worker/release"\n',
        )
        self.git("add", "-A")
        self.git("commit", "-m", "fixture")
        self.git("update-ref", "refs/remotes/origin/master", "HEAD")

    def write(self, relative: str, text: str) -> Path:
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def git(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        environment = os.environ.copy()
        environment.update(
            GIT_AUTHOR_NAME="fixture",
            GIT_AUTHOR_EMAIL="fixture@example.invalid",
            GIT_COMMITTER_NAME="fixture",
            GIT_COMMITTER_EMAIL="fixture@example.invalid",
        )
        return subprocess.run(
            ["git", "-C", str(self.root), *arguments],
            env=environment,
            text=True,
            capture_output=True,
            check=True,
        )


class ParseTests(unittest.TestCase):
    def test_ps(self) -> None:
        records = parse_ps(
            " 100 Mon Nov 30 09:38:11 2026 /usr/local/bin/worker --name worker\n"
            " 101 Tue Dec  1 10:00:00 2026 tail\n"
        )
        self.assertEqual(
            records,
            (
                Process(100, "Mon Nov 30 09:38:11 2026", "/usr/local/bin/worker --name worker"),
                Process(101, "Tue Dec 1 10:00:00 2026", "tail"),
            ),
        )

    def test_ps_rejects_malformed(self) -> None:
        with self.assertRaises(CutoverError):
            parse_ps("100 not-a-start worker\n")

    def test_proc(self) -> None:
        records = parse_proc(
            "B|00000000-0000-0000-0000-000000000001\n"
            "P|100|557|/usr/local/bin/worker --name worker \n"
        )
        self.assertEqual(
            records,
            (
                Process(
                    100,
                    "boot:00000000-0000-0000-0000-000000000001:557",
                    "/usr/local/bin/worker --name worker",
                ),
            ),
        )

    def test_proc_requires_boot_id(self) -> None:
        with self.assertRaises(CutoverError):
            parse_proc("P|100|557|worker\n")

    def test_busybox_fallback(self) -> None:
        transport = FakeTransport(
            ps_error=True,
            proc="B|00000000-0000-0000-0000-000000000001\nP|100|557|worker \n",
        )
        records = capture_processes(host(), transport)
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0].pid, 100)

    def test_ps_supported(self) -> None:
        class Supported:
            def run(self, host: Host, script: str) -> CommandResult:
                return CommandResult(stdout="100 Mon Nov 30 09:38:11 2026 worker\n", stderr="")

        self.assertEqual(capture_processes(host(), Supported())[0].args, "worker")


class FilterTests(unittest.TestCase):
    def test_distinctive_names_and_paths(self) -> None:
        unit = parse_unit(
            "units/core/worker.openrc",
            'command="/bin/setpriv"\n'
            'command_args="--reuid=core /usr/local/bin/worker --config /etc/worker/config.json --name worker"\n',
            None,
        )
        anchors = unit.anchors[0]
        self.assertIn("/usr/local/bin/worker", anchors)
        self.assertIn("/etc/worker/config.json", anchors)
        self.assertIn("worker", anchors)
        self.assertNotIn("/bin/setpriv", anchors)

    def test_variants_are_alternatives(self) -> None:
        unit = parse_unit(
            "units/core/worker.openrc",
            'command="/usr/local/bin/worker"\n'
            'command_args="--one /etc/one"\n'
            'command_args="--two /etc/two"\n',
            None,
        )
        self.assertEqual(
            unit.anchors,
            (
                ("/usr/local/bin/worker", "/etc/one"),
                ("/usr/local/bin/worker", "/etc/two"),
            ),
        )

    def test_qemu_uses_disk_basenames(self) -> None:
        unit = parse_unit(
            "units/core/vm.openrc",
            "qemu=/usr/bin/qemu-system-x86_64\n"
            "start() {\n"
            '  start-stop-daemon --exec "$qemu" -- -drive file="$vm_dir/data.qcow2" -cdrom seed.iso\n'
            "}\n",
            None,
        )
        anchors = unit.anchors[0]
        self.assertIn("/usr/bin/qemu-system-x86_64", anchors)
        self.assertIn("data.qcow2", anchors)
        self.assertIn("seed.iso", anchors)
        self.assertNotIn("vm_dir/data.qcow2", anchors)

    def test_resource_without_unit_is_refused(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        inventory = Inventory(
            root=root,
            hosts={"alpha": host()},
            scopes={
                "core": Scope(
                    id="core",
                    kind="deployment",
                    description="fixture",
                    hosts=("alpha",),
                    production_apply=True,
                )
            },
            resources={"core/alpha-worker": resource("worker")},
        )
        with self.assertRaisesRegex(CutoverError, "no committed unit"):
            filters(root, inventory, "core")

    def test_filter_maps_unit_to_resource(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "units" / "core").mkdir(parents=True)
        (root / "units" / "core" / "worker.openrc").write_text(
            'command="/usr/local/bin/worker"\n'
            'command_args="--config /etc/worker/config.json"\n',
            encoding="utf-8",
        )
        inventory = Inventory(
            root=root,
            hosts={"alpha": host()},
            scopes={
                "core": Scope(
                    id="core",
                    kind="deployment",
                    description="fixture",
                    hosts=("alpha",),
                    production_apply=True,
                )
            },
            resources={"core/alpha-worker": resource("worker")},
        )
        rules = filters(root, inventory, "core")["alpha"]
        self.assertEqual(len(rules), 1)
        self.assertTrue(rules[0].matches("/usr/local/bin/worker --config /etc/worker/config.json"))

    def test_rendered_unit_is_read(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "render" / "core").mkdir(parents=True)
        (root / "render" / "core" / "worker.openrc").write_text(
            'command="/usr/local/bin/worker"\n',
            encoding="utf-8",
        )
        inventory = Inventory(
            root=root,
            hosts={"alpha": host()},
            scopes={
                "core": Scope(
                    id="core",
                    kind="deployment",
                    description="fixture",
                    hosts=("alpha",),
                    production_apply=True,
                )
            },
            resources={"core/alpha-worker": resource("worker")},
        )
        self.assertEqual(filters(root, inventory, "core")["alpha"][0].source, "render/core/worker.openrc")


class IdentityTests(unittest.TestCase):
    def identity(self, processes: tuple[Process, ...], *, boot: str = "boot") -> HostIdentity:
        return HostIdentity(
            host="alpha",
            boot_id=boot,
            processes=processes,
            services=(("worker", "started"),),
            containers=(("bundle", OBSERVED),),
        )

    def test_unchanged(self) -> None:
        processes = (Process(100, "start", "worker"),)
        self.assertEqual(
            compare_identity((self.identity(processes),), (self.identity(processes),)),
            (),
        )

    def test_changed_start(self) -> None:
        errors = compare_identity(
            (self.identity((Process(100, "start", "worker"),)),),
            (self.identity((Process(100, "other", "worker"),)),),
        )
        self.assertTrue(any("start time changed" in error for error in errors))

    def test_changed_args(self) -> None:
        errors = compare_identity(
            (self.identity((Process(100, "start", "worker"),)),),
            (self.identity((Process(100, "start", "worker --other"),)),),
        )
        self.assertTrue(any("arguments changed" in error for error in errors))

    def test_disappeared_and_appeared(self) -> None:
        errors = compare_identity(
            (self.identity((Process(100, "start", "worker"),)),),
            (self.identity((Process(101, "start", "worker"),)),),
        )
        self.assertTrue(any("100 disappeared" in error for error in errors))
        self.assertTrue(any("101 appeared" in error for error in errors))

    def test_boot_and_service_and_container(self) -> None:
        left = self.identity((Process(100, "start", "worker"),))
        right = HostIdentity(
            host="alpha",
            boot_id="other",
            processes=left.processes,
            services=(("worker", "crashed"),),
            containers=(("bundle", "2026-11-30T01:00:00Z"),),
        )
        errors = compare_identity((left,), (right,))
        self.assertTrue(any("boot id" in error for error in errors))
        self.assertTrue(any("service state" in error for error in errors))
        self.assertTrue(any("container start" in error for error in errors))

    def test_coverage_requires_live_service(self) -> None:
        rules = (Rule("core/alpha-worker", "fixture", ("/usr/local/bin/worker",)),)
        document = observation(["worker"])
        with self.assertRaisesRegex(CutoverError, "no live process"):
            _capture_identity(
                "alpha",
                (resource("worker"),),
                document,
                rules,
                (Process(100, "start", "/usr/local/bin/other"),),
            )

    def test_missing_container_is_refused(self) -> None:
        rules = (Rule("core/alpha-worker", "fixture", ("worker",)),)
        document = observation(["worker"])
        with self.assertRaisesRegex(CutoverError, "container 'bundle' is not observed"):
            _capture_identity(
                "alpha",
                (resource("bundle", "container"),),
                document,
                rules,
                (Process(100, "start", "worker"),),
            )


class FreshnessTests(unittest.TestCase):
    def test_fresh(self) -> None:
        self.assertEqual(_freshness(observation(["worker"]), NOW, MAX_OBSERVATION_AGE_S), ())

    def test_stale(self) -> None:
        document = observation(["worker"], observed_at="2026-11-29T00:00:00Z")
        self.assertTrue(_freshness(document, NOW, MAX_OBSERVATION_AGE_S))

    def test_future(self) -> None:
        document = observation(["worker"], observed_at="2026-11-30T02:00:00Z")
        self.assertTrue(_freshness(document, NOW, MAX_OBSERVATION_AGE_S))


class RevisionTests(unittest.TestCase):
    def test_default_is_origin_master(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        repo = FixtureRepo(root)
        revision = resolve_revision(root)
        self.assertEqual(revision, repo.git("rev-parse", "HEAD").stdout.strip())

    def test_dirty_tracked_tree_is_refused(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        FixtureRepo(root)
        (root / "inventory" / "hosts.toml").write_text("dirty\n", encoding="utf-8")
        with self.assertRaisesRegex(CutoverError, "dirty"):
            resolve_revision(root)

    def test_unpushed_revision_is_refused(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        repo = FixtureRepo(root)
        repo.write("docs/local.txt", "local\n")
        repo.git("add", "-A")
        repo.git("commit", "-m", "local")
        with self.assertRaisesRegex(CutoverError, "not pushed"):
            resolve_revision(root, "HEAD")

    def test_default_ignores_unpushed_docs(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        repo = FixtureRepo(root)
        repo.write("docs/local.txt", "local\n")
        repo.git("add", "-A")
        repo.git("commit", "-m", "local")
        self.assertEqual(
            resolve_revision(root),
            repo.git("rev-parse", "HEAD~1").stdout.strip(),
        )

    def test_inventory_drift_is_refused(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        repo = FixtureRepo(root)
        repo.write("inventory/services/core.toml", "schema = 1\nchanged = true\n")
        repo.git("add", "-A")
        repo.git("commit", "-m", "inventory")
        with self.assertRaisesRegex(CutoverError, "differ from the working tree"):
            resolve_revision(root)

    def test_missing_origin_is_refused(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        FixtureRepo(root)
        subprocess.run(["git", "-C", str(root), "update-ref", "-d", "refs/remotes/origin/master"], check=True)
        with self.assertRaisesRegex(CutoverError, "origin/master"):
            resolve_revision(root)


class EvidenceFixture:
    def __init__(self, root: Path, inventory: Inventory, scope: str = "core") -> None:
        self.root = root
        self.inventory = inventory
        self.scope = scope

    def report(
        self,
        *,
        ok: bool = True,
        results: tuple[PathResult, ...] | None = None,
        reconstruction: tuple[ReconstructResult, ...] = (),
        errors: tuple[str, ...] = (),
    ) -> DrillReport:
        return DrillReport(
            ok=ok,
            elapsed_s=0.0,
            started_at=OBSERVED,
            inputs=tuple(
                InputState(item, InputStatus.VERIFIED, "fixture") for item in INPUTS
            ),
            reconstruction=reconstruction,
            paths=results
            if results is not None
            else (PathResult(self.scope, "application", "worker", True, "restored"),),
            errors=errors,
            probes=(),
            work=".work/drill",
        )

    def evidence(self, **overrides) -> Evidence:
        report = overrides.pop("report", None) or self.report()
        require_real = overrides.pop("require_real", True)
        return build_evidence(
            report,
            self.inventory,
            (self.scope,),
            require_real=require_real,
            offline=True,
        )

    def path(self, name: str = "evidence.json", **overrides) -> Path:
        evidence = self.evidence(**overrides)
        path = self.root / name
        path.write_text(json.dumps(evidence.to_json()), encoding="utf-8")
        return path


class RunTests(unittest.TestCase):
    def fixture(self, resources: tuple[Resource, ...]) -> tuple[Path, Inventory, Path]:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        FixtureRepo(root)
        inventory = Inventory(
            root=root,
            hosts={"alpha": host()},
            scopes={
                "core": Scope(
                    id="core",
                    kind="deployment",
                    description="fixture",
                    hosts=("alpha",),
                    production_apply=True,
                )
            },
            resources={item.id: item for item in resources},
        )
        return root, inventory, root / ".work" / "obs"

    def processes(self, pid: int = 100, started: str = "Mon Nov 30 00:00:00 2026") -> tuple[Process, ...]:
        return (
            Process(pid, started, "/usr/local/bin/worker --config /etc/worker/config.json --name worker"),
        )

    def evidence(self, root: Path, inventory: Inventory, name: str = "evidence.json") -> Path:
        return EvidenceFixture(root, inventory).path(name)

    def test_empty_plan_writes_receipt(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        probe = FakeProbe(
            {"alpha": [observation(["worker"]), observation(["worker"])]},
            {"alpha": [self.processes(), self.processes()]},
        )
        evidence = self.evidence(root, inventory)
        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            now=NOW,
            evidence_path=evidence,
        )
        self.assertTrue(report.ok, report.errors)
        self.assertTrue(report.receipt)
        self.assertTrue(Path(report.receipt).is_file())
        self.assertEqual(report.before, report.after)
        payload = report.to_json()
        self.assertNotIn("args", payload["before"][0]["processes"][0])
        receipt = json.loads(Path(report.receipt).read_text(encoding="utf-8"))
        self.assertEqual(receipt["outcome"], "no-change")
        self.assertEqual(receipt["revision"], resolve_revision(root))
        self.assertEqual(receipt["identity_digest"], report.plan.identity.digest())
        self.assertEqual(payload["verification"], "live")
        self.assertIn("real evidence", payload["drill"])
        self.assertNotIn("IAC-12", payload["drill"])
        self.assertEqual(payload["evidence"], str(evidence))

    def test_nonempty_plan_is_not_applied(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        called = []
        probe = FakeProbe(
            {"alpha": [observation([])]},
            {"alpha": [self.processes()]},
        )
        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            applier=lambda *args, **kwargs: called.append(args),
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertEqual(report.receipt, None)
        self.assertEqual(called, [])
        self.assertTrue(any("worker" in error for error in report.errors))

    def test_stale_observation_is_not_applied(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        called = []
        probe = FakeProbe(
            {"alpha": [observation(["worker"], observed_at="2026-11-29T00:00:00Z")]},
            {"alpha": [self.processes()]},
        )
        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            applier=lambda *args, **kwargs: called.append(args),
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertEqual(called, [])
        self.assertTrue(any("stale" in error for error in report.errors))

    def test_missing_legacy_writer_is_refused(self) -> None:
        root, inventory, observations = self.fixture(
            (resource("worker", legacy_writer=None, removal_item=None),)
        )
        called = []
        probe = FakeProbe(
            {"alpha": [observation(["worker"])]},
            {"alpha": [self.processes()]},
        )
        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            applier=lambda *args, **kwargs: called.append(args),
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertEqual(called, [])
        self.assertTrue(any("legacy writer" in error for error in report.errors))

    def test_changed_pid_after_apply_is_refused(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        probe = FakeProbe(
            {"alpha": [observation(["worker"]), observation(["worker"])]},
            {"alpha": [self.processes(100), self.processes(101)]},
        )
        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertTrue(report.receipt)
        self.assertTrue(any("100 disappeared" in error for error in report.errors))
        self.assertTrue(any("101 appeared" in error for error in report.errors))

    def test_inconsistent_receipt_is_refused(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        probe = FakeProbe(
            {"alpha": [observation(["worker"]), observation(["worker"])]},
            {"alpha": [self.processes(), self.processes()]},
        )

        def tampered(*args, **kwargs):
            receipt = apply_plan(*args, **kwargs)
            path = next((root / "state" / "receipts").glob("*-core.json"))
            document = json.loads(path.read_text(encoding="utf-8"))
            document["outcome"] = "applied"
            path.write_text(json.dumps(document), encoding="utf-8")
            return receipt

        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            applier=tampered,
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertTrue(any("outcome is not no-change" in error for error in report.errors))

    def test_inconsistent_identity_receipt_is_refused(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        probe = FakeProbe(
            {"alpha": [observation(["worker"]), observation(["worker"])]},
            {"alpha": [self.processes(), self.processes()]},
        )

        def tampered(*args, **kwargs):
            receipt = apply_plan(*args, **kwargs)
            path = next((root / "state" / "receipts").glob("*-core.json"))
            document = json.loads(path.read_text(encoding="utf-8"))
            document["identity_digest"] = "f" * 64
            path.write_text(json.dumps(document), encoding="utf-8")
            return receipt

        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            applier=tampered,
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertTrue(
            any("identity digest" in error for error in report.errors), report.errors
        )

    def test_changed_container_after_apply_is_refused(self) -> None:
        root, inventory, observations = self.fixture(
            (resource("worker"), resource("bundle", "container"))
        )
        before = observation(["worker"], [("bundle", OBSERVED)])
        after = observation(["worker"], [("bundle", "2026-11-30T00:30:00Z")])
        probe = FakeProbe(
            {"alpha": [before, after]},
            {"alpha": [self.processes(), self.processes()]},
        )
        report = run(
            inventory,
            "core",
            root,
            observations,
            root / "state",
            probe=probe,
            now=NOW,
            evidence_path=self.evidence(root, inventory),
        )
        self.assertFalse(report.ok)
        self.assertTrue(any("container start" in error for error in report.errors))

    def test_no_production_apply_scope(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        inventory = Inventory(
            root=root,
            hosts={"alpha": host()},
            scopes={
                "usr": Scope(
                    id="usr",
                    kind="control",
                    description="fixture",
                    hosts=(),
                    production_apply=False,
                )
            },
            resources={},
        )
        called = []
        report = run(
            inventory,
            "usr",
            root,
            root / ".work" / "obs",
            root / "state",
            probe=FakeProbe({}, {}),
            applier=lambda *args, **kwargs: called.append(args),
        )
        self.assertTrue(report.ok)
        self.assertFalse(report.production_apply)
        payload = report.to_json()
        self.assertEqual(payload["verification"], "none")
        self.assertEqual(payload["drill"], "not required (no production apply)")
        self.assertIsNone(payload["evidence"])
        self.assertEqual(report.receipt, None)
        self.assertEqual(called, [])
        self.assertEqual(list((root / "state").glob("receipts/*")), [])

    def test_unknown_scope(self) -> None:
        root, inventory, observations = self.fixture((resource("worker"),))
        with self.assertRaisesRegex(CutoverError, "unknown scope"):
            run(inventory, "ghost", root, observations, root / "state", now=NOW)


class EvidenceBindingTests(unittest.TestCase):
    def fixture(self) -> tuple[Path, Inventory, EvidenceFixture]:
        root = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        FixtureRepo(root)
        inventory = Inventory(
            root=root,
            hosts={"alpha": host()},
            scopes={
                "core": Scope(
                    id="core",
                    kind="deployment",
                    description="fixture",
                    hosts=("alpha",),
                    production_apply=True,
                )
            },
            resources={"core/alpha-worker": resource("worker")},
        )
        return root, inventory, EvidenceFixture(root, inventory)

    def errors(self, evidence: Evidence, inventory: Inventory) -> tuple[str, ...]:
        current = scope_identity(inventory, "core")
        return evidence_errors(
            evidence,
            current,
            "core",
            revision=current_revision(),
            tools_sha256=tools_digest(),
            source="fixture",
        )

    def test_matching_evidence_passes(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        self.assertEqual(self.errors(evidence, inventory), ())
        self.assertEqual(load_evidence(helper.path()).scopes, ("core",))

    def test_absent_evidence_fails_before_observation(self) -> None:
        root, inventory, _ = self.fixture()

        class RefusingProbe:
            def observe(self, host: Host) -> dict:
                raise AssertionError("host contacted before evidence validation")

            def processes(self, host: Host) -> tuple[Process, ...]:
                raise AssertionError("host contacted before evidence validation")

        with self.assertRaisesRegex(CutoverError, "evidence is missing"):
            run(
                inventory,
                "core",
                root,
                root / ".work" / "obs",
                root / "state",
                probe=RefusingProbe(),
                now=NOW,
                evidence_path=root / "absent.json",
            )

    def test_mismatched_file_fails_before_observation(self) -> None:
        root, inventory, helper = self.fixture()
        document = helper.evidence().to_json()
        document["identities"]["core"]["configuration_sha256"] = "f" * 64
        path = root / "mismatched.json"
        path.write_text(json.dumps(document), encoding="utf-8")

        class RefusingProbe:
            def observe(self, host: Host) -> dict:
                raise AssertionError("host contacted before evidence validation")

            def processes(self, host: Host) -> tuple[Process, ...]:
                raise AssertionError("host contacted before evidence validation")

        with self.assertRaisesRegex(CutoverError, "configuration_sha256"):
            run(
                inventory,
                "core",
                root,
                root / ".work" / "obs",
                root / "state",
                probe=RefusingProbe(),
                now=NOW,
                evidence_path=path,
            )

    def test_aborted_evidence_fails(self) -> None:
        _, inventory, helper = self.fixture()
        problems = self.errors(replace(helper.evidence(), complete=False), inventory)
        self.assertTrue(any("incomplete" in error for error in problems), problems)

    def test_failed_drill_evidence_fails(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence(report=helper.report(ok=False, errors=("edge: failed",)))
        problems = self.errors(evidence, inventory)
        self.assertTrue(any("did not pass" in error for error in problems), problems)
        self.assertTrue(any("real gate was failed" in error for error in problems), problems)

    def test_failed_scope_result_fails(self) -> None:
        _, inventory, helper = self.fixture()
        results = (PathResult("core", "application", "worker", False, "rollback failed"),)
        problems = self.errors(helper.evidence(report=helper.report(results=results)), inventory)
        self.assertTrue(any("result failed" in error for error in problems), problems)

    def test_failed_reconstruction_fails(self) -> None:
        _, inventory, helper = self.fixture()
        reconstruction = (
            ReconstructResult("core", False, "tree digest mismatch", ReconstructMode.CONTAINER),
        )
        problems = self.errors(
            helper.evidence(
                report=helper.report(reconstruction=reconstruction, results=())
            ),
            inventory,
        )
        self.assertTrue(any("reconstruction failed" in error for error in problems), problems)

    def test_wrong_scope_fails(self) -> None:
        _, inventory, helper = self.fixture()
        problems = self.errors(replace(helper.evidence(), scopes=("other",)), inventory)
        self.assertTrue(any("is not in evidence scopes" in error for error in problems), problems)

    def test_scope_omitted_from_identity_fails(self) -> None:
        _, inventory, helper = self.fixture()
        problems = self.errors(replace(helper.evidence(), identities=()), inventory)
        self.assertTrue(any("has no identity" in error for error in problems), problems)

    def test_wrong_inventory_digest_fails(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        identity = replace(evidence.identity("core"), inventory_sha256="f" * 64)
        problems = self.errors(replace(evidence, identities=(identity,)), inventory)
        self.assertTrue(any("inventory_sha256" in error for error in problems), problems)

    def test_wrong_configuration_digest_fails(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        identity = replace(evidence.identity("core"), configuration_sha256="f" * 64)
        problems = self.errors(replace(evidence, identities=(identity,)), inventory)
        self.assertTrue(any("configuration_sha256" in error for error in problems), problems)

    def test_wrong_artifact_digest_fails(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        identity = replace(evidence.identity("core"), artifacts_sha256="f" * 64)
        problems = self.errors(replace(evidence, identities=(identity,)), inventory)
        self.assertTrue(any("artifacts_sha256" in error for error in problems), problems)

    def test_wrong_selected_artifacts_fail(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        identity = replace(
            evidence.identity("core"),
            artifacts=(ArtifactRef("core/other", "other", "/opt/other", "c" * 64),),
        )
        problems = self.errors(replace(evidence, identities=(identity,)), inventory)
        self.assertTrue(any("selected artifacts" in error for error in problems), problems)

    def test_wrong_implementation_revision_fails(self) -> None:
        _, inventory, helper = self.fixture()
        problems = self.errors(replace(helper.evidence(), revision="f" * 12), inventory)
        self.assertTrue(any("implementation revision" in error for error in problems), problems)

    def test_wrong_implementation_digest_fails(self) -> None:
        _, inventory, helper = self.fixture()
        problems = self.errors(replace(helper.evidence(), tools_sha256="f" * 64), inventory)
        self.assertTrue(any("implementation digest" in error for error in problems), problems)

    def test_local_mode_evidence_fails(self) -> None:
        _, inventory, helper = self.fixture()
        problems = self.errors(helper.evidence(require_real=False), inventory)
        self.assertTrue(any("drill mode was local" in error for error in problems), problems)

    def test_missing_input_state_fails(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        problems = self.errors(replace(evidence, inputs=evidence.inputs[:-1]), inventory)
        self.assertTrue(any("has no recorded state" in error for error in problems), problems)

    def test_unrecorded_omission_fails(self) -> None:
        _, inventory, helper = self.fixture()
        evidence = helper.evidence()
        inputs = tuple(
            {**item, "state": "synthetic"} if item["id"] == "discover-release" else item
            for item in evidence.inputs
        )
        problems = self.errors(
            replace(evidence, inputs=inputs, omissions=()), inventory
        )
        self.assertTrue(any("no omission records" in error for error in problems), problems)


class CutoverCliTests(unittest.TestCase):
    def test_usr_is_honest(self) -> None:
        out = StringIO()
        with redirect_stdout(out):
            code = cutover_main(["--scope", "usr", "--root", str(ROOT)])
        self.assertEqual(code, 0)
        text = out.getvalue()
        self.assertIn("usr: drill not required (no production apply)", text)
        self.assertIn("production_apply is false", text)
        self.assertNotIn("IAC-12", text)
        self.assertNotIn("drill passed", text)

    def test_usr_json_is_honest(self) -> None:
        out = StringIO()
        with redirect_stdout(out):
            code = cutover_main(["--scope", "usr", "--root", str(ROOT), "--json"])
        self.assertEqual(code, 0)
        payload = json.loads(out.getvalue())
        self.assertEqual(payload["verification"], "none")
        self.assertEqual(payload["drill"], "not required (no production apply)")
        self.assertIsNone(payload["evidence"])
        self.assertFalse(payload["production_apply"])

    def test_absent_evidence_fails(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        err = StringIO()
        with redirect_stderr(err):
            code = cutover_main(
                [
                    "--scope",
                    "edge",
                    "--root",
                    str(ROOT),
                    "--evidence",
                    str(root / "absent.json"),
                ]
            )
        self.assertEqual(code, 1)
        self.assertIn("evidence is missing", err.getvalue())

    def test_mismatched_evidence_fails(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory(dir=TEMP)))
        inventory = Inventory.load(ROOT)
        document = EvidenceFixture(ROOT, inventory, "edge").evidence().to_json()
        document["identities"]["edge"]["configuration_sha256"] = "f" * 64
        path = root / "mismatched.json"
        path.write_text(json.dumps(document), encoding="utf-8")
        err = StringIO()
        with redirect_stderr(err):
            code = cutover_main(
                ["--scope", "edge", "--root", str(ROOT), "--evidence", str(path)]
            )
        self.assertEqual(code, 1)
        self.assertIn("configuration_sha256", err.getvalue())


if __name__ == "__main__":
    unittest.main()
