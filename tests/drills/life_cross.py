"""Cross-implementation steps for the XSH lifecycle drill.

`tests/drills/life_native.xsh` runs this module to leave a run interrupted by the
Python engine and to settle a run the XSH engine left, against the same
disposable container and controller state directory.
"""

from __future__ import annotations

import sys
from pathlib import Path

from tests.drills.life_native import HOST, Crash, CrashingTransport, desired, run_deploy
from tools.iac import deploy, lifecycle
from tools.iac.transport import Transport

CRASHED = 70


def main() -> int:
    command, state = sys.argv[1], Path(sys.argv[2])
    if command == "crash-deploy":
        descriptor_path = Path(sys.argv[3])
        descriptor = deploy.load_descriptor(descriptor_path)
        try:
            run_deploy(
                descriptor, descriptor_path.parent / descriptor.archive_path, state,
                transport=CrashingTransport("rc-update add"),
            )
        except Crash:
            return CRASHED
        print("the crashing deploy did not crash", file=sys.stderr)
        return 1
    if command == "settle":
        print(lifecycle.settle(HOST, Transport({}), desired(), state))
        return 0
    print(f"unknown command {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
