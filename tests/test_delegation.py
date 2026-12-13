import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from dataclasses import dataclass
from pathlib import Path

from tools.iac.close import SIBLING_OVERRIDE
from tools.iac.inventory import Inventory

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = Path(__file__).resolve().parent / "fixtures" / "delegation"
BLOCK = FIXTURES / "require-iac.sh"
BLOCK_TEXT = BLOCK.read_text(encoding="utf-8")
INTEGRATION = FIXTURES / "integration.toml"
SIBLINGS_ENV = "IAC_SIBLINGS"
REQUIRE_ENV = "IAC_REQUIRE_SIBLINGS"
SIBLING_SCOPES = ("stats", "stuff", "discover", "usr")
SIBLING_FILES = {
    "stats": (("deploy/deploy-host.sh", "sh"),),
    "stuff": (("Makefile", "make"),),
    "discover": (("Makefile", "make"), ("deploy/workerd/deploy.sh", "workload")),
    "usr": (("tailscale/Makefile", "make"), ("host/setup-deploy", "sh")),
}
SCOPES = {
    "stats": ("stats", "lisa"),
    "stuff": ("stuff", ""),
    "discover": ("discover", "lisa"),
    "usr": ("usr", ""),
}
REVISION = re.compile(r"^[0-9a-f]{40}$")


class ContractError(Exception):
    pass


@dataclass(frozen=True)
class Contract:
    scope: str
    repository: str
    worktree: str
    remote: str
    revision: str


def load_contracts(path: Path = INTEGRATION) -> dict[str, Contract]:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    if data.get("schema") != 1:
        raise ContractError(f"{path}: schema is not 1")
    scopes = data.get("scopes")
    if not isinstance(scopes, dict) or set(scopes) != set(SIBLING_SCOPES):
        raise ContractError(f"{path}: scopes must name {', '.join(SIBLING_SCOPES)}")
    contracts = {}
    for scope in SIBLING_SCOPES:
        entry = scopes[scope]
        if not isinstance(entry, dict):
            raise ContractError(f"{path}: scopes.{scope} must be a table")
        missing = [
            key
            for key in ("repository", "worktree", "remote", "revision")
            if not isinstance(entry.get(key), str) or not entry[key]
        ]
        if missing:
            raise ContractError(f"{path}: scopes.{scope} is missing {', '.join(missing)}")
        if REVISION.match(entry["revision"]) is None:
            raise ContractError(
                f"{path}: scopes.{scope}.revision must be a full 40-character revision"
            )
        contracts[scope] = Contract(
            scope=scope,
            repository=entry["repository"],
            worktree=entry["worktree"],
            remote=entry["remote"],
            revision=entry["revision"],
        )
    return contracts


def resolve_sibling(
    contract: Contract, roots: tuple[Path, ...], override: str = ""
) -> Path | None:
    if override:
        path = Path(override).expanduser()
        if not path.is_dir():
            raise ContractError(
                f"{SIBLING_OVERRIDE.format(contract.scope.upper())} points at {path}, "
                "which is not a directory"
            )
        return path
    for root in roots:
        candidate = Path(root) / contract.repository / ".work" / "wt" / contract.worktree
        if candidate.is_dir():
            return candidate
    return None


def checkout_revision(path: Path) -> str:
    result = subprocess.run(
        ["git", "-C", str(path), "rev-parse", "HEAD"],
        text=True,
        capture_output=True,
    )
    if result.returncode != 0:
        raise ContractError(
            f"cannot read the revision at {path}: {result.stderr.strip() or 'git failed'}"
        )
    return result.stdout.strip()


def verify_revision(contract: Contract, path: Path) -> None:
    head = checkout_revision(path)
    if head != contract.revision:
        raise ContractError(
            f"{contract.scope}: {path} is at {head}, expected {contract.revision} "
            "from tests/fixtures/delegation/integration.toml"
        )


STATS_MAPPING = r'''field() {
  printf '%s\n' "$inventory" | jaq -r --arg host "$name" --arg field "$1" ".hosts[] | select(.id == \$host) | .[\$field] // \"\""
}
transport=$(field transport)
init=$(field init)
elevate=$(field elevate)
ssh=$(field ssh)
ssh_config=$(field ssh_config)
ssh_host=$(field ssh_host)
placement=$(field placement)
target=$(jaq -er --arg host "$name" ".hosts[\$host].target" "$STATS_MANIFEST")
case "$transport" in
  ssh|ssh_config|guest_ssh) ;;
  *) printf 'deploy: %s has unsupported transport %s\n' "$name" "$transport" >&2; exit 1 ;;
esac
case "$init" in
  openrc|systemd) ;;
  *) printf 'deploy: %s has unsupported init %s\n' "$name" "$init" >&2; exit 1 ;;
esac
elevate_raw=$elevate
case "$elevate" in
  sudo|doas) ;;
  root|none) elevate= ;;
  *) printf 'deploy: %s has unsupported elevation %s\n' "$name" "$elevate" >&2; exit 1 ;;
esac
printf 'name=%s\n' "$name"
printf 'transport=%s\n' "$transport"
printf 'init=%s\n' "$init"
printf 'elevate=%s\n' "$elevate"
printf 'elevate_raw=%s\n' "$elevate_raw"
printf 'ssh=%s\n' "$ssh"
printf 'ssh_config=%s\n' "$ssh_config"
printf 'ssh_host=%s\n' "$ssh_host"
printf 'placement=%s\n' "$placement"
printf 'target=%s\n' "$target"
'''
STATS_COMMAND = (
    "set -eu\nname=$1\niac_scope=stats\niac_host=$name\n"
    + BLOCK_TEXT
    + "\n"
    + STATS_MAPPING
)


def make_recipe(scope: str, host: str = "") -> str:
    body = [line.replace("$", "$$") for line in BLOCK_TEXT.splitlines() if line]
    joined = " \\\n\t".join(
        line if index == len(body) - 1 else f"{line};"
        for index, line in enumerate(body)
    )
    return f"\t@set -eu; iac_scope={scope}; iac_host={host}; \\\n\t{joined}"


def normalize(text: str) -> str:
    text = text.replace("$$", "$")
    text = re.sub(r"\\\n", " ", text)
    text = re.sub(r"\s+", " ", text)
    return text.strip()


class Delegation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.good = json.dumps(Inventory.load(ROOT).to_json(), sort_keys=True)

    def setUp(self) -> None:
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.tools = self.root / "tools"
        self.tools.mkdir()
        jaq = shutil.which("jaq")
        self.assertIsNotNone(jaq, "jaq is required")
        (self.tools / "jaq").symlink_to(jaq)
        self.base_path = f"{self.tools}:/usr/sbin:/sbin:/usr/bin:/bin"
        self.log = self.root / "iac.log"
        self.log.write_text("", encoding="utf-8")
        self.inventory = self.root / "inventory.json"
        self.inventory.write_text(self.good, encoding="utf-8")

    def shim(self, root: Path) -> Path:
        path = root / "bin" / "iac"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            "#!/bin/sh\n"
            'printf \'%s %s\\n\' "$0" "$*" >> "$IAC_TEST_LOG"\n'
            'if [ -n "${IAC_TEST_STATUS:-}" ]; then exit "$IAC_TEST_STATUS"; fi\n'
            '[ -n "${IAC_TEST_INVENTORY:-}" ] || exit 1\n'
            '/bin/cat "$IAC_TEST_INVENTORY"\n',
            encoding="utf-8",
        )
        path.chmod(0o755)
        return path

    def env(self, path: str | None = None, **values: str) -> dict[str, str]:
        env = {
            "HOME": str(self.root),
            "PATH": self.base_path if path is None else path,
            "TMPDIR": str(self.root),
            "LC_ALL": "C",
            "IAC_TEST_LOG": str(self.log),
            "IAC_TEST_INVENTORY": str(self.inventory),
        }
        env.update(values)
        return env

    def run_contract(
        self, scope: str, host: str = "", shell: str = "sh", **values: str
    ) -> subprocess.CompletedProcess[str]:
        env = self.env(**values)
        env["iac_scope"] = scope
        env["iac_host"] = host
        return subprocess.run(
            [shell, "-eu", str(BLOCK)],
            cwd=self.root,
            env=env,
            text=True,
            capture_output=True,
        )

    def test_iac_root_resolution(self) -> None:
        root = self.root / "iac-root"
        shim = self.shim(root)
        result = self.run_contract("stats", "lisa", IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 0, result.stderr)
        line = self.log.read_text(encoding="utf-8").splitlines()[0]
        self.assertEqual(line, f"{shim} inventory --json")

    def test_path_resolution(self) -> None:
        root = self.root / "path-root"
        shim = self.shim(root)
        result = self.run_contract("stats", "lisa", path=f"{shim.parent}:{self.base_path}")
        self.assertEqual(result.returncode, 0, result.stderr)
        line = self.log.read_text(encoding="utf-8").splitlines()[0]
        self.assertEqual(line, f"{shim} inventory --json")

    def test_iac_root_wins_over_path(self) -> None:
        root = self.root / "iac-root"
        shim = self.shim(root)
        other = self.root / "path-root"
        self.shim(other)
        result = self.run_contract(
            "stats",
            "lisa",
            IAC_ROOT=str(root),
            path=f"{other}/bin:{self.base_path}",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        line = self.log.read_text(encoding="utf-8").splitlines()[0]
        self.assertEqual(line, f"{shim} inventory --json")

    def test_missing_iac_fails_closed_without_sibling_fallback(self) -> None:
        for relative in ("iac", "sibling/iac"):
            decoy = self.root / relative / "bin" / "iac"
            decoy.parent.mkdir(parents=True)
            decoy.write_text(
                f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{self.log}'\nexit 9\n",
                encoding="utf-8",
            )
            decoy.chmod(0o755)
        result = self.run_contract("stats", "lisa")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("set IAC_ROOT", result.stderr)
        self.assertEqual(self.log.read_text(encoding="utf-8"), "")

    def test_invalid_iac_root_does_not_fall_back_to_path(self) -> None:
        root = self.root / "path-root"
        shim = self.shim(root)
        result = self.run_contract(
            "stats",
            "lisa",
            IAC_ROOT=str(self.root / "absent"),
            path=f"{shim.parent}:{self.base_path}",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("set IAC_ROOT", result.stderr)
        self.assertEqual(self.log.read_text(encoding="utf-8"), "")

    def test_schema_mismatch_fails_closed(self) -> None:
        inventory = json.loads(self.good)
        inventory["schema"] = 2
        self.inventory.write_text(json.dumps(inventory), encoding="utf-8")
        root = self.root / "iac-root"
        self.shim(root)
        result = self.run_contract("stats", "lisa", IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("schema is not 1", result.stderr)

    def test_malformed_inventory_fails_closed(self) -> None:
        self.inventory.write_text("{not json", encoding="utf-8")
        root = self.root / "iac-root"
        self.shim(root)
        result = self.run_contract("stats", "lisa", IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("schema is not 1", result.stderr)

    def test_inventory_failure_fails_closed(self) -> None:
        root = self.root / "iac-root"
        self.shim(root)
        result = self.run_contract(
            "stats", "lisa", IAC_ROOT=str(root), IAC_TEST_STATUS="3"
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("cannot read the inventory", result.stderr)

    def test_unknown_host_fails_closed(self) -> None:
        root = self.root / "iac-root"
        self.shim(root)
        result = self.run_contract("stats", "ghost", IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not describe host ghost in scope stats", result.stderr)

    def test_host_outside_scope_fails_closed(self) -> None:
        root = self.root / "iac-root"
        self.shim(root)
        for scope in ("stats", "stuff", "discover"):
            result = self.run_contract(scope, "m1-max", IAC_ROOT=str(root))
            self.assertEqual(result.returncode, 1, scope)
            self.assertIn("does not describe host m1-max", result.stderr)

    def test_unknown_scope_fails_closed(self) -> None:
        root = self.root / "iac-root"
        self.shim(root)
        result = self.run_contract("ghost", "", IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not describe scope ghost", result.stderr)

    def test_each_scope_and_host_is_accepted(self) -> None:
        root = self.root / "iac-root"
        self.shim(root)
        inventory = json.loads(self.good)
        members = {
            scope["id"]: tuple(scope["hosts"]) for scope in inventory["scopes"]
        }
        for scope, host in SCOPES.values():
            result = self.run_contract(scope, host, IAC_ROOT=str(root))
            self.assertEqual(result.returncode, 0, f"{scope}:{host}: {result.stderr}")
            for member in members[scope][:1]:
                result = self.run_contract(scope, member, IAC_ROOT=str(root))
                self.assertEqual(
                    result.returncode, 0, f"{scope}:{member}: {result.stderr}"
                )

    def test_contract_under_dash(self) -> None:
        dash = shutil.which("dash")
        if dash is None:
            self.skipTest("dash is not installed")
        root = self.root / "iac-root"
        self.shim(root)
        result = self.run_contract("stats", "lisa", shell=dash, IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 0, result.stderr)
        result = self.run_contract("stats", "ghost", shell=dash, IAC_ROOT=str(root))
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not describe host ghost in scope stats", result.stderr)

    def test_makefile_recipe_fails_closed(self) -> None:
        fixture = self.root / "Makefile"
        fixture.write_text(
            "require-iac:\n"
            f"{make_recipe('stuff')}\n"
            "\n"
            "deploy: require-iac\n"
            "\t@printf 'deployed\\n'\n",
            encoding="utf-8",
        )
        result = subprocess.run(
            ["make", "-f", str(fixture), "deploy"],
            cwd=self.root,
            env=self.env(),
            text=True,
            capture_output=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("deployed", result.stdout)
        self.assertIn("set IAC_ROOT", result.stderr)
        self.assertEqual(self.log.read_text(encoding="utf-8"), "")

    def test_makefile_recipe_delegates(self) -> None:
        root = self.root / "iac-root"
        shim = self.shim(root)
        fixture = self.root / "Makefile"
        fixture.write_text(
            "require-iac:\n"
            f"{make_recipe('discover', 'lisa')}\n"
            "\n"
            "deploy: require-iac\n"
            "\t@printf 'deployed\\n'\n",
            encoding="utf-8",
        )
        result = subprocess.run(
            ["make", "-f", str(fixture), "deploy"],
            cwd=self.root,
            env=self.env(IAC_ROOT=str(root)),
            text=True,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("deployed", result.stdout)
        self.assertIn(f"{shim} inventory --json", self.log.read_text(encoding="utf-8"))

    def test_stats_field_mapping(self) -> None:
        manifest = self.root / "hosts.json"
        manifest.write_text(
            json.dumps(
                {
                    "hosts": {
                        "lisa": {"target": "x86_64-unknown-linux-musl"},
                        "threadripper": {"target": "x86_64-unknown-linux-musl"},
                        "stuff-primary": {"target": "x86_64-unknown-linux-musl"},
                        "stats-recovery-vm": {"target": "x86_64-unknown-linux-musl"},
                    }
                }
            ),
            encoding="utf-8",
        )
        root = self.root / "iac-root"
        self.shim(root)
        expected = {
            "lisa": {
                "transport": "ssh",
                "ssh": "josh@lisa",
                "ssh_config": "",
                "ssh_host": "",
                "init": "openrc",
                "elevate": "doas",
                "elevate_raw": "doas",
                "placement": "",
            },
            "threadripper": {
                "transport": "ssh",
                "ssh": "josh@threadripper",
                "ssh_config": "",
                "ssh_host": "",
                "init": "openrc",
                "elevate": "doas",
                "elevate_raw": "doas",
                "placement": "",
            },
            "stuff-primary": {
                "transport": "ssh_config",
                "ssh": "",
                "ssh_config": "~/.config/stuff/primary/ssh_config",
                "ssh_host": "stuff-primary",
                "init": "openrc",
                "elevate": "",
                "elevate_raw": "root",
                "placement": "threadripper",
            },
            "stats-recovery-vm": {
                "transport": "guest_ssh",
                "ssh": "",
                "ssh_config": "",
                "ssh_host": "",
                "init": "openrc",
                "elevate": "",
                "elevate_raw": "root",
                "placement": "threadripper",
            },
        }
        command = self.root / "stats-deploy.sh"
        command.write_text(STATS_COMMAND, encoding="utf-8")
        for host, fields in expected.items():
            env = self.env(
                IAC_ROOT=str(root),
                STATS_MANIFEST=str(manifest),
            )
            result = subprocess.run(
                ["sh", "-eu", str(command), host],
                cwd=self.root,
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, f"{host}: {result.stderr}")
            values = dict(
                line.split("=", 1)
                for line in result.stdout.splitlines()
                if "=" in line
            )
            for key, value in fields.items():
                self.assertEqual(values.get(key), value, f"{host}.{key}")
            self.assertEqual(values.get("target"), "x86_64-unknown-linux-musl")

    def test_app_build_test_package_without_iac(self) -> None:
        app = self.root / "app"
        app.mkdir()
        (app / "Makefile").write_text(
            "check:\n"
            "\t@printf 'check:ok\\n'\n"
            "\n"
            "test: check\n"
            "\t@printf 'test:ok\\n'\n"
            "\n"
            "package: test\n"
            "\t@printf 'package:ok\\n'\n",
            encoding="utf-8",
        )
        for target, marker in (
            ("check", "check:ok"),
            ("test", "test:ok"),
            ("package", "package:ok"),
        ):
            result = subprocess.run(
                ["make", "-C", str(app), target],
                env=self.env(IAC_ROOT=str(self.root / "absent")),
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(marker, result.stdout)
        self.assertEqual(self.log.read_text(encoding="utf-8"), "")


class IntegrationContractTests(unittest.TestCase):
    def test_contract_covers_every_scope(self) -> None:
        contracts = load_contracts()
        self.assertEqual(set(contracts), set(SIBLING_SCOPES))
        for scope, contract in contracts.items():
            with self.subTest(scope=scope):
                self.assertEqual(contract.scope, scope)
                self.assertTrue(contract.remote.startswith("https://github.com/"))
                self.assertRegex(contract.revision, REVISION)

    def test_wrong_revision_fails(self) -> None:
        path = Path(self.enterContext(tempfile.TemporaryDirectory()))
        subprocess.run(["git", "-C", str(path), "init", "-q"], check=True)
        subprocess.run(
            [
                "git",
                "-C",
                str(path),
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "commit",
                "-q",
                "--allow-empty",
                "-m",
                "fixture",
            ],
            check=True,
        )
        contract = Contract(
            scope="stats",
            repository="stats",
            worktree="iac-13-stats",
            remote="https://github.com/joshuarli/stats.git",
            revision="0" * 40,
        )
        with self.assertRaises(ContractError) as raised:
            verify_revision(contract, path)
        self.assertIn(contract.revision, str(raised.exception))

    def test_matching_revision_passes(self) -> None:
        path = Path(self.enterContext(tempfile.TemporaryDirectory()))
        subprocess.run(["git", "-C", str(path), "init", "-q"], check=True)
        subprocess.run(
            [
                "git",
                "-C",
                str(path),
                "-c",
                "user.name=fixture",
                "-c",
                "user.email=fixture@example.invalid",
                "commit",
                "-q",
                "--allow-empty",
                "-m",
                "fixture",
            ],
            check=True,
        )
        contract = Contract(
            scope="stats",
            repository="stats",
            worktree="iac-13-stats",
            remote="https://github.com/joshuarli/stats.git",
            revision=checkout_revision(path),
        )
        verify_revision(contract, path)

    def test_scope_override_wins_over_roots(self) -> None:
        contract = load_contracts()["stats"]
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        layout = root / contract.repository / ".work" / "wt" / contract.worktree
        layout.mkdir(parents=True)
        override = root / "checkout"
        override.mkdir()
        self.assertEqual(
            resolve_sibling(contract, (root,), str(override)), override
        )
        self.assertEqual(resolve_sibling(contract, (root,)), layout)

    def test_absent_checkout_is_not_an_error(self) -> None:
        contract = load_contracts()["stuff"]
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.assertIsNone(resolve_sibling(contract, (root,)))

    def test_override_must_exist(self) -> None:
        contract = load_contracts()["usr"]
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        with self.assertRaises(ContractError) as raised:
            resolve_sibling(contract, (root,), str(root / "absent"))
        self.assertIn("IAC_SIBLING_USR", str(raised.exception))


class SiblingDelegation(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        roots = os.environ.get(SIBLINGS_ENV)
        if roots is None:
            roots = str(Path.home() / "repos")
        cls.roots = tuple(
            Path(item).expanduser() for item in roots.split(":") if item
        )
        cls.require = os.environ.get(REQUIRE_ENV, "") == "1"
        cls.public_only = os.environ.get("IAC_HOSTED_PUBLIC_ONLY") == "1"
        cls.contracts = load_contracts()

    def requires_checkout(self, app: str) -> bool:
        return self.require and not (self.public_only and app == "discover")

    def find_checkout(self, app: str) -> Path | None:
        contract = self.contracts[app]
        override = os.environ.get(SIBLING_OVERRIDE.format(app.upper()), "")
        path: Path | None = None
        try:
            path = resolve_sibling(contract, self.roots, override)
            if path is not None:
                verify_revision(contract, path)
        except ContractError as error:
            self.fail(str(error))
        return path

    def checkout(self, app: str) -> Path:
        path = self.find_checkout(app)
        if path is None:
            contract = self.contracts[app]
            message = (
                f"{app} needs a checkout at {contract.revision}; set "
                f"{SIBLING_OVERRIDE.format(app.upper())} to one, or {SIBLINGS_ENV} "
                f"to a root holding {contract.repository}/.work/wt/{contract.worktree}"
            )
            if self.requires_checkout(app):
                self.fail(f"{REQUIRE_ENV} is set and {message}")
            self.skipTest(f"not compared: {message}")
        return path

    def sibling_files(self, app: str) -> dict[str, str]:
        worktree = self.checkout(app)
        files: dict[str, str] = {}
        for relative, _ in SIBLING_FILES[app]:
            path = worktree / relative
            self.assertTrue(path.is_file(), path)
            files[relative] = path.read_text(encoding="utf-8")
        return files

    def test_scripts_carry_the_accepted_block(self) -> None:
        for app in ("stats", "usr"):
            with self.subTest(app=app):
                files = self.sibling_files(app)
                for relative, kind in SIBLING_FILES[app]:
                    if kind != "sh":
                        continue
                    self.assertIn(
                        BLOCK_TEXT.strip(), files[relative], f"{app}:{relative}"
                    )
                if any(kind == "sh" for _, kind in SIBLING_FILES[app]):
                    self.assertTrue(
                        any(
                            f"iac_scope={SCOPES[app][0]}" in text
                            for text in files.values()
                        ),
                        app,
                    )

    def test_workload_scripts_package_and_deploy_through_iac(self) -> None:
        files = self.sibling_files("discover")
        script = files["deploy/workerd/deploy.sh"]
        self.assertIn('"$iac" package "discover:$mode"', script)
        self.assertIn('"$iac" deploy "discover:$mode"', script)
        self.assertNotIn("require-iac", files["Makefile"])

    def test_makefiles_carry_the_accepted_recipe(self) -> None:
        for app in ("stuff", "usr"):
            with self.subTest(app=app):
                files = self.sibling_files(app)
                recipe = normalize(make_recipe(*SCOPES[app]))
                makefiles = [
                    files[relative]
                    for relative, kind in SIBLING_FILES[app]
                    if kind == "make"
                ]
                self.assertTrue(makefiles, app)
                self.assertTrue(any(recipe in normalize(text) for text in makefiles), app)

    def test_stats_script_reaches_activation_with_iac_fields(self) -> None:
        worktree = self.checkout("stats")
        inventory = Path(self.enterContext(tempfile.TemporaryDirectory())) / "inventory.json"
        inventory.write_text(
            json.dumps(Inventory.load(ROOT).to_json(), sort_keys=True),
            encoding="utf-8",
        )
        with tempfile.TemporaryDirectory() as directory:
            binaries = Path(directory)
            log = binaries / "ssh.log"
            iac = binaries / "iac"
            iac.write_text(
                f'#!/bin/sh\n/bin/cat "{inventory}"\n', encoding="utf-8"
            )
            iac.chmod(0o755)
            ssh = binaries / "ssh"
            ssh.write_text(
                f'#!/bin/sh\nprintf \'%s\\n\' "$*" >> "{log}"\nprintf \'0\\n\'\n',
                encoding="utf-8",
            )
            ssh.chmod(0o755)
            env = {
                "HOME": str(Path.home()),
                "PATH": f"{binaries}:{os.environ.get('PATH', '/usr/sbin:/sbin:/usr/bin:/bin')}",
                "TMPDIR": str(binaries),
                "LC_ALL": "C",
            }
            expected = {
                "lisa": ["--", "josh@lisa"],
                "stuff-primary": [
                    "-F",
                    str(Path.home() / ".config/stuff/primary/ssh_config"),
                    "--",
                    "stuff-primary",
                ],
            }
            for host in expected:
                log.write_text("", encoding="utf-8")
                result = subprocess.run(
                    ["sh", "deploy/deploy-host.sh", host],
                    cwd=worktree,
                    env=env,
                    text=True,
                    capture_output=True,
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("run make agent-build", result.stderr)
                self.assertNotIn("inventory", result.stderr)
                self.assertIn(" ".join(expected[host]), log.read_text(encoding="utf-8"))
            dash = shutil.which("dash")
            if dash is not None:
                result = subprocess.run(
                    [dash, "deploy/deploy-host.sh", "stuff-primary"],
                    cwd=worktree,
                    env=env,
                    text=True,
                    capture_output=True,
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("run make agent-build", result.stderr)

    def test_app_paths_do_not_call_iac(self) -> None:
        checks = {
            "stats": [["make", "-n", "agent-test", "agent-build"]],
            "stuff": [["make", "-n", "build", "test", "worker-bundle"]],
            "discover": [["make", "-n", "check", "test", "cloud-build"]],
            "usr": [
                ["make", "-C", "tailscale", "check"],
                ["make", "-C", "tailscale", "-n", "apply"],
                ["sh", "-n", "host/setup-deploy"],
            ],
        }
        present = {}
        missing = []
        for app in checks:
            path = self.find_checkout(app)
            if path is None:
                missing.append(app)
            else:
                present[app] = path
        if missing:
            message = (
                f"{', '.join(missing)} have no pinned delegation checkout; set "
                "IAC_SIBLING_<SCOPE> or IAC_SIBLINGS"
            )
            if any(self.requires_checkout(app) for app in missing):
                self.fail(f"{REQUIRE_ENV} is set and {message}")
            print(f"delegation: not compared: {message}", file=sys.stderr)
        if not present:
            self.skipTest("no pinned delegation checkout is present")
        for app, worktree in present.items():
            with tempfile.TemporaryDirectory() as directory:
                poison = Path(directory)
                log = poison / "poison.log"
                log.write_text("", encoding="utf-8")
                shim = poison / "iac"
                shim.write_text(
                    f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{log}'\nexit 99\n",
                    encoding="utf-8",
                )
                shim.chmod(0o755)
                env = {
                    "HOME": str(Path.home()),
                    "PATH": f"{poison}:{os.environ.get('PATH', '/usr/sbin:/sbin:/usr/bin:/bin')}",
                    "TMPDIR": str(poison),
                    "LC_ALL": "C",
                }
                for command in checks[app]:
                    result = subprocess.run(
                        command,
                        cwd=worktree,
                        env=env,
                        text=True,
                        capture_output=True,
                    )
                    self.assertEqual(
                        result.returncode,
                        0,
                        f"{app}: {' '.join(command)}: {result.stderr}",
                    )
                self.assertEqual(log.read_text(encoding="utf-8"), "", app)


if __name__ == "__main__":
    unittest.main()
