import hashlib
import io
import json
import re
import shlex
import socket
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tools.iac import deploy, lifecycle
from tools.iac.inventory import Host, Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
REVISION = "d" * 40
RELEASE = "d" * 12
RELEASE2 = "e" * 12
DIGEST = "b" * 64


def file_entry(path="tansu", mode="0755", digest=DIGEST, nbytes=8):
    return {"path": path, "mode": mode, "sha256": digest, "bytes": nbytes}


def link_entry(path, target):
    return {"path": path, "link": target}


def tree_digest(entries):
    files = []
    for entry in entries:
        if "link" in entry:
            encoded = entry["link"].encode()
            files.append(
                deploy.DescriptorFile(
                    path=entry["path"], mode="0777",
                    sha256=hashlib.sha256(encoded).hexdigest(),
                    bytes=len(encoded), link=entry["link"],
                )
            )
        else:
            files.append(
                deploy.DescriptorFile(
                    path=entry["path"], mode=entry["mode"],
                    sha256=entry["sha256"], bytes=entry["bytes"],
                )
            )
    return deploy.tree_sha256(tuple(files))


def build_archive(directory, files):
    path = Path(directory) / "release.tar.gz"
    with tarfile.open(path, "w:gz") as archive:
        for item in files:
            if isinstance(item, dict):
                if "link" in item:
                    info = tarfile.TarInfo(item["path"])
                    info.type = tarfile.SYMTYPE
                    info.linkname = item["link"]
                    archive.addfile(info)
                    continue
                name = item["path"]
            else:
                name = item
            info = tarfile.TarInfo(name)
            info.size = 8
            info.mode = 0o755
            archive.addfile(info, io.BytesIO(b"x" * 8))
    raw = path.read_bytes()
    return path, hashlib.sha256(raw).hexdigest(), len(raw)


def descriptor_document(release, archive_digest, archive_bytes, files):
    return {
        "schema": 2,
        "workload": "tansu",
        "environment": "disposable",
        "kind": "native",
        "source_revision": release + "a" * 28,
        "release": release,
        "archive": {"path": "release.tar.gz", "sha256": archive_digest, "bytes": archive_bytes},
        "tree_sha256": tree_digest(files),
        "files": files,
        "entry": {"executable": "tansu"},
        "values": {"vars": {"PORT": "8080"}, "secrets": ["DEPOT_TOKEN"]},
        "built_at": "2026-12-12T00:00:00Z",
    }


class Crash(BaseException):
    pass


class FakeTarget:
    def __init__(self, descriptor_files):
        self.healthy = None
        self.descriptor_files = descriptor_files
        self.current = None
        self.releases = {}
        self.configs = {}
        self.blobs = {}
        self.restarts = []
        self.lock = None
        self.owner: str | None = None
        self.state_files: dict[str, str] = {}
        self.groups: set[str] = set()
        self.accounts: set[str] = set()
        self.secret_files: dict[str, str] = {}
        self.probe_output = "ok release\n"
        self.probe_down = False
        self.slow_probes = 0
        self.private: set[str] = set()
        self.fail_restart = set()
        self.order: list[str] = []
        self.file_text: dict[str, tuple[str, str]] = {}
        self.tree_links: dict[str, str] = {}
        self.release_links: dict[str, dict[str, str]] = {}
        self.release_extractions: list[str] = []
        self.calls = []
        self.timeouts: list[tuple[str, int]] = []
        self.fail_put: set[str] = set()
        self.crash_on: str | None = None
        self.dead = False
        self.reported: str | None = None

    def file_map(self):
        return {entry["path"]: entry for entry in self.descriptor_files}


class FakeTransport(Transport):
    def __init__(self, target, probe_output=None):
        super().__init__({})
        self.target = target
        if probe_output is not None:
            target.probe_output = probe_output

    def run(self, host, script, *, timeout=120, stdin=None):
        if self.target.dead:
            raise Crash()
        if self.target.crash_on is not None and self.target.crash_on in script:
            self.target.dead = True
            raise Crash()
        if "getent " in script or "stat -c '%U:%G %a'" in script:
            self.target.calls.append(script)
            return CommandResult(stdout=self.prepare_script(script), stderr="")
        if "/deploy/state" in script:
            if not script.startswith("set -eu\nrm -rf "):
                return CommandResult(stdout=self.state_script(script, stdin), stderr="")
            self.state_script(script, stdin)
        self.target.calls.append(script)
        self.target.timeouts.append((script, timeout))
        return CommandResult(stdout=self.handle(host, script), stderr="")

    def prepare_script(self, script):
        target, problems = self.target, []
        for name in re.findall(r"getent group (\S+)", script):
            if name not in target.groups:
                if f"addgroup -S {name}" in script:
                    target.groups.add(name)
                else:
                    problems.append(f"group {name} is missing")
        for name in re.findall(r"getent passwd (\S+)", script):
            if name not in target.accounts:
                if "adduser -S" in script:
                    target.accounts.add(name)
                else:
                    problems.append(f"account {name} is missing")
        for path, owner, mode in re.findall(r"echo 'secret (\S+) is missing; provide it as (\S+) (\S+)'", script):
            found = target.secret_files.get(path)
            if found is None:
                problems.append(f"secret {path} is missing")
            elif found != f"{owner} {int(mode, 8):o}":
                problems.append(f"secret {path} is {found}, not {owner} {mode}")
        return "\n".join(problems)

    def state_script(self, script, stdin):
        files = self.target.state_files
        if "cat > " in script and stdin is not None:
            path = script.split("cat > ")[1].split()[0].removesuffix(".new")
            files[path] = stdin
            return ""
        if "for f in journal.json" in script:
            directory = script.split("cd ")[1].split()[0]
            lines = []
            for path, text in sorted(files.items()):
                name = path.removeprefix(directory + "/")
                if path.startswith(directory + "/") and (name in ("journal.json", "activations.json") or (name.startswith("releases/") and name.endswith(".json"))):
                    lines.append(f"{name} {text.rstrip()}")
            return "\n".join(lines) + ("\n" if lines else "")
        if "sha256sum < " in script and "artifact.json" in script:
            path = script.split("sha256sum < ")[1].split()[0]
            kept = files.get(path)
            if kept is None:
                return "missing"
            return hashlib.sha256(kept if isinstance(kept, bytes) else kept.encode()).hexdigest() + "\n"
        if script.startswith("set -eu\nmv -f "):
            source, destination = shlex.split(script.split("mv -f ", 1)[1])
            files[destination] = files.pop(source)
            return ""
        if "cp " in script and "mkdir -p" in script:
            source, destination = shlex.split(script.split("cp ")[1].split(" ||")[0])
            files[destination.removesuffix(".new")] = self.target.blobs.get(source, b"")
            return ""
        if script.startswith("set -eu\nrm -rf "):
            for path in shlex.split(script.split("rm -rf ", 1)[1]):
                for known in list(files):
                    if known == path or known.startswith(path + "/"):
                        del files[known]
        return ""

    def upload(self, host, source, destination, *, timeout=120):
        if "/deploy/state/" in destination:
            self.target.state_files[destination] = source.read_bytes()
            return CommandResult(stdout="", stderr="")
        self.target.calls.append(f"upload {destination}")
        self.target.blobs[destination] = getattr(self.target, "upload_override", None) or source.read_bytes()
        return CommandResult(stdout="", stderr="")

    def download(self, host, source, destination, *, timeout=120):
        self.target.calls.append(f"download {source}")
        if source in self.target.state_files:
            kept = self.target.state_files[source]
            destination.write_bytes(kept if isinstance(kept, bytes) else kept.encode())
            return
        if source not in self.target.blobs:
            raise TransportError(host.id, "command exited 1: no such file")
        destination.write_bytes(getattr(self.target, "download_override", None) or self.target.blobs[source])

    def handle(self, host, script):
        target = self.target
        fail = TransportError(host.id, "injected network loss")
        if getattr(target, "blackout", False):
            raise fail
        if "deploy/lock" in script and "rmdir" in script:
            if target.lock is not None and f"'{target.lock}'" in script:
                target.lock = None
            return ""
        if "mkdir" in script and "deploy/lock" in script:
            run = script.split("printf '%s' '")[1].split("'")[0]
            owner = shlex.split(script.split("lock/run\n  printf '%s' ")[1].split(" > ")[0])[0]
            if target.lock is not None and target.lock != run:
                return "held\n"
            if target.lock == run:
                return "resumed\n" + (target.owner or "")
            target.lock, target.owner = run, owner
            return "locked\n"
        if "deploy/lock/owner" in script and script.startswith("set -eu\nprintf "):
            target.owner = shlex.split(script.split("printf '%s' ")[1].split(" > ")[0])[0]
            return ""
        if "readlink" in script and "current" in script:
            link = "missing\n" if target.current is None else f"releases/{target.current}\n"
            if "for path in" not in script:
                return link
            lines = [link.rstrip("\n")]
            for chunk in script.split("for path in", 1)[1].split(";")[0].split():
                lines.append(f"{target.configs.get(chunk, 'missing')} {chunk}")
            return "\n".join(lines) + "\n"
        if "releases/order" in script and "grep -v" in script:
            release = script.split('grep -v "^')[1].split('$"')[0]
            target.order = [entry for entry in target.order if entry != release] + [release]
            return ""
        if "releases/order" in script and script.strip().startswith("set -eu\ncat "):
            return "\n".join(target.order) + "\n" if target.order else ""
        if "for path in" in script:
            lines = []
            for chunk in script.split("for path in", 1)[1].split(";")[0].split():
                digest = target.configs.get(chunk, "missing")
                lines.append(f"{digest} {chunk}")
            return "\n".join(lines) + "\n"
        if "while read -r kind a b c" in script:
            tree = script.split("target=")[1].split('/"')[0]
            manifest = script.split("done < ")[1].split()[0]
            if tree.endswith("/tree"):
                available = target.file_map()
                links = target.tree_links
            else:
                release = tree.split("/releases/")[1]
                stored = target.releases.get(release, [])
                available = {entry["path"]: entry for entry in stored}
                links = target.release_links.get(release, {})
            problems = []
            for line in target.blobs[manifest].decode().splitlines():
                if line.startswith("l "):
                    _, want, path = line.split(" ", 2)
                    if links.get(path) != want:
                        problems.append(f"link {path}")
                    continue
                mode, nbytes, digest, path = line.split(" ", 3)
                entry = available.get(path)
                if entry is None:
                    problems.append(f"absent {path}")
                elif entry["sha256"] != digest:
                    problems.append(f"digest {path}")
            if problems:
                raise TransportError(host.id, "command exited 4: " + "; ".join(problems))
            return "verified\n"
        if "sha256sum <" in script:
            path = script.split("sha256sum <")[1].split()[0].strip("'")
            blob = target.blobs.get(path)
            if blob is not None:
                return hashlib.sha256(blob).hexdigest() + "\n"
            return (target.configs.get(path, "missing")) + "\n"
        if "wc -c <" in script:
            path = script.split("wc -c <")[1].split()[0]
            return f"{len(target.blobs[path])}\n"
        if "tar -xzf" in script:
            if "/releases/" in script:
                release = script.split("/releases/")[1].split()[0]
                target.releases[release] = list(target.file_map().values())
                target.release_links[release] = dict(target.tree_links)
                target.release_extractions.append(release)
            return ""
        if "if [ -d " in script and "releases" in script:
            release = script.split("releases/")[1].split("]")[0].strip()
            return "present\n" if release in target.releases else "absent\n"
        if ".new" in script and "mv -f" in script and "chmod" in script:
            moved = script.split("mv -f ")[1].split()
            staged, path = moved[0], moved[1]
            if path in target.fail_put:
                raise TransportError(host.id, f"command exited 1: cannot write {path}")
            assert staged == f"{path}.new", script
            mode = script.split("chmod ")[1].split()[0]
            target.configs[path] = hashlib.sha256(target.blobs[staged]).hexdigest()
            target.file_text[path] = (mode, target.blobs[staged].decode())
            return ""
        if "stat -L -c %a" in script and "if [ -f " in script:
            path = script.split("if [ -f ")[1].split(" ]")[0]
            if path in target.file_text:
                mode, text = target.file_text[path]
                return f"{mode}\n{text}"
            return "missing"
        if script.startswith("set -eu\nrm -f ") and "releases/" not in script:
            path = script.split("rm -f ")[1].split()[0]
            target.configs.pop(path, None)
            target.file_text.pop(path, None)
            return ""
        if "then rm -f" in script and "/current; fi" in script:
            target.current = None
            return ""
        if "ln -s releases/" in script:
            release = script.split("ln -s releases/")[1].split()[0]
            target.current = release
            return ""
        if "ls -1" in script and "releases" in script:
            return "\n".join(reversed(list(target.releases))) + "\n"
        if script.startswith("set -eu\nrm -rf ") and "releases/" in script:
            release = script.split("releases/")[1].split()[0]
            target.releases.pop(release, None)
            return ""
        if script.startswith("set -eu\nrm -rf "):
            return ""
        if script.startswith("set -eu\nmkdir -p "):
            return ""
        if "rc-update add " in script:
            target.restarts.append("enable:" + script.split("rc-update add ")[1].split()[0])
            return ""
        if script.startswith("set -eu\nchmod 600 "):
            target.private.add(shlex.split(script.split("chmod 600 ", 1)[1])[0])
            return ""
        if script.startswith("set -eu\nmv -f "):
            source, destination = shlex.split(script.split("mv -f ", 1)[1])
            if source in target.private:
                target.private.add(destination)
            target.blobs[destination] = target.blobs.pop(source)
            target.restarts.append("moved")
            return ""
        if script.startswith("rm -f ") and ".iac-" in script:
            target.blobs.pop(shlex.split(script)[2], None)
            return ""
        if script.startswith("umask 077\n"):
            _, command, chmod = script.rstrip("\n").split("\n")
            if command == "export-fails":
                raise TransportError(host.id, "command exited 1: disk full")
            target.blobs["/var/lib/synth/auth.db"] = b"export-bytes"
            target.private.add(shlex.split(chmod)[2])
            return "backup ok\n"
        if script == "settle-auth":
            target.restarts.append("settled")
            return ""
        if script == "import-auth":
            target.restored = target.blobs["/var/lib/synth/auth.db"]
            return "restore ok\n"
        if script.startswith("set -eu\nsite-restart "):
            service = shlex.split(script.split("site-restart ", 1)[1])[0]
            if service in target.fail_restart:
                raise TransportError(host.id, f"command exited 1: {service} failed to start")
            target.restarts.append("site:" + service)
            target.probe_down = False
            return ""
        if "rc-service " in script and script.rstrip().endswith(" stop"):
            target.restarts.append("stop:" + script.split("rc-service ")[1].split()[0])
            return ""
        if "rc-service " in script and script.rstrip().endswith(" start"):
            target.restarts.append("start:" + script.split("rc-service ")[1].split()[0])
            target.probe_down = False
            return ""
        if "rc-service " in script and "restart" in script:
            service = script.split("rc-service ")[1].split()[0]
            if service in target.fail_restart:
                raise TransportError(host.id, f"command exited 1: {service} failed to start")
            target.restarts.append(service)
            target.probe_down = False
            return ""
        if script.startswith("probe-release"):
            if target.probe_down or (target.healthy is not None and target.current != target.healthy):
                raise TransportError(host.id, "command exited 1: probe refused")
            reported = target.reported or target.current
            return json.dumps({"ok": True, "release": reported}, separators=(",", ":")) + "\n"
        if script == "probe-service":
            if target.slow_probes:
                target.slow_probes -= 1
                raise TransportError(host.id, "command exited 56: connection reset")
            if target.probe_output is None or target.probe_down:
                raise TransportError(host.id, "command exited 1: probe refused")
            if target.healthy is not None and target.current != target.healthy:
                raise TransportError(host.id, "command exited 1: probe refused")
            return target.probe_output
        raise TransportError(host.id, f"unexpected script: {script[:80]!r}")


BACKUP = deploy.Backup(path="/var/lib/synth/auth.db", export="export-auth", restore="import-auth", timeout=5, settle="settle-auth")


SITE_RESTART = deploy.Restart(command="site-restart {service}", timeout=900)


def make_plan(release, run, descriptor, retain=2, probe=None, restart=None, restart_on_release=True):
    inventory = Inventory.load(ROOT)
    target = deploy.resolve_target("tansu", "disposable", "lisa", True, inventory)
    return lifecycle.Plan(
        target=target,
        descriptor=descriptor,
        root="/opt/synth",
        run=run,
        observed=lifecycle.Observed(current=None, configs=()),
        services=("synth",),
        config=(deploy.ConfigFile(path="/etc/synth.env", content="PORT=8080\n"),),
        probe=probe or deploy.Probe(command="probe-service", expect="ok", timeout=5),
        retain=retain,
        restart=restart,
        restart_on_release=restart_on_release,
    )


RELEASE_PROBE = deploy.Probe(command="probe-release {release}", expect='"ok":true', timeout=5, release_field="release")


def observed(target, config):
    return lifecycle.Observed(
        current=target.current,
        configs=tuple(sorted((entry.path, target.configs.get(entry.path, "missing")) for entry in config)),
    )


def desired_of(plan):
    return deploy.Desired(
        target=plan.target,
        root=plan.root,
        services=plan.services,
        config=plan.config,
        probe=plan.probe,
        retain=plan.retain,
        restart=plan.restart,
        restart_on_release=plan.restart_on_release,
    )


class LifecycleTest(unittest.TestCase):
    def setUp(self):
        self.work = self.enterContext(tempfile.TemporaryDirectory())
        self.state = Path(self.work) / "state"
        self.host = Host(
            id="proof", kind="external", managed=True, transport="local", init="openrc",
            elevate="none", tailnet=None, placement=None, provisioner_profile="server",
            provisioner_revision="d" * 40, ssh=None, ssh_config=None, ssh_host=None,
            port=None, key_reference=None, known_hosts_reference=None,
            host_key_alias=None, runner=None, jump=None,
        )

    def fixture(self, release=RELEASE, files=None):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        if files is None:
            files = [file_entry()]
        archive, digest, size = build_archive(directory, files)
        document = descriptor_document(release, digest, size, files)
        path = Path(directory) / "descriptor.json"
        path.write_text(json.dumps(document))
        descriptor = deploy.load_descriptor(path)
        return descriptor, archive

    def link_fixture(self, release=RELEASE, links=None):
        files = [file_entry()]
        if links is None:
            links = {"current-bin": "tansu"}
        files.extend(link_entry(path, target) for path, target in links.items())
        return self.fixture(release, files)

    def deploy(self, transport, plan, archive, emit=None, state=None):
        if lifecycle.RUN.fullmatch(plan.run):
            lifecycle.settle(self.host, transport, desired_of(plan), state or self.state)
        bound = replace(plan, observed=observed(transport.target, plan.config))
        return lifecycle.deploy(self.host, transport, bound, archive, state or self.state, emit=emit)

    def rollback(self, transport, plan, release=None, run="run-rb", emit=None):
        return lifecycle.rollback(
            self.host, transport, desired_of(plan), self.state, run=run,
            observed=observed(transport.target, plan.config), release=release, emit=emit,
        )

    def deployed(self, transport, release, run, **options):
        descriptor, archive = self.fixture(release)
        receipt = self.deploy(transport, make_plan(release, run, descriptor, **options), archive)
        self.assertEqual(receipt.result, "deployed", receipt.errors)
        return descriptor, archive

    def test_target_substitution_fails_before_contact(self):
        descriptor, archive = self.fixture()
        inventory = Inventory.load(ROOT)
        other = deploy.resolve_target("stats", "disposable", "lisa", True, inventory)
        plan = replace(make_plan(RELEASE, "run-1", descriptor), target=other)
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = self.deploy(transport, plan, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("does not match", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_tampered_archive_fails_before_contact(self):
        descriptor, archive = self.fixture()
        archive.write_bytes(b"tampered")
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("verification", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_unsafe_run_identity_fails_before_contact(self):
        descriptor, archive = self.fixture()
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = self.deploy(transport, make_plan(RELEASE, "run'; rm -rf /", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("safe run identity", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_container_kind_needs_a_backend(self):
        descriptor, archive = self.fixture()
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = self.deploy(transport, make_plan(RELEASE, "run-1", replace(descriptor, kind="container")), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("container backend", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_unsafe_root_is_refused(self):
        descriptor, archive = self.fixture()
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = self.deploy(transport, replace(make_plan(RELEASE, "run-1", descriptor), root="/"), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("root", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_config_inside_the_release_root_is_refused(self):
        descriptor, archive = self.fixture()
        bad = replace(
            make_plan(RELEASE, "run-1", descriptor),
            config=(deploy.ConfigFile(path="/opt/synth/releases/x", content="y"),),
        )
        transport = FakeTransport(FakeTarget([file_entry()]))
        receipt = self.deploy(transport, bad, archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("release root", receipt.errors[0])
        self.assertEqual(transport.target.calls, [])

    def test_changed_observation_fails_before_any_mutation(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        plan = replace(
            make_plan(RELEASE, "run-1", descriptor),
            observed=lifecycle.Observed(current=RELEASE2, configs=(("/etc/synth.env", "missing"),)),
        )
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("observed state changed", receipt.errors[0])
        self.assertIsNone(target.current)
        self.assertEqual(target.configs, {})
        self.assertFalse(any("upload" in call for call in target.calls))
        self.assertIsNone(target.lock)

    def test_run_identities_are_unique_within_one_instant(self):
        moment = datetime(2026, 12, 12, 0, 0, 0, tzinfo=timezone.utc)
        runs = {lifecycle.new_run(moment) for _ in range(500)}
        self.assertEqual(len(runs), 500)
        for run in runs:
            self.assertRegex(run, r"^20261212T000000000000Z-[0-9a-f]{8}$")
            self.assertRegex(run, lifecycle.RUN)

    def test_concurrent_controllers_in_the_same_second_are_excluded(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        moment = datetime.now(timezone.utc)
        first, second = lifecycle.new_run(moment), lifecycle.new_run(moment)
        target.lock = first
        other = Path(self.work) / "other-controller"
        receipt = self.deploy(transport, make_plan(RELEASE, second, descriptor), archive, state=other)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("held by another run", receipt.errors[0])
        self.assertEqual(target.lock, first)
        self.assertIsNone(target.current)

    def test_lock_contention_fails(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.lock = "other-run"
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("held by another run", receipt.errors[0])

    def test_first_deploy_and_no_op(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        emitted = []
        plan = make_plan(RELEASE, "run-1", descriptor)
        receipt = self.deploy(transport, plan, archive, emit=lambda m: emitted.append((m.id, m.version)))
        self.assertEqual(receipt.result, "deployed")
        self.assertIsNone(receipt.previous)
        self.assertEqual(receipt.restarted, ("synth",))
        self.assertEqual(receipt.marker, "recorded")
        self.assertEqual(target.current, RELEASE)
        self.assertIsNone(target.lock)
        again = self.deploy(transport, replace(plan, run="run-2"), archive, emit=lambda m: emitted.append((m.id, m.version)))
        self.assertEqual(again.result, "no-op")
        self.assertEqual(again.restarted, ())
        self.assertIsNone(again.marker)
        self.assertEqual(emitted, [("disposable:lisa:run-1", RELEASE)])

    def test_the_release_switch_is_atomic(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        self.deployed(transport, RELEASE2, "run-2")
        switches = [call for call in target.calls if "ln -s releases/" in call]
        self.assertEqual(len(switches), 2)
        for script in switches:
            self.assertIn("mv -T /opt/synth/current.", script)
            self.assertNotIn("rm -f /opt/synth/current\n", script)

    def test_no_op_new_run_does_not_rewrite_the_release(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.deployed(transport, RELEASE, "run-1")
        again = self.deploy(transport, make_plan(RELEASE, "run-2", descriptor), archive)
        self.assertEqual(again.result, "no-op")
        self.assertEqual(target.release_extractions, [RELEASE])

    def test_stale_release_bytes_are_reinstalled(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.deployed(transport, RELEASE, "run-1")
        target.releases[RELEASE] = [file_entry(digest="c" * 64)]
        again = self.deploy(transport, make_plan(RELEASE, "run-2", descriptor), archive)
        self.assertEqual(again.result, "deployed")
        self.assertEqual(target.release_extractions, [RELEASE, RELEASE])

    def test_redeploying_a_release_id_with_different_bytes_is_refused(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        store = lifecycle.Store(self.state, "tansu:disposable@lisa")
        recorded = store.release(RELEASE)
        changed = [file_entry(digest="c" * 64)]
        descriptor, archive = self.fixture(RELEASE, files=changed)
        target.descriptor_files = changed
        calls = len(target.calls)
        receipt = self.deploy(transport, make_plan(RELEASE, "run-2", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("new revision" in error for error in receipt.errors), receipt.errors)
        self.assertEqual(target.release_extractions, [RELEASE])
        self.assertEqual(target.releases[RELEASE], [file_entry()])
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(store.release(RELEASE), recorded)
        self.assertFalse(any("rm -rf /opt/synth/releases/" in call for call in target.calls[calls:]))
        self.assertFalse(any(call.startswith("upload") for call in target.calls[calls:]))
        self.assertIsNone(target.lock)

    def test_upgrade_rolls_back_on_failed_health(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.healthy = RELEASE
        upgraded = deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n")
        receipt = self.deploy(transport, replace(make_plan(RELEASE2, "run-2", descriptor2), config=(upgraded,)), archive2)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(receipt.previous, RELEASE)
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))

    def test_failed_restart_after_config_write_rolls_back(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        upgraded = deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n")
        original = transport.handle
        failed = []

        def handle(host, script):
            if "rc-service synth restart" in script and target.current == RELEASE2 and not failed:
                failed.append(script)
                raise TransportError(host.id, "command exited 1: synth failed to start")
            return original(host, script)

        transport.handle = handle
        receipt = self.deploy(transport, replace(make_plan(RELEASE2, "run-2", descriptor2), config=(upgraded,)), archive2)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))

    def rc_restarts(self, target):
        return [(script, timeout) for script, timeout in target.timeouts if script.endswith("rc-service synth restart\n")]

    def site_restarts(self, target):
        return [(script, timeout) for script, timeout in target.timeouts if script.startswith("set -eu\nsite-restart ")]

    def test_without_a_restart_table_services_restart_through_rc_service(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        self.assertEqual(self.rc_restarts(target), [("set -eu\nrc-service synth restart\n", 120)])
        self.assertEqual(self.site_restarts(target), [])

    def test_a_declared_restart_replaces_rc_service_restart_with_its_timeout(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART)
        self.assertEqual(self.rc_restarts(target), [])
        self.assertEqual(self.site_restarts(target), [("set -eu\nsite-restart synth\n", 900)])
        self.assertEqual(target.restarts[:2], ["enable:synth", "site:synth"])

    def test_the_service_name_is_shell_quoted_in_the_declared_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        done = lifecycle._services(self.host, transport, ("odd name",), "restart", SITE_RESTART)
        self.assertEqual(done, ["odd name"])
        self.assertEqual(target.calls, ["set -eu\nsite-restart 'odd name'\n"])

    def test_a_declared_restart_leaves_enable_stop_and_start_unchanged(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        lifecycle._services(self.host, transport, ("synth",), "enable", SITE_RESTART)
        lifecycle._services(self.host, transport, ("synth",), "stop", SITE_RESTART)
        lifecycle._services(self.host, transport, ("synth",), "start", SITE_RESTART)
        self.assertEqual(
            target.calls,
            ["set -eu\nrc-update add synth default\n", "set -eu\nrc-service synth stop\n", "set -eu\nrc-service synth start\n"],
        )
        self.assertEqual({timeout for _, timeout in target.timeouts}, {120})

    def test_a_failed_deploy_reverts_through_the_declared_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART)
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.healthy = RELEASE
        receipt = self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2, restart=SITE_RESTART), archive2)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(receipt.restarted, ("synth",))
        self.assertEqual(self.rc_restarts(target), [])
        self.assertEqual([timeout for _, timeout in self.site_restarts(target)], [900, 900, 900])

    def test_a_failing_declared_restart_rolls_back(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART)
        descriptor2, archive2 = self.fixture(RELEASE2)
        original = transport.handle
        failed = []

        def handle(host, script):
            if script.startswith("set -eu\nsite-restart ") and target.current == RELEASE2 and not failed:
                failed.append(script)
                raise TransportError(host.id, "command exited 1: synth failed to start")
            return original(host, script)

        transport.handle = handle
        receipt = self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2, restart=SITE_RESTART), archive2)
        self.assertEqual((receipt.result, target.current), ("rolled-back", RELEASE))
        self.assertEqual(self.rc_restarts(target), [])

    def test_a_recovered_service_restarts_through_the_declared_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART)
        target.probe_down = True
        rerun = self.deploy(transport, make_plan(RELEASE, "run-2", descriptor, restart=SITE_RESTART), archive)
        self.assertEqual((rerun.result, rerun.restarted), ("recovered", ("synth",)))
        self.assertEqual(self.rc_restarts(target), [])
        self.assertEqual(len(self.site_restarts(target)), 2)

    def test_an_explicit_rollback_restarts_through_the_declared_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART)
        descriptor2, archive2 = self.fixture(RELEASE2)
        plan2 = make_plan(RELEASE2, "run-2", descriptor2, restart=SITE_RESTART)
        self.assertEqual(self.deploy(transport, plan2, archive2).result, "deployed")
        receipt = self.rollback(transport, plan2)
        self.assertEqual((receipt.result, target.current), ("rolled-back", RELEASE))
        self.assertEqual(self.rc_restarts(target), [])
        self.assertEqual(len(self.site_restarts(target)), 3)

    def test_an_interrupted_deploy_settles_through_the_declared_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART)
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2, restart=SITE_RESTART), archive2)
        target.dead = False
        target.crash_on = None
        target.lock = "run-2"
        descriptor3, archive3 = self.fixture("c" * 12)
        receipt = self.deploy(transport, make_plan("c" * 12, "run-3", descriptor3, restart=SITE_RESTART), archive3)
        self.assertEqual(receipt.result, "deployed")
        settled = json.loads((self.state / "tansu_disposable_lisa.run-2.receipt").read_text())
        self.assertEqual(settled["result"], "rolled-back")
        self.assertEqual(self.rc_restarts(target), [])

    def upgrade(self, transport, release, run, content=None, **options):
        descriptor, archive = self.fixture(release)
        plan = make_plan(release, run, descriptor, **options)
        if content is not None:
            plan = replace(plan, config=(deploy.ConfigFile(path="/etc/synth.env", content=content),))
        return plan, self.deploy(transport, plan, archive)

    def test_a_release_only_change_restarts_by_default(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        _, receipt = self.upgrade(transport, RELEASE2, "run-2")
        self.assertEqual((receipt.result, receipt.restarted), ("deployed", ("synth",)))
        self.assertEqual(target.restarts.count("synth"), 2)

    def test_a_release_only_change_does_not_restart_when_restart_on_release_is_false(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart_on_release=False)
        restarts = target.restarts.count("synth")
        calls = len(target.calls)
        _, receipt = self.upgrade(transport, RELEASE2, "run-2", restart_on_release=False)
        self.assertEqual((receipt.result, receipt.restarted), ("deployed", ()))
        self.assertEqual((target.current, target.restarts.count("synth")), (RELEASE2, restarts))
        self.assertFalse(any("rc-service" in script and "restart" in script for script in target.calls[calls:]))
        self.assertIn("probe-service", target.calls[calls:])
        self.assertEqual(target.restarts.count("enable:synth"), 2)

    def test_a_config_change_restarts_when_restart_on_release_is_false(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart=SITE_RESTART, restart_on_release=False)
        _, receipt = self.upgrade(
            transport, RELEASE2, "run-2", content="PORT=9090\n", restart=SITE_RESTART, restart_on_release=False
        )
        self.assertEqual((receipt.result, receipt.restarted), ("deployed", ("synth",)))
        self.assertEqual(len(self.site_restarts(target)), 2)

    def test_a_failed_release_only_change_reverts_without_restarting(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart_on_release=False)
        restarts = target.restarts.count("synth")
        target.healthy = RELEASE
        _, receipt = self.upgrade(transport, RELEASE2, "run-2", restart_on_release=False)
        self.assertEqual((receipt.result, receipt.restarted), ("rolled-back", ()))
        self.assertEqual((target.current, target.restarts.count("synth")), (RELEASE, restarts))

    def test_a_failed_config_change_reverts_with_a_restart_when_restart_on_release_is_false(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart_on_release=False)
        target.healthy = RELEASE
        _, receipt = self.upgrade(transport, RELEASE2, "run-2", content="PORT=9090\n", restart_on_release=False)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))
        self.assertEqual(target.restarts.count("synth"), 3)

    def test_an_explicit_rollback_of_a_release_only_change_does_not_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", restart_on_release=False)
        plan2, _ = self.upgrade(transport, RELEASE2, "run-2", restart_on_release=False)
        restarts = target.restarts.count("synth")
        receipt = self.rollback(transport, plan2)
        self.assertEqual((receipt.result, receipt.restarted, target.current), ("rolled-back", (), RELEASE))
        self.assertEqual(target.restarts.count("synth"), restarts)

    def test_a_failed_first_install_over_identical_config_touches_no_service(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        self.adopted(target, "PORT=8080\n")
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor, restart_on_release=False), archive)
        self.assertEqual((receipt.result, receipt.restarted), ("failed", ()))
        self.assertIsNone(target.current)
        self.assertEqual(target.restarts, ["enable:synth"])

    def test_a_drifted_service_is_still_restarted_when_restart_on_release_is_false(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.deployed(transport, RELEASE, "run-1", restart_on_release=False)
        target.probe_down = True
        rerun = self.deploy(transport, make_plan(RELEASE, "run-2", descriptor, restart_on_release=False), archive)
        self.assertEqual((rerun.result, rerun.restarted), ("recovered", ("synth",)))

    def test_partial_config_write_is_restored(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        config = (
            deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n"),
            deploy.ConfigFile(path="/etc/synth.extra", content="EXTRA=1\n"),
        )
        target.fail_put.add("/etc/synth.extra")
        receipt = self.deploy(transport, replace(make_plan(RELEASE2, "run-2", descriptor2), config=config), archive2)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))
        self.assertNotIn("/etc/synth.extra", target.configs)

    def test_first_install_failure_removes_the_link_and_config(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIsNone(receipt.previous)
        self.assertIsNone(target.current)
        self.assertNotIn("/etc/synth.env", target.configs)
        self.assertIn("stop:synth", target.restarts)

    def adopted(self, target, content="PORT=7070\n"):
        target.configs["/etc/synth.env"] = hashlib.sha256(content.encode()).hexdigest()
        target.file_text["/etc/synth.env"] = ("0644", content)

    def test_first_install_over_existing_config_restarts_the_legacy_service(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        self.adopted(target)
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIsNone(receipt.previous)
        self.assertEqual(receipt.restarted, ("synth",))
        self.assertIsNone(target.current)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=7070\n"))
        self.assertNotIn("stop:synth", target.restarts)
        self.assertEqual(target.restarts[-1], "synth")
        self.assertEqual(lifecycle.Store(self.state, receipt.target).activations(), [])

    def test_first_install_over_identical_config_restarts_the_legacy_service(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        self.adopted(target, "PORT=8080\n")
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIsNone(target.current)
        self.assertNotIn("stop:synth", target.restarts)
        self.assertEqual(target.restarts[-1], "synth")

    def test_first_install_revert_restarts_through_the_declared_restart(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        self.adopted(target)
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor, restart=SITE_RESTART), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertEqual(target.restarts[-1], "site:synth")
        self.assertNotIn("stop:synth", target.restarts)
        self.assertEqual(self.rc_restarts(target), [])

    def test_first_install_revert_that_cannot_restart_is_rollback_failed(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        self.adopted(target)
        transport = FakeTransport(target)
        handle = transport.handle
        seen = []

        def failing(host, script):
            if "rc-service synth restart" in script:
                seen.append(script)
                if len(seen) > 1:
                    raise TransportError(host.id, "command exited 1: synth failed to start")
            return handle(host, script)

        transport.handle = failing
        receipt = self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "rollback-failed")
        self.assertTrue(any(error.startswith("rollback: ") for error in receipt.errors))

    def test_first_install_without_prior_config_still_stops_services(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.probe_output = None
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor, restart=SITE_RESTART), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertEqual(target.restarts[-1], "stop:synth")
        self.assertEqual(len(self.site_restarts(target)), 1)
        self.assertEqual(receipt.restarted, ("synth",))

    def test_interrupted_first_install_over_existing_config_restarts_and_logs_nothing(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.adopted(target)
        target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive)
        target.dead = False
        target.crash_on = None
        target.lock = "run-1"
        descriptor2, archive2 = self.fixture(RELEASE2)
        before = len(target.restarts)
        receipt = self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2), archive2)
        settled = json.loads((self.state / "tansu_disposable_lisa.run-1.receipt").read_text())
        self.assertEqual(settled["result"], "failed")
        self.assertEqual(settled["restarted"], ["synth"])
        self.assertNotIn("stop:synth", target.restarts[before:])
        self.assertEqual(receipt.result, "deployed")
        self.assertEqual(
            [item["id"] for item in lifecycle.Store(self.state, receipt.target).activations()], ["run-2"]
        )

    def test_release_aware_probe_rejects_a_stale_process(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1", probe=RELEASE_PROBE)
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.reported = RELEASE
        receipt = self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2, probe=RELEASE_PROBE), archive2)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertTrue(any(f"not release {RELEASE2}" in error for error in receipt.errors))
        self.assertEqual(target.current, RELEASE)

    def interrupted_upgrade(self, transport):
        """Leave run-2 crashed mid-activation of RELEASE2 over a healthy RELEASE, with the target lock still held."""
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        transport.target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2), archive2)
        transport.target.dead = False
        transport.target.crash_on = None
        self.assertEqual(transport.target.lock, "run-2")
        return desired_of(make_plan(RELEASE2, "run-3", descriptor2))

    def test_settle_refuses_a_run_another_process_still_holds(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired = self.interrupted_upgrade(transport)
        claim = lifecycle._claim_path(self.state, "run-2")
        holder = subprocess.Popen(
            [
                sys.executable, "-c",
                "import fcntl, os, sys\n"
                "fd = os.open(sys.argv[1], os.O_RDWR)\n"
                "fcntl.flock(fd, fcntl.LOCK_EX)\n"
                "print('held', flush=True)\n"
                "sys.stdin.read()\n",
                str(claim),
            ],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        )
        try:
            self.assertEqual(holder.stdout.readline().strip(), "held")
            with self.assertRaisesRegex(lifecycle.LifecycleError, "still active in another iac process"):
                lifecycle.settle(self.host, transport, desired, self.state)
            self.assertEqual(target.current, RELEASE2)
            self.assertEqual(target.lock, "run-2")
            self.assertNotIn("result", lifecycle.Store(self.state, desired.target.label).journal())
        finally:
            holder.stdin.close()
            holder.wait()
            holder.stdout.close()
        lifecycle.settle(self.host, transport, desired, self.state)
        settled = json.loads((self.state / "tansu_disposable_lisa.run-2.receipt").read_text())
        self.assertEqual(settled["result"], "rolled-back")
        self.assertEqual(target.current, RELEASE)
        self.assertIsNone(target.lock)
        self.assertFalse(claim.exists())

    def test_settle_proves_a_dead_claim_from_another_state_directory(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired = self.interrupted_upgrade(transport)
        other = Path(self.work) / "other" / "run-2.lock"
        other.parent.mkdir()
        other.touch()
        target.owner = f"{socket.gethostname()}\n{other}"
        lifecycle.settle(self.host, transport, desired, self.state)
        self.assertEqual(target.current, RELEASE)
        self.assertIsNone(target.lock)

    def test_settle_of_another_controllers_run_needs_a_named_takeover(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired = self.interrupted_upgrade(transport)
        target.owner = "elsewhere\n/home/op/.local/state/iac/lifecycle/runs/run-2.lock"
        with self.assertRaisesRegex(lifecycle.LifecycleError, "belongs to controller elsewhere.*--takeover run-2"):
            lifecycle.settle(self.host, transport, desired, self.state)
        with self.assertRaisesRegex(lifecycle.LifecycleError, "belongs to controller elsewhere"):
            lifecycle.settle(self.host, transport, desired, self.state, takeover="run-9")
        self.assertEqual(target.current, RELEASE2)
        self.assertEqual(target.lock, "run-2")
        lifecycle.settle(self.host, transport, desired, self.state, takeover="run-2")
        self.assertEqual(target.current, RELEASE)
        self.assertIsNone(target.lock)

    def fresh(self):
        return Path(self.enterContext(tempfile.TemporaryDirectory())) / "state"

    def test_a_fresh_controller_rolls_back_from_the_targets_records(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, _ = self.deployed(transport, RELEASE2, "run-2")
        fresh = self.fresh()
        plan = make_plan(RELEASE2, "run-3", descriptor2)
        receipt = lifecycle.rollback(
            self.host, transport, desired_of(plan), fresh, run="run-3", observed=observed(target, plan.config)
        )
        self.assertEqual(receipt.result, "rolled-back", receipt.errors)
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(lifecycle.Store(fresh, receipt.target).release(RELEASE)["release"], RELEASE)
        self.assertEqual(
            [item["id"] for item in lifecycle.Store(self.state, receipt.target).activations()], ["run-1", "run-2"]
        )
        lifecycle.settle(self.host, transport, desired_of(plan), self.state)
        self.assertEqual(
            [item["id"] for item in lifecycle.Store(self.state, receipt.target).activations()], ["run-1", "run-2", "run-3"]
        )

    def test_a_fresh_controller_takes_over_a_run_from_a_lost_controller(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired = self.interrupted_upgrade(transport)
        target.owner = "lost-laptop\n/home/op/.local/state/iac/lifecycle/runs/run-2.lock"
        fresh = self.fresh()
        with self.assertRaisesRegex(lifecycle.LifecycleError, "belongs to controller lost-laptop"):
            lifecycle.settle(self.host, transport, desired, fresh)
        self.assertEqual(lifecycle.settle(self.host, transport, desired, fresh, takeover="run-2"), "rolled-back")
        self.assertEqual(target.current, RELEASE)
        self.assertIsNone(target.lock)
        on_target = json.loads(target.state_files["/opt/synth/deploy/state/journal.json"])
        self.assertEqual((on_target["run"], on_target["result"]), ("run-2", "rolled-back"))

    def test_a_corrupt_target_journal_is_refused_not_replaced(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired = self.interrupted_upgrade(transport)
        target.state_files["/opt/synth/deploy/state/journal.json"] = '{"run": "run-2"'
        with self.assertRaisesRegex(lifecycle.LifecycleError, "journal.json on the target is not JSON"):
            lifecycle.settle(self.host, transport, desired, self.fresh())
        self.assertEqual(target.state_files["/opt/synth/deploy/state/journal.json"], '{"run": "run-2"')

    def test_a_fresh_controller_delivers_markers_another_controller_left_pending(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.fixture()

        def down(marker):
            raise RuntimeError("Stats is unreachable")

        first = self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive, emit=down)
        self.assertEqual(first.marker, "pending")
        emitted = []
        descriptor2, archive2 = self.fixture(RELEASE2)
        second = self.deploy(
            transport, make_plan(RELEASE2, "run-2", descriptor2), archive2,
            emit=lambda marker: emitted.append(marker.id), state=self.fresh(),
        )
        self.assertEqual(second.marker, "recorded")
        self.assertEqual(emitted, [lifecycle.marker_id(second.target, "run-1"), lifecycle.marker_id(second.target, "run-2")])
        on_target = json.loads(target.state_files["/opt/synth/deploy/state/activations.json"])
        self.assertEqual([item["marker"] for item in on_target["activations"]], ["recorded", "recorded"])

    def test_the_target_keeps_each_deployed_artifact_for_a_fresh_controller(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.deployed(transport, RELEASE, "run-1")
        fetched = lifecycle.fetch_artifact(self.host, transport, "/opt/synth", RELEASE, Path(self.work) / "fetched")
        kept = deploy.load_descriptor(fetched / "artifact.json")
        self.assertEqual((fetched / "artifact.json").read_bytes(), descriptor.descriptor_path.read_bytes())
        self.assertEqual((fetched / kept.archive_path).read_bytes(), archive.read_bytes())
        with self.assertRaisesRegex(lifecycle.LifecycleError, "no artifact retained"):
            lifecycle.fetch_artifact(self.host, transport, "/opt/synth", RELEASE2, Path(self.work) / "missing")

    def test_a_target_receives_an_artifact_it_does_not_keep_once(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.fixture()
        self.assertTrue(lifecycle.keep_artifact(self.host, transport, "/opt/synth", descriptor, archive))
        self.assertFalse(lifecycle.keep_artifact(self.host, transport, "/opt/synth", descriptor, archive))
        fetched = lifecycle.fetch_artifact(self.host, transport, "/opt/synth", RELEASE, Path(self.work) / "fetched")
        self.assertEqual((fetched / "artifact.json").read_bytes(), descriptor.descriptor_path.read_bytes())
        self.assertEqual((fetched / descriptor.archive_path).read_bytes(), archive.read_bytes())

    def prepared_plan(self, descriptor, run="run-1"):
        return replace(
            make_plan(RELEASE, run, descriptor),
            account=deploy.Account(name="synth", home="/var/lib/synth"),
            secrets=(deploy.SecretFile(path="/etc/synth/token.env", owner="root:synth", mode="0640"),),
        )

    def test_deploy_creates_the_declared_account_and_needs_the_declared_secret(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.fixture()
        missing = self.deploy(transport, self.prepared_plan(descriptor), archive)
        self.assertEqual(missing.result, "failed")
        self.assertIn("secret /etc/synth/token.env is missing", missing.errors[0])
        self.assertIsNone(target.current)
        self.assertFalse(any(call.startswith("upload") for call in target.calls))
        self.assertEqual(target.configs, {})
        self.assertEqual(target.accounts, {"synth"})
        target.secret_files["/etc/synth/token.env"] = "root:synth 644"
        loose = self.deploy(transport, self.prepared_plan(descriptor, "run-2"), archive)
        self.assertIn("is root:synth 644, not root:synth 0640", loose.errors[0])
        target.secret_files["/etc/synth/token.env"] = "root:synth 640"
        deployed = self.deploy(transport, self.prepared_plan(descriptor, "run-3"), archive)
        self.assertEqual(deployed.result, "deployed", deployed.errors)
        self.assertEqual(
            lifecycle.prepare(self.host, transport, deploy.Account(name="synth", home="/var/lib/synth"), (), apply=False), []
        )
        self.assertEqual(
            lifecycle.prepare(self.host, transport, deploy.Account(name="other", home="/var/lib/other"), (), apply=False),
            ["group other is missing", "account other is missing"],
        )
        self.assertNotIn("other", target.accounts)

    def test_a_step_the_target_cannot_record_fails_before_it_mutates(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.fixture()
        original = transport.state_script

        def refuse(script, stdin):
            if "journal.json.new" in script and '"mutating"' in (stdin or ""):
                raise TransportError("proof", "command exited 1: disk full")
            return original(script, stdin)

        transport.state_script = refuse
        receipt = self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertIsNone(target.current)
        self.assertEqual(target.configs, {})

    def test_interrupted_deploy_is_reverted_by_the_next_run(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        upgraded = deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n")
        target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.deploy(transport, replace(make_plan(RELEASE2, "run-2", descriptor2), config=(upgraded,)), archive2)
        self.assertEqual(target.current, RELEASE2)
        target.dead = False
        target.crash_on = None
        target.lock = "run-2"
        descriptor3, archive3 = self.fixture("c" * 12)
        receipt = self.deploy(transport, make_plan("c" * 12, "run-3", descriptor3), archive3)
        self.assertEqual(receipt.result, "deployed")
        settled = json.loads((self.state / "tansu_disposable_lisa.run-2.receipt").read_text())
        self.assertEqual(settled["result"], "rolled-back")
        self.assertEqual(target.current, "c" * 12)
        self.assertIsNone(target.lock)

    def test_interrupted_rollback_resumes_reverting(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.healthy = RELEASE
        target.crash_on = "ln -s releases/" + RELEASE + " "
        with self.assertRaises(Crash):
            self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2), archive2)
        self.assertEqual(target.current, RELEASE2)
        target.dead = False
        target.crash_on = None
        target.lock = "run-2"
        descriptor1, archive1 = self.fixture(RELEASE)
        receipt = self.deploy(transport, make_plan(RELEASE, "run-3", descriptor1), archive1)
        self.assertEqual(target.current, RELEASE)
        self.assertIn(receipt.result, {"no-op", "recovered"})
        journal = json.loads((self.state / "tansu_disposable_lisa.run-2.receipt").read_text())
        self.assertEqual(journal["result"], "rolled-back")

    def test_an_interrupted_explicit_rollback_settles_as_failed(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, _ = self.deployed(transport, RELEASE2, "run-2")
        plan2 = make_plan(RELEASE2, "run-x", descriptor2)
        target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.rollback(transport, plan2, run="run-3")
        self.assertEqual(target.current, RELEASE)
        target.dead = False
        target.crash_on = None
        target.lock = "run-3"
        descriptor3, archive3 = self.fixture("c" * 12)
        self.assertEqual(self.deploy(transport, make_plan("c" * 12, "run-4", descriptor3), archive3).result, "deployed")
        settled = json.loads((self.state / "tansu_disposable_lisa.run-3.receipt").read_text())
        self.assertEqual(settled["result"], "failed")

    def test_a_stale_journal_does_not_revert_a_newer_deploy_by_another_controller(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        upgraded = deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n")
        target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.deploy(transport, replace(make_plan(RELEASE2, "run-2", descriptor2), config=(upgraded,)), archive2)
        target.dead = False
        target.crash_on = None
        target.lock = None
        newest = "c" * 12
        descriptor3, archive3 = self.fixture(newest)
        newer = deploy.ConfigFile(path="/etc/synth.env", content="PORT=7070\n")
        other = Path(self.work) / "other-controller"
        built = self.deploy(
            transport, replace(make_plan(newest, "run-3", descriptor3), config=(newer,)), archive3, state=other
        )
        self.assertEqual(built.result, "deployed", built.errors)
        self.assertEqual(target.current, newest)
        descriptor4, archive4 = self.fixture("a" * 12)
        plan4 = replace(make_plan("a" * 12, "run-4", descriptor4), config=(newer,))
        calls = len(target.calls)
        receipt = self.deploy(transport, plan4, archive4)
        self.assertEqual(receipt.result, "deployed", receipt.errors)
        settled = json.loads((other / "tansu_disposable_lisa.run-2.receipt").read_text())
        self.assertEqual(settled["result"], "rolled-back")
        self.assertFalse((self.state / "tansu_disposable_lisa.run-2.receipt").exists())
        self.assertEqual(lifecycle.Store(self.state, receipt.target).journal()["run"], "run-4")
        self.assertEqual(receipt.previous, newest)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=7070\n"))
        self.assertFalse(any(f"ln -s releases/{RELEASE} " in call for call in target.calls[calls:]))
        self.assertIsNone(target.lock)

    def test_a_stale_journal_whose_release_is_still_current_is_reverted(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.crash_on = "rc-update add"
        with self.assertRaises(Crash):
            self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2), archive2)
        target.dead = False
        target.crash_on = None
        target.lock = None
        lifecycle.settle(self.host, transport, desired_of(make_plan(RELEASE2, "run-3", descriptor2)), self.state)
        settled = json.loads((self.state / "tansu_disposable_lisa.run-2.receipt").read_text())
        self.assertEqual(settled["result"], "rolled-back")
        self.assertEqual(target.current, RELEASE)

    def test_interrupted_after_health_is_kept(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        target.crash_on = "cat /opt/synth/releases/order"
        with self.assertRaises(Crash):
            self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2), archive2)
        target.dead = False
        target.crash_on = None
        target.lock = "run-2"
        receipt = self.deploy(transport, make_plan(RELEASE2, "run-3", descriptor2), archive2)
        self.assertEqual(receipt.result, "no-op")
        self.assertEqual(target.current, RELEASE2)

    def test_legacy_journal_is_not_reverted(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.state.mkdir(parents=True)
        (self.state / "tansu_disposable_lisa.json").write_text(json.dumps({"run": "old", "steps": ["activated"]}))
        self.deployed(transport, RELEASE, "run-1")
        self.assertFalse(any("'old'" in call for call in target.calls))

    def test_linked_files_deploy_and_verify(self):
        descriptor, archive = self.link_fixture()
        target = FakeTarget([file_entry()])
        target.tree_links = {"current-bin": "tansu"}
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "deployed")
        self.assertEqual(target.release_links[RELEASE], {"current-bin": "tansu"})

    def test_substituted_link_fails_verification(self):
        descriptor, archive = self.link_fixture()
        target = FakeTarget([file_entry()])
        target.tree_links = {"current-bin": "other"}
        receipt = self.deploy(FakeTransport(target), make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("link current-bin" in error for error in receipt.errors))
        self.assertIsNone(target.current)

    def test_drifted_service_is_recovered(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.deployed(transport, RELEASE, "run-1")
        target.probe_down = True
        rerun = self.deploy(transport, make_plan(RELEASE, "run-2", descriptor), archive)
        self.assertEqual(rerun.result, "recovered")
        self.assertEqual(rerun.restarted, ("synth",))

    def test_explicit_rollback_restores_the_recorded_config(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, archive2 = self.fixture(RELEASE2)
        upgraded = deploy.ConfigFile(path="/etc/synth.env", content="PORT=9090\n")
        plan2 = replace(make_plan(RELEASE2, "run-2", descriptor2), config=(upgraded,))
        self.assertEqual(self.deploy(transport, plan2, archive2).result, "deployed")
        receipt = self.rollback(transport, plan2)
        self.assertEqual(receipt.result, "rolled-back", receipt.errors)
        self.assertEqual(receipt.release, RELEASE)
        self.assertEqual(target.current, RELEASE)
        self.assertEqual(target.file_text["/etc/synth.env"], ("0644", "PORT=8080\n"))

    def test_rollback_refuses_a_tampered_release(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, _ = self.deployed(transport, RELEASE2, "run-2")
        target.releases[RELEASE] = [file_entry(digest="c" * 64)]
        receipt = self.rollback(transport, make_plan(RELEASE2, "run-x", descriptor2), release=RELEASE)
        self.assertEqual(receipt.result, "failed")
        self.assertTrue(any("failed verification" in error for error in receipt.errors))
        self.assertEqual(target.current, RELEASE2)

    def test_rollback_to_an_unrecorded_release_fails_before_contact(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, _ = self.deployed(transport, RELEASE, "run-1")
        calls = len(target.calls)
        receipt = self.rollback(transport, make_plan(RELEASE, "run-9", descriptor), release="f" * 12)
        self.assertEqual(receipt.result, "failed")
        self.assertIn("no verified record", receipt.errors[0])
        self.assertEqual(len(target.calls), calls)

    def test_failed_rollback_returns_to_the_running_release(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        descriptor2, _ = self.deployed(transport, RELEASE2, "run-2")
        target.healthy = RELEASE2
        receipt = self.rollback(transport, make_plan(RELEASE2, "run-x", descriptor2), release=RELEASE)
        self.assertEqual(receipt.result, "failed")
        self.assertEqual(target.current, RELEASE2)
        self.assertTrue(any("readiness probe" in error for error in receipt.errors))
        journal = lifecycle.Store(self.state, receipt.target).journal()
        self.assertEqual(journal["result"], "failed")

    def test_a_b_a_records_three_distinct_activations(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        emitted = []

        def emit(marker):
            emitted.append((marker.id, marker.version, marker.message))

        descriptor, archive = self.fixture(RELEASE)
        self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive, emit=emit)
        descriptor2, archive2 = self.fixture(RELEASE2)
        plan2 = make_plan(RELEASE2, "run-2", descriptor2)
        self.deploy(transport, plan2, archive2, emit=emit)
        receipt = self.rollback(transport, plan2, run="run-3", emit=emit)
        self.assertEqual(receipt.result, "rolled-back")
        self.assertEqual(
            [(ident.rsplit(":", 1)[1], version) for ident, version, _ in emitted],
            [("run-1", RELEASE), ("run-2", RELEASE2), ("run-3", RELEASE)],
        )
        self.assertEqual(len({ident for ident, _, _ in emitted}), 3)
        self.assertIn("rollback", emitted[-1][2])

    def test_pending_markers_survive_later_deploys(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        emitted = []

        def outage(marker):
            raise RuntimeError("telemetry down")

        descriptor, archive = self.fixture(RELEASE)
        first = self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive, emit=outage)
        self.assertEqual(first.result, "deployed")
        self.assertEqual(first.marker, "pending")
        descriptor2, archive2 = self.fixture(RELEASE2)
        second = self.deploy(transport, make_plan(RELEASE2, "run-2", descriptor2), archive2, emit=outage)
        self.assertEqual(second.result, "deployed")
        self.assertEqual(second.marker, "pending")
        store = lifecycle.Store(self.state, "tansu:disposable@lisa")
        counts = lifecycle.sync_markers(store, lambda m: emitted.append(m.id))
        self.assertEqual(counts, {"recorded": 2, "pending": 0, "rejected": 0})
        self.assertEqual([ident.rsplit(":", 1)[1] for ident in emitted], ["run-1", "run-2"])
        self.assertEqual(lifecycle.sync_markers(store, lambda m: emitted.append(m.id)), {"recorded": 0, "pending": 0, "rejected": 0})

    def test_a_workload_without_a_marker_service_queues_no_marker(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        descriptor, archive = self.fixture(RELEASE)
        receipt = self.deploy(transport, make_plan(RELEASE, "run-1", descriptor), archive)
        self.assertEqual((receipt.result, receipt.marker), ("deployed", None))
        store = lifecycle.Store(self.state, "tansu:disposable@lisa")
        self.assertEqual([item["marker"] for item in store.activations()], ["none"])

    def test_a_rejected_marker_does_not_hold_later_markers(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)

        def outage(marker):
            raise RuntimeError("telemetry down")

        for run, release in (("run-1", RELEASE), ("run-2", RELEASE2)):
            descriptor, archive = self.fixture(release)
            self.deploy(transport, make_plan(release, run, descriptor), archive, emit=outage)
        emitted = []

        def refuse_first(marker):
            if marker.id.endswith(":run-1"):
                raise lifecycle.MarkerRejected("Stats refused the marker with 409")
            emitted.append(marker)

        store = lifecycle.Store(self.state, "tansu:disposable@lisa")
        self.assertEqual(lifecycle.sync_markers(store, refuse_first), {"recorded": 1, "pending": 0, "rejected": 1})
        self.assertEqual([(m.id.rsplit(":", 1)[1], m.version) for m in emitted], [("run-2", RELEASE2)])
        self.assertGreater(emitted[0].at_ms, 1_600_000_000_000)
        markers = {item["id"]: item["marker"] for item in store.activations()}
        self.assertEqual(markers, {"run-1": "rejected", "run-2": "recorded"})
        self.assertEqual(lifecycle.sync_markers(store, refuse_first), {"recorded": 0, "pending": 0, "rejected": 0})

    def test_retention_keeps_the_newest_releases(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        for index, release in enumerate(["b" * 12, "c" * 12, "d" * 12, "e" * 12, "f" * 12], start=1):
            self.deployed(transport, release, f"run-{index}", retain=3)
        self.assertEqual(sorted(target.releases), ["d" * 12, "e" * 12, "f" * 12])

    def test_retention_leaves_unrecorded_release_directories(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        target.releases["legacy-install"] = [file_entry()]
        for index, release in enumerate(["b" * 12, "c" * 12, "d" * 12, "e" * 12], start=1):
            self.deployed(transport, release, f"run-{index}", retain=2)
        self.assertEqual(sorted(target.releases), ["d" * 12, "e" * 12, "legacy-install"])
        self.assertEqual(target.order, ["b" * 12, "c" * 12, "d" * 12, "e" * 12])

    def test_retention_keeps_current_and_previous(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        for index, release in enumerate([RELEASE, "b" * 12, "c" * 12], start=1):
            self.deployed(transport, release, f"run-{index}")
        self.assertEqual(sorted(target.releases), ["b" * 12, "c" * 12])

    def test_network_loss_then_retry(self):
        descriptor, archive = self.fixture()
        target = FakeTarget([file_entry()])
        target.blackout = True
        transport = FakeTransport(target)
        plan = make_plan(RELEASE, "run-1", descriptor)
        receipt = lifecycle.deploy(self.host, transport, plan, archive, self.state)
        self.assertEqual(receipt.result, "failed")
        target.blackout = False
        retry = self.deploy(transport, replace(plan, run="run-2"), archive)
        self.assertEqual(retry.result, "deployed")

    def desired(self, backup=BACKUP):
        plan = make_plan(RELEASE, "run-x", None)
        return deploy.Desired(
            target=plan.target, root=plan.root, services=plan.services, config=plan.config,
            probe=plan.probe, retain=plan.retain, backup=backup,
        )

    def backed_up(self, transport):
        self.deployed(transport, RELEASE, "run-1")
        desired = self.desired()
        found = observed(transport.target, desired.config)
        return desired, lifecycle.backup(self.host, transport, desired, self.state, run="run-b", observed=found)

    def test_backup_stops_services_and_keeps_a_verified_copy(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        _, record = self.backed_up(transport)
        self.assertEqual(record.digest, hashlib.sha256(b"export-bytes").hexdigest())
        self.assertEqual(record.release, RELEASE)
        self.assertEqual(record.path.read_bytes(), b"export-bytes")
        self.assertEqual(target.restarts[-2:], ["stop:synth", "start:synth"])
        self.assertEqual(target.private, {"/var/lib/synth/auth.db"})
        self.assertEqual(lifecycle.backups(self.state, record.target), [{"run": "run-b", "digest": record.digest, "release": RELEASE}])
        self.assertIsNone(target.lock)

    def test_backup_waits_for_a_slow_restart(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        target.slow_probes = 3
        desired = self.desired()
        with mock.patch.object(lifecycle, "PROBE_RETRY_SECONDS", 0):
            record = lifecycle.backup(self.host, transport, desired, self.state, run="run-b", observed=observed(target, desired.config))
        self.assertEqual((record.release, target.slow_probes), (RELEASE, 0))

    def test_probe_retries_stay_within_the_probe_timeout(self):
        clock = [0.0]
        asked: list[int] = []

        class Slow:
            def run(self, host, command, *, timeout):
                asked.append(timeout)
                clock[0] += min(timeout, 7)
                raise TransportError(host.id, "timed out")

        probe = deploy.Probe(command="probe", expect="ok", timeout=10)
        with mock.patch.object(lifecycle.time, "monotonic", lambda: clock[0]), \
                mock.patch.object(lifecycle.time, "sleep", lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            with self.assertRaises(lifecycle.LifecycleError):
                lifecycle._await_probe(self.host, Slow(), probe, RELEASE, "synth")
        self.assertEqual(asked, [10, 1])
        self.assertLessEqual(clock[0], 10)

    def test_corrupt_download_keeps_nothing(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        target.download_override = b"truncated"
        desired = self.desired()
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.backup(self.host, transport, desired, self.state, run="run-b", observed=observed(target, desired.config))
        self.assertIn("does not match", str(context.exception))
        directory = self.state / "backups"
        self.assertEqual([path for path in directory.rglob("*") if path.is_file()], [])
        self.assertIsNone(target.lock)

    def test_backup_refuses_a_changed_observation_before_stopping(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        stale = lifecycle.Observed(current=RELEASE2, configs=())
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.backup(self.host, transport, self.desired(), self.state, run="run-b", observed=stale)
        self.assertIn("observed state changed", str(context.exception))
        self.assertNotIn("stop:synth", target.restarts)

    def test_restore_uploads_verifies_and_restores(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired, record = self.backed_up(transport)
        target.blobs["/var/lib/synth/auth.db"] = b"lost"
        release = lifecycle.restore(
            self.host, transport, desired, self.state, run="run-r", observed=observed(target, desired.config), digest=record.digest
        )
        self.assertEqual(release, RELEASE)
        self.assertEqual(target.restored, b"export-bytes")
        self.assertEqual(target.restarts[-4:], ["stop:synth", "moved", "start:synth", "settled"])
        self.assertIn("/var/lib/synth/auth.db", target.private)
        self.assertEqual([path for path in target.blobs if ".iac-" in path], [])

    def test_restore_keeps_the_replaced_state_when_the_probe_fails(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired, record = self.backed_up(transport)
        target.healthy = RELEASE2
        clock = iter(range(0, 10_000, 100))
        with mock.patch.object(lifecycle.time, "monotonic", lambda: next(clock)), \
                mock.patch.object(lifecycle, "PROBE_RETRY_SECONDS", 0):
            with self.assertRaises(lifecycle.LifecycleError):
                lifecycle.restore(
                    self.host, transport, desired, self.state, run="run-r", observed=observed(target, desired.config), digest=record.digest
                )
        self.assertEqual(target.restored, b"export-bytes")
        self.assertNotIn("settled", target.restarts)
        self.assertIsNone(target.lock)

    def test_restore_refuses_a_tampered_local_copy_before_contact(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired, record = self.backed_up(transport)
        record.path.write_bytes(b"tampered")
        calls = len(target.calls)
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.restore(
                self.host, transport, desired, self.state, run="run-r", observed=observed(target, desired.config), digest=record.digest
            )
        self.assertIn("failed verification", str(context.exception))
        self.assertEqual(len(target.calls), calls)

    def test_restore_refuses_a_corrupt_upload_before_stopping(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        desired, record = self.backed_up(transport)
        target.upload_override = b"corrupt"
        stops = target.restarts.count("stop:synth")
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.restore(
                self.host, transport, desired, self.state, run="run-r", observed=observed(target, desired.config), digest=record.digest
            )
        self.assertIn("does not match its digest", str(context.exception))
        self.assertEqual(target.restarts.count("stop:synth"), stops)
        self.assertEqual(target.blobs["/var/lib/synth/auth.db"], b"export-bytes")
        self.assertEqual([path for path in target.blobs if ".iac-" in path], [])
        self.assertFalse(hasattr(target, "restored"))
        self.assertIsNone(target.lock)

    def test_a_failed_export_restarts_services_and_reports_the_export(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        self.deployed(transport, RELEASE, "run-1")
        desired = self.desired(backup=replace(BACKUP, export="export-fails"))
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.backup(self.host, transport, desired, self.state, run="run-b", observed=observed(target, desired.config))
        self.assertIn("export failed", str(context.exception))
        self.assertEqual(target.restarts[-2:], ["stop:synth", "start:synth"])
        self.assertIsNone(target.lock)

    def test_no_declared_backup_is_refused(self):
        target = FakeTarget([file_entry()])
        transport = FakeTransport(target)
        with self.assertRaises(lifecycle.LifecycleError) as context:
            lifecycle.backup(self.host, transport, self.desired(backup=None), self.state, run="run-b", observed=lifecycle.Observed(current=None, configs=()))
        self.assertIn("declares no backup", str(context.exception))
        self.assertEqual(target.calls, [])

if __name__ == "__main__":
    unittest.main()
