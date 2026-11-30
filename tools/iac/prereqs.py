from __future__ import annotations

import re
import shutil
import subprocess
import sys

PYTHON_MIN = (3, 12)
JAQ_MIN = (3, 0, 0)
JAQ_PIN = "3.2.0"
VERSION = re.compile(r"^(\d+(?:\.\d+)*)")


class PrereqError(Exception):
    pass


def parse_version(text: str) -> tuple[int, ...]:
    match = VERSION.match(text.strip())
    if match is None:
        raise PrereqError(f"cannot read a version from {text!r}")
    return tuple(int(part) for part in match.group(1).split("."))


def at_least(have: tuple[int, ...], need: tuple[int, ...]) -> bool:
    width = max(len(have), len(need))
    padded = have + (0,) * (width - len(have))
    required = need + (0,) * (width - len(need))
    return padded >= required


def check_python(version: tuple[int, ...]) -> None:
    if not at_least(version, PYTHON_MIN):
        shown = ".".join(str(part) for part in version)
        raise PrereqError(
            f"Python {shown} is not supported; Python "
            f"{'.'.join(str(part) for part in PYTHON_MIN)} or newer is required"
        )


def check_jaq(version: tuple[int, ...]) -> None:
    if not at_least(version, JAQ_MIN):
        shown = ".".join(str(part) for part in version)
        raise PrereqError(
            f"jaq {shown} is not supported; jaq "
            f"{'.'.join(str(part) for part in JAQ_MIN)} or newer is required "
            f"(pinned {JAQ_PIN})"
        )


def jaq_version() -> str:
    if shutil.which("jaq") is None:
        raise PrereqError(
            f"jaq is not on PATH; jaq {'.'.join(str(part) for part in JAQ_MIN)} "
            f"or newer is required (pinned {JAQ_PIN})"
        )
    result = subprocess.run(
        ["jaq", "--version"], text=True, capture_output=True, check=False
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or "jaq failed"
        raise PrereqError(f"cannot run jaq --version: {detail}")
    text = result.stdout.strip()
    if not text.startswith("jaq "):
        raise PrereqError(f"cannot read a version from jaq output {text!r}")
    return text[len("jaq ") :]


def main() -> int:
    try:
        version = sys.version_info[:3]
        check_python(version)
        installed = jaq_version()
        check_jaq(parse_version(installed))
    except PrereqError as error:
        print(f"check-prereqs: {error}", file=sys.stderr)
        return 1
    shown = ".".join(str(part) for part in version)
    print(f"check-prereqs: Python {shown}, jaq {installed}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
