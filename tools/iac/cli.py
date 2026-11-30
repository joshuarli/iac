from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import NoReturn

from .inventory import Inventory, InventoryError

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
        choices=("inventory", "validate"),
        help="inventory shows hosts and scopes; validate checks the inventory",
    )
    parser.add_argument("--root", help="repository root (default: this checkout)")
    parser.add_argument("--json", action="store_true", help="emit stable JSON")
    parser.add_argument("--version", action="version", version=f"iac {VERSION} (git {REVISION})")
    return parser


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

    try:
        inventory = Inventory.load(_root(args.root))
    except InventoryError as error:
        print(error, file=sys.stderr)
        return 1
    except OSError as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1

    if args.command == "inventory":
        if args.json:
            print(json.dumps(inventory.to_json(), indent=2, sort_keys=True))
        else:
            print(inventory.render_text())
        return 0

    if args.json:
        print(json.dumps({"ok": True, "hosts": len(inventory.hosts), "scopes": len(inventory.scopes)}))
    else:
        print(f"ok: {len(inventory.hosts)} hosts, {len(inventory.scopes)} scopes")
    return 0
