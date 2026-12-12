import hashlib
import json
import shlex
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock

from tools.iac import stats_receiver
from tools.iac.accept import verify_files
from tools.iac.adapters import stats as stats_adapter
from tools.iac.adapters import render_scope
from tools.iac.adapters.stats import _observer_targets
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
LIVE = {
    ("lisa", "/etc/init.d/stats"): "6fef4cdf4515b5613bfbead2090a674a43f7c254e19d0744da0ef64b1f2c008d",
    ("lisa", "/etc/local.d/stats-producer-egress.start"): "0ecca859cd29c51da96daae5f3ee5f7ad746b9c391719a11239c3a4124f27a3e",
    ("threadripper", "/etc/init.d/stats"): "6fef4cdf4515b5613bfbead2090a674a43f7c254e19d0744da0ef64b1f2c008d",
    ("threadripper", "/etc/init.d/stats-edge"): "75bc559c2f8044e2c336a302accaeeb2916a11ad1e34198d0ff5bc4a57f9f24b",
    ("threadripper", "/etc/init.d/stats-edge-identity"): "d931d9d39a341bc6bb38dd91bb787ba3af2fd409f2657fc4daba5f8c9bf949ab",
    ("threadripper", "/etc/init.d/stats-local-tunnel"): "d3c793f9c38cae27fb9361b85ce8f58fbc8ea33e0d34ac94a06f4ee1c02c15ec",
    ("threadripper", "/etc/stats-edge/Caddyfile"): "ac3b40b8352d8f746a5899bc1f20c2329024f759f7ffed430c62628b0e8a38b5",
    ("threadripper", "/etc/init.d/stats-observer"): "be358d58de4ed701dcc4a232f9e838e72fae5ac8d9f71dee7102307cc30c4c3c",
    ("threadripper", "/etc/init.d/stats-recovery-vm"): "11af96bb84ca34610d68e6f7b755ad9c066e77440f7dfc64d8eea0032aca129b",
    ("threadripper", "/etc/init.d/stats-recovery-vm-watchdog"): "bb6191c06d4fa1952e67b56c9ae311619845e42173226b171e663fa835598edc",
    ("threadripper", "/etc/conf.d/stats-recovery-vm"): "c299f401efc701bc21025e426d030ac0e9be45ff274a18cc86dd1c4ad3674036",
    ("stuff-primary", "/etc/init.d/stats"): "9255948ad45e37fecf11ca18944837691e64f04b0cad87f77173ac2a8ee44cf3",
    ("stats-recovery-vm", "/etc/init.d/stats"): "9255948ad45e37fecf11ca18944837691e64f04b0cad87f77173ac2a8ee44cf3",
    ("stats-recovery-vm", "/etc/init.d/stats-node"): "5c05e793965cea28f463c801ec36bba6496106eca0d39e29e39bd40ad22f9d95",
    ("stats-recovery-vm", "/etc/conf.d/stats-node.main"): "fd8b70ba8170ff420a7ced184e7068cef053b23f9630df0314bebd3467387df2",
}
AGENTS = {
    "lisa": "6f485d4b0bc3140b00735a470a8b597b7b10b565bc356c077d1cfaab2b76a7e3",
    "threadripper": "6f485d4b0bc3140b00735a470a8b597b7b10b565bc356c077d1cfaab2b76a7e3",
    "stuff-primary": "b86653ab66c231c321fa50e90082291d5a5aa38caa2d357f5bf9024010c953d6",
    "stats-recovery-vm": "b86653ab66c231c321fa50e90082291d5a5aa38caa2d357f5bf9024010c953d6",
}
GUEST = """release=0e8ef0ad19b0
data=/var/lib/stats-node/main
listen=127.0.0.1:8080
main=stats-node
manifest=7337
data_meta=700 stats-node stats-node
{"status":"ok","service":"stats","release":"stats-node-0e8ef0ad19b0","checks":{}}
"""


class FakeTransport:
    def __init__(self, files, agents=None, guest=GUEST, observer=True, dns="100.98.145.91"):
        self.files = files
        self.agents = dict(AGENTS if agents is None else agents)
        self.guest = guest
        self.observer = observer
        self.dns = dns

    def run(self, host, script, timeout=120):
        if "api.cloudflare.com" in script:
            assert host.id == "threadripper"
            return CommandResult(stdout=json.dumps({"success": True, "result": [{
                "name": "stats.17166969.xyz", "type": "A", "content": self.dns,
                "proxied": False, "ttl": 60,
            }]}), stderr="")
        if script.startswith("rc-service stats-observer status"):
            if not self.observer:
                raise TransportError(host.id, "command exited 1: stopped")
            return CommandResult(stdout=" * status: started\n", stderr="")
        if "stats_release" in script:
            if isinstance(self.guest, Exception):
                raise TransportError(host.id, str(self.guest))
            return CommandResult(stdout=self.guest, stderr="")
        if script.startswith("sha256sum /usr/local/bin/stats"):
            return CommandResult(stdout=f"{self.agents[host.id]}  /usr/local/bin/stats\n", stderr="")
        if script.startswith("stat -c"):
            path = shlex.split(script)[-1]
            info = self.files.get((host.id, path))
            if info is None:
                raise TransportError(host.id, "command exited 1: missing")
            mode, owner, group, digest = info
            return CommandResult(stdout=f"{mode:o} {owner} {group}\n{digest}  {path}\n", stderr="")
        raise TransportError(host.id, "unexpected command")


def file_map(files):
    return {(item.host, item.path): (item.mode, item.owner, item.group, item.sha256) for item in files}


class StatsTests(unittest.TestCase):
    def render(self):
        inventory = Inventory.load(ROOT)
        return inventory, render_scope("stats", ROOT, inventory)

    def test_rendered_hashes(self) -> None:
        inventory, files = self.render()
        self.assertEqual({item.host for item in files}, {"lisa", "threadripper", "stuff-primary", "stats-recovery-vm"})
        self.assertEqual(len(files), len(LIVE))
        for item in files:
            self.assertEqual(item.sha256, LIVE[(item.host, item.path)], f"{item.host}:{item.path}")
            self.assertTrue(item.content, item.path)
            self.assertEqual(item.owner, "root")
            self.assertEqual(item.group, "root")
        self.assertEqual({item.host for item in files if item.path == "/etc/init.d/stats"}, {
            "lisa", "threadripper", "stuff-primary", "stats-recovery-vm",
        })
        self.assertTrue(all(inventory.hosts[host].managed for host in {item.host for item in files}))

    def test_observer_candidate_matches_vm_recovery_directory(self) -> None:
        _, files = self.render()
        threadripper = {item.path: item.content.decode() for item in files if item.host == "threadripper"}
        vm_config = threadripper["/etc/conf.d/stats-recovery-vm"]
        recovery_dir, = [line.split("=", 1)[1] for line in vm_config.splitlines() if line.startswith("recovery_dir=")]
        observer = threadripper["/etc/init.d/stats-observer"]
        args_line, = [line for line in observer.splitlines() if line.startswith("command_args=")]
        args = shlex.split(shlex.split(args_line)[0].removeprefix("command_args="))
        self.assertEqual(args[args.index("--candidate-dir") + 1], recovery_dir)

    def test_byte_identical(self) -> None:
        inventory, files = self.render()
        self.assertEqual(verify_files(files, inventory.hosts, FakeTransport(file_map(files))), ())

    def test_negative_fixture_per_file(self) -> None:
        inventory, files = self.render()
        for item in files:
            with self.subTest(f"{item.host}:{item.path}"):
                files_by_key = file_map(files)
                mode, owner, group, digest = files_by_key[(item.host, item.path)]
                changed = hashlib.sha256(item.content + b"x").hexdigest()
                files_by_key[(item.host, item.path)] = (mode, owner, group, changed)
                errors = verify_files(files, inventory.hosts, FakeTransport(files_by_key))
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(item.path, errors[0])
                self.assertIn("digest", errors[0])

    def test_missing_file(self) -> None:
        inventory, files = self.render()
        files_by_key = file_map(files)
        del files_by_key[(files[-1].host, files[-1].path)]
        errors = verify_files(files, inventory.hosts, FakeTransport(files_by_key))
        self.assertEqual(len(errors), 1, errors)
        self.assertIn(files[-1].path, errors[0])
        self.assertIn("missing or unreadable", errors[0])

    def test_mode_mismatch(self) -> None:
        inventory, files = self.render()
        files_by_key = file_map(files)
        for key, (mode, owner, group, digest) in list(files_by_key.items()):
            if key[1].startswith("/etc/init.d/"):
                files_by_key[key] = (0o644, owner, group, digest)
        errors = verify_files(files, inventory.hosts, FakeTransport(files_by_key))
        self.assertEqual(len(errors), sum(item.path.startswith("/etc/init.d/") for item in files), errors)
        for error in errors:
            self.assertIn("mode 644, expected 755", error)

    def test_agent_digest_mismatch(self) -> None:
        inventory, files = self.render()
        agents = dict(AGENTS)
        agents["stuff-primary"] = "0" * 64
        errors = stats_adapter.verify(inventory, FakeTransport(file_map(files), agents=agents))
        self.assertTrue(any("stats/agent-stuff-primary" in error for error in errors), errors)

    def test_guest_release_mismatch(self) -> None:
        inventory, files = self.render()
        guest = GUEST.replace("0e8ef0ad19b0", "000000000000")
        errors = stats_adapter.verify(inventory, FakeTransport(file_map(files), guest=guest))
        self.assertTrue(any("release 000000000000" in error for error in errors), errors)

    def test_guest_unreachable(self) -> None:
        inventory, files = self.render()
        errors = stats_adapter.verify(
            inventory, FakeTransport(file_map(files), guest=TransportError("stats-recovery-vm", "timed out"))
        )
        self.assertTrue(any("stats-recovery-vm" in error for error in errors), errors)

    def test_observer_service_stopped(self) -> None:
        inventory, files = self.render()
        errors = stats_adapter.verify(inventory, FakeTransport(file_map(files), observer=False))
        self.assertTrue(any("stats-observer" in error for error in errors), errors)

    def test_observer_targets(self) -> None:
        content = (ROOT / "render" / "stats" / "stats-observer.openrc").read_bytes()
        http, tcp = _observer_targets(content)
        self.assertEqual(len(http), 5)
        self.assertIn("niceforge=https://niceforge.17166969.xyz/api/forge/v1/health", http)
        self.assertIn("mirror=https://mirror.17166969.xyz/current/SHA256SUMS", http)
        self.assertEqual(tcp, ("niceforge-ssh=100.98.145.91:12222",))

    def test_verify_clean(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(file_map(files))
        self.assertEqual(verify_files(files, inventory.hosts, transport), ())
        self.assertEqual(stats_adapter.verify(inventory, transport), ())

    def test_dns_regression_to_lisa_fails(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(file_map(files), dns="100.68.104.43")
        self.assertIn("Stats has no matching DNS-only Cloudflare record", stats_adapter.verify(inventory, transport))

    def test_interrupted_upload_cleans_up_staging_under_receiver_lock(self) -> None:
        inventory = Inventory.load(ROOT)
        host = stats_receiver.receiver(inventory)
        temporary = Path(self.enterContext(tempfile.TemporaryDirectory()))
        archive = temporary / "release.tar"
        payload = temporary / "payload"
        payload.write_text("fixture", encoding="utf-8")
        with tarfile.open(archive, "w") as tar:
            tar.add(payload, arcname="payload")
        activator = temporary / "activate.mjs"
        activator.write_text("export {};", encoding="utf-8")
        transport = Mock(spec=Transport)
        staging = "/opt/stats-node/releases/.stage.ABC123"
        transport.run.side_effect = [CommandResult(staging + "\n", ""), CommandResult("", "")]
        transport.upload.side_effect = KeyboardInterrupt

        with self.assertRaises(KeyboardInterrupt):
            stats_receiver.deploy(host, transport, archive, activator, "a" * 40)

        cleanup = transport.run.call_args.args[1]
        self.assertIn("flock -n 9 &&", cleanup)
        self.assertIn(staging, cleanup)
