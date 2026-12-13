import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from tools.iac.adapters import AdapterError, RenderedFile
from tools.iac.close import (
    DELEGATION_LINE,
    REPORT,
    CloseError,
    _sibling_overrides,
    audit,
    audit_cutover,
    audit_delegations,
    audit_entry_points,
    audit_ownership,
    audit_paths,
    audit_report,
    audit_writers,
    implementation_digest,
)
from tools.iac.inventory import Host, Inventory, Resource, Scope
from tools.iac.status import Ownership, OwnershipScope

ROOT = Path(__file__).resolve().parents[1]
SECTIONS = (
    "Ownership boundary",
    "Repositories and resources migrated",
    "Operator commands",
    "Verification evidence",
    "Recovery evidence",
    "Remaining blockers",
    "Changed procedures",
)
RECORDED = (
    "Ultrareview covered `dffa3a3` on 2026-11-30 and found no P1 or P2."
)
PENDING = (
    "Ultrareview is pending against `dffa3a3` (2026-11-30); "
    "its P1/P2 result is not recorded."
)


def host(name: str = "alpha") -> Host:
    return Host(
        id=name,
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


def scope(name: str = "alpha") -> Scope:
    return Scope(
        id=name,
        kind="deployment",
        description="fixture",
        hosts=(name,),
        production_apply=True,
    )


def resource(
    resource_id: str,
    *,
    state: str = "active",
    writer: str = "iac",
    legacy: str | None = None,
    removal: str | None = None,
) -> Resource:
    return Resource(
        id=resource_id,
        scope=resource_id.split("/")[0],
        kind="service",
        host=resource_id.split("/")[0],
        name=resource_id.split("/", 1)[1],
        owner="owner",
        writer=writer,
        legacy_writer=legacy,
        removal_item=removal,
        state=state,
        apply=state == "active",
        evidence="obs",
        protocol=None,
    )


def inventory(resources=(), scopes=None) -> Inventory:
    scopes = scopes or {"alpha": scope()}
    hosts = {name: host(name) for name in scopes}
    return Inventory(
        root=Path("."),
        hosts=hosts,
        scopes=scopes,
        resources={item.id: item for item in resources},
    )


def rendered(
    host_name: str, path: str, source: str, content: bytes
) -> RenderedFile:
    return RenderedFile(
        host=host_name,
        path=path,
        source=source,
        mode=0o644,
        owner="root",
        group="root",
        content=content,
    )


class Renderer:
    def __init__(self, files: dict[str, object]) -> None:
        self.files = files

    def __call__(self, name: str, root: Path, items: Inventory):
        value = self.files[name]
        if isinstance(value, Exception):
            raise value
        return value


def report_text(
    review: str = RECORDED,
    *,
    drop: str | None = None,
    implementation: str | None = None,
) -> str:
    if implementation is not None:
        review = f"{review} Implementation digest `{implementation}`."
    lines = ["# Close report", ""]
    for heading in SECTIONS:
        if heading == drop:
            continue
        lines.extend([f"## {heading}", "", f"{heading} content.", ""])
    if drop != "Review":
        lines.extend(["## Review", "", review, ""])
    return "\n".join(lines)


CUTOVER_ROWS = (
    "| Application | Entry point | `iac` query | Taken from `iac` | Stays in the application |",
    "| --- | --- | --- | --- | --- |",
    "| stats | `make deploy-hosts` | `iac package stats:agent-HOST`, `iac deploy stats:agent-HOST` | lifecycle | agent build |",
    "| stats | `make observer-deploy` | `iac package stats:observer`, `iac deploy stats:observer` | lifecycle | observer bundle |",
    "| stats | `make recovery-deploy` | `iac package stats:recovery`, `iac deploy stats:recovery` | lifecycle | watchdog script |",
    "| stuff | `make worker-deploy` (also `make deploy`) | scope `stuff` | scope presence | worker build and activation |",
    "| discover | `make cloud-deploy`, `make cloud-preview` (also `make deploy`) | scope `discover`, host `lisa` | host and scope presence | workerd build and activation |",
    "| usr | `make -C tailscale apply`, `sh host/setup-deploy` | scope `usr` | scope presence | policy bytes and setup payload |",
    "| stats | `make stats-deploy` | `iac package stats`, `iac deploy stats` | lifecycle | receiver build |",
    "| discover | `sh deploy/workerd/deploy.sh wine` | `iac package discover:wine`, `iac deploy discover:wine` | lifecycle | wine build |",
)


STATS_MAKEFILE = (
    "stats-deploy:\n\tdeploy/native/deploy.sh\n\n"
    "deploy-hosts: agent-build\n\t@$(MAKE) --no-print-directory push-hosts\n\n"
    "push-hosts:\n\tfor host in $hosts; do deploy/deploy-host.sh \"$host\"; done\n\n"
    "observer-deploy:\n\tdeploy/observer/deploy.sh\n\n"
    "recovery-deploy:\n\tdeploy/native/recovery-deploy.sh\n"
)
STATS_SCRIPTS = {
    "deploy/native/deploy.sh": '"$iac" package stats:production --tree t\n"$iac" deploy stats:production --yes\n',
    "deploy/deploy-host.sh": '"$iac" package "stats:agent-$name" --tree t\n"$iac" deploy "stats:agent-$name" --yes\n',
    "deploy/observer/deploy.sh": '"$iac" package stats:observer --tree t\n"$iac" deploy stats:observer --yes\n',
    "deploy/native/recovery-deploy.sh": '"$iac" package stats:recovery --tree t\n"$iac" deploy stats:recovery --yes\n',
}


def write_stats(path: Path) -> None:
    (path / "Makefile").write_text(STATS_MAKEFILE, encoding="utf-8")
    for name, text in STATS_SCRIPTS.items():
        (path / name).parent.mkdir(parents=True, exist_ok=True)
        (path / name).write_text("#!/bin/sh\n" + text, encoding="utf-8")


def cutover_text(drop: str | None = None, omit_limit: str | None = None) -> str:
    lines = ["# Cutover", "", "## Per-application boundary", ""]
    for row in CUTOVER_ROWS:
        if drop and drop in row:
            continue
        if omit_limit and omit_limit in row:
            cells = row.split("|")
            cells[-2] = " "
            row = "|".join(cells)
        lines.append(row)
    lines.extend(
        [
            "",
            "### Current limit",
            "",
            "The application still selects its own artifact.",
            "",
        ]
    )
    return "\n".join(lines)


def ownership_text(
    scope: str = "alpha",
    *,
    exercised: bool = False,
    legacy_evidence: bool = True,
) -> str:
    evidence = ['  "inventory:services/core.toml",']
    if exercised:
        evidence.append('  "deployment:alpha/example@20261201T000000000000Z",')
        evidence.append('  "recovery:alpha/example@20261201T000000000000Z",')
    else:
        evidence.append('  "receipt:no-change:alpha@20261201T000000000000Z",')
    evidence.append('  "sibling:stats/docs/delegation.md",')
    return (
        "schema = 1\n\n"
        f"[scopes.{scope}]\n"
        "production = true\n"
        "inventoried = true\n"
        f"parity_verified = {'true' if legacy_evidence else 'false'}\n"
        f"delegation_integrated = {'true' if legacy_evidence else 'false'}\n"
        f"operation_exercised = {'true' if exercised else 'false'}\n"
        "evidence = [\n" + "\n".join(evidence) + "\n]\n\n"
        "[operations]\n"
    )


def ownership_scope(
    name: str = "alpha",
    *,
    exercised: bool = False,
    evidence: tuple[str, ...] = (),
) -> OwnershipScope:
    return OwnershipScope(
        id=name,
        production=True,
        inventoried=True,
        parity_verified=True,
        delegation_integrated=True,
        operation_exercised=exercised,
        evidence=evidence
        or (
            "inventory:services/core.toml",
            "receipt:no-change:alpha@20261201T000000000000Z",
            "sibling:stats/docs/delegation.md",
        ),
    )


def ownership(*records: OwnershipScope) -> Ownership:
    return Ownership(scopes=records or (ownership_scope(),), operations=())


class WriterTests(unittest.TestCase):
    def test_clean_writer(self) -> None:
        items = inventory(
            [resource("alpha/one", legacy="app:deploy", removal="IAC-14")]
        )
        self.assertEqual(audit_writers(items), ())

    def test_active_without_writer(self) -> None:
        items = inventory([resource("alpha/one", writer="")])
        findings = audit_writers(items)
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].subject, "alpha/one")
        self.assertIn("no writer", findings[0].detail)

    def test_legacy_without_removal(self) -> None:
        items = inventory([resource("alpha/one", legacy="app:deploy")])
        findings = audit_writers(items)
        self.assertEqual(len(findings), 1)
        self.assertIn("without a removal item", findings[0].detail)

    def test_removal_without_legacy(self) -> None:
        items = inventory([resource("alpha/one", removal="IAC-14")])
        findings = audit_writers(items)
        self.assertEqual(len(findings), 1)
        self.assertIn("without a legacy writer", findings[0].detail)

    def test_same_writer_twice(self) -> None:
        items = inventory(
            [
                resource(
                    "alpha/one",
                    writer="app:deploy",
                    legacy="app:deploy",
                    removal="owner:merge",
                )
            ]
        )
        findings = audit_writers(items)
        self.assertEqual(len(findings), 1)
        self.assertIn("identical", findings[0].detail)

    def test_empty_ledger(self) -> None:
        findings = audit_writers(inventory([]))
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].kind, "ledger")
        self.assertEqual(findings[0].subject, "resources")

    def test_every_offender_is_reported(self) -> None:
        items = inventory(
            [
                resource("alpha/one", writer=""),
                resource("alpha/two", legacy="app:deploy"),
                resource("alpha/three", removal="IAC-14"),
                resource("beta/one", writer=""),
            ],
            scopes={"alpha": scope("alpha"), "beta": scope("beta")},
        )
        subjects = {finding.subject for finding in audit_writers(items)}
        self.assertEqual(subjects, {"alpha/one", "alpha/two", "alpha/three", "beta/one"})

    def test_retired_without_writer_is_ignored(self) -> None:
        items = inventory([resource("alpha/one", state="retired", writer="")])
        self.assertEqual(audit_writers(items), ())


class OwnershipAuditTests(unittest.TestCase):
    def test_clean_legacy_writers(self) -> None:
        items = inventory(
            [resource("alpha/one", legacy="app:deploy", removal="owner:deploy")]
        )
        self.assertEqual(audit_ownership(items, ownership()), ())

    def test_legacy_writer_removed_before_exercise(self) -> None:
        items = inventory([resource("alpha/one")])
        findings = audit_ownership(items, ownership())
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].kind, "ownership")
        self.assertIn("legacy writer removed", findings[0].detail)

    def test_exercised_scope_may_remove_legacy_writer(self) -> None:
        items = inventory([resource("alpha/one")])
        record = ownership_scope(
            exercised=True,
            evidence=(
                "inventory:services/core.toml",
                "deployment:alpha/example@20261201T000000000000Z",
                "recovery:alpha/example@20261201T000000000000Z",
            ),
        )
        self.assertEqual(audit_ownership(items, ownership(record)), ())

    def test_production_exercise_needs_deployment_evidence(self) -> None:
        items = inventory(
            [resource("alpha/one", legacy="app:deploy", removal="owner:deploy")]
        )
        record = ownership_scope(
            exercised=True,
            evidence=(
                "inventory:services/core.toml",
                "receipt:no-change:alpha@20261201T000000000000Z",
            ),
        )
        findings = audit_ownership(items, ownership(record))
        self.assertEqual(len(findings), 1)
        self.assertIn("without deployment evidence", findings[0].detail)


class CutoverAuditTests(unittest.TestCase):
    def root(self, text: str) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "docs").mkdir()
        (root / "docs" / "cutover.md").write_text(text, encoding="utf-8")
        return root

    def test_complete_table(self) -> None:
        self.assertEqual(audit_cutover(self.root(cutover_text())), ())

    def test_missing_entry_point(self) -> None:
        findings = audit_cutover(self.root(cutover_text(drop="make cloud-preview")))
        self.assertGreaterEqual(len(findings), 1)
        self.assertEqual({item.kind for item in findings}, {"entry-point"})
        subjects = {item.subject for item in findings}
        self.assertIn("make cloud-preview", subjects)
        self.assertIn("make cloud-deploy", subjects)

    def test_omitted_limit(self) -> None:
        findings = audit_cutover(
            self.root(cutover_text(omit_limit="make deploy-hosts"))
        )
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].subject, "make deploy-hosts")
        self.assertIn("documented limit", findings[0].detail)

    def test_missing_current_limit(self) -> None:
        text = cutover_text().replace("### Current limit", "### Boundary").replace(
            "The application still selects its own artifact.", ""
        )
        findings = audit_cutover(self.root(text))
        self.assertEqual(len(findings), 1)
        self.assertIn("current limit", findings[0].detail)

    def test_missing_table(self) -> None:
        findings = audit_cutover(self.root("# Cutover\n"))
        self.assertGreater(len(findings), 1)


class EntryPointAuditTests(unittest.TestCase):
    def checkout(self, name: str) -> Path:
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / name
        (path / "docs").mkdir(parents=True)
        (path / "docs" / "delegation.md").write_text(DELEGATION_LINE, encoding="utf-8")
        if name == "stats":
            write_stats(path)
        return path

    def test_make_bypass(self) -> None:
        path = self.checkout("stuff")
        (path / "Makefile").write_text(
            "deploy:\n\t@printf 'deployed\\n'\n", encoding="utf-8"
        )
        findings = audit_entry_points((), {"stuff": str(path)})
        details = " ".join(item.detail for item in findings)
        self.assertIn("bypasses iac", details)
        subjects = {item.subject for item in findings}
        self.assertIn("make deploy", subjects)
        self.assertIn("make worker-deploy", subjects)

    def test_make_reaches_iac(self) -> None:
        path = self.checkout("stuff")
        (path / "Makefile").write_text(
            "require-iac:\n"
            "\t@inventory=$(iac) inventory --json; "
            "printf '%s\\n' \"$$inventory\" | jaq -e '.schema == 1'\n"
            "\n"
            "worker-deploy: require-iac\n"
            "\t@printf 'worker\\n'\n"
            "\n"
            "deploy: worker-deploy\n"
            "\t@printf 'deploy\\n'\n",
            encoding="utf-8",
        )
        self.assertEqual(audit_entry_points((), {"stuff": str(path)}), ())

    def test_current_stats_checkout_passes(self) -> None:
        path = self.checkout("stats")
        self.assertEqual(audit_entry_points((), {"stats": str(path)}), ())

    def test_script_bypass(self) -> None:
        path = self.checkout("stats")
        (path / "deploy" / "deploy-host.sh").write_text(
            "#!/bin/sh\nprintf 'deployed\\n'\n", encoding="utf-8"
        )
        findings = audit_entry_points((), {"stats": str(path)})
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].subject, "make deploy-hosts")
        self.assertIn("bypasses iac", findings[0].detail)

    def test_missing_entry_file(self) -> None:
        path = self.checkout("stats")
        (path / "deploy" / "observer" / "deploy.sh").unlink()
        findings = audit_entry_points((), {"stats": str(path)})
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].subject, "make observer-deploy")
        self.assertIn("entry point file is missing", findings[0].detail)

    def test_missing_workload_entry_file(self) -> None:
        path = self.checkout("stats")
        (path / "deploy" / "native" / "deploy.sh").unlink()
        findings = audit_entry_points((), {"stats": str(path)})
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].subject, "make stats-deploy")
        self.assertIn("entry point file is missing", findings[0].detail)

    def test_make_target_must_reach_the_agent_script(self) -> None:
        path = self.checkout("stats")
        (path / "Makefile").write_text(
            STATS_MAKEFILE.replace('\t@$(MAKE) --no-print-directory push-hosts', '\t@sh deploy/direct.sh'), encoding="utf-8"
        )
        findings = audit_entry_points((), {"stats": str(path)})
        self.assertEqual([item.subject for item in findings], ["make deploy-hosts"])

    def discover(self, script: str, makefile: str) -> Path:
        path = self.checkout("discover")
        (path / "deploy" / "workerd").mkdir(parents=True)
        (path / "deploy" / "workerd" / "deploy.sh").write_text(script, encoding="utf-8")
        (path / "Makefile").write_text(makefile, encoding="utf-8")
        return path

    DEPLOYS = '"$iac" package "discover:$mode" --tree t\n"$iac" deploy "discover:$mode" --yes\n'
    MAKEFILE = (
        "deploy:\n\t$(MAKE) cloud-deploy\n\n"
        "cloud-deploy:\n\tsh deploy/workerd/deploy.sh production\n\n"
        "cloud-preview: work-ready\n\tsh deploy/workerd/deploy.sh preview\n"
    )

    def test_workload_entry_points_deploy_through_iac(self) -> None:
        path = self.discover(self.DEPLOYS, self.MAKEFILE)
        self.assertEqual(audit_entry_points((), {"discover": str(path)}), ())

    def test_workload_script_that_skips_iac_deploy_is_a_bypass(self) -> None:
        path = self.discover('"$iac" package "discover:$mode"\nsh activate.sh\n', self.MAKEFILE)
        findings = audit_entry_points((), {"discover": str(path)})
        self.assertEqual(len(findings), 4)
        self.assertTrue(all("bypasses iac" in item.detail for item in findings))

    def test_workload_script_matches_only_live_commands_for_its_workload(self) -> None:
        for script in (
            '"$iac" package "discover-other:$mode"\n"$iac" deploy "discover-other:$mode"\n',
            '# "$iac" package "discover:$mode"\n# "$iac" deploy "discover:$mode"\n',
        ):
            with self.subTest(script=script):
                path = self.discover(script, self.MAKEFILE)
                self.assertEqual(len(audit_entry_points((), {"discover": str(path)})), 4)

    def test_stats_make_target_reaches_its_script_through_a_variable(self) -> None:
        path = self.checkout("stats")
        rest = STATS_MAKEFILE.split("\n\n", 1)[1]
        rule = "NATIVE_DEPLOY ?= deploy/native/deploy.sh\nstats-deploy native-deploy: work-ready\n\t$(NATIVE_DEPLOY)\n\n" + rest
        (path / "Makefile").write_text(rule, encoding="utf-8")
        self.assertEqual(audit_entry_points((), {"stats": str(path)}), ())
        (path / "Makefile").write_text(rule.replace("\t$(NATIVE_DEPLOY)", "\tsh deploy/direct.sh"), encoding="utf-8")
        findings = audit_entry_points((), {"stats": str(path)})
        self.assertEqual([item.subject for item in findings], ["make stats-deploy"])

    def test_make_target_that_skips_the_workload_script_is_a_bypass(self) -> None:
        makefile = self.MAKEFILE.replace("sh deploy/workerd/deploy.sh preview", "sh deploy/direct.sh preview")
        path = self.discover(self.DEPLOYS, makefile)
        findings = audit_entry_points((), {"discover": str(path)})
        self.assertEqual([item.subject for item in findings], ["make cloud-preview"])

    def test_absent_worktree_fails_unless_skipped_explicitly(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        findings = audit_entry_points((root,))
        self.assertEqual(len(findings), 4)
        self.assertTrue(all("not audited" in item.detail for item in findings))
        self.assertEqual(audit_entry_points(()), ())


class PathTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.scopes = {"alpha": scope("alpha"), "beta": scope("beta")}

    def audit(self, files: dict[str, object]):
        items = inventory([], scopes=self.scopes)
        return audit_paths(items, self.root, render=Renderer(files))

    def test_distinct_paths_are_clean(self) -> None:
        findings, scopes, skipped, files, paths = self.audit(
            {
                "alpha": (rendered("alpha", "/etc/one", "render/alpha/one", b"a"),),
                "beta": (rendered("beta", "/etc/two", "render/beta/two", b"b"),),
            }
        )
        self.assertEqual(findings, ())
        self.assertEqual(scopes, ("alpha", "beta"))
        self.assertEqual(skipped, ())
        self.assertEqual((files, paths), (2, 2))

    def test_same_path_same_bytes_across_scopes(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (rendered("lisa", "/etc/one", "render/alpha/one", b"a"),),
                "beta": (rendered("lisa", "/etc/one", "render/beta/one", b"a"),),
            }
        )
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].kind, "duplicate-path")
        self.assertEqual(findings[0].subject, "lisa:/etc/one")
        self.assertIn("alpha, beta", findings[0].detail)

    def test_same_path_different_bytes_across_scopes(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (rendered("lisa", "/etc/one", "render/alpha/one", b"a"),),
                "beta": (rendered("lisa", "/etc/one", "render/beta/one", b"b"),),
            }
        )
        kinds = {finding.kind for finding in findings}
        self.assertIn("duplicate-path", kinds)
        self.assertTrue(
            any(
                "different byte contents" in finding.detail
                for finding in findings
            )
        )

    def test_same_path_different_bytes_in_one_scope(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (
                    rendered("lisa", "/etc/one", "render/alpha/one", b"a"),
                    rendered("lisa", "/etc/one", "render/alpha/two", b"b"),
                ),
                "beta": (),
            }
        )
        self.assertEqual(len(findings), 1)
        self.assertIn("different byte contents", findings[0].detail)

    def test_committed_source_reused_with_different_bytes(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (
                    rendered("lisa", "/etc/one", "units/alpha/one.openrc", b"a"),
                ),
                "beta": (
                    rendered("threadripper", "/etc/two", "units/alpha/one.openrc", b"b"),
                ),
            }
        )
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].kind, "duplicate-source")
        self.assertEqual(findings[0].subject, "units/alpha/one.openrc")

    def test_committed_source_reused_with_same_bytes(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (
                    rendered("lisa", "/etc/one", "render/alpha/one", b"a"),
                ),
                "beta": (
                    rendered("threadripper", "/etc/two", "render/alpha/one", b"a"),
                ),
            }
        )
        self.assertEqual(findings, ())

    def test_shared_source_outside_scope_is_not_duplicate(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (
                    rendered("lisa", "/etc/one", "inventory/shared/x", b"a"),
                ),
                "beta": (
                    rendered("threadripper", "/etc/two", "inventory/shared/x", b"b"),
                ),
            }
        )
        self.assertEqual(findings, ())

    def test_missing_renderer_is_skipped(self) -> None:
        findings, scopes, skipped, _, _ = self.audit(
            {
                "alpha": (rendered("alpha", "/etc/one", "render/alpha/one", b"a"),),
                "beta": AdapterError("beta: no renderer for this scope"),
            }
        )
        self.assertEqual(findings, ())
        self.assertEqual(scopes, ("alpha",))
        self.assertEqual(skipped, ("beta",))

    def test_adapter_error_is_a_finding(self) -> None:
        findings, _, _, _, _ = self.audit(
            {
                "alpha": (rendered("alpha", "/etc/one", "render/alpha/one", b"a"),),
                "beta": AdapterError("beta: render/one: missing"),
            }
        )
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].kind, "render")
        self.assertEqual(findings[0].subject, "beta")


class ImplementationDigestTests(unittest.TestCase):
    def test_symlink_in_the_implementation_tree_fails(self) -> None:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (root / "tools").mkdir()
        (root / "tools" / "real.py").write_text("x = 1\n", encoding="utf-8")
        (root / "tools" / "link.py").symlink_to(root / "tools" / "real.py")
        with self.assertRaises(CloseError):
            implementation_digest(root)


class ReportTests(unittest.TestCase):
    def test_complete_recorded_report(self) -> None:
        findings, review = audit_report(report_text(RECORDED))
        self.assertEqual(findings, ())
        self.assertEqual(review.state, "recorded")
        self.assertEqual(review.revision, "dffa3a3")
        self.assertEqual(review.date, "2026-11-30")

    def test_review_digest_binds_the_implementation(self) -> None:
        digest = "a" * 64
        findings, review = audit_report(
            report_text(RECORDED, implementation=digest), implementation=digest
        )
        self.assertEqual(findings, ())
        self.assertEqual(review.digest, digest)

    def test_stale_review_digest_fails(self) -> None:
        text = report_text(RECORDED, implementation="a" * 64)
        findings, _ = audit_report(text, implementation="b" * 64)
        self.assertTrue(
            any("does not match the current tree" in finding.detail for finding in findings)
        )

    def test_review_without_a_digest_fails(self) -> None:
        findings, _ = audit_report(report_text(RECORDED), implementation="b" * 64)
        self.assertTrue(
            any("implementation digest" in finding.detail for finding in findings)
        )

    def test_pending_review_fails(self) -> None:
        findings, review = audit_report(report_text(PENDING))
        self.assertEqual(review.state, "pending")
        self.assertTrue(
            any("ultrareview result is not recorded" in finding.detail for finding in findings)
        )

    def test_missing_report(self) -> None:
        findings, review = audit_report(None)
        self.assertEqual(len(findings), 1)
        self.assertEqual(findings[0].subject, REPORT)
        self.assertEqual(review.state, "missing")

    def test_each_required_section_is_named(self) -> None:
        for heading in (*SECTIONS, "Review"):
            with self.subTest(heading=heading):
                findings, _ = audit_report(report_text(drop=heading))
                self.assertTrue(findings)
                self.assertEqual(findings[0].kind, "report")
                self.assertEqual(
                    findings[0].subject, heading.lower()
                    if heading != "Review"
                    else "review",
                )

    def test_review_must_name_a_pass_or_pending(self) -> None:
        findings, review = audit_report(
            report_text("Ultrareview covered `dffa3a3` on 2026-11-30; P1 is open.")
        )
        self.assertEqual(review.state, "unstated")
        self.assertTrue(any("neither" in finding.detail for finding in findings))

    def test_review_must_name_the_ultrareview_pass(self) -> None:
        findings, _ = audit_report(
            report_text("Covered `dffa3a3` on 2026-11-30 with no P1 or P2.")
        )
        self.assertTrue(
            any("does not name the ultrareview" in finding.detail for finding in findings)
        )

    def test_review_must_name_revision_and_date(self) -> None:
        findings, _ = audit_report(
            report_text("Ultrareview found no P1 or P2.")
        )
        details = " ".join(finding.detail for finding in findings)
        self.assertIn("covered revision", details)
        self.assertIn("covered date", details)


class DelegationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def worktree(self, name: str) -> Path:
        repository = "laputa-systems/stuff" if name == "stuff" else name
        path = self.root / repository / ".work" / "wt" / f"iac-13-{name}"
        path.mkdir(parents=True)
        return path

    def write(self, name: str, text: str = DELEGATION_LINE) -> Path:
        path = self.worktree(name) / "docs" / "delegation.md"
        path.parent.mkdir(parents=True)
        path.write_text(text, encoding="utf-8")
        return path

    def test_all_present(self) -> None:
        for name in ("stats", "stuff", "discover", "usr"):
            self.write(name)
        delegations, findings = audit_delegations((self.root,))
        self.assertEqual(findings, ())
        self.assertEqual(
            {item.state for item in delegations}, {"historical"}
        )

    def test_absent_worktree_is_recorded_not_failed(self) -> None:
        self.write("stats")
        delegations, findings = audit_delegations((self.root,))
        self.assertEqual(findings, ())
        states = {item.scope: item.state for item in delegations}
        self.assertEqual(states["stats"], "historical")
        self.assertEqual(states["stuff"], "absent")

    def test_absent_file_is_recorded_not_failed(self) -> None:
        self.worktree("stats")
        delegations, findings = audit_delegations((self.root,))
        self.assertEqual(findings, ())
        self.assertEqual(
            next(item.state for item in delegations if item.scope == "stats"),
            "absent",
        )

    def test_stale_documentation_fails(self) -> None:
        for name in ("stats", "stuff", "discover", "usr"):
            self.write(name, "The old deploy command is current.\n")
        delegations, findings = audit_delegations((self.root,))
        self.assertEqual(len(findings), 4)
        self.assertEqual({finding.subject for finding in findings}, {"stats", "stuff", "discover", "usr"})
        self.assertEqual({item.state for item in delegations}, {"stale"})

    def test_empty_roots_skip(self) -> None:
        self.write("stats")
        delegations, findings = audit_delegations(())
        self.assertEqual(findings, ())
        self.assertEqual({item.state for item in delegations}, {"skipped"})

    def test_override_is_used_without_roots(self) -> None:
        checkout = self.root / "checkouts" / "stats"
        (checkout / "docs").mkdir(parents=True)
        (checkout / "docs" / "delegation.md").write_text(DELEGATION_LINE, encoding="utf-8")
        delegations, findings = audit_delegations((), {"stats": str(checkout)})
        self.assertEqual(findings, ())
        states = {item.scope: (item.state, item.path) for item in delegations}
        self.assertEqual(states["stats"], ("historical", str(checkout)))
        self.assertEqual(states["stuff"], ("skipped", ""))

    def test_override_wins_over_roots(self) -> None:
        self.write("stats")
        checkout = self.root / "checkouts" / "stats"
        (checkout / "docs").mkdir(parents=True)
        (checkout / "docs" / "delegation.md").write_text("current\n", encoding="utf-8")
        delegations, findings = audit_delegations((self.root,), {"stats": str(checkout)})
        item = next(item for item in delegations if item.scope == "stats")
        self.assertEqual((item.state, item.path), ("stale", str(checkout)))
        self.assertEqual([finding.subject for finding in findings], ["stats"])

    def test_absent_override_is_a_finding(self) -> None:
        delegations, findings = audit_delegations(
            (), {"usr": str(self.root / "absent")}
        )
        self.assertEqual(len(findings), 1)
        self.assertIn("IAC_SIBLING_USR", findings[0].detail)
        item = next(item for item in delegations if item.scope == "usr")
        self.assertEqual(item.state, "absent")

    def test_environment_overrides_are_named_per_scope(self) -> None:
        with patch.dict(
            os.environ,
            {"IAC_SIBLING_STATS": "/checkouts/stats", "IAC_SIBLING_USR": "  "},
            clear=True,
        ):
            self.assertEqual(_sibling_overrides(), {"stats": "/checkouts/stats"})


class AuditTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (self.root / "docs").mkdir()
        (self.root / "docs" / "cutover.md").write_text(
            cutover_text(), encoding="utf-8"
        )
        (self.root / "inventory").mkdir()
        (self.root / "inventory" / "ownership.toml").write_text(
            ownership_text(), encoding="utf-8"
        )
        self.digest = implementation_digest(self.root)
        (self.root / "docs" / "report.md").write_text(
            report_text(RECORDED, implementation=self.digest), encoding="utf-8"
        )

    def test_success_path(self) -> None:
        items = inventory(
            [resource("alpha/one", legacy="app:deploy", removal="IAC-14")],
            scopes={"alpha": scope("alpha")},
        )
        report = audit(
            items,
            self.root,
            render=Renderer(
                {
                    "alpha": (
                        rendered("alpha", "/etc/one", "render/alpha/one", b"a"),
                    )
                }
            ),
            siblings=(),
        )
        self.assertTrue(report.ok, report.findings)
        self.assertEqual(report.paths, 1)
        self.assertEqual(report.review.state, "recorded")
        self.assertEqual(report.review.digest, self.digest)
        self.assertEqual({item.state for item in report.delegations}, {"skipped"})

    def test_overrides_reach_the_report(self) -> None:
        checkout = self.root / "checkouts" / "stats"
        (checkout / "docs").mkdir(parents=True)
        (checkout / "docs" / "delegation.md").write_text(DELEGATION_LINE, encoding="utf-8")
        write_stats(checkout)
        items = inventory(
            [resource("alpha/one", legacy="app:deploy", removal="IAC-14")],
            scopes={"alpha": scope("alpha")},
        )
        report = audit(
            items,
            self.root,
            render=Renderer({"alpha": ()}),
            siblings=(),
            overrides={"stats": str(checkout)},
        )
        self.assertTrue(report.ok, report.findings)
        item = next(item for item in report.delegations if item.scope == "stats")
        self.assertEqual((item.state, item.path), ("historical", str(checkout)))

    def test_every_failure_kind_is_aggregated(self) -> None:
        stale = self.root / "stale"
        for name in ("stats", "stuff", "discover", "usr"):
            repository = "laputa-systems/stuff" if name == "stuff" else name
            path = stale / repository / ".work" / "wt" / f"iac-13-{name}" / "docs"
            path.mkdir(parents=True)
            (path / "delegation.md").write_text("current\n", encoding="utf-8")
        (self.root / "docs" / "report.md").write_text(
            report_text(RECORDED, drop="Operator commands"), encoding="utf-8"
        )
        items = inventory(
            [resource("alpha/one", writer="")],
            scopes={"alpha": scope("alpha")},
        )
        report = audit(
            items,
            self.root,
            render=Renderer(
                {
                    "alpha": (
                        rendered("lisa", "/etc/one", "render/alpha/one", b"a"),
                        rendered("lisa", "/etc/one", "render/beta/one", b"b"),
                    )
                }
            ),
            siblings=(stale,),
        )
        self.assertFalse(report.ok)
        kinds = {finding.kind for finding in report.findings}
        self.assertEqual(
            kinds,
            {
                "writer",
                "duplicate-path",
                "report",
                "delegation",
                "entry-point",
                "ownership",
                "review",
            },
        )


if __name__ == "__main__":
    unittest.main()
