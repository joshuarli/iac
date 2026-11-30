from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import NoReturn

from .artifacts import ArtifactError, Report as ArtifactReport, load as load_artifacts, verify as verify_artifacts
from .inventory import Inventory, InventoryError
from .observe import ObservationError, Summary, collect, read, work_directory, write
from .status import inspect as inspect_ledger
from .status import ledger
from .transport import Transport, TransportError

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
    "iac inventory --json",
    "iac validate",
    "iac validate --json",
    "iac observe",
    "iac observe --host lisa",
    "iac observe --check",
    "iac status",
    "iac status --json",
    "iac status --check",
    "iac artifacts",
    "iac artifacts --verify",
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
        choices=("inventory", "validate", "observe", "status", "artifacts"),
        help="inventory shows hosts and resources; validate checks them; observe snapshots live hosts; status reads the ledger; artifacts checks selected digests",
    )
    parser.add_argument("--root", help="repository root (default: this checkout)")
    parser.add_argument("--json", action="store_true", help="emit stable JSON")
    parser.add_argument("--host", action="append", metavar="HOST", help="observe only this host (repeatable)")
    parser.add_argument("--out", help="snapshot directory under .work/ (default: .work/obs)")
    parser.add_argument("--obs", help="snapshot directory used by status --check (default: .work/obs)")
    parser.add_argument("--check", action="store_true", help="check existing snapshots and ledger without connecting")
    parser.add_argument("--verify", action="store_true", help="verify selected artifact digests on their hosts")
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


def _status(inventory: Inventory, root: Path, args: argparse.Namespace) -> int:
    if not args.check:
        report = ledger(inventory)
    else:
        observations = Path(args.obs) if args.obs else Path(".work") / "obs"
        if not observations.is_absolute():
            observations = root / observations
        try:
            directory = work_directory(root, observations)
        except ObservationError as error:
            print(error, file=sys.stderr)
            return 1
        report = inspect_ledger(inventory, directory)
    if args.json:
        print(json.dumps(report.to_json(), indent=2, sort_keys=True))
    else:
        print(report.render_text())
    if args.check and not report.ok:
        for error in report.errors:
            print(f"iac: {error}", file=sys.stderr)
        return 1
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

    artifacts = {}
    try:
        root = _root(args.root)
        inventory = Inventory.load(root)
        if args.command in {"validate", "artifacts"}:
            artifacts = load_artifacts(root, inventory.hosts)
    except InventoryError as error:
        print(error, file=sys.stderr)
        return 1
    except ArtifactError as error:
        print(error, file=sys.stderr)
        return 1
    except OSError as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1

    if args.command == "artifacts":
        if args.host or args.out or args.obs or args.check:
            parser.error("--host, --out, --obs and --check are not valid with artifacts")
        return _artifacts(inventory, artifacts, args)

    if args.command == "observe":
        if args.obs or args.verify:
            parser.error("--obs and --verify are only valid with status and artifacts")
        return _observe(inventory, root, args)
    if args.command == "status":
        if args.host or args.out or args.verify:
            parser.error("--host, --out and --verify are only valid with observe and artifacts")
        if args.obs and not args.check:
            parser.error("--obs requires --check")
        return _status(inventory, root, args)

    if args.host or args.out:
        parser.error("--host and --out are only valid with observe")
    if args.obs:
        parser.error("--obs is only valid with status")
    if args.check:
        parser.error("--check is only valid with observe or status")
    if args.verify:
        parser.error("--verify is only valid with artifacts")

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
                }
            )
        )
    else:
        print(
            f"ok: {len(inventory.hosts)} hosts, {len(inventory.scopes)} scopes, "
            f"{len(inventory.resources)} resources, {len(artifacts)} artifacts"
        )
    return 0
