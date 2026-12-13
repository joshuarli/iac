import hashlib
import json
import shlex
import unittest
from pathlib import Path

from tools.iac.accept import verify_files
from tools.iac.adapters import stats as stats_adapter
from tools.iac.adapters import render_scope
from tools.iac.deploy import load_workload, workload_environments
from tools.iac.inventory import Inventory
from tools.iac.transport import CommandResult, Transport, TransportError

ROOT = Path(__file__).resolve().parents[1]
LIVE = {
    ("lisa", "/etc/local.d/stats-producer-egress.start"): "0ecca859cd29c51da96daae5f3ee5f7ad746b9c391719a11239c3a4124f27a3e",
    ("threadripper", "/etc/init.d/stats-edge"): "75bc559c2f8044e2c336a302accaeeb2916a11ad1e34198d0ff5bc4a57f9f24b",
    ("threadripper", "/etc/init.d/stats-edge-identity"): "d931d9d39a341bc6bb38dd91bb787ba3af2fd409f2657fc4daba5f8c9bf949ab",
    ("threadripper", "/etc/init.d/stats-local-tunnel"): "d3c793f9c38cae27fb9361b85ce8f58fbc8ea33e0d34ac94a06f4ee1c02c15ec",
    ("threadripper", "/etc/stats-edge/Caddyfile"): "ac3b40b8352d8f746a5899bc1f20c2329024f759f7ffed430c62628b0e8a38b5",
    ("threadripper", "/etc/conf.d/stats-recovery-vm"): "c299f401efc701bc21025e426d030ac0e9be45ff274a18cc86dd1c4ad3674036",
}
class FakeTransport:
    def __init__(self, files, dns="100.98.145.91"):
        self.files = files
        self.dns = dns

    def run(self, host, script, timeout=120):
        if "api.cloudflare.com" in script:
            assert host.id == "threadripper"
            return CommandResult(stdout=json.dumps({"success": True, "result": [{
                "name": "stats.17166969.xyz", "type": "A", "content": self.dns,
                "proxied": False, "ttl": 60,
            }]}), stderr="")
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
        self.assertEqual({item.host for item in files}, {"lisa", "threadripper"})
        self.assertEqual(len(files), len(LIVE))
        for item in files:
            self.assertEqual(item.sha256, LIVE[(item.host, item.path)], f"{item.host}:{item.path}")
            self.assertTrue(item.content, item.path)
            self.assertEqual(item.owner, "root")
            self.assertEqual(item.group, "root")
        self.assertTrue(all(inventory.hosts[host].managed for host in {item.host for item in files}))

    def test_workload_record_owns_its_paths(self) -> None:
        inventory, files = self.render()
        owned = {
            (desired.target.host, item.path)
            for environment in workload_environments(ROOT, "stats")
            for desired in (load_workload(ROOT, "stats", environment, inventory),)
            for item in desired.config
        }
        self.assertIn(("threadripper", "/etc/init.d/stats-observer"), owned)
        self.assertIn(("lisa", "/etc/init.d/stats"), owned)
        self.assertEqual(owned & {(item.host, item.path) for item in files}, set())
        self.assertEqual(owned & set(LIVE), set())

    def test_observer_candidate_matches_vm_recovery_directory(self) -> None:
        _, files = self.render()
        inventory = Inventory.load(ROOT)
        threadripper = {item.path: item.content.decode() for item in files if item.host == "threadripper"}
        vm_config = threadripper["/etc/conf.d/stats-recovery-vm"]
        recovery_dir, = [line.split("=", 1)[1] for line in vm_config.splitlines() if line.startswith("recovery_dir=")]
        observer = {
            item.path: item.content for item in load_workload(ROOT, "stats", "observer", inventory).config
        }["/etc/init.d/stats-observer"]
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

    def test_verify_clean(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(file_map(files))
        self.assertEqual(verify_files(files, inventory.hosts, transport), ())
        self.assertEqual(stats_adapter.verify(inventory, transport), ())

    def test_dns_regression_to_lisa_fails(self) -> None:
        inventory, files = self.render()
        transport = FakeTransport(file_map(files), dns="100.68.104.43")
        self.assertIn("Stats has no matching DNS-only Cloudflare record", stats_adapter.verify(inventory, transport))

