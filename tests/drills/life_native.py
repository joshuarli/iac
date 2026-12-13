"""Disposable Alpine/OpenRC drill for the native lifecycle engine.

Run with `make accept-life`. It starts a throwaway container, exercises the
engine against real BusyBox and OpenRC, and removes the container. It never
contacts a managed host.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import replace
from datetime import datetime, timezone
from pathlib import Path

from tools.iac import deploy, lifecycle, operate, package
from tools.iac.deploy import Target
from tools.iac.inventory import Host
from tools.iac.transport import Transport

CONTAINER = "iac-life-drill"
IMAGE = "alpine:3.21"
ROOT = "/opt/synth"
UNIT = """#!/sbin/openrc-run
command="/opt/synth/current/synth"
command_background="yes"
pidfile="/run/synth.pid"
"""
PROBE = deploy.Probe(
    command=(
        "i=0; while [ $i -lt 20 ]; do "
        "if rc-service synth status >/dev/null 2>&1 && grep -q '\"release\":\"{release}\"' /run/synth.health; then break; fi; "
        "i=$((i + 1)); sleep 0.5; done; cat /run/synth.health"
    ),
    expect='"ok":true',
    timeout=20,
    release_field="release",
)
CONFIG = (
    deploy.ConfigFile(path="/etc/init.d/synth", content=UNIT, mode="0755"),
    deploy.ConfigFile(path="/etc/synth.env", content="PORT=8081\n", mode="0644"),
)
RESTART = deploy.Restart(command="rc-service {service} restart && echo {service} >> /run/synth.restarts", timeout=60)
TARGET = Target(workload="synth", environment="disposable", host="drill", disposable=True)
HOST = Host(
    id="drill", kind="external", managed=True, transport="docker", init="openrc",
    elevate="none", tailnet=None, placement=None, provisioner_profile="server",
    provisioner_revision="d" * 40, ssh=None, ssh_config=None, ssh_host=None,
    port=None, key_reference=None, known_hosts_reference=None,
    host_key_alias=None, runner=None, jump=None, container=CONTAINER,
)


class Crash(BaseException):
    pass


class CrashingTransport(Transport):
    def __init__(self, marker: str) -> None:
        super().__init__({})
        self.marker = marker
        self.dead = False

    def run(self, host, script, *, timeout=120, stdin=None):
        if self.dead or self.marker in script:
            self.dead = True
            raise Crash(self.marker)
        return super().run(host, script, timeout=timeout, stdin=stdin)


class HoldingTransport(Transport):
    """Pause the first activation step until the gate file exists, so another process can race this run."""

    def __init__(self, gate: Path) -> None:
        super().__init__({})
        self.gate = gate
        self.held = False

    def run(self, host, script, *, timeout=120, stdin=None):
        if not self.held and "rc-update add" in script:
            self.held = True
            print("holding", flush=True)
            while not self.gate.exists():
                time.sleep(0.1)
        return super().run(host, script, timeout=timeout, stdin=stdin)


def held_deploy(state: Path, descriptor_path: Path, gate: Path) -> None:
    descriptor = deploy.load_descriptor(descriptor_path)
    receipt = run_deploy(
        descriptor, descriptor_path.parent / descriptor.archive_path, state, transport=HoldingTransport(gate)
    )
    print(receipt.result, flush=True)


def docker(*args: str, check: bool = True) -> str:
    return subprocess.run(["docker", *args], capture_output=True, text=True, check=check).stdout


def target(script: str) -> str:
    return docker("exec", CONTAINER, "sh", "-c", script)


def check(name: str, actual, expected, errors=()) -> None:
    print(f"DRILL {name}: {actual}")
    for error in errors:
        print(f"DRILL   error: {error}")
    if actual != expected:
        raise SystemExit(f"drill failed at {name}: {actual!r} != {expected!r}")


def build(work: Path, release: str, reports: str | None = None):
    reported = reports or release
    tree = Path(tempfile.mkdtemp(dir=work))
    (tree / "synth").write_text(
        "#!/bin/sh\n"
        f"printf '{{\"ok\":true,\"release\":\"{reported}\"}}\\n' > /run/synth.health\n"
        "exec sleep 100000\n"
    )
    (tree / "synth").chmod(0o755)
    (tree / "VERSION").write_text(release)
    (tree / "VERSION").chmod(0o644)
    descriptor = package.package(desired(), tree, Path(tempfile.mkdtemp(dir=work)), revision=release + "a" * 28, executable="synth")
    return descriptor, descriptor.descriptor_path.parent / descriptor.archive_path


BACKUP = deploy.Backup(
    path="/var/lib/synth-backup.tar",
    export="set -eu; tar -C /var/lib/synth -cf /var/lib/synth-backup.tar data",
    restore=(
        "set -eu\n"
        "if [ -e /var/lib/synth/data.iac-previous ]; then echo 'unsettled restore' >&2; exit 1; fi\n"
        "rm -rf /var/lib/synth/data.iac-restore\n"
        "mkdir -m 0700 /var/lib/synth/data.iac-restore\n"
        "tar -C /var/lib/synth/data.iac-restore -xpf /var/lib/synth-backup.tar\n"
        "mv /var/lib/synth/data /var/lib/synth/data.iac-previous\n"
        "mv /var/lib/synth/data.iac-restore/data /var/lib/synth/data\n"
        "rm -rf /var/lib/synth/data.iac-restore\n"
    ),
    settle="rm -rf /var/lib/synth/data.iac-previous",
    timeout=60,
)


def desired() -> deploy.Desired:
    return deploy.Desired(target=TARGET, root=ROOT, services=("synth",), config=CONFIG, probe=PROBE, retain=3, backup=BACKUP, restart=RESTART)


def plan(descriptor, transport: Transport, run: str | None = None) -> lifecycle.Plan:
    return lifecycle.Plan(
        target=TARGET, descriptor=descriptor, root=ROOT, run=run or lifecycle.new_run(),
        observed=lifecycle.observe(HOST, transport, ROOT, CONFIG),
        services=("synth",), config=CONFIG, probe=PROBE, retain=3, restart=RESTART,
    )


def run_deploy(descriptor, archive, state: Path, emit=None, transport: Transport | None = None):
    transport = transport or Transport({})
    lifecycle.settle(HOST, transport, desired(), state)
    return lifecycle.deploy(HOST, transport, plan(descriptor, transport), archive, state, emit=emit)


def start() -> None:
    docker("rm", "-f", CONTAINER, check=False)
    docker("run", "-d", "--init", "--name", CONTAINER, IMAGE, "sleep", "100000")
    target("apk add --no-cache openrc >/dev/null && mkdir -p /run/openrc && touch /run/openrc/softlevel && openrc sysinit >/dev/null 2>&1 || true")


def main() -> None:
    if sys.argv[1:2] == ["--held-deploy"]:
        held_deploy(Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
        return
    with tempfile.TemporaryDirectory(dir=Path.cwd() / ".work") as directory:
        work = Path(directory)
        state = work / "state"
        try:
            start()
            drill(work, state)
        finally:
            docker("rm", "-f", CONTAINER, check=False)
    print("DRILL done: every disposable-target check passed")


def drill(work: Path, state: Path) -> None:
    emitted: list[tuple[str, str, str]] = []

    def emit(marker: lifecycle.Marker) -> None:
        emitted.append((marker.id, marker.version, marker.message))

    a = build(work, "a" * 12)
    b = build(work, "b" * 12)
    stale = build(work, "c" * 12, reports="b" * 12)

    check("first-deploy", run_deploy(*a, state, emit).result, "deployed")
    check("first-health", json.loads(target("cat /run/synth.health"))["release"], "a" * 12)

    target("rm -f /tmp/missing; (while [ ! -e /tmp/stop ]; do readlink /opt/synth/current >/dev/null || echo x >> /tmp/missing; done) >/dev/null 2>&1 &")
    upgrade = run_deploy(*b, state, emit)
    target("touch /tmp/stop; sleep 1")
    check("upgrade", upgrade.result, "deployed", upgrade.errors)
    check("switch-never-missing", target("cat /tmp/missing 2>/dev/null | wc -l").strip(), "0")
    check("current-is-b", target("readlink /opt/synth/current").strip(), "releases/" + "b" * 12)

    rejected = run_deploy(*stale, state, emit)
    check("stale-process-rolls-back", rejected.result, "rolled-back")
    check("stale-reason", any("not release " + "c" * 12 in error for error in rejected.errors), True)
    check("current-after-stale", target("readlink /opt/synth/current").strip(), "releases/" + "b" * 12)

    moment = datetime.now(timezone.utc)
    runs = [lifecycle.new_run(moment), lifecycle.new_run(moment)]
    results: list[str] = [""] * 2
    failures: list[BaseException] = []
    gate = threading.Barrier(2)

    def controller(index: int) -> None:
        transport = Transport({})
        observed = lifecycle.observe(HOST, transport, ROOT, CONFIG)
        gate.wait()
        own = work / f"controller-{index}"
        try:
            results[index] = lifecycle.deploy(
                HOST, transport, replace(plan(a[0], transport, runs[index]), observed=observed), a[1], own
            ).result
        except BaseException as error:
            failures.append(error)

    threads = [threading.Thread(target=controller, args=(index,)) for index in range(2)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    check("controllers-raised-nothing", failures, [])
    check("same-second-runs-differ", runs[0] != runs[1] and runs[0][:22] == runs[1][:22], True)
    check("one-controller-wins", sorted(results), ["deployed", "failed"])
    check("lock-released", target("test -e /opt/synth/deploy/lock && echo held || echo free").strip(), "free")

    rollback = lifecycle.rollback(
        HOST, Transport({}), desired(), state, run=lifecycle.new_run(),
        observed=lifecycle.observe(HOST, Transport({}), ROOT, CONFIG), release="b" * 12, emit=emit,
    )
    check("rollback-to-b", rollback.result, "rolled-back")
    target("printf tampered > /opt/synth/releases/" + "a" * 12 + "/VERSION")
    refused = lifecycle.rollback(
        HOST, Transport({}), desired(), state, run=lifecycle.new_run(),
        observed=lifecycle.observe(HOST, Transport({}), ROOT, CONFIG), release="a" * 12, emit=emit,
    )
    check("tampered-rollback-refused", refused.result, "failed")
    check("current-after-refusal", target("readlink /opt/synth/current").strip(), "releases/" + "b" * 12)

    crashing = CrashingTransport("rc-update add")
    try:
        run_deploy(*a, state, emit, transport=crashing)
    except Crash:
        pass
    check("crash-left-lock", target("cat /opt/synth/deploy/lock/run").strip() != "", True)
    check("crash-left-a-linked", target("readlink /opt/synth/current").strip(), "releases/" + "a" * 12)
    settled = run_deploy(*b, state, emit)
    check("next-run-settles-and-no-ops", settled.result, "no-op")
    check("current-after-settle", target("readlink /opt/synth/current").strip(), "releases/" + "b" * 12)
    check("lock-free-after-settle", target("test -e /opt/synth/deploy/lock && echo held || echo free").strip(), "free")

    target("mkdir -p /var/lib/synth/data && head -c 65536 /dev/urandom > /var/lib/synth/data/blob && printf v1 > /var/lib/synth/data/version")
    seeded = target("sha256sum /var/lib/synth/data/blob | cut -d' ' -f1").strip()
    saved = lifecycle.backup(
        HOST, Transport({}), desired(), state, run=lifecycle.new_run(), observed=lifecycle.observe(HOST, Transport({}), ROOT, CONFIG)
    )
    check("backup-copy-matches-target", saved.digest, target("sha256sum < /var/lib/synth-backup.tar | cut -d' ' -f1").strip())
    check("backup-release", saved.release, "b" * 12)
    target("rm -rf /var/lib/synth/data /var/lib/synth-backup.tar && mkdir -p /var/lib/synth/data && printf lost > /var/lib/synth/data/version")
    restored = lifecycle.restore(
        HOST, Transport({}), desired(), state, run=lifecycle.new_run(),
        observed=lifecycle.observe(HOST, Transport({}), ROOT, CONFIG), digest=saved.digest,
    )
    check("restore-under-release", restored, "b" * 12)
    check("restored-version", target("cat /var/lib/synth/data/version").strip(), "v1")
    check("restored-binary-blob", target("sha256sum /var/lib/synth/data/blob | cut -d' ' -f1").strip(), seeded)
    check("backup-file-private", target("stat -c %a /var/lib/synth-backup.tar").strip(), "600")
    check("settled-previous-removed", target("test -e /var/lib/synth/data.iac-previous && echo kept || echo gone").strip(), "gone")
    target("mkdir /var/lib/synth/data.iac-previous && printf kept > /var/lib/synth/data.iac-previous/version")
    try:
        lifecycle.restore(
            HOST, Transport({}), desired(), state, run=lifecycle.new_run(),
            observed=lifecycle.observe(HOST, Transport({}), ROOT, CONFIG), digest=saved.digest,
        )
        refused = "restored"
    except lifecycle.LifecycleError as error:
        refused = "refused" if "unsettled restore" in str(error) else str(error)
    check("unsettled-restore-refused", refused, "refused")
    check("unsettled-previous-kept", target("cat /var/lib/synth/data.iac-previous/version").strip(), "kept")
    check("live-data-kept", target("cat /var/lib/synth/data/version").strip(), "v1")
    target("rm -rf /var/lib/synth/data.iac-previous")
    check("lock-free-after-restore", target("test -e /opt/synth/deploy/lock && echo held || echo free").strip(), "free")

    gate = work / "release-held-deploy"
    held = subprocess.Popen(
        [sys.executable, "-m", "tests.drills.life_native", "--held-deploy", str(state), str(a[0].descriptor_path), str(gate)],
        stdout=subprocess.PIPE, text=True,
    )
    try:
        check("held-deploy-paused", held.stdout.readline().strip(), "holding")
        try:
            lifecycle.settle(HOST, Transport({}), desired(), state)
            raced = "settled"
        except lifecycle.LifecycleError as error:
            raced = "refused" if "still active in another iac process" in str(error) else str(error)
        check("second-process-refuses-active-run", raced, "refused")
        check("active-run-kept-its-lock", target("cat /opt/synth/deploy/lock/run").strip() != "", True)
    finally:
        gate.touch()
        finished = held.stdout.read().strip()
        held.wait()
        held.stdout.close()
    check("held-deploy-completes", finished, "deployed")
    check("current-after-held-deploy", target("readlink /opt/synth/current").strip(), "releases/" + "a" * 12)

    fresh_controller(work, state, b)
    host_preparation()

    check("declared-restart-ran", target("wc -l < /run/synth.restarts").strip() != "0", True)
    ids = [ident.rsplit(":", 1)[1] for ident, _, _ in emitted]
    check("markers-unique", len(ids), len(set(ids)))
    check("markers-in-order", [version for _, version, _ in emitted][:3], ["a" * 12, "b" * 12, "b" * 12])


def host_preparation() -> None:
    """Exercise the declared account and secret checks against real BusyBox tools."""
    account = deploy.Account(name="synthsvc", home="/var/lib/synthsvc")
    secret = deploy.SecretFile(path="/etc/synthsvc/token.env", owner="root:synthsvc", mode="0640")
    check(
        "prepare-reports-missing",
        lifecycle.prepare(HOST, Transport({}), account, (secret,), apply=False),
        [
            "group synthsvc is missing",
            "account synthsvc is missing",
            "directory /etc/synthsvc is missing",
            "secret /etc/synthsvc/token.env is missing; provide it as root:synthsvc 0640",
        ],
    )
    check(
        "prepare-creates-account-and-directory",
        lifecycle.prepare(HOST, Transport({}), account, (secret,), apply=True),
        ["secret /etc/synthsvc/token.env is missing; provide it as root:synthsvc 0640"],
    )
    check("account-entry", target("getent passwd synthsvc | cut -d: -f6,7").strip(), "/var/lib/synthsvc:/sbin/nologin")
    check("secret-directory", target("stat -c '%U:%G %a' /etc/synthsvc").strip(), "root:synthsvc 750")
    target("printf 'TOKEN=x\\n' > /etc/synthsvc/token.env && chmod 0644 /etc/synthsvc/token.env")
    check(
        "prepare-reports-loose-secret",
        lifecycle.prepare(HOST, Transport({}), account, (secret,), apply=True),
        ["secret /etc/synthsvc/token.env is root:root 644, not root:synthsvc 0640"],
    )
    target("chown root:synthsvc /etc/synthsvc/token.env && chmod 0640 /etc/synthsvc/token.env")
    check("prepare-complete", lifecycle.prepare(HOST, Transport({}), account, (secret,), apply=False), [])


def fresh_controller(work: Path, state: Path, b) -> None:
    """Recover from a state directory that has never seen this target, as a new controller would."""
    fresh = work / "fresh-controller"
    store = lifecycle.attach(lifecycle.Store(fresh, TARGET.label), HOST, Transport({}), ROOT, push=False)
    check("fresh-sees-activations", len(store.activations()) > 0, True)
    check("fresh-sees-release-records", "a" * 12 in store.recorded_releases() and "b" * 12 in store.recorded_releases(), True)
    check("fresh-rollback-target", lifecycle.previous_release(store, "a" * 12), "b" * 12)

    fetched = lifecycle.fetch_artifact(HOST, Transport({}), ROOT, "b" * 12, work / "fetched")
    imported = operate.import_artifact(fresh.parent / "fresh-store", fetched)
    check("fetched-archive-digest", imported.archive_sha256, b[0].archive_sha256)
    check(
        "fetched-descriptor-bytes",
        imported.descriptor_path.read_bytes() == b[0].descriptor_path.read_bytes(),
        True,
    )

    crashing = CrashingTransport("rc-update add")
    try:
        run_deploy(*b, state, transport=crashing)
    except Crash:
        pass
    run = target("cat /opt/synth/deploy/lock/run").strip()
    target("printf 'lost-controller\\n/nowhere/runs/%s.lock' " + run + " > /opt/synth/deploy/lock/owner")
    try:
        lifecycle.settle(HOST, Transport({}), desired(), fresh)
        refused = "settled"
    except lifecycle.LifecycleError as error:
        refused = "refused" if "belongs to controller lost-controller" in str(error) else str(error)
    check("fresh-refuses-unproven-run", refused, "refused")
    check("fresh-takeover-settles", lifecycle.settle(HOST, Transport({}), desired(), fresh, takeover=run), "rolled-back")
    check("current-after-takeover", target("readlink /opt/synth/current").strip(), "releases/" + "a" * 12)
    check("lock-free-after-takeover", target("test -e /opt/synth/deploy/lock && echo held || echo free").strip(), "free")

    rolled = lifecycle.rollback(
        HOST, Transport({}), desired(), fresh, run=lifecycle.new_run(),
        observed=lifecycle.observe(HOST, Transport({}), ROOT, CONFIG),
    )
    check("fresh-rollback", rolled.result, "rolled-back", rolled.errors)
    check("current-after-fresh-rollback", target("readlink /opt/synth/current").strip(), "releases/" + "b" * 12)
    original = lifecycle.attach(lifecycle.Store(state, TARGET.label), HOST, Transport({}), ROOT, push=False)
    check("original-adopts-fresh-runs", original.activations()[-1]["id"], rolled.run)


if __name__ == "__main__":
    sys.exit(main())
