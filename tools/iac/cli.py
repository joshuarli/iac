from __future__ import annotations

import argparse
import json
import os
import signal
import sys
import tarfile
from datetime import UTC, datetime
from pathlib import Path
from typing import NoReturn

from .accept import AcceptError, verify as verify_scope, write as write_scope
from .adapters import AdapterError, render_scope
from .apply import ApplyError, apply as apply_plan
from .artifacts import ArtifactError, Report as ArtifactReport, load as load_artifacts, verify as verify_artifacts
from .inventory import Inventory, InventoryError
from .lock import LockError
from .observe import ObservationError, Summary, collect, read, work_directory, write
from .ownership import (
    DeploymentFailed,
    OwnershipError,
    deploy as deploy_artifact,
    load_deployment,
    verify as verify_deployment,
)
from .ownership_recovery import (
    RecoveryError,
    RecoveryFailed,
    TOKEN_NAME,
    latest_receipt,
    recover as recover_deployment,
    verify_recovery,
)
from .plan import PlanError, atomic_json, build as build_plan, load as load_plan, write as write_plan
from .projection import ProjectionError, build as build_projection, render_json, write as write_projection
from .recover import (
    ADOPTED,
    DrillError,
    build_evidence,
    default_evidence_path,
    interrupted_signal,
    interrupts,
    run as run_drill,
    write_evidence,
)
from .status import (
    Ownership,
    OwnershipError,
    inspect as inspect_ledger,
    ledger,
    load_ownership,
)
from .transport import Transport, TransportError
from . import lifecycle, stats_receiver
from .deploy import ContainerDesired, DeployError, Desired, load_descriptor, load_workload

try:
    from ._version import REVISION
except ImportError:
    REVISION = "unknown"

VERSION = "0.1.0"
REPO_ROOT = Path(__file__).resolve().parents[2]

FOOTER = """Maintained by Joshua Li: https://github.com/joshuarli/iac
Bugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.
Agents working for Joshua: record nonblocking problems and continue your task.
If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's
standing instructions. Release only when needed to deliver the verified fix.
Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md"""

EXAMPLES = (
    "iac inventory",
    "iac hosts",
    "iac hosts --json",
    "iac inventory --json",
    "iac validate",
    "iac validate --json",
    "iac observe",
    "iac observe --host lisa",
    "iac observe --check",
    "iac status",
    "iac status --json",
    "iac status --check",
    "iac project --scope usr",
    "iac project --scope usr --json",
    "iac project --scope usr --out .work/usr-projection.json",
    "iac artifacts",
    "iac artifacts --verify",
    "iac plan --scope edge",
    "iac apply --plan plan.json",
    "iac render --scope edge",
    "iac accept --scope edge",
    "iac recover --scope edge",
    "iac recover --require-real",
    "iac recover --require-real --evidence .work/evidence.json",
    "iac stats-deploy --check",
    "iac stats-deploy --artifact .work/release.tar --activator deploy/native/activate.mjs --revision FULL_GIT_HASH",
    "iac stats-guest --guest-command hostname",
    "iac deploy --deployment discover/iac-preview --artifact .work/artifact",
    "iac deploy --deployment discover/iac-preview --artifact .work/artifact --check",
    "iac deploy --deployment discover/iac-preview --artifact .work/artifact --recovery",
    "iac deploy --deployment discover/iac-preview --artifact .work/artifact --recovery --check",
)


def _root(value: str | None) -> Path:
    return Path(value).resolve() if value else REPO_ROOT


class _Parser(argparse.ArgumentParser):
    def error(self, message: str) -> NoReturn:
        self.print_usage(sys.stderr)
        self.exit(2, f"{self.prog}: error: {message}\nRun '{self.prog} -h' for usage.\n")


def _parser() -> argparse.ArgumentParser:
    epilog = "examples:\n" + "\n".join(f"  {example}" for example in EXAMPLES) + "\n\n" + FOOTER
    parser = _Parser(
        prog="iac",
        description="Deployed infrastructure inventory and operations",
        epilog=epilog,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "command",
        choices=("inventory", "hosts", "validate", "observe", "status", "project", "artifacts", "plan", "apply", "render", "accept", "recover", "deploy", "rollback", "stats-deploy", "stats-guest"),
        help="inventory shows hosts and resources; hosts shows the tailnet map; validate checks them; observe snapshots live hosts; status reads the ledger and ownership records; project writes a versioned usr projection; artifacts checks digests; plan and apply run a scope no-op; render and accept check a scope's committed bytes; recover runs the local recovery drill; deploy selects and activates a canonical workload or a disposable application artifact; stats-deploy stages and activates a production Stats receiver release; stats-guest runs a command through the receiver SSH transport",
    )
    parser.add_argument("--root", help="repository root (default: this checkout)")
    parser.add_argument("--json", action="store_true", help="emit stable JSON")
    parser.add_argument("--host", action="append", metavar="HOST", help="observe only this host (repeatable)")
    parser.add_argument("--out", help="output file for project, or output directory under .work/ for observe or render")
    parser.add_argument("--obs", help="snapshot directory used by status --check or accept (default: .work/obs)")
    parser.add_argument("--check", action="store_true", help="check existing snapshots and ledger without connecting")
    parser.add_argument("--verify", action="store_true", help="verify selected artifact digests on their hosts")
    parser.add_argument("--scope", help="scope for plan, project, render, accept or recover")
    parser.add_argument("--plan", help="plan file for apply")
    parser.add_argument("--deployment", help="deployment record id for deploy")
    parser.add_argument("--artifact", help="artifact directory or artifact.json for deploy; release tar for stats-deploy")
    parser.add_argument("--workload", help="canonical workload id for deploy or rollback")
    parser.add_argument("--environment", help="workload environment for deploy or rollback")
    parser.add_argument("--archive", help="release archive for a canonical deploy")
    parser.add_argument("--mark-version", help="Stats marker version recorded by a canonical deploy")
    parser.add_argument("--release", help="release for rollback")
    parser.add_argument(
        "--allow-production",
        action="store_true",
        help="confirm a canonical deploy or rollback to a non-disposable target",
    )
    parser.add_argument("--activator", help="Stats application activation module for stats-deploy")
    parser.add_argument("--revision", help="full source Git hash for stats-deploy")
    parser.add_argument("--guest-command", help="command passed to the Stats guest shell by stats-guest")
    parser.add_argument(
        "--recovery",
        action="store_true",
        help="deploy proves recovery after the deployment; with --check it verifies the latest recovery receipt only; Ctrl-C stops the proof and exits 130",
    )
    parser.add_argument(
        "--token",
        metavar="FILE",
        help=f"bootstrap token for deploy --recovery (default: {TOKEN_NAME} beside artifact.json)",
    )
    parser.add_argument(
        "--app-root",
        metavar="DIR",
        help="application checkout for the recovery command (default: ~/repos/discover)",
    )
    parser.add_argument(
        "--recovery-command",
        metavar="COMMAND",
        help="application recovery command (default: make iac-preview-recovery)",
    )
    parser.add_argument("--state", help="state directory for locks and receipts (default: ~/.local/state/iac)")
    parser.add_argument("--work", help="drill directory under .work/ (default: .work/drill)")
    parser.add_argument(
        "--evidence",
        help="recover writes drill evidence here (default: ~/.local/state/iac/drills/latest.json)",
    )
    parser.add_argument("--offline", action="store_true", help="recover uses only cached or local inputs")
    parser.add_argument("--keep", action="store_true", help="recover keeps its drill containers and session files")
    parser.add_argument(
        "--require-real",
        action="store_true",
        help="recover fails unless every required release input is verified and exercised",
    )
    parser.add_argument("--version", action="version", version=f"iac {VERSION} (git {REVISION})")
    return parser


def _observe(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    selected = args.host or [name for name, host in sorted(inventory.hosts.items()) if host.managed]
    unknown = [name for name in selected if name not in inventory.hosts]
    if unknown:
        print(f"iac: error: unknown host {unknown[0]!r}\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    unmanaged = [name for name in selected if not inventory.hosts[name].managed]
    if unmanaged:
        print(f"iac: error: host {unmanaged[0]!r} is not managed\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    output = Path(args.out) if args.out else Path(".work") / "obs"
    if not output.is_absolute():
        output = root / output
    try:
        directory = work_directory(root, output)
    except ObservationError as error:
        print(error, file=sys.stderr)
        return 1

    summaries: list[Summary] = []
    failed = False
    for name in selected:
        path = directory / f"{name}.json"
        try:
            if args.check:
                document = read(path)
                if document["host"] != name:
                    raise ObservationError(str(path), "host", f"expected {name!r}, found {document['host']!r}")
            else:
                document = collect(inventory.hosts[name], Transport(inventory.hosts))
                write(root, directory, document)
            summaries.append(Summary.of(document))
        except (ObservationError, TransportError, OSError) as error:
            print(error, file=sys.stderr)
            failed = True
    if failed:
        return 1

    if args.json:
        print(json.dumps({"ok": True, "snapshots": [summary.to_json() for summary in summaries]}, indent=2))
    else:
        for summary in summaries:
            print(
                f"{summary.host}: {summary.services} services, {summary.files} files, "
                f"{summary.secret_files} secret files, {summary.containers} containers"
            )
    return 0


def _hosts(inventory: Inventory, args: argparse.Namespace) -> int:
    hosts = inventory.host_map()
    if args.json:
        print(json.dumps({"hosts": hosts}, indent=2, sort_keys=True))
    else:
        for name, address in sorted(hosts.items()):
            print(f"{name:<20} {address}")
    return 0


def _status(
    inventory: Inventory,
    root: Path,
    args: argparse.Namespace,
    ownership: Ownership | None,
) -> int:
    if not args.check:
        report = ledger(inventory, ownership)
    else:
        observations = Path(args.obs) if args.obs else Path(".work") / "obs"
        if not observations.is_absolute():
            observations = root / observations
        try:
            directory = work_directory(root, observations)
        except ObservationError as error:
            print(error, file=sys.stderr)
            return 1
        report = inspect_ledger(inventory, directory, ownership)
    if args.json:
        print(json.dumps(report.to_json(), indent=2, sort_keys=True))
    else:
        print(report.render_text())
    if args.check and not report.ok:
        for error in report.errors:
            print(f"iac: {error}", file=sys.stderr)
        return 1
    return 0


def _project(
    inventory: Inventory,
    root: Path,
    args: argparse.Namespace,
    ownership: Ownership | None,
) -> int:
    if not args.scope:
        print("iac: error: project needs --scope usr\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    if args.scope != "usr":
        print(
            f"iac: error: project supports only the usr scope, not {args.scope!r}\n"
            "Run 'iac -h' for usage.",
            file=sys.stderr,
        )
        return 2
    try:
        projection = build_projection(inventory, args.scope, ownership)
        text = render_json(projection)
        if args.out:
            path = Path(args.out)
            if not path.is_absolute():
                path = root / path
            write_projection(path, projection)
    except (ProjectionError, OwnershipError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    if args.json or not args.out:
        print(text, end="")
    else:
        print(
            f"{args.scope}: projection schema {projection['schema']} "
            f"with {len(projection['files'])} files; wrote {path}"
        )
    return 0


def _artifacts(inventory: Inventory, artifacts: dict, args: argparse.Namespace) -> int:
    if args.verify:
        report = verify_artifacts(artifacts, inventory.hosts, Transport(inventory.hosts))
    else:
        report = ArtifactReport(artifacts=tuple(artifacts[name] for name in sorted(artifacts)), errors=())
    if args.json:
        print(json.dumps(report.to_json(), indent=2, sort_keys=True))
    else:
        print(report.render_text())
        for error in report.errors:
            print(f"iac: {error}", file=sys.stderr)
    return 0 if report.ok else 1


def _state_dir(value: str | None) -> Path:
    if value:
        return Path(value).resolve()
    configured = os.environ.get("IAC_STATE_DIR")
    if configured:
        return Path(configured).resolve()
    return Path.home() / ".local" / "state" / "iac"


def _observations(root: Path, value: str | None) -> Path:
    path = Path(value or ".work/obs")
    if not path.is_absolute():
        path = root / path
    return work_directory(root, path)


def _plan(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.scope:
        print("iac: error: plan needs --scope\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    out = Path(args.out or ".work/plans")
    if not out.is_absolute():
        out = root / out
    try:
        observations = _observations(root, args.obs)
        plan = build_plan(inventory, args.scope, observations, REVISION)
        path = write_plan(root, out, plan)
    except (ObservationError, PlanError, OSError) as error:
        print(error, file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps({"path": str(path), **plan.to_json()}, indent=2, sort_keys=True))
    else:
        print(f"{plan.scope}: {len(plan.resources)} resources, {len(plan.changes)} changes; wrote {path}")
        for change in plan.changes:
            print(f"  {change.resource}: {change.detail}")
    return 0 if plan.empty else 1


def _render(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.scope:
        print("iac: error: render needs --scope\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    out = Path(args.out or f".work/render/{args.scope}")
    if not out.is_absolute():
        out = root / out
    try:
        files = render_scope(args.scope, root, inventory)
        written = write_scope(root, out, files)
    except (AdapterError, ObservationError, OSError) as error:
        print(error, file=sys.stderr)
        return 1
    if args.json:
        print(
            json.dumps(
                {
                    "scope": args.scope,
                    "files": [
                        {"path": item.path, "source": item.source, "output": str(path), "sha256": item.sha256}
                        for item, path in zip(files, written)
                    ],
                },
                indent=2,
                sort_keys=True,
            )
        )
    else:
        for item, path in zip(files, written):
            print(f"{item.path} -> {path}")
    return 0


def _accept(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.scope:
        print("iac: error: accept needs --scope\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    if args.scope not in inventory.scopes:
        print(f"iac: error: unknown scope {args.scope!r}", file=sys.stderr)
        return 2
    transport = Transport(inventory.hosts)
    try:
        observations = _observations(root, args.obs)
        for host in inventory.scopes[args.scope].hosts:
            write(root, observations, collect(inventory.hosts[host], transport))
        report = verify_scope(inventory, root, args.scope, observations, transport, REVISION)
    except (AcceptError, AdapterError, ObservationError, TransportError, PlanError, OSError) as error:
        print(error, file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(report.to_json(), indent=2, sort_keys=True))
    else:
        print(report.render_text())
        for error in report.errors:
            print(f"iac: {error}", file=sys.stderr)
    return 0 if report.ok else 1


def _interrupted(message: str) -> NoReturn:
    number = interrupted_signal() or signal.SIGINT
    print(message, file=sys.stderr)
    signal.signal(number, signal.SIG_DFL)
    os.kill(os.getpid(), number)
    raise SystemExit(128 + number)


def _recover(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if args.scope and args.scope not in ADOPTED:
        print(f"iac: error: {args.scope!r} has no recovery drill", file=sys.stderr)
        return 2
    work = Path(args.work or ".work/drill")
    if not work.is_absolute():
        work = root / work
    scopes = (args.scope,) if args.scope else ADOPTED
    evidence_path = Path(args.evidence).resolve() if args.evidence else default_evidence_path()
    try:
        with interrupts():
            report = run_drill(
                inventory,
                root,
                work,
                scopes=scopes,
                offline=args.offline,
                keep=args.keep,
                require_real=args.require_real,
            )
            evidence = build_evidence(
                report,
                inventory,
                scopes,
                require_real=args.require_real,
                offline=args.offline,
            )
            written = write_evidence(evidence_path, evidence)
    except KeyboardInterrupt:
        _interrupted("iac: interrupted; the drill session was cleaned up")
    except (DrillError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    if args.json:
        payload = report.to_json()
        payload["evidence"] = str(written)
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        print(report.render_text())
        print(f"evidence: {written}")
    return 0 if report.ok else 1


def _apply(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.plan:
        print("iac: error: apply needs --plan\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    try:
        plan = load_plan(Path(args.plan))
        receipt = apply_plan(plan, inventory, _observations(root, args.obs), _state_dir(args.state))
    except (ApplyError, LockError, ObservationError, PlanError, OSError) as error:
        print(error, file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(receipt.to_json(), indent=2, sort_keys=True))
    else:
        print(f"{receipt.scope}: no-change; receipt plan {receipt.plan_digest[:12]} at {receipt.applied_at}")
    return 0


def _print_receipt(receipt, as_json: bool) -> None:
    if as_json:
        print(json.dumps(receipt.to_json(), indent=2, sort_keys=True))
        return
    print(f"{receipt.scope}: {receipt.result} release {receipt.release or '-'} on {receipt.host}")
    if receipt.health:
        print(
            f"{receipt.scope}: health release {receipt.health.get('release')} "
            f"ok {receipt.health.get('ok')}"
        )
    print(f"{receipt.scope}: receipt {receipt.path}")


def _print_recovery(receipt, as_json: bool) -> None:
    if as_json:
        print(json.dumps(receipt.to_json(), indent=2, sort_keys=True))
        return
    print(f"{receipt.scope}: recovery {receipt.result} on {receipt.host}")
    if receipt.gate:
        print(
            f"{receipt.scope}: launch gate {receipt.gate.get('after_restart')} "
            f"persisted {receipt.gate.get('persisted')}"
        )
    if receipt.recovery:
        export = receipt.recovery.get("export") or {}
        restore = receipt.recovery.get("restore") or {}
        print(
            f"{receipt.scope}: export job {export.get('job_id')} "
            f"({export.get('rows')} rows, {export.get('chunks')} chunks), "
            f"restore {restore.get('target')} verified {restore.get('verified')}"
        )
    print(f"{receipt.scope}: recovery receipt {receipt.path}")


def _deploy(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if args.workload or args.environment or args.archive or args.mark_version or args.allow_production:
        if args.deployment or args.check or args.recovery or args.token or args.app_root or args.recovery_command:
            print(
                "iac: error: --workload deploys do not take --deployment, --check, --recovery, "
                "--token, --app-root or --recovery-command",
                file=sys.stderr,
            )
            return 2
        return _canonical_deploy(inventory, root, args)
    if not args.deployment or not args.artifact:
        print("iac: error: deploy needs --deployment and --artifact\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    descriptor = Path(args.artifact)
    if not descriptor.is_absolute():
        descriptor = root / descriptor
    if descriptor.is_dir():
        descriptor = descriptor / "artifact.json"
    token = None
    if args.token:
        token = Path(args.token)
        if not token.is_absolute():
            token = root / token
    application = Path(args.app_root).expanduser() if args.app_root else None
    transport = Transport(inventory.hosts)
    state = _state_dir(args.state)
    if args.check:
        verification = verify_deployment(inventory, args.deployment, descriptor, transport)
        if not verification.ok:
            if args.json:
                print(json.dumps(verification.to_json(), indent=2, sort_keys=True))
            else:
                print(f"{args.deployment}: failed")
                for error in verification.errors:
                    print(f"iac: {error}", file=sys.stderr)
            return 1
        if not args.recovery:
            if args.json:
                print(json.dumps(verification.to_json(), indent=2, sort_keys=True))
            else:
                print(f"{args.deployment}: verified")
            return 0
        try:
            deployment = load_deployment(inventory.root, inventory, args.deployment)
            recovery = verify_recovery(
                inventory,
                args.deployment,
                descriptor,
                transport,
                latest_receipt(state, deployment.scope),
            )
        except (RecoveryError, OwnershipError, TransportError, OSError) as error:
            print(f"iac: {error}", file=sys.stderr)
            return 1
        if args.json:
            print(
                json.dumps(
                    {"deployment": verification.to_json(), "recovery": recovery.to_json()},
                    indent=2,
                    sort_keys=True,
                )
            )
        else:
            print(f"{args.deployment}: verified")
            print(f"{args.deployment}: recovery receipt {'verified' if recovery.ok else 'failed'}")
            for error in recovery.errors:
                print(f"iac: {error}", file=sys.stderr)
        return 0 if recovery.ok else 1
    try:
        receipt = deploy_artifact(
            inventory,
            args.deployment,
            descriptor,
            transport,
            state_dir=state,
        )
    except DeploymentFailed as error:
        _print_receipt(error.receipt, args.json)
        for item in error.receipt.errors:
            print(f"iac: {item}", file=sys.stderr)
        return 1
    except (OwnershipError, TransportError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    _print_receipt(receipt, args.json)
    if not args.recovery:
        return 0 if receipt.ok else 1
    try:
        recovery_receipt = recover_deployment(
            inventory,
            args.deployment,
            descriptor,
            transport,
            token_path=token,
            state_dir=state,
            application_root=application,
            command=args.recovery_command,
        )
    except RecoveryFailed as error:
        _print_recovery(error.receipt, args.json)
        for item in error.receipt.errors:
            print(f"iac: {item}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        _interrupted("iac: interrupted; the recovery stopped without a receipt")
    except (RecoveryError, OwnershipError, TransportError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    _print_recovery(recovery_receipt, args.json)
    return 0 if recovery_receipt.ok else 1


def _print_lifecycle(receipt, as_json: bool) -> None:
    if as_json:
        print(json.dumps(receipt.to_json(), indent=2, sort_keys=True))
        return
    print(f"{receipt.target}: {receipt.result} release {receipt.release}")
    if receipt.previous:
        print(f"{receipt.target}: previous release {receipt.previous}")
    if receipt.restarted:
        print(f"{receipt.target}: restarted {', '.join(receipt.restarted)}")
    if receipt.marker:
        print(f"{receipt.target}: marker {receipt.marker}")


def _resolve_artifact(root: Path, value: str) -> Path:
    path = Path(value)
    if not path.is_absolute():
        path = root / path
    if path.is_dir():
        path = path / "artifact.json"
    return path


def _observed_at(moment: datetime) -> str:
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


class _UsageError(Exception):
    pass


def _canonical_target(
    inventory: Inventory, root: Path, args: argparse.Namespace
) -> Desired | ContainerDesired:
    if not args.workload or not args.environment:
        print("iac: error: deploy needs --workload and --environment\nRun 'iac -h' for usage.", file=sys.stderr)
        raise _UsageError
    try:
        desired = load_workload(root, args.workload, args.environment, inventory)
    except (DeployError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        raise _UsageError from error
    if not desired.target.disposable and not args.allow_production:
        print(
            f"iac: error: {desired.target.label} is a production target; "
            "pass --allow-production to confirm",
            file=sys.stderr,
        )
        raise _UsageError
    return desired


def _canonical_deploy(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.artifact or not args.archive:
        print("iac: error: deploy needs --artifact and --archive\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    try:
        desired = _canonical_target(inventory, root, args)
    except _UsageError:
        return 2
    archive = Path(args.archive)
    if not archive.is_absolute():
        archive = root / archive
    try:
        descriptor = load_descriptor(_resolve_artifact(root, args.artifact))
    except (DeployError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    moment = datetime.now(UTC)
    transport = Transport(inventory.hosts)
    state = _state_dir(args.state) / "lifecycle"
    host = inventory.hosts[desired.target.host]
    try:
        if isinstance(desired, ContainerDesired):
            container_plan = lifecycle.ContainerPlan(
                target=desired.target,
                descriptor=descriptor,
                run=moment.strftime("%Y%m%dT%H%M%SZ"),
                mode=desired.mode,
                container=desired.container,
                port=desired.port,
                health_host=desired.health_host,
                install_root=desired.install_root,
                staging_root=desired.staging_root,
                activator=desired.activator,
                mounts=desired.mounts,
                probe=desired.probe,
                release_field=desired.release_field,
                observed_at=_observed_at(moment),
            )
            receipt = lifecycle.deploy_container(host, transport, container_plan, archive, state)
        else:
            plan = lifecycle.Plan(
                target=desired.target,
                descriptor=descriptor,
                root=desired.root,
                run=moment.strftime("%Y%m%dT%H%M%SZ"),
                services=desired.services,
                config=desired.config,
                probe=desired.probe,
                mark_version=args.mark_version,
                retain=desired.retain,
                observed_at=_observed_at(moment),
            )
            receipt = lifecycle.deploy(host, transport, plan, archive, state)
    except (lifecycle.LifecycleError, DeployError, TransportError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    _print_lifecycle(receipt, args.json)
    for error in receipt.errors:
        print(f"iac: {error}", file=sys.stderr)
    return 0 if receipt.result in ("deployed", "no-op", "recovered") else 1


def _canonical_rollback(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.release:
        print("iac: error: rollback needs --release\nRun 'iac -h' for usage.", file=sys.stderr)
        return 2
    try:
        desired = _canonical_target(inventory, root, args)
    except _UsageError:
        return 2
    if isinstance(desired, ContainerDesired):
        print(
            f"iac: error: {desired.target.label} rolls back through its application activator; "
            "deploy the retained release instead",
            file=sys.stderr,
        )
        return 2
    moment = datetime.now(UTC)
    transport = Transport(inventory.hosts)
    state = _state_dir(args.state) / "lifecycle"
    try:
        receipt = lifecycle.rollback(
            inventory.hosts[desired.target.host],
            transport,
            desired,
            args.release,
            state,
            run=moment.strftime("%Y%m%dT%H%M%SZ"),
            observed_at=_observed_at(moment),
        )
    except (lifecycle.LifecycleError, DeployError, TransportError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    _print_lifecycle(receipt, args.json)
    for error in receipt.errors:
        print(f"iac: {error}", file=sys.stderr)
    return 0 if receipt.result == "rolled-back" else 1


def _run_stats_deploy(inventory: Inventory, args: argparse.Namespace) -> int:
    try:
        host = stats_receiver.receiver(inventory)
        transport = Transport(inventory.hosts)
        release = stats_receiver.check(host, transport)
        result = {"host": host.id, "runner": host.runner, "release": release}
        if not args.check:
            digest = stats_receiver.deploy(
                host, transport, Path(args.artifact), Path(args.activator), args.revision
            )
            now = datetime.now(UTC)
            result.update(
                previous_release=release, release=args.revision[:12],
                source_revision=args.revision, archive_sha256=digest, checked_at=now.isoformat(),
            )
            receipt = atomic_json(
                _state_dir(args.state) / "deployments",
                now.strftime("%Y%m%dT%H%M%S%fZ-stats.json"),
                result,
            )
            print(f"Stats receiver deployment receipt: {receipt}", file=sys.stderr)
    except (OSError, tarfile.TarError, TransportError, stats_receiver.StatsReceiverError) as error:
        print(f"iac: {error}", file=sys.stderr)
        for note in getattr(error, "__notes__", ()):
            print(f"iac: {note}", file=sys.stderr)
        return 1
    print(json.dumps(result) if args.json else f"{result['host']} through {result['runner']}: {result['release']}")
    return 0


def _stats_deploy(inventory: Inventory, args: argparse.Namespace) -> int:
    try:
        with interrupts():
            return _run_stats_deploy(inventory, args)
    except KeyboardInterrupt as error:
        for note in getattr(error, "__notes__", ()):
            print(f"iac: {note}", file=sys.stderr)
        _interrupted("iac: Stats receiver operation interrupted; inspect current health before retrying")


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else list(argv)
    if arguments == ["--version"]:
        print(f"iac {VERSION} (git {REVISION})")
        if sys.stdout.isatty():
            print(FOOTER)
        return 0

    parser = _parser()
    if not arguments:
        parser.print_help()
        return 0
    args = parser.parse_args(arguments)
    if args.command not in {"deploy", "stats-deploy"} and (
        args.deployment
        or args.artifact
        or args.recovery
        or args.token
        or args.app_root
        or args.recovery_command
    ):
        parser.error(
            "--deployment, --artifact, --recovery, --token, --app-root and --recovery-command "
            "are only valid with deploy or stats-deploy"
        )
    if args.command not in {"deploy", "rollback"} and (
        args.workload
        or args.environment
        or args.archive
        or args.mark_version
        or args.release
        or args.allow_production
    ):
        parser.error(
            "--workload, --environment, --archive, --mark-version, --release and --allow-production "
            "are only valid with deploy or rollback"
        )
    if args.command != "stats-deploy" and (args.activator or args.revision):
        parser.error("--activator and --revision are only valid with stats-deploy")
    if args.command != "stats-guest" and args.guest_command:
        parser.error("--guest-command is only valid with stats-guest")
    if args.token and not args.recovery:
        parser.error("--token requires --recovery")
    if (args.app_root or args.recovery_command) and not args.recovery:
        parser.error("--app-root and --recovery-command require --recovery")

    artifacts = {}
    ownership = None
    try:
        root = _root(args.root)
        inventory = Inventory.load(root)
        if args.command in {"validate", "artifacts"}:
            artifacts = load_artifacts(root, inventory.hosts)
        if args.command in {"validate", "status", "project"}:
            ownership = load_ownership(root, inventory)
    except (InventoryError, OwnershipError) as error:
        print(error, file=sys.stderr)
        return 1
    except ArtifactError as error:
        print(error, file=sys.stderr)
        return 1
    except OSError as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1

    if args.command == "hosts":
        if args.host or args.out or args.obs or args.check or args.verify or args.scope or args.plan or args.state or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --json is valid with hosts")
        return _hosts(inventory, args)

    if args.command == "artifacts":
        if args.host or args.out or args.obs or args.check or args.scope or args.plan or args.state or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --json and --verify are valid with artifacts")
        return _artifacts(inventory, artifacts, args)

    if args.command == "project":
        if (
            args.host
            or args.obs
            or args.check
            or args.verify
            or args.plan
            or args.state
            or args.work
            or args.evidence
            or args.offline
            or args.keep
            or args.require_real
        ):
            parser.error("only --scope, --out and --json are valid with project")
        return _project(inventory, root, args, ownership)

    if args.command == "plan":
        if args.host or args.check or args.verify or args.plan or args.state or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --scope, --obs, --out and --json are valid with plan")
        return _plan(inventory, root, args)
    if args.command == "apply":
        if args.host or args.check or args.verify or args.scope or args.out or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --plan, --obs, --state and --json are valid with apply")
        return _apply(inventory, root, args)
    if args.command == "stats-guest":
        if not args.guest_command or args.json or args.host or args.out or args.obs or args.check or args.verify or args.scope or args.plan or args.work or args.state or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("stats-guest requires --guest-command and accepts --root")
        try:
            host = stats_receiver.receiver(inventory)
            command = Transport(inventory.hosts).guest_command(host, args.guest_command)
            os.execvp(command[0], command)
        except (OSError, TransportError, stats_receiver.StatsReceiverError) as error:
            print(f"iac: {error}", file=sys.stderr)
            return 1
    if args.command == "stats-deploy":
        if args.host or args.out or args.obs or args.verify or args.scope or args.plan or args.work or args.evidence or args.offline or args.keep or args.require_real or args.deployment or args.recovery or args.token or args.app_root or args.recovery_command:
            parser.error("only --check, --artifact, --activator, --revision, --state and --json are valid with stats-deploy")
        if args.check:
            if args.artifact or args.activator or args.revision:
                parser.error("--check requires no artifact, activator or revision")
        elif not (args.artifact and args.activator and args.revision):
            parser.error("stats-deploy requires --artifact, --activator and --revision, or --check")
        return _stats_deploy(inventory, args)
    if args.command == "deploy":
        if args.host or args.out or args.obs or args.verify or args.scope or args.plan or args.work or args.evidence or args.offline or args.keep or args.require_real or args.release:
            parser.error(
                "only --deployment, --artifact, --workload, --environment, --archive, --mark-version, "
                "--allow-production, --check, --recovery, --token, --app-root, "
                "--recovery-command, --state and --json are valid with deploy"
            )
        return _deploy(inventory, root, args)
    if args.command == "rollback":
        if args.host or args.out or args.obs or args.verify or args.scope or args.plan or args.work or args.evidence or args.offline or args.keep or args.require_real or args.deployment or args.artifact or args.archive or args.check or args.recovery or args.token or args.app_root or args.recovery_command or args.mark_version:
            parser.error(
                "only --workload, --environment, --release, --allow-production, --state and --json "
                "are valid with rollback"
            )
        return _canonical_rollback(inventory, root, args)
    if args.command == "render":
        if args.host or args.check or args.verify or args.plan or args.state or args.obs or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --scope, --out and --json are valid with render")
        return _render(inventory, root, args)
    if args.command == "accept":
        if args.host or args.out or args.check or args.verify or args.plan or args.state or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --scope, --obs and --json are valid with accept")
        return _accept(inventory, root, args)
    if args.command == "recover":
        if args.host or args.out or args.obs or args.check or args.verify or args.plan or args.state:
            parser.error("only --scope, --work, --evidence, --offline, --keep, --require-real and --json are valid with recover")
        return _recover(inventory, root, args)

    if args.command == "observe":
        if args.obs or args.verify or args.scope or args.plan or args.state or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --host, --out, --check and --json are valid with observe")
        return _observe(inventory, root, args)
    if args.command == "status":
        if args.host or args.out or args.verify or args.scope or args.plan or args.state or args.work or args.evidence or args.offline or args.keep or args.require_real:
            parser.error("only --check, --obs and --json are valid with status")
        if args.obs and not args.check:
            parser.error("--obs requires --check")
        return _status(inventory, root, args, ownership)

    if args.host or args.out:
        parser.error("--host is only valid with observe; --out is only valid with observe, render or project")
    if args.obs:
        parser.error("--obs is only valid with status, plan, apply or accept")
    if args.check:
        parser.error("--check is only valid with observe, status or deploy")
    if args.verify:
        parser.error("--verify is only valid with artifacts")
    if args.scope:
        parser.error("--scope is only valid with plan, project, render or accept")
    if args.plan:
        parser.error("--plan is only valid with apply")
    if args.state:
        parser.error("--state is only valid with apply, deploy or rollback")
    if args.workload:
        parser.error("--workload is only valid with deploy or rollback")
    if args.environment:
        parser.error("--environment is only valid with deploy or rollback")
    if args.archive:
        parser.error("--archive is only valid with deploy")
    if args.mark_version:
        parser.error("--mark-version is only valid with deploy")
    if args.release:
        parser.error("--release is only valid with rollback")
    if args.allow_production:
        parser.error("--allow-production is only valid with deploy or rollback")
    if args.work:
        parser.error("--work is only valid with recover")
    if args.evidence:
        parser.error("--evidence is only valid with recover")
    if args.offline:
        parser.error("--offline is only valid with recover")
    if args.keep:
        parser.error("--keep is only valid with recover")
    if args.require_real:
        parser.error("--require-real is only valid with recover")

    if args.command == "inventory":
        if args.json:
            print(json.dumps(inventory.to_json(), indent=2, sort_keys=True))
        else:
            print(inventory.render_text())
        return 0

    if args.json:
        print(
            json.dumps(
                {
                    "ok": True,
                    "hosts": len(inventory.hosts),
                    "scopes": len(inventory.scopes),
                    "resources": len(inventory.resources),
                    "artifacts": len(artifacts),
                    "ownership_scopes": len(ownership.scopes) if ownership else 0,
                    "ownership_operations": (
                        len(ownership.operations) if ownership else 0
                    ),
                }
            )
        )
    else:
        print(
            f"ok: {len(inventory.hosts)} hosts, {len(inventory.scopes)} scopes, "
            f"{len(inventory.resources)} resources, {len(artifacts)} artifacts, "
            f"{len(ownership.scopes) if ownership else 0} ownership records"
        )
    return 0
