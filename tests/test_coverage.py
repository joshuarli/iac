import copy
import json
import shutil
import tempfile
import unittest
from pathlib import Path

from tools.iac.inventory import Inventory
from tools.iac.observe import write
from tools.iac.status import inspect

ROOT = Path(__file__).resolve().parents[1]
VALID = Path(__file__).resolve().parent / "fixtures" / "obs" / "valid.json"
EXPECTED = {
    "inventory/lisa-agent-mail-hub",
    "inventory/lisa-agentctl-workerd",
    "inventory/lisa-nanoshop-native",
    "inventory/lisa-tansu",
    "inventory/lisa-tansu-http-redirect",
    "inventory/threadripper-agentctl-node",
    "inventory/threadripper-openorange-rollout-watchdog",
    "inventory/threadripper-smolrunners",
}


def snapshot(host: str, inventory: Inventory) -> dict:
    document = json.loads(VALID.read_text(encoding="utf-8"))
    document["host"] = host
    document["system"]["hostname"] = host
    services = []
    containers = []
    for resource in inventory.resources.values():
        if resource.host != host:
            continue
        if resource.kind == "service":
            services.append({"name": resource.name, "runlevel": "default", "state": "started"})
        else:
            container = copy.deepcopy(document["containers"][0])
            container["name"] = resource.name
            container["image"] = f"example/{resource.name}:1"
            container["state"] = "running"
            container["started_at"] = "2026-11-30T00:00:00Z"
            container["ports"] = []
            container["mounts"] = []
            container["env_names"] = []
            containers.append(container)
    document["services"] = services
    document["containers"] = containers
    return document


class CoverageTests(unittest.TestCase):
    def fixture_root(self) -> Path:
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        shutil.copytree(ROOT / "inventory", root / "inventory")
        return root

    def observations(self, root: Path, inventory: Inventory) -> Path:
        directory = root / ".work" / "obs"
        for host in sorted(name for name, host in inventory.hosts.items() if host.managed):
            write(root, directory, snapshot(host, inventory))
        return directory

    def test_inventory_scope_records(self) -> None:
        inventory = Inventory.load(ROOT)
        resources = {
            name: resource for name, resource in inventory.resources.items()
            if resource.scope == "inventory"
        }
        self.assertEqual(set(resources), EXPECTED)
        for name, resource in resources.items():
            with self.subTest(name):
                self.assertTrue(resource.owner)
                self.assertTrue(resource.writer)
                self.assertFalse(resource.apply)
                self.assertTrue(resource.evidence.startswith(f"obs:{resource.host}:"))
        self.assertEqual(resources["inventory/lisa-agentctl-workerd"].protocol, "workerd")

    def test_removed_entry_fails(self) -> None:
        root = self.fixture_root()
        inventory = Inventory.load(root)
        observations = self.observations(root, inventory)
        self.assertTrue(inspect(inventory, observations).ok)
        (root / "inventory" / "services" / "agent-mail-hub.toml").unlink()
        inventory = Inventory.load(root)
        report = inspect(inventory, observations)
        self.assertFalse(report.ok)
        self.assertIn("lisa: service 'agent-mail-hub' has no ledger entry", report.errors)
