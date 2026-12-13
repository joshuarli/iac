import copy
import hashlib
import json
import tempfile
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path

from tools.iac import deploy
from tools.iac.deploy import DeployError
from tools.iac.inventory import Host, Inventory, Resource, Scope

ROOT = Path(__file__).resolve().parents[1]
REVISION = "a" * 40
RELEASE = "a" * 12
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


def native_document(**overrides):
    files = [file_entry()]
    document = {
        "schema": 2,
        "workload": "tansu",
        "environment": "disposable",
        "kind": "native",
        "source_revision": REVISION,
        "release": RELEASE,
        "archive": {"path": "tansu.tar.gz", "sha256": DIGEST, "bytes": 128},
        "tree_sha256": tree_digest(files),
        "files": files,
        "entry": {"executable": "tansu"},
        "values": {"vars": {"PORT": "8080"}, "secrets": ["DEPLOY_TOKEN"]},
        "built_at": "2026-12-12T00:00:00Z",
    }
    document.update(overrides)
    return document


def container_document(**overrides):
    document = native_document(**overrides)
    document["kind"] = "container"
    document["entry"] = {"image": "registry.example.com/app@sha256:" + DIGEST, "user": "65532:65532"}
    return document


def write_document(directory, document):
    path = Path(directory) / "descriptor.json"
    path.write_text(json.dumps(document))
    return path


def load(document):
    with tempfile.TemporaryDirectory() as directory:
        return deploy.load_descriptor(write_document(directory, document))


class DeployTest(unittest.TestCase):
    def assertDeployError(self, document, fragment):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(DeployError) as context:
                deploy.load_descriptor(write_document(directory, document))
        self.assertIn(fragment, str(context.exception))

    def test_native_descriptor_loads_without_discover_fields(self):
        descriptor = load(native_document())
        self.assertEqual(descriptor.kind, "native")
        self.assertEqual(descriptor.executable, "tansu")
        self.assertIsNone(descriptor.image)
        self.assertEqual(descriptor.label, "tansu:disposable#" + RELEASE)

    def test_container_descriptor_loads(self):
        descriptor = load(container_document())
        self.assertEqual(descriptor.kind, "container")
        self.assertIsNone(descriptor.executable)
        self.assertTrue(descriptor.image.endswith(DIGEST))

    def test_legacy_schema_is_refused(self):
        document = native_document(schema=1)
        self.assertDeployError(document, "legacy workerd contract")

    def test_unknown_schema_is_refused(self):
        self.assertDeployError(native_document(schema=3), "unsupported schema")

    def test_unknown_key_is_refused(self):
        document = native_document()
        document["worker_prefix"] = "worker"
        self.assertDeployError(document, "unknown key")

    def test_missing_field_is_refused(self):
        document = native_document()
        del document["release"]
        self.assertDeployError(document, "missing required field")

    def test_bad_workload_id_is_refused(self):
        self.assertDeployError(native_document(workload="Tansu"), "workload id")

    def test_bad_kind_is_refused(self):
        self.assertDeployError(native_document(kind="workerd"), "expected 'native' or 'container'")

    def test_bad_revision_is_refused(self):
        self.assertDeployError(native_document(source_revision="xyz"), "40-hex")

    def test_release_must_match_revision_prefix(self):
        self.assertDeployError(native_document(release="c" * 12), "revision prefix")

    def test_absolute_archive_path_is_refused(self):
        document = native_document()
        document["archive"] = {"path": "/tmp/x.tar.gz", "sha256": DIGEST, "bytes": 1}
        self.assertDeployError(document, "relative path")

    def test_parent_archive_path_is_refused(self):
        document = native_document()
        document["archive"] = {"path": "../x.tar.gz", "sha256": DIGEST, "bytes": 1}
        self.assertDeployError(document, "parent component")

    def test_bad_archive_digest_is_refused(self):
        document = native_document()
        document["archive"] = {"path": "x.tar.gz", "sha256": "zz", "bytes": 1}
        self.assertDeployError(document, "64-hex digest")

    def test_duplicate_file_is_refused(self):
        document = native_document()
        document["files"] = [file_entry(), file_entry()]
        self.assertDeployError(document, "duplicate file")

    def test_tree_mismatch_is_refused(self):
        self.assertDeployError(native_document(tree_sha256=DIGEST), "tree digest")

    def test_native_without_files_is_refused(self):
        document = native_document(files=[])
        document["tree_sha256"] = tree_digest([])
        self.assertDeployError(document, "at least one file")

    def test_native_missing_executable_is_refused(self):
        document = native_document()
        document["entry"] = {"executable": "missing"}
        self.assertDeployError(document, "is not in files")

    def test_native_non_executable_is_refused(self):
        files = [file_entry(mode="0644")]
        document = native_document(files=files, tree_sha256=tree_digest(files))
        self.assertDeployError(document, "is not executable")

    def test_link_entry_loads(self):
        files = [file_entry(), link_entry("current-bin", "tansu")]
        document = native_document(files=files, tree_sha256=tree_digest(files))
        descriptor = load(document)
        link = next(item for item in descriptor.files if item.path == "current-bin")
        self.assertEqual(link.link, "tansu")

    def test_absolute_link_is_refused(self):
        files = [file_entry(), link_entry("current-bin", "/tansu")]
        document = native_document(files=files, tree_sha256=tree_digest(files))
        self.assertDeployError(document, "relative path")

    def test_parent_link_is_refused(self):
        files = [file_entry(), link_entry("current-bin", "../tansu")]
        document = native_document(files=files, tree_sha256=tree_digest(files))
        self.assertDeployError(document, "outside the listed tree")

    def test_dangling_link_is_refused(self):
        files = [file_entry(), link_entry("current-bin", "missing")]
        document = native_document(files=files, tree_sha256=tree_digest(files))
        self.assertDeployError(document, "outside the listed tree")

    def test_link_executable_is_refused(self):
        files = [file_entry(), link_entry("tansu-link", "tansu")]
        document = native_document(files=files, tree_sha256=tree_digest(files))
        document["entry"] = {"executable": "tansu-link"}
        self.assertDeployError(document, "not a file")

    def test_native_with_image_is_refused(self):
        document = native_document()
        document["entry"] = {"executable": "tansu", "image": "x@sha256:" + DIGEST}
        self.assertDeployError(document, "not an image")

    def test_container_unpinned_image_is_refused(self):
        document = container_document()
        document["entry"] = {"image": "registry.example.com/app:latest", "user": "u"}
        self.assertDeployError(document, "digest-pinned image")

    def test_container_with_executable_is_refused(self):
        document = container_document()
        document["entry"] = {"executable": "tansu", "image": "x@sha256:" + DIGEST, "user": "u"}
        self.assertDeployError(document, "not an executable")

    def test_secret_value_in_vars_is_refused(self):
        document = native_document()
        document["values"] = {"vars": {"DEPLOY_TOKEN": "abc"}, "secrets": []}
        self.assertDeployError(document, "must not carry a secret value")

    def test_secret_in_vars_and_secrets_is_refused(self):
        document = native_document()
        document["values"] = {"vars": {"DEPLOY_TOKEN": "x"}, "secrets": ["DEPLOY_TOKEN"]}
        self.assertDeployError(document, "must not carry a secret value")

    def test_bad_timestamp_is_refused(self):
        self.assertDeployError(native_document(built_at="yesterday"), "ISO timestamp")

    def test_bind_rejects_workload_substitution(self):
        inventory = Inventory.load(ROOT)
        descriptor = load(native_document())
        target = deploy.resolve_target("tansu", "disposable", "lisa", True, inventory)
        other = copy.deepcopy(native_document())
        other["workload"] = "stats"
        with tempfile.TemporaryDirectory() as directory:
            swapped = deploy.load_descriptor(write_document(directory, other))
        with self.assertRaises(DeployError) as context:
            deploy.bind(swapped, target)
        self.assertIn("does not match the deployment target", str(context.exception))

    def test_bind_rejects_environment_substitution(self):
        inventory = Inventory.load(ROOT)
        descriptor = load(native_document())
        target = deploy.resolve_target("tansu", "production", "lisa", False, inventory)
        with self.assertRaises(DeployError) as context:
            deploy.bind(descriptor, target)
        self.assertIn("does not match the deployment target", str(context.exception))

    def test_verify_archive_rejects_digest_substitution(self):
        descriptor = load(native_document())
        with self.assertRaises(DeployError) as context:
            deploy.verify_archive(descriptor, "c" * 64, 128)
        self.assertIn("does not match the descriptor", str(context.exception))

    def test_verify_archive_rejects_size_substitution(self):
        descriptor = load(native_document())
        with self.assertRaises(DeployError) as context:
            deploy.verify_archive(descriptor, DIGEST, 129)
        self.assertIn("does not match the descriptor", str(context.exception))

    def test_verify_archive_accepts_declared_bytes(self):
        descriptor = load(native_document())
        deploy.verify_archive(descriptor, DIGEST, 128)
        deploy.bind(descriptor, deploy.Target("tansu", "disposable", "lisa", True))

    def test_resolve_real_target(self):
        inventory = Inventory.load(ROOT)
        target = deploy.resolve_target("tansu", "disposable", "lisa", True, inventory)
        self.assertEqual(target.label, "tansu:disposable@lisa")

    def test_resolve_rejects_production_disposable(self):
        inventory = Inventory.load(ROOT)
        with self.assertRaises(DeployError) as context:
            deploy.resolve_target("tansu", "production", "lisa", True, inventory)
        self.assertIn("must not be disposable", str(context.exception))

    def test_resolve_rejects_unknown_workload(self):
        inventory = Inventory.load(ROOT)
        with self.assertRaises(DeployError) as context:
            deploy.resolve_target("nope", "disposable", "lisa", True, inventory)
        self.assertIn("unknown workload", str(context.exception))

    def test_resolve_rejects_unmanaged_host(self):
        inventory = Inventory.load(ROOT)
        with self.assertRaises(DeployError) as context:
            deploy.resolve_target("tansu", "disposable", "work", True, inventory)
        self.assertIn("not managed", str(context.exception))

    def test_resolve_rejects_unserved_host(self):
        inventory = Inventory.load(ROOT)
        with self.assertRaises(DeployError) as context:
            deploy.resolve_target("tansu", "disposable", "threadripper", True, inventory)
        self.assertIn("serves no", str(context.exception))

    def test_resolve_rejects_ambiguous_workload(self):
        host = Host(
            id="h", kind="host", managed=True, transport="ssh", init="openrc",
            elevate="doas", tailnet=None, placement=None, provisioner_profile="server",
            provisioner_revision="x", ssh="u@h", ssh_config=None, ssh_host=None,
            port=None, key_reference=None, known_hosts_reference=None,
            host_key_alias=None, runner=None, jump=None,
        )
        scopes = {
            "w": Scope(id="w", kind="deployment", description="w", hosts=("h",), production_apply=True),
            "s": Scope(id="s", kind="deployment", description="s", hosts=("h",), production_apply=True),
        }
        resources = {
            "a": Resource(id="a", scope="w", kind="service", host="h", name="a", owner="other",
                          writer="x", legacy_writer=None, removal_item=None, state="active",
                          apply=False, evidence="e", protocol=None),
            "b": Resource(id="b", scope="s", kind="service", host="h", name="b", owner="w",
                          writer="x", legacy_writer=None, removal_item=None, state="active",
                          apply=False, evidence="e", protocol=None),
        }
        inventory = Inventory(root=ROOT, hosts={"h": host}, scopes=scopes, resources=resources)
        with self.assertRaises(DeployError) as context:
            deploy.resolve_target("w", "disposable", "h", True, inventory)
        self.assertIn("both a scope and an owner", str(context.exception))

    def test_read_toml_target(self):
        inventory = Inventory.load(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "target.toml"
            path.write_text(
                'workload = "tansu"\nenvironment = "disposable"\n'
                'host = "lisa"\ndisposable = true\n'
            )
            target = deploy.read_toml_target(path, inventory)
        self.assertEqual(target.label, "tansu:disposable@lisa")


def workload_document(**overrides):
    document = {
        "schema": 2,
        "workload": "tansu",
        "environments": [
            {
                "name": "disposable",
                "host": "lisa",
                "disposable": True,
                "kind": "native",
                "root": "/opt/tansu",
                "services": ["tansu"],
                "retain": 2,
                "config": [
                    {"path": "/etc/tansu.env", "mode": "0644", "content": "PORT=8080\n"},
                ],
                "probe": {"command": "probe-tansu", "expect": "ok", "timeout": 5},
            }
        ],
    }
    document.update(overrides)
    return document


def write_workload_toml(root, name, text):
    directory = Path(root) / "inventory" / "workloads"
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"{name}.toml"
    path.write_text(text)
    return path


def workload_toml_text(document):
    lines = [f'schema = {document["schema"]}', f'workload = "{document["workload"]}"', ""]
    for env in document["environments"]:
        lines.append("[[environments]]")
        lines.append(f'name = "{env["name"]}"')
        lines.append(f'host = "{env["host"]}"')
        lines.append(f'disposable = {"true" if env["disposable"] else "false"}')
        kind = env.get("kind", "native")
        lines.append(f'kind = "{kind}"')
        if kind == "native":
            lines.append(f'root = "{env["root"]}"')
            lines.append(f'services = {env["services"]!r}'.replace("'", '"'))
            lines.append(f'retain = {env["retain"]}')
            if "restart_on_release" in env:
                lines.append(f'restart_on_release = {json.dumps(env["restart_on_release"])}')
            for entry in env["config"]:
                lines.append("[[environments.config]]")
                lines.append(f'path = "{entry["path"]}"')
                lines.append(f'mode = "{entry["mode"]}"')
                lines.append(f'content = """{entry["content"]}"""')
        else:
            for key in (
                "mode",
                "container",
                "health_host",
                "install_root",
                "staging_root",
                "port",
                "activator",
                "mounts",
            ):
                if key not in env:
                    continue
                value = env[key]
                if isinstance(value, (str, list)):
                    lines.append(f"{key} = {json.dumps(value)}")
                else:
                    lines.append(f"{key} = {value}")
            for key, value in env.items():
                if key in {
                    "name", "host", "disposable", "kind", "mode", "container", "health_host",
                    "install_root", "staging_root", "port", "activator", "mounts", "probe", "backup", "restart",
                }:
                    continue
                lines.append(f"{key} = {json.dumps(value)}")
        if "account" in env:
            lines.append("[environments.account]")
            for key, value in env["account"].items():
                lines.append(f"{key} = {json.dumps(value)}")
        for secret in env.get("secret", []):
            lines.append("[[environments.secret]]")
            for key, value in secret.items():
                lines.append(f"{key} = {json.dumps(value)}")
        lines.append("[environments.probe]")
        lines.append(f'command = {json.dumps(env["probe"]["command"])}')
        lines.append(f'expect = {json.dumps(env["probe"]["expect"])}')
        lines.append(f'timeout = {env["probe"]["timeout"]}')
        if "release_field" in env["probe"]:
            lines.append(f'release_field = {json.dumps(env["probe"]["release_field"])}')
        if "backup" in env:
            lines.append("[environments.backup]")
            for key, value in env["backup"].items():
                lines.append(f"{key} = {json.dumps(value)}")
        if "restart" in env:
            lines.append("[environments.restart]")
            for key, value in env["restart"].items():
                lines.append(f"{key} = {json.dumps(value)}")
        lines.append("")
    return "\n".join(lines)


class WorkloadTest(unittest.TestCase):
    def load(self, document, name="tansu", environment="disposable"):
        inventory = Inventory.load(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            write_workload_toml(directory, name, workload_toml_text(document))
            return deploy.load_workload(Path(directory), name, environment, inventory)

    def load_error(self, document, fragment, name="tansu", environment="disposable"):
        inventory = Inventory.load(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            write_workload_toml(directory, name, workload_toml_text(document))
            with self.assertRaises(DeployError) as context:
                deploy.load_workload(Path(directory), name, environment, inventory)
        self.assertIn(fragment, str(context.exception))

    def test_valid_workload(self):
        desired = self.load(workload_document())
        self.assertEqual(desired.label, "tansu:disposable@lisa")
        self.assertEqual(desired.root, "/opt/tansu")
        self.assertEqual(desired.services, ("tansu",))
        self.assertEqual(desired.probe.expect, "ok")
        self.assertEqual(desired.retain, 2)

    def test_restart_is_absent_by_default(self):
        self.assertIsNone(self.load(workload_document()).restart)

    def test_restart_is_parsed(self):
        document = workload_document()
        document["environments"][0]["restart"] = {"command": "stuff-restart {service}", "timeout": 900}
        desired = self.load(document)
        self.assertEqual(desired.restart, deploy.Restart(command="stuff-restart {service}", timeout=900))
        document["environments"][0]["restart"]["timeout"] = 3600
        self.assertEqual(self.load(document).restart.timeout, 3600)

    def test_malformed_restart_is_refused(self):
        valid = {"command": "stuff-restart {service}", "timeout": 900}
        for change, fragment in (
            ({"command": "stuff-restart"}, "{service}"),
            ({"command": "stuff-restart {name} {service}"}, "unknown placeholder"),
            ({"command": "stuff-restart {service"}, "unbalanced"),
            ({"command": ""}, "non-empty string"),
            ({"command": 1}, "non-empty string"),
            ({"timeout": 0}, "at least 1"),
            ({"timeout": 3601}, "at most 3600"),
            ({"timeout": True}, "integer"),
            ({"timeout": "900"}, "integer"),
            ({"extra": "x"}, "unknown key"),
        ):
            document = workload_document()
            document["environments"][0]["restart"] = {**valid, **change}
            with self.subTest(change=change):
                self.load_error(document, fragment)
        for key in valid:
            document = workload_document()
            document["environments"][0]["restart"] = {name: value for name, value in valid.items() if name != key}
            with self.subTest(missing=key):
                self.load_error(document, "missing")

    def test_check_desired_refuses_a_restart_the_parser_would_refuse(self):
        desired = self.load(workload_document())
        for restart, fragment in (
            (deploy.Restart(command="stuff-restart", timeout=60), "{service}"),
            (deploy.Restart(command="stuff-restart {service}", timeout=0), "timeout"),
            (deploy.Restart(command="stuff-restart {service}", timeout=3601), "timeout"),
        ):
            with self.subTest(restart=restart):
                with self.assertRaises(DeployError) as context:
                    deploy.check_desired(replace(desired, restart=restart))
                self.assertIn(fragment, str(context.exception))

    def test_restart_on_release_defaults_to_true_and_parses_false(self):
        document = workload_document()
        self.assertTrue(self.load(document).restart_on_release)
        document["environments"][0]["restart_on_release"] = False
        self.assertFalse(self.load(document).restart_on_release)
        document["environments"][0]["restart_on_release"] = True
        self.assertTrue(self.load(document).restart_on_release)

    def test_restart_on_release_must_be_a_boolean(self):
        for value in ("false", 0, 1):
            document = workload_document()
            document["environments"][0]["restart_on_release"] = value
            with self.subTest(value=value):
                self.load_error(document, "expected a boolean")

    def test_skipping_the_restart_is_refused_when_the_config_runs_from_the_release_tree(self):
        for content in (
            "command=/opt/tansu/current/tansu\n",
            "command=/opt/tansu/current\n",
            "exec /opt/tansu/current/bin/run --serve\n",
        ):
            document = workload_document()
            document["environments"][0]["restart_on_release"] = False
            document["environments"][0]["config"][0]["content"] = content
            with self.subTest(content=content):
                self.load_error(document, "restart_on_release")
                document["environments"][0]["restart_on_release"] = True
                self.assertTrue(self.load(document).restart_on_release)

    def test_skipping_the_restart_allows_config_that_names_other_paths(self):
        document = workload_document()
        document["environments"][0]["restart_on_release"] = False
        document["environments"][0]["config"][0]["content"] = (
            "command=/opt/other/current/run\nlog=/opt/tansu/current-log\nroot=/opt/tansu/releases/x\n"
        )
        self.assertFalse(self.load(document).restart_on_release)

    def test_committed_vm_watchdog_restarts_on_release(self):
        inventory = Inventory.load(ROOT)
        desired = deploy.load_workload(ROOT, "stuff", "vm-watchdog", inventory)
        self.assertTrue(desired.restart_on_release)
        self.assertTrue(any("/opt/stuff-vm-watchdog/current/" in entry.content for entry in desired.config))

    def test_missing_file_is_refused(self):
        inventory = Inventory.load(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(DeployError) as context:
                deploy.load_workload(Path(directory), "tansu", "disposable", inventory)
        self.assertIn("missing", str(context.exception))

    def test_name_mismatch_is_refused(self):
        document = workload_document(workload="stats")
        self.load_error(document, "does not match file", name="tansu")

    def test_missing_environment_is_refused(self):
        self.load_error(workload_document(), "exactly one", environment="production")

    def test_unserved_host_is_refused(self):
        document = workload_document()
        document["environments"][0]["host"] = "threadripper"
        self.load_error(document, "serves no")

    def test_production_disposable_is_refused(self):
        document = workload_document()
        document["environments"][0]["name"] = "production"
        self.load_error(document, "must not be disposable", environment="production")

    def test_shallow_root_is_refused(self):
        document = workload_document()
        document["environments"][0]["root"] = "/opt"
        self.load_error(document, "below a base")

    def test_config_inside_root_is_refused(self):
        document = workload_document()
        document["environments"][0]["config"][0]["path"] = "/opt/tansu/env"
        self.load_error(document, "outside the release root")

    def test_account_and_secrets_are_parsed(self):
        document = workload_document()
        document["environments"][0]["account"] = {"name": "tansu", "home": "/var/lib/tansu"}
        document["environments"][0]["secret"] = [{"path": "/etc/tansu/stats.env", "owner": "root:tansu", "mode": "0640"}]
        desired = self.load(document)
        self.assertEqual(desired.account, deploy.Account(name="tansu", home="/var/lib/tansu"))
        self.assertEqual(desired.secrets, (deploy.SecretFile(path="/etc/tansu/stats.env", owner="root:tansu", mode="0640"),))
        self.assertIsNone(self.load(workload_document()).account)

    def test_malformed_preparation_is_refused(self):
        secret = {"path": "/etc/tansu/stats.env", "owner": "root:tansu", "mode": "0640"}
        for change, fragment in (
            ({"account": {"name": "Tansu", "home": "/var/lib/tansu"}}, "account name"),
            ({"account": {"name": "tansu", "home": "var/lib"}}, "absolute path"),
            ({"account": {"name": "tansu"}}, "home"),
            ({"secret": [{**secret, "mode": "0644"}]}, "no access for others"),
            ({"secret": [{**secret, "owner": "root"}]}, "USER:GROUP"),
            ({"secret": [{**secret, "path": "/etc/tansu/$(id).env"}]}, "letters, digits"),
            ({"secret": [secret, secret]}, "appears once"),
            ({"secret": [{**secret, "path": "/etc/synth.env"}]}, "cannot also be a rendered config file"),
        ):
            with self.subTest(change):
                document = workload_document()
                document["environments"][0]["config"][0]["path"] = "/etc/synth.env"
                document["environments"][0].update(change)
                self.load_error(document, fragment)


def container_workload_document(**overrides):
    document = {
        "schema": 2,
        "workload": "discover",
        "environments": [
            {
                "name": "iac-preview",
                "host": "lisa",
                "disposable": True,
                "kind": "container",
                "mode": "iac-preview",
                "container": "discover-iac-preview-workerd",
                "port": 18466,
                "health_host": "hq-iac-preview.17166969.xyz",
                "install_root": "/home/josh/.work/discover-iac-preview",
                "staging_root": "/home/josh/.cache/discover-iac-preview",
                "activator": ["node", "{stage}/activate.mjs", "{mode}", "{release}", "{stage}"],
                "mounts": [
                    "/app",
                    "/app/wrangler.json",
                    "/state",
                    "/etc/ssl/certs/ca-certificates.crt",
                ],
                "probe": {
                    "command": "curl -fsS -H 'Host: {health_host}' http://127.0.0.1:{port}/healthz",
                    "expect": '"ok":true',
                    "timeout": 10,
                    "release_field": "release",
                },
            }
        ],
    }
    document.update(overrides)
    return document


class ContainerWorkloadTest(unittest.TestCase):
    def load(self, document):
        inventory = Inventory.load(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            write_workload_toml(directory, "discover", workload_toml_text(document))
            return deploy.load_workload(Path(directory), "discover", "iac-preview", inventory)

    def load_error(self, document, fragment):
        inventory = Inventory.load(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            write_workload_toml(directory, "discover", workload_toml_text(document))
            with self.assertRaises(DeployError) as context:
                deploy.load_workload(Path(directory), "discover", "iac-preview", inventory)
        self.assertIn(fragment, str(context.exception))

    def test_valid_container_workload(self):
        desired = self.load(container_workload_document())
        self.assertIsInstance(desired, deploy.ContainerDesired)
        self.assertEqual(desired.target.label, "discover:iac-preview@lisa")
        self.assertEqual(desired.mode, "iac-preview")
        self.assertEqual(desired.container, "discover-iac-preview-workerd")
        self.assertEqual(desired.port, 18466)
        self.assertEqual(desired.mounts[0], "/app")
        self.assertEqual(desired.probe.release_field, "release")
        self.assertIn("http://127.0.0.1:18466/healthz", desired.probe.command)
        self.assertIn("hq-iac-preview.17166969.xyz", desired.probe.command)

    def test_native_field_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["root"] = "/opt/tansu"
        self.load_error(document, "unknown key")

    def test_missing_activator_is_refused(self):
        document = container_workload_document()
        del document["environments"][0]["activator"]
        self.load_error(document, "missing required field")

    def test_unknown_activator_placeholder_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["activator"][1] = "{stage}/activate-{nope}.mjs"
        self.load_error(document, "unknown placeholder")

    def test_relative_mount_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["mounts"][0] = "app"
        self.load_error(document, "absolute path")

    def test_duplicate_mount_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["mounts"][1] = "/app"
        self.load_error(document, "duplicate mount")

    def test_bad_port_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["port"] = 70000
        self.load_error(document, "TCP port")

    def test_bad_release_field_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["probe"]["release_field"] = "not a key"
        self.load_error(document, "JSON key")

    def test_backup_is_parsed(self):
        document = container_workload_document()
        document["environments"][0]["backup"] = {"path": "/state/backup.tar", "export": "make-backup", "restore": "load-backup", "timeout": 60}
        desired = self.load(document)
        self.assertEqual(desired.backup, deploy.Backup(path="/state/backup.tar", export="make-backup", restore="load-backup", timeout=60))
        document["environments"][0]["backup"]["settle"] = "drop-previous"
        self.assertEqual(self.load(document).backup.settle, "drop-previous")

    def test_malformed_backup_is_refused(self):
        for change, fragment in (
            ({"path": "state/backup.tar"}, "absolute path"),
            ({"path": "/state/../backup.tar"}, "absolute path"),
            ({"path": "/state/it's.tar"}, "absolute path"),
            ({"timeout": 0}, "timeout"),
            ({"settle": 1}, "settle"),
            ({"extra": "x"}, "unknown key"),
        ):
            document = container_workload_document()
            backup = {"path": "/state/backup.tar", "export": "make-backup", "restore": "load-backup", "timeout": 60}
            backup.update(change)
            document["environments"][0]["backup"] = backup
            with self.subTest(change=change):
                self.load_error(document, fragment)

    def test_a_container_environment_refuses_restart_on_release(self):
        document = container_workload_document()
        document["environments"][0]["restart_on_release"] = False
        self.load_error(document, "unknown key")

    def test_a_container_environment_refuses_restart(self):
        document = container_workload_document()
        document["environments"][0]["restart"] = {"command": "stuff-restart {service}", "timeout": 900}
        self.load_error(document, "unknown key")

    def test_environment_level_release_field_is_refused(self):
        document = container_workload_document()
        document["environments"][0]["release_field"] = "release"
        self.load_error(document, "unknown key")


if __name__ == "__main__":
    unittest.main()
