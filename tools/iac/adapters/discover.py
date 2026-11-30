from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import shlex
import signal
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from ..inventory import Host, Inventory, InventoryError
from ..transport import Transport, TransportError
from . import AdapterError, RenderedFile

HOST = "lisa"
CONTRACT = "render/discover/contract.json"
MODES = ("production", "preview", "wine")
RELEASE = re.compile(r"^[0-9a-f]{12}$")
DESCRIPTOR_KEYS = {
    "name",
    "main",
    "no_bundle",
    "compatibility_date",
    "compatibility_flags",
    "durable_objects",
    "migrations",
    "r2_buckets",
    "assets",
    "vars",
}
DESCRIPTOR_VARS = (
    "AUTH_ADAPTER",
    "RUNTIME",
    "RELEASE",
    "ENVIRONMENT",
    "SPACE_NAME",
    "HQ_HOST",
    "RESEARCH_HOST",
    "HQ_ADMIN_HOST",
)
MODE_KEYS = {
    "container",
    "release",
    "port",
    "image",
    "user",
    "restart",
    "label",
    "release_path",
    "state",
    "config",
    "serve",
    "render",
    "descriptor",
}
CA_CERTIFICATE = "/etc/ssl/certs/ca-certificates.crt"


@dataclass(frozen=True)
class Mode:
    name: str
    container: str
    release: str
    port: int
    image: str
    user: str
    restart: str
    label: str | None
    release_path: str
    state: str
    config: str
    serve: str | None
    render_path: str
    descriptor: dict[str, Any]

    @property
    def command(self) -> tuple[str, ...]:
        base = ("/app/workerd", "serve", "--experimental")
        if self.serve is not None:
            return (*base, "/app/serve.capnp")
        return (*base, "--data-dir", "/state", "-s", "http=0.0.0.0:8080", "/app/wrangler.json")

    @property
    def mounts(self) -> tuple[tuple[str, str, bool], ...]:
        items = [
            ("/app", self.release_path, False),
            ("/state", self.state, True),
            ("/app/wrangler.json", self.config, False),
        ]
        if self.serve is not None:
            items.append(("/app/serve.capnp", self.serve, False))
        items.append((CA_CERTIFICATE, CA_CERTIFICATE, False))
        items.append(("/tmp", "", True))
        return tuple(items)


@dataclass(frozen=True)
class Contract:
    interval_ms: int
    retention: int
    cron: str
    modes: dict[str, Mode]


@dataclass(frozen=True)
class DrillReport:
    container: str
    health: dict[str, Any] | None
    errors: tuple[str, ...]


def _fail(location: str, message: str) -> None:
    raise AdapterError(f"{CONTRACT}: {location}: {message}")


def _table(value: Any, location: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        _fail(location, "expected a table")
    return value


def _array(value: Any, location: str) -> list[Any]:
    if not isinstance(value, list):
        _fail(location, "expected an array")
    return value


def _text(value: Any, location: str) -> str:
    if not isinstance(value, str) or not value:
        _fail(location, "expected a non-empty string")
    return value


def _integer(value: Any, location: str, *, positive: bool = False) -> int:
    if not isinstance(value, int) or isinstance(value, bool):
        _fail(location, "expected an integer")
    if positive and value <= 0:
        _fail(location, "expected a positive integer")
    return value


def _boolean(value: Any, location: str) -> bool:
    if not isinstance(value, bool):
        _fail(location, "expected a boolean")
    return value


def _known(table: dict[str, Any], allowed: set[str], location: str) -> None:
    for key in table:
        if key not in allowed:
            _fail(f"{location}.{key}", "unknown key")


def _required(table: dict[str, Any], key: str, location: str) -> Any:
    if key not in table:
        _fail(f"{location}.{key}", "missing required field")
    return table[key]


def _parse_descriptor(value: Any, location: str) -> dict[str, Any]:
    descriptor = _table(value, location)
    _known(descriptor, DESCRIPTOR_KEYS, location)
    for key in DESCRIPTOR_KEYS:
        if key not in descriptor:
            _fail(f"{location}.{key}", "missing required field")
    _text(descriptor["name"], f"{location}.name")
    _text(descriptor["main"], f"{location}.main")
    _boolean(descriptor["no_bundle"], f"{location}.no_bundle")
    _text(descriptor["compatibility_date"], f"{location}.compatibility_date")
    for index, flag in enumerate(_array(descriptor["compatibility_flags"], f"{location}.compatibility_flags")):
        _text(flag, f"{location}.compatibility_flags[{index}]")
    bindings = _table(descriptor["durable_objects"], f"{location}.durable_objects")
    for index, item in enumerate(_array(_required(bindings, "bindings", f"{location}.durable_objects"), f"{location}.durable_objects.bindings")):
        binding = _table(item, f"{location}.durable_objects.bindings[{index}]")
        _text(_required(binding, "name", f"{location}.durable_objects.bindings[{index}]"), f"{location}.durable_objects.bindings[{index}].name")
        _text(
            _required(binding, "class_name", f"{location}.durable_objects.bindings[{index}]"),
            f"{location}.durable_objects.bindings[{index}].class_name",
        )
    for index, item in enumerate(_array(descriptor["migrations"], f"{location}.migrations")):
        migration = _table(item, f"{location}.migrations[{index}]")
        _text(_required(migration, "tag", f"{location}.migrations[{index}]"), f"{location}.migrations[{index}].tag")
        _array(_required(migration, "new_sqlite_classes", f"{location}.migrations[{index}]"), f"{location}.migrations[{index}].new_sqlite_classes")
    for index, item in enumerate(_array(descriptor["r2_buckets"], f"{location}.r2_buckets")):
        bucket = _table(item, f"{location}.r2_buckets[{index}]")
        _text(_required(bucket, "binding", f"{location}.r2_buckets[{index}]"), f"{location}.r2_buckets[{index}].binding")
        _text(
            _required(bucket, "bucket_name", f"{location}.r2_buckets[{index}]"),
            f"{location}.r2_buckets[{index}].bucket_name",
        )
    assets = descriptor["assets"]
    if assets is not None:
        table = _table(assets, f"{location}.assets")
        _text(_required(table, "binding", f"{location}.assets"), f"{location}.assets.binding")
        _text(_required(table, "directory", f"{location}.assets"), f"{location}.assets.directory")
        _boolean(_required(table, "run_worker_first", f"{location}.assets"), f"{location}.assets.run_worker_first")
    variables = _table(descriptor["vars"], f"{location}.vars")
    if set(variables) != set(DESCRIPTOR_VARS):
        _fail(f"{location}.vars", "expected exactly " + ", ".join(DESCRIPTOR_VARS))
    for key in DESCRIPTOR_VARS:
        _text(variables[key], f"{location}.vars.{key}")
    return descriptor


def _mode(name: str, value: Any) -> Mode:
    location = f"modes.{name}"
    raw = _table(value, location)
    _known(raw, MODE_KEYS, location)
    for key in MODE_KEYS:
        if key not in raw:
            _fail(f"{location}.{key}", "missing required field")
    container = _text(raw["container"], f"{location}.container")
    release = _text(raw["release"], f"{location}.release")
    if not RELEASE.fullmatch(release):
        _fail(f"{location}.release", "expected a 12-hex release")
    port = _integer(raw["port"], f"{location}.port", positive=True)
    if port > 65535:
        _fail(f"{location}.port", "expected a port between 1 and 65535")
    image = _text(raw["image"], f"{location}.image")
    user = _text(raw["user"], f"{location}.user")
    restart = _text(raw["restart"], f"{location}.restart")
    label_value = raw["label"]
    label = None if label_value is None else _text(label_value, f"{location}.label")
    release_path = _text(raw["release_path"], f"{location}.release_path")
    state = _text(raw["state"], f"{location}.state")
    config = _text(raw["config"], f"{location}.config")
    serve_value = raw["serve"]
    serve = None if serve_value is None else _text(serve_value, f"{location}.serve")
    render_path = _text(raw["render"], f"{location}.render")
    for key, value_text in (
        ("release_path", release_path),
        ("state", state),
        ("config", config),
        ("serve", serve),
        ("render", render_path),
    ):
        if value_text is not None and not value_text.startswith("/") and key != "render":
            _fail(f"{location}.{key}", "expected an absolute path")
    render = Path(render_path)
    if render.is_absolute() or any(part in {"", ".", ".."} for part in render.parts):
        _fail(f"{location}.render", "expected a relative path inside the repository")
    return Mode(
        name=name,
        container=container,
        release=release,
        port=port,
        image=image,
        user=user,
        restart=restart,
        label=label,
        release_path=release_path,
        state=state,
        config=config,
        serve=serve,
        render_path=render_path,
        descriptor=_parse_descriptor(raw["descriptor"], f"{location}.descriptor"),
    )


def load_contract(root: Path) -> Contract:
    path = root / CONTRACT
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        raise AdapterError(f"{CONTRACT}: missing") from None
    except UnicodeDecodeError as error:
        raise AdapterError(f"{CONTRACT}: not UTF-8") from error
    except OSError as error:
        raise AdapterError(f"{CONTRACT}: {error.strerror or error}") from error
    try:
        document = json.loads(text)
    except json.JSONDecodeError as error:
        raise AdapterError(f"{CONTRACT}: line {error.lineno}, column {error.colno}: invalid JSON: {error.msg}") from error
    data = _table(document, "document")
    _known(data, {"schema", "snapshot_schedule", "modes"}, "document")
    for key in ("schema", "snapshot_schedule", "modes"):
        if key not in data:
            _fail(f"document.{key}", "missing required field")
    if data["schema"] != 1:
        _fail("schema", f"unsupported schema {data['schema']!r}")
    schedule = _table(data["snapshot_schedule"], "snapshot_schedule")
    _known(schedule, {"interval_ms", "retention", "cron"}, "snapshot_schedule")
    for key in ("interval_ms", "retention", "cron"):
        if key not in schedule:
            _fail(f"snapshot_schedule.{key}", "missing required field")
    interval = _integer(schedule["interval_ms"], "snapshot_schedule.interval_ms", positive=True)
    retention = _integer(schedule["retention"], "snapshot_schedule.retention", positive=True)
    cron = _text(schedule["cron"], "snapshot_schedule.cron")
    raw_modes = _table(data["modes"], "modes")
    if set(raw_modes) != set(MODES):
        _fail("modes", "expected exactly " + ", ".join(MODES))
    modes = {name: _mode(name, raw_modes[name]) for name in MODES}
    return Contract(interval_ms=interval, retention=retention, cron=cron, modes=modes)


def _read(root: Path, relative: str) -> bytes:
    path = root / relative
    try:
        if not path.is_file():
            raise AdapterError(f"{relative}: missing")
        return path.read_bytes()
    except OSError as error:
        raise AdapterError(f"{relative}: {error.strerror or error}") from error


def render(root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    if HOST not in inventory.hosts:
        raise AdapterError(f"{HOST}: host is not in the inventory")
    if not inventory.hosts[HOST].managed:
        raise AdapterError(f"{HOST}: host is not managed")
    contract = load_contract(root)
    files = []
    for name in MODES:
        mode = contract.modes[name]
        content = _read(root, mode.render_path)
        files.append(
            RenderedFile(
                host=HOST,
                path=f"{mode.release_path}/worker/worker.config.json",
                source=mode.render_path,
                mode=0o644,
                owner="root",
                group="root",
                content=content,
            )
        )
    return tuple(files)


def compare_descriptor(mode: Mode, live: dict[str, Any]) -> tuple[str, ...]:
    errors = []
    for key in sorted(mode.descriptor):
        expected = mode.descriptor[key]
        actual = live.get(key)
        if key == "vars":
            actual_vars = actual if isinstance(actual, dict) else {}
            for name in DESCRIPTOR_VARS:
                if actual_vars.get(name) != expected[name]:
                    errors.append(
                        f"{mode.container}: {name} {actual_vars.get(name)!r}, expected {expected[name]!r}"
                    )
        elif actual != expected:
            errors.append(f"{mode.container}: {key} {actual!r}, expected {expected!r}")
    for key in live:
        if key not in mode.descriptor:
            errors.append(f"{mode.container}: unexpected descriptor field {key!r}")
    return tuple(errors)


def compare_container(mode: Mode, live: dict[str, Any]) -> tuple[str, ...]:
    errors = []
    config = live.get("Config") if isinstance(live.get("Config"), dict) else {}
    host_config = live.get("HostConfig") if isinstance(live.get("HostConfig"), dict) else {}
    state = live.get("State") if isinstance(live.get("State"), dict) else {}
    if config.get("Image") != mode.image:
        errors.append(f"{mode.container}: image {config.get('Image')!r}, expected {mode.image!r}")
    if config.get("User") != mode.user:
        errors.append(f"{mode.container}: user {config.get('User')!r}, expected {mode.user!r}")
    command = config.get("Cmd")
    if tuple(command or ()) != mode.command:
        errors.append(f"{mode.container}: command {command!r}, expected {list(mode.command)!r}")
    if state.get("Status") != "running":
        errors.append(f"{mode.container}: state {state.get('Status')!r}, expected 'running'")
    restart = host_config.get("RestartPolicy") if isinstance(host_config.get("RestartPolicy"), dict) else {}
    if restart.get("Name") != mode.restart:
        errors.append(f"{mode.container}: restart {restart.get('Name')!r}, expected {mode.restart!r}")
    bindings = host_config.get("PortBindings") if isinstance(host_config.get("PortBindings"), dict) else {}
    expected_binding = [{"HostIp": "127.0.0.1", "HostPort": str(mode.port)}]
    if bindings.get("8080/tcp") != expected_binding:
        errors.append(
            f"{mode.container}: port 8080/tcp {bindings.get('8080/tcp')!r}, expected {expected_binding!r}"
        )
    labels = config.get("Labels") if isinstance(config.get("Labels"), dict) else {}
    if mode.label is None:
        if "discover.release" in labels:
            errors.append(f"{mode.container}: unexpected label discover.release {labels['discover.release']!r}")
    elif labels.get("discover.release") != mode.label:
        errors.append(
            f"{mode.container}: label discover.release {labels.get('discover.release')!r}, expected {mode.label!r}"
        )
    mounts: dict[str, tuple[str, bool]] = {}
    for item in live.get("Mounts") or ():
        if isinstance(item, dict):
            mounts[str(item.get("Destination"))] = (str(item.get("Source") or ""), bool(item.get("RW")))
    expected_mounts = {destination: (source, rw) for destination, source, rw in mode.mounts}
    for destination, expected in expected_mounts.items():
        if destination not in mounts:
            errors.append(f"{mode.container}: mount {destination} is missing")
        elif mounts[destination] != expected:
            errors.append(f"{mode.container}: mount {destination} {mounts[destination]!r}, expected {expected!r}")
    for destination in mounts:
        if destination not in expected_mounts:
            errors.append(f"{mode.container}: unexpected mount {destination}")
    return tuple(errors)


def _health(host: Host, transport: Transport, mode: Mode) -> tuple[str, ...]:
    command = "curl -fsS --max-time 5 -H {header} {url}".format(
        header=shlex.quote(f"Host: {mode.descriptor['vars']['HQ_HOST']}"),
        url=shlex.quote(f"http://127.0.0.1:{mode.port}/healthz"),
    )
    try:
        result = transport.run(host, command)
    except TransportError as error:
        return (f"{mode.container}: health check failed ({error})",)
    try:
        health = json.loads(result.stdout)
    except ValueError:
        return (f"{mode.container}: health check returned invalid JSON",)
    if not isinstance(health, dict):
        return (f"{mode.container}: health check is not an object",)
    if health.get("ok") is not True:
        return (f"{mode.container}: health ok {health.get('ok')!r}, expected True",)
    if health.get("release") != mode.release:
        return (f"{mode.container}: health release {health.get('release')!r}, expected {mode.release!r}",)
    return ()


def _container(host: Host, transport: Transport, mode: Mode) -> tuple[str, ...]:
    try:
        result = transport.run(host, f"docker inspect {shlex.quote(mode.container)}")
    except TransportError as error:
        return (f"{mode.container}: docker inspect failed ({error})",)
    try:
        document = json.loads(result.stdout)
    except ValueError:
        return (f"{mode.container}: docker inspect returned invalid JSON",)
    if not isinstance(document, list) or len(document) != 1 or not isinstance(document[0], dict):
        return (f"{mode.container}: docker inspect returned an unexpected document",)
    return compare_container(mode, document[0])


def _descriptor(host: Host, transport: Transport, mode: Mode) -> tuple[str, ...]:
    script = f"""python3 - {shlex.quote(mode.config)} <<'IAC_DISCOVER'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    document = json.load(stream)
values = document.get("vars") or {{}}
keys = {json.dumps(list(DESCRIPTOR_VARS))}
selected = {{
    "name": document.get("name"),
    "main": document.get("main"),
    "no_bundle": document.get("no_bundle"),
    "compatibility_date": document.get("compatibility_date"),
    "compatibility_flags": document.get("compatibility_flags"),
    "durable_objects": document.get("durable_objects"),
    "migrations": document.get("migrations"),
    "r2_buckets": document.get("r2_buckets"),
    "assets": document.get("assets"),
    "vars": {{key: values[key] for key in keys if key in values}},
}}
print(json.dumps(selected, sort_keys=True))
IAC_DISCOVER"""
    try:
        result = transport.run(host, script)
    except TransportError as error:
        return (f"{mode.container}: deployed descriptor unreadable ({error})",)
    try:
        live = json.loads(result.stdout)
    except ValueError:
        return (f"{mode.container}: deployed descriptor returned invalid JSON",)
    if not isinstance(live, dict):
        return (f"{mode.container}: deployed descriptor is not an object",)
    return compare_descriptor(mode, live)


def _schedule(host: Host, transport: Transport, contract: Contract) -> tuple[str, ...]:
    roots = json.dumps(
        {name: contract.modes[name].state for name in MODES},
        sort_keys=True,
    )
    script = f"""python3 - <<'IAC_DISCOVER'
import glob
import json
import sqlite3
from urllib.parse import quote

roots = {roots}
result = {{}}
for mode, root in roots.items():
    rows = []
    problems = []
    for path in sorted(glob.glob(root + "/*/*.sqlite")):
        try:
            connection = sqlite3.connect("file:" + quote(path, safe="/") + "?mode=ro", uri=True, timeout=5.0)
            try:
                connection.execute("PRAGMA query_only = ON")
                connection.execute("BEGIN")
                try:
                    names = {{
                        row[0]
                        for row in connection.execute(
                            "SELECT name FROM sqlite_master WHERE type = 'table'"
                        )
                    }}
                    if "snapshot_schedule" in names:
                        rows.append(
                            connection.execute(
                                "SELECT interval_ms, retention FROM snapshot_schedule WHERE id = 'snapshot'"
                            ).fetchone()
                        )
                finally:
                    connection.execute("ROLLBACK")
            finally:
                connection.close()
        except sqlite3.Error as error:
            problems.append(path + ": " + str(error))
    result[mode] = {{"rows": rows, "problems": problems}}
print(json.dumps(result, sort_keys=True))
IAC_DISCOVER"""
    try:
        result = transport.run(host, script)
    except TransportError as error:
        return (f"discover: snapshot schedule unreadable ({error})",)
    try:
        live = json.loads(result.stdout)
    except ValueError:
        return ("discover: snapshot schedule returned invalid JSON",)
    errors = []
    for name in MODES:
        entry = live.get(name) if isinstance(live, dict) else None
        if not isinstance(entry, dict):
            errors.append(f"discover: snapshot schedule missing for {name}")
            continue
        for problem in entry.get("problems") or ():
            errors.append(f"discover: snapshot schedule {problem}")
        rows = entry.get("rows") or []
        if not rows:
            errors.append(f"discover: snapshot schedule missing for {name}")
        expected = [contract.interval_ms, contract.retention]
        for row in rows:
            if row != expected:
                errors.append(f"discover: snapshot schedule {row!r} in {name}, expected {expected!r}")
    return tuple(errors)


def _drill(host: Host, transport: Transport, mode: Mode) -> DrillReport:
    nonce = secrets.token_hex(6)
    name = f"discover-drill-{nonce}"
    directory = f"/home/josh/.work/{name}"
    descriptor = json.loads(json.dumps(mode.descriptor))
    descriptor["vars"]["SPACE_NAME"] = f"replacement-workerd-drill-{nonce}"
    document = json.dumps(descriptor, sort_keys=True, separators=(",", ":"))
    script = f"""set -eu
name={shlex.quote(name)}
dir={shlex.quote(directory)}
cleanup() {{ docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$dir"; }}
interrupt() {{ cleanup; trap - "$1"; kill -s "$1" "$$"; }}
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM
mkdir -p "$dir"
cat > "$dir/wrangler.json" <<'IAC_DISCOVER'
{document}
IAC_DISCOVER
chmod 644 "$dir/wrangler.json"
docker run -d --name "$name" --label "iac.discover.drill={nonce}" --read-only --cap-drop ALL --security-opt no-new-privileges --user {shlex.quote(mode.user)} --tmpfs /tmp:rw,noexec,nosuid,nodev --tmpfs /state:rw,uid=65532,gid=65532 --publish 127.0.0.1::8080 --mount type=bind,src={shlex.quote(mode.release_path)},dst=/app,readonly --mount type=bind,src="$dir/wrangler.json",dst=/app/wrangler.json,readonly --mount type=bind,src={CA_CERTIFICATE},dst={CA_CERTIFICATE},readonly {shlex.quote(mode.image)} /app/workerd serve --experimental --data-dir /state -s http=0.0.0.0:8080 /app/wrangler.json >/dev/null
port=$(docker inspect --format '{{{{(index (index .NetworkSettings.Ports "8080/tcp") 0).HostPort}}}}' "$name")
attempt=0
body=
while [ "$attempt" -lt 30 ]; do
  body=$(curl -fsS --max-time 2 -H {shlex.quote("Host: " + mode.descriptor["vars"]["HQ_HOST"])} "http://127.0.0.1:$port/healthz" 2>/dev/null) && break
  attempt=$((attempt + 1))
  sleep 0.5
done
if [ -z "$body" ]; then
  docker logs "$name" >&2 || true
  exit 1
fi
printf '%s\\n' "$body"
"""
    try:
        result = transport.run(host, script)
    except TransportError as error:
        return DrillReport(mode.container, None, (f"{mode.container}: replacement drill failed ({error})",))
    try:
        health = json.loads(result.stdout)
    except ValueError:
        return DrillReport(mode.container, None, (f"{mode.container}: replacement drill returned invalid JSON",))
    if not isinstance(health, dict):
        return DrillReport(mode.container, None, (f"{mode.container}: replacement drill is not an object",))
    if health.get("ok") is not True:
        return DrillReport(mode.container, health, (f"{mode.container}: replacement drill ok {health.get('ok')!r}, expected True",))
    if health.get("release") != mode.release:
        return DrillReport(
            mode.container,
            health,
            (f"{mode.container}: replacement drill release {health.get('release')!r}, expected {mode.release!r}",),
        )
    return DrillReport(mode.container, health, ())


def drill(inventory: Inventory, transport: Transport, mode_name: str = "wine") -> DrillReport:
    try:
        contract = load_contract(inventory.root)
    except AdapterError as error:
        return DrillReport(mode_name, None, (str(error),))
    host = inventory.hosts.get(HOST)
    if host is None:
        return DrillReport(mode_name, None, (f"{HOST}: host is not in the inventory",))
    if mode_name not in contract.modes:
        return DrillReport(mode_name, None, (f"{mode_name}: no such discover mode",))
    return _drill(host, transport, contract.modes[mode_name])


def verify(inventory: Inventory, transport: Transport) -> tuple[str, ...]:
    try:
        contract = load_contract(inventory.root)
    except AdapterError as error:
        return (str(error),)
    host = inventory.hosts.get(HOST)
    if host is None:
        return (f"{HOST}: host is not in the inventory",)
    errors = []
    for name in MODES:
        mode = contract.modes[name]
        errors.extend(_container(host, transport, mode))
        errors.extend(_descriptor(host, transport, mode))
        errors.extend(_health(host, transport, mode))
    errors.extend(_schedule(host, transport, contract))
    return tuple(errors)


def _main(argv: list[str] | None = None) -> int:
    from ..cli import FOOTER

    parser = argparse.ArgumentParser(
        prog="python -m tools.iac.adapters.discover",
        description="Discover scope adapter",
        epilog=(
            "examples:\n"
            "  python -m tools.iac.adapters.discover --drill\n"
            "  python -m tools.iac.adapters.discover --drill --json\n\n"
            "Read-only acceptance is `iac accept --scope discover`; it never creates a host resource. "
            "The --drill command is separate and effectful: on lisa it creates "
            "/home/josh/.work/discover-drill-<nonce> and one wine container, then removes both. "
            "Ctrl-C stops after the current remote step and the shell sees 130.\n\n"
            + FOOTER
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--drill", action="store_true", help="run the effectful replacement drill on lisa")
    parser.add_argument("--json", action="store_true", help="emit stable JSON")
    parser.add_argument("--root", help="repository root (default: this checkout)")
    args = parser.parse_args(argv)
    if not args.drill:
        parser.print_help()
        return 0
    root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parents[3]
    try:
        inventory = Inventory.load(root)
    except (InventoryError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    try:
        report = drill(inventory, Transport(inventory.hosts))
    except KeyboardInterrupt:
        print("iac: interrupted; the drill trap removes the container and directory", file=sys.stderr)
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        os.kill(os.getpid(), signal.SIGINT)
        return 130
    if args.json:
        print(
            json.dumps(
                {
                    "ok": not report.errors,
                    "container": report.container,
                    "health": report.health,
                    "errors": list(report.errors),
                    "target": f"{HOST}: wine replacement drill (creates and removes a container and directory)",
                },
                indent=2,
                sort_keys=True,
            )
        )
    else:
        print(
            f"discover drill: target {HOST}; creates a wine replacement container and "
            "/home/josh/.work/discover-drill-<nonce>, removes both on exit"
        )
        if report.errors:
            for error in report.errors:
                print(f"iac: {error}", file=sys.stderr)
        else:
            print(f"discover drill: {report.container} healthy")
    return 0 if not report.errors else 1


if __name__ == "__main__":
    raise SystemExit(_main())
