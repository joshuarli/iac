##! The discover scope: the workerd containers on threadripper, their configuration and their snapshot schedule.

use adapters
use check
use inventory
use pyjson
use transport
use tables

const HOST = "threadripper"
const CONTRACT = "render/discover/contract.json"
## The modes the contract describes, in the order the scope checks them.
export const MODES = ["production", "preview", "wine"]
const RELEASE = rx"^[0-9a-f]{12}$"
const DESCRIPTOR_KEYS = ["name", "main", "no_bundle", "compatibility_date", "compatibility_flags", "durable_objects", "migrations", "r2_buckets", "assets", "vars"]
const DESCRIPTOR_VARS = ["AUTH_ADAPTER", "RUNTIME", "RELEASE", "ENVIRONMENT", "SPACE_NAME", "HQ_HOST", "RESEARCH_HOST", "HQ_ADMIN_HOST"]
const MODE_KEYS = ["container", "release", "port", "image", "user", "restart", "label", "release_path", "state", "config", "serve", "render", "descriptor"]
const CA_CERTIFICATE = "/etc/ssl/certs/ca-certificates.crt"

const DESCRIPTOR_SCRIPT = r"""
python3 - @CONFIG@ <<'IAC_DISCOVER'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    document = json.load(stream)
values = document.get("vars") or {}
keys = @KEYS@
selected = {
    "name": document.get("name"),
    "main": document.get("main"),
    "no_bundle": document.get("no_bundle"),
    "compatibility_date": document.get("compatibility_date"),
    "compatibility_flags": document.get("compatibility_flags"),
    "durable_objects": document.get("durable_objects"),
    "migrations": document.get("migrations"),
    "r2_buckets": document.get("r2_buckets"),
    "assets": document.get("assets"),
    "vars": {key: values[key] for key in keys if key in values},
}
print(json.dumps(selected, sort_keys=True))
IAC_DISCOVER
"""

const SCHEDULE_SCRIPT = r"""
python3 - <<'IAC_DISCOVER'
import glob
import json
import sqlite3
from urllib.parse import quote

roots = @ROOTS@
result = {}
for mode, root in roots.items():
    rows = []
    problems = []
    for path in sorted(glob.glob(root + "/*/*.sqlite")):
        try:
            connection = sqlite3.connect("file:" + quote(path, safe="/") + "?mode=ro", uri=True, timeout=5.0)
            try:
                connection.execute("PRAGMA query_only = ON")
                connection.execute("BEGIN")
                names = {
                    row[0]
                    for row in connection.execute(
                        "SELECT name FROM sqlite_master WHERE type = 'table'"
                    )
                }
                if "snapshot_schedule" in names:
                    rows.append(
                        connection.execute(
                            "SELECT interval_ms, retention FROM snapshot_schedule WHERE id = 'snapshot'"
                        ).fetchone()
                    )
            except sqlite3.Error:
                # A WAL database whose writer has closed leaves no -shm to
                # recover from; read the committed main file as immutable.
                connection.close()
                connection = sqlite3.connect("file:" + quote(path, safe="/") + "?mode=ro&immutable=1", uri=True, timeout=5.0)
                connection.execute("PRAGMA query_only = ON")
                connection.execute("BEGIN")
                names = {
                    row[0]
                    for row in connection.execute(
                        "SELECT name FROM sqlite_master WHERE type = 'table'"
                    )
                }
                if "snapshot_schedule" in names:
                    rows.append(
                        connection.execute(
                            "SELECT interval_ms, retention FROM snapshot_schedule WHERE id = 'snapshot'"
                        ).fetchone()
                    )
            finally:
                try:
                    connection.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                connection.close()
        except sqlite3.Error as error:
            problems.append(path + ": " + str(error))
    result[mode] = {"rows": rows, "problems": problems}
print(json.dumps(result, sort_keys=True))
IAC_DISCOVER
"""

## One workerd container the scope keeps: where it runs, what it mounts and the descriptor it deploys.
export type Mode = {
  name: Str,
  container: Str,
  release: Str,
  port: Int,
  image: Str,
  user: Str,
  restart: Str,
  label: Str?,
  release_path: Str,
  state: Str,
  config: Str,
  serve: Str?,
  render_path: Str,
  descriptor: Map[Any],
}

## The committed discover contract: the snapshot schedule and the three modes.
export type Contract = {interval_ms: Int, retention: Int, cron: Str, modes: Map[Mode]}

## A container mount: where it appears, where it comes from and whether it is writable.
export type Mount = {destination: Str, source: Str, writable: Bool}

pure fail(location: Str, message: Str) -> adapters.AdapterError {
  adapters.failed(f"{CONTRACT}: {location}: {message}")
}

pure table(value: Any, location: Str) -> Result[Map[Any], adapters.AdapterError] {
  match value {
    found_raw is Map[Any] => {
      let found = tables.tabled(found_raw)
      Ok(found)
    }
    else => Err(fail(location, "expected a table"))
  }
}

pure array(value: Any, location: Str) -> Result[List[Any], adapters.AdapterError] {
  match value {
    found is List[Any] => Ok(found)
    else => Err(fail(location, "expected an array"))
  }
}

pure text(value: Any, location: Str) -> Result[Str, adapters.AdapterError] {
  match value {
    found is Str => if found == "" { Err(fail(location, "expected a non-empty string")) } else { Ok(found) }
    else => Err(fail(location, "expected a non-empty string"))
  }
}

pure integer(value: Any, location: Str, positive = false) -> Result[Int, adapters.AdapterError] {
  match value {
    found is Int => if positive and found <= 0 { Err(fail(location, "expected a positive integer")) } else { Ok(found) }
    else => Err(fail(location, "expected an integer"))
  }
}

pure boolean(value: Any, location: Str) -> Result[Bool, adapters.AdapterError] {
  match value {
    found is Bool => Ok(found)
    else => Err(fail(location, "expected a boolean"))
  }
}

pure known(raw: Map[Any], allowed: List[Str], location: Str) -> Result[Unit, adapters.AdapterError] {
  for key in raw.keys() {
    if key not in allowed {
      return Err(fail(f"{location}.{key}", "unknown key"))
    }
  }
  Ok()
}

pure required(raw: Map[Any], key: Str, location: Str) -> Result[Any, adapters.AdapterError] {
  if !check.has(raw, key) {
    return Err(fail(f"{location}.{key}", "missing required field"))
  }
  Ok(check.optional(raw, key))
}

pure all_present(raw: Map[Any], keys: List[Str], location: Str) -> Result[Unit, adapters.AdapterError] {
  for key in keys |> sort() {
    let _ = required(raw, key, location)?
  }
  Ok()
}

pure parse_descriptor(value: Any, location: Str) -> Result[Map[Any], adapters.AdapterError] {
  let descriptor = table(value, location)?
  known(descriptor, DESCRIPTOR_KEYS, location)?
  all_present(descriptor, DESCRIPTOR_KEYS, location)?
  let _ = text(check.optional(descriptor, "name"), f"{location}.name")?
  let _ = text(check.optional(descriptor, "main"), f"{location}.main")?
  let _ = boolean(check.optional(descriptor, "no_bundle"), f"{location}.no_bundle")?
  let _ = text(check.optional(descriptor, "compatibility_date"), f"{location}.compatibility_date")?
  var index = 0
  for flag in array(check.optional(descriptor, "compatibility_flags"), f"{location}.compatibility_flags")? {
    let _ = text(flag, f"{location}.compatibility_flags[{index}]")?
    index += 1
  }
  let bindings = table(check.optional(descriptor, "durable_objects"), f"{location}.durable_objects")?
  index = 0
  for item in array(required(bindings, "bindings", f"{location}.durable_objects")?, f"{location}.durable_objects.bindings")? {
    let at = f"{location}.durable_objects.bindings[{index}]"
    let binding = table(item, at)?
    let _ = text(required(binding, "name", at)?, f"{at}.name")?
    let _ = text(required(binding, "class_name", at)?, f"{at}.class_name")?
    index += 1
  }
  index = 0
  for item in array(check.optional(descriptor, "migrations"), f"{location}.migrations")? {
    let at = f"{location}.migrations[{index}]"
    let migration = table(item, at)?
    let _ = text(required(migration, "tag", at)?, f"{at}.tag")?
    let _ = array(required(migration, "new_sqlite_classes", at)?, f"{at}.new_sqlite_classes")?
    index += 1
  }
  index = 0
  for item in array(check.optional(descriptor, "r2_buckets"), f"{location}.r2_buckets")? {
    let at = f"{location}.r2_buckets[{index}]"
    let bucket = table(item, at)?
    let _ = text(required(bucket, "binding", at)?, f"{at}.binding")?
    let _ = text(required(bucket, "bucket_name", at)?, f"{at}.bucket_name")?
    index += 1
  }
  let assets = check.optional(descriptor, "assets")
  if assets != null {
    let at = f"{location}.assets"
    let found = table(assets, at)?
    let _ = text(required(found, "binding", at)?, f"{at}.binding")?
    let _ = text(required(found, "directory", at)?, f"{at}.directory")?
    let _ = boolean(required(found, "run_worker_first", at)?, f"{at}.run_worker_first")?
  }
  let variables = table(check.optional(descriptor, "vars"), f"{location}.vars")?
  if (variables.keys() |> sort()) != (DESCRIPTOR_VARS |> sort()) {
    return Err(fail(f"{location}.vars", "expected exactly " + DESCRIPTOR_VARS.join(", ")))
  }
  for key in DESCRIPTOR_VARS {
    let _ = text(check.optional(variables, key), f"{location}.vars.{key}")?
  }
  Ok(descriptor)
}

pure optional_text(raw: Map[Any], key: Str, location: Str) -> Result[Str?, adapters.AdapterError] {
  let value = check.optional(raw, key)
  if value == null {
    return Ok(null)
  }
  Ok(text(value, location)?)
}

pure parse_mode(name: Str, value: Any) -> Result[Mode, adapters.AdapterError] {
  let location = f"modes.{name}"
  let raw = table(value, location)?
  known(raw, MODE_KEYS, location)?
  all_present(raw, MODE_KEYS, location)?
  let container = text(check.optional(raw, "container"), f"{location}.container")?
  let release = text(check.optional(raw, "release"), f"{location}.release")?
  if !RELEASE.matches(release) {
    return Err(fail(f"{location}.release", "expected a 12-hex release"))
  }
  let port = integer(check.optional(raw, "port"), f"{location}.port", positive: true)?
  if port > 65535 {
    return Err(fail(f"{location}.port", "expected a port between 1 and 65535"))
  }
  let image = text(check.optional(raw, "image"), f"{location}.image")?
  let account = text(check.optional(raw, "user"), f"{location}.user")?
  let restart = text(check.optional(raw, "restart"), f"{location}.restart")?
  let label = optional_text(raw, "label", f"{location}.label")?
  let release_path = text(check.optional(raw, "release_path"), f"{location}.release_path")?
  let state = text(check.optional(raw, "state"), f"{location}.state")?
  let config = text(check.optional(raw, "config"), f"{location}.config")?
  let serve = optional_text(raw, "serve", f"{location}.serve")?
  let render_path = text(check.optional(raw, "render"), f"{location}.render")?
  for pair in [["release_path", release_path], ["state", state], ["config", config], ["serve", serve ?? "/"]] {
    if !pair[1].starts_with("/") {
      return Err(fail(f"{location}.{pair[0]}", "expected an absolute path"))
    }
  }
  if render_path.starts_with("/") or ".." in render_path.split("/") {
    return Err(fail(f"{location}.render", "expected a relative path inside the repository"))
  }
  Ok(Mode(
    name: name,
    container: container,
    release: release,
    port: port,
    image: image,
    user: account,
    restart: restart,
    label: label,
    release_path: release_path,
    state: state,
    config: config,
    serve: serve,
    render_path: render_path,
    descriptor: parse_descriptor(check.optional(raw, "descriptor"), f"{location}.descriptor")?,
  ))
}

## Load and validate the committed discover contract.
export proc load_contract(root: Path) [fs, error] -> Result[Contract, adapters.AdapterError] {
  let source = fp"{root}/{CONTRACT}"
  guard let raw = source.read_bytes() else { |error|
    if error is NotFound {
      return Err(adapters.failed(f"{CONTRACT}: missing"))
    }
    return Err(adapters.failed(f"{CONTRACT}: {check.os_detail(error.message)}"))
  }
  guard let content = raw.utf8() else {
    return Err(adapters.failed(f"{CONTRACT}: not UTF-8"))
  }
  guard let document = json.decode(content) else { |error|
    return Err(adapters.failed(f"{CONTRACT}: invalid JSON: {error.message}"))
  }
  let data = table(document, "document")?
  known(data, ["schema", "snapshot_schedule", "modes"], "document")?
  for key in ["schema", "snapshot_schedule", "modes"] {
    if !check.has(data, key) {
      return Err(fail(f"document.{key}", "missing required field"))
    }
  }
  if check.optional(data, "schema") != 1 {
    return Err(fail("schema", f"unsupported schema {check.repr(check.optional(data, "schema"))}"))
  }
  let schedule = table(check.optional(data, "snapshot_schedule"), "snapshot_schedule")?
  known(schedule, ["interval_ms", "retention", "cron"], "snapshot_schedule")?
  for key in ["interval_ms", "retention", "cron"] {
    if !check.has(schedule, key) {
      return Err(fail(f"snapshot_schedule.{key}", "missing required field"))
    }
  }
  let interval = integer(check.optional(schedule, "interval_ms"), "snapshot_schedule.interval_ms", positive: true)?
  let retention = integer(check.optional(schedule, "retention"), "snapshot_schedule.retention", positive: true)?
  let cron = text(check.optional(schedule, "cron"), "snapshot_schedule.cron")?
  let raw_modes = table(check.optional(data, "modes"), "modes")?
  if (raw_modes.keys() |> sort()) != (MODES |> sort()) {
    return Err(fail("modes", "expected exactly " + MODES.join(", ")))
  }
  var modes: Map[Mode] = {}
  for name in MODES {
    modes[name] = parse_mode(name, check.optional(raw_modes, name))?
  }
  Ok(Contract(interval_ms: interval, retention: retention, cron: cron, modes: modes))
}

## Render the discover scope's files: one worker configuration per mode.
export proc render(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  adapters.require_managed(loaded, HOST)?
  let contract = load_contract(root)?
  var rendered: List[adapters.RenderedFile] = []
  for name in MODES {
    let mode = mode_of(contract, name)?
    rendered += [
      adapters.RenderedFile(
        host: HOST,
        path: f"{mode.release_path}/worker/worker.config.json",
        source: mode.render_path,
        mode: 0o644,
        owner: "root",
        group: "root",
        content: adapters.read(root, mode.render_path)?,
      ),
    ]
  }
  Ok(rendered)
}

pure mode_of(contract: Contract, name: Str) -> Result[Mode, adapters.AdapterError] {
  guard let mode = contract.modes.get(name) else {
    return Err(adapters.failed(f"{CONTRACT}: modes: no such discover mode {check.quote(name)}"))
  }
  Ok(mode)
}

## The command a mode's container runs.
export pure command(mode: Mode) -> List[Str] {
  let base = ["/app/workerd", "serve", "--experimental"]
  if mode.serve != null {
    return base + ["/app/serve.capnp"]
  }
  base + ["--data-dir", "/state", "-s", "http=0.0.0.0:8080", "/app/wrangler.json"]
}

## The mounts a mode's container has.
export pure mounts(mode: Mode) -> List[Mount] {
  var items = [
    Mount(destination: "/app", source: mode.release_path, writable: false),
    Mount(destination: "/state", source: mode.state, writable: true),
    Mount(destination: "/app/wrangler.json", source: mode.config, writable: false),
  ]
  if mode.serve != null {
    items += [Mount(destination: "/app/serve.capnp", source: mode.serve ?? "", writable: false)]
  }
  items += [Mount(destination: CA_CERTIFICATE, source: CA_CERTIFICATE, writable: false)]
  items += [Mount(destination: "/tmp", source: "", writable: true)]
  items
}

pure table_or_empty(value: Any) -> Map[Any] {
  match value {
    found_raw is Map[Any] => {
      let found = tables.tabled(found_raw)
      found
    }
    else => {
      let none: Map[Any] = {}
      none
    }
  }
}

pure shown(table: Map[Any], key: Str) -> Str {
  check.repr(check.optional(table, key))
}

## Compare a deployed descriptor with the contract's.
export pure compare_descriptor(mode: Mode, live: Map[Any]) -> List[Str] {
  var errors: List[Str] = []
  for key in mode.descriptor.keys() |> sort() {
    let expected = check.optional(mode.descriptor, key)
    let actual = check.optional(live, key)
    if key == "vars" {
      let actual_vars = table_or_empty(actual)
      let expected_vars = table_or_empty(expected)
      for name in DESCRIPTOR_VARS {
        if check.optional(actual_vars, name) != check.optional(expected_vars, name) {
          errors += [f"{mode.container}: {name} {shown(actual_vars, name)}, expected {shown(expected_vars, name)}"]
        }
      }
    } else if pyjson.compact(actual) != pyjson.compact(expected) {
      errors += [f"{mode.container}: {key} {check.repr(actual)}, expected {check.repr(expected)}"]
    }
  }
  for key in live.keys() {
    if !check.has(mode.descriptor, key) {
      errors += [f"{mode.container}: unexpected descriptor field {check.quote(key)}"]
    }
  }
  errors
}

pure sorted_pairs(table: Map[Any]) -> List[Str] {
  table.keys() |> sort()
}

pure bool_text(flag: Bool) -> Str {
  if flag { "True" } else { "False" }
}

pure truthy(value: Any) -> Bool {
  match value {
    flag is Bool => flag
    number is Int => number != 0
    found is Str => found != ""
    items is List[Any] => !items.is_empty()
    entries_raw is Map[Any] => {
      let entries = tables.tabled(entries_raw)
      !entries.is_empty()
    }
    else => false
  }
}

pure mount_text(source: Str, writable: Bool) -> Str {
  f"({check.quote(source)}, {bool_text(writable)})"
}

## Compare a container's inspect document with the contract.
export pure compare_container(mode: Mode, live: Map[Any]) -> List[Str] {
  var errors: List[Str] = []
  let config = table_or_empty(check.optional(live, "Config"))
  let host_config = table_or_empty(check.optional(live, "HostConfig"))
  let state = table_or_empty(check.optional(live, "State"))
  if check.optional(config, "Image") != mode.image {
    errors += [f"{mode.container}: image {shown(config, "Image")}, expected {check.quote(mode.image)}"]
  }
  if check.optional(config, "User") != mode.user {
    errors += [f"{mode.container}: user {shown(config, "User")}, expected {check.quote(mode.user)}"]
  }
  let wanted = command(mode)
  let given = check.optional(config, "Cmd")
  let found: List[Any] = match given {
    items is List[Any] => items
    else => []
  }
  var same = found.len() == wanted.len()
  if same {
    var index = 0
    for item in found {
      if item != wanted[index] {
        same = false
      }
      index += 1
    }
  }
  if !same {
    errors += [f"{mode.container}: command {check.repr(given)}, expected {check.repr(wanted)}"]
  }
  if check.optional(state, "Status") != "running" {
    errors += [f"{mode.container}: state {shown(state, "Status")}, expected 'running'"]
  }
  let restart = table_or_empty(check.optional(host_config, "RestartPolicy"))
  if check.optional(restart, "Name") != mode.restart {
    errors += [f"{mode.container}: restart {shown(restart, "Name")}, expected {check.quote(mode.restart)}"]
  }
  let bindings = table_or_empty(check.optional(host_config, "PortBindings"))
  let expected_binding = [{HostIp: "127.0.0.1", HostPort: f"{mode.port}"}]
  if pyjson.compact(check.optional(bindings, "8080/tcp")) != pyjson.compact(expected_binding) {
    errors += [f"{mode.container}: port 8080/tcp {shown(bindings, "8080/tcp")}, expected {check.repr(expected_binding)}"]
  }
  let labels = table_or_empty(check.optional(config, "Labels"))
  if mode.label == null {
    if check.has(labels, "discover.release") {
      errors += [f"{mode.container}: unexpected label discover.release {shown(labels, "discover.release")}"]
    }
  } else if check.optional(labels, "discover.release") != mode.label {
    errors += [f"{mode.container}: label discover.release {shown(labels, "discover.release")}, expected {check.quote(mode.label ?? "")}"]
  }
  var seen: Map[Mount] = {}
  var order: List[Str] = []
  match check.optional(live, "Mounts") {
    items is List[Any] => {
      for item in items {
        match item {
          entry_raw is Map[Any] => {
            let entry = tables.tabled(entry_raw)
            let destination = check.python_str(check.optional(entry, "Destination"))
            let source = if truthy(check.optional(entry, "Source")) { check.python_str(check.optional(entry, "Source")) } else { "" }
            seen[destination] = Mount(destination:, source:, writable: truthy(check.optional(entry, "RW")))
            if destination not in order {
              order += [destination]
            }
          }
          else => {}
        }
      }
    }
    else => {}
  }
  var expected_names: List[Str] = []
  for expected in mounts(mode) {
    expected_names += [expected.destination]
    match seen.get(expected.destination) {
      Ok(actual) => {
        if actual.source != expected.source or actual.writable != expected.writable {
          errors += [f"{mode.container}: mount {expected.destination} {mount_text(actual.source, actual.writable)}, expected {mount_text(expected.source, expected.writable)}"]
        }
      }
      Err(_) => errors += [f"{mode.container}: mount {expected.destination} is missing"]
    }
  }
  for destination in order {
    if destination not in expected_names {
      errors += [f"{mode.container}: unexpected mount {destination}"]
    }
  }
  errors
}

proc health(loaded: inventory.Inventory, host: inventory.Host, reach: adapters.Runner, mode: Mode) [env, fs, process, time, error] -> List[Str] {
  let variables = table_or_empty(check.optional(mode.descriptor, "vars"))
  let hq = check.python_str(check.optional(variables, "HQ_HOST"))
  let script = f"curl -fsS --max-time 5 -H {transport.quote(f"Host: {hq}")} {transport.quote(f"http://127.0.0.1:{mode.port}/healthz")}"
  guard let result = reach(loaded.hosts, host, script) else { |error|
    return [f"{mode.container}: health check failed ({error.message})"]
  }
  guard let document = json.decode(result.stdout) else {
    return [f"{mode.container}: health check returned invalid JSON"]
  }
  match document {
    reported_raw is Map[Any] => {
      let reported = tables.tabled(reported_raw)
      if check.optional(reported, "ok") != true {
        return [f"{mode.container}: health ok {shown(reported, "ok")}, expected True"]
      }
      if check.optional(reported, "release") != mode.release {
        return [f"{mode.container}: health release {shown(reported, "release")}, expected {check.quote(mode.release)}"]
      }
      []
    }
    else => [f"{mode.container}: health check is not an object"]
  }
}

proc container(loaded: inventory.Inventory, host: inventory.Host, reach: adapters.Runner, mode: Mode) [env, fs, process, time, error] -> List[Str] {
  guard let result = reach(loaded.hosts, host, f"docker inspect {transport.quote(mode.container)}") else { |error|
    return [f"{mode.container}: docker inspect failed ({error.message})"]
  }
  guard let document = json.decode(result.stdout) else {
    return [f"{mode.container}: docker inspect returned invalid JSON"]
  }
  match document {
    items is List[Any] => {
      if items.len() != 1 {
        return [f"{mode.container}: docker inspect returned an unexpected document"]
      }
      for item in items {
        match item {
          inspected_raw is Map[Any] => {
            let inspected = tables.tabled(inspected_raw)
            return compare_container(mode, inspected)
          }
          else => {}
        }
      }
      [f"{mode.container}: docker inspect returned an unexpected document"]
    }
    else => [f"{mode.container}: docker inspect returned an unexpected document"]
  }
}

proc descriptor(loaded: inventory.Inventory, host: inventory.Host, reach: adapters.Runner, mode: Mode) [env, fs, process, time, error] -> List[Str] {
  let keys = "[" + [json.encode(name) ?? "" for name in DESCRIPTOR_VARS].join(", ") + "]"
  let script = DESCRIPTOR_SCRIPT.replace("@CONFIG@", with: transport.quote(mode.config)).replace("@KEYS@", with: keys)
  guard let result = reach(loaded.hosts, host, script) else { |error|
    return [f"{mode.container}: deployed descriptor unreadable ({error.message})"]
  }
  guard let document = json.decode(result.stdout) else {
    return [f"{mode.container}: deployed descriptor returned invalid JSON"]
  }
  match document {
    live_raw is Map[Any] => {
      let live = tables.tabled(live_raw)
      compare_descriptor(mode, live)
    }
    else => [f"{mode.container}: deployed descriptor is not an object"]
  }
}

## Compare every snapshot schedule database under the three state roots with the contract's schedule.
export proc schedule(loaded: inventory.Inventory, host: inventory.Host, reach: adapters.Runner, contract: Contract) [env, fs, process, time, error] -> List[Str] {
  var roots: List[Str] = []
  for name in MODES |> sort() {
    roots += [f"{json.encode(name) ?? ""}: {json.encode(contract.modes[name].state) ?? ""}"]
  }
  let script = SCHEDULE_SCRIPT.replace("@ROOTS@", with: "{" + roots.join(", ") + "}")
  guard let result = reach(loaded.hosts, host, script) else { |error|
    return [f"discover: snapshot schedule unreadable ({error.message})"]
  }
  guard let document = json.decode(result.stdout) else {
    return ["discover: snapshot schedule returned invalid JSON"]
  }
  var errors: List[Str] = []
  let live = table_or_empty(document)
  for name in MODES {
    match check.optional(live, name) {
      entry_raw is Map[Any] => {
        let entry = tables.tabled(entry_raw)
        match check.optional(entry, "problems") {
          problems is List[Any] => {
            for problem in problems {
              errors += [f"discover: snapshot schedule {check.python_str(problem)}"]
            }
          }
          else => {}
        }
        var rows: List[Any] = []
        match check.optional(entry, "rows") {
          found is List[Any] => rows = found
          else => {}
        }
        if rows.is_empty() {
          errors += [f"discover: snapshot schedule missing for {name}"]
        }
        let expected = [contract.interval_ms, contract.retention]
        for row in rows {
          if pyjson.compact(row) != pyjson.compact(expected) {
            errors += [f"discover: snapshot schedule {check.repr(row)} in {name}, expected {check.repr(expected)}"]
          }
        }
      }
      else => errors += [f"discover: snapshot schedule missing for {name}"]
    }
  }
  errors
}

## Compare the three workerd containers, their deployed descriptors and the snapshot schedule with the contract.
export proc verify(loaded: inventory.Inventory, reach: adapters.Runner) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  guard let contract = load_contract(loaded.root) else { |error|
    return Ok([error.message])
  }
  guard let host = loaded.hosts.get(HOST) else {
    return Ok([f"{HOST}: host is not in the inventory"])
  }
  var errors: List[Str] = []
  for name in MODES {
    let mode = mode_of(contract, name)?
    errors += container(loaded, host, reach, mode)
    errors += descriptor(loaded, host, reach, mode)
    errors += health(loaded, host, reach, mode)
  }
  errors += schedule(loaded, host, reach, contract)
  Ok(errors)
}

## The outcome of the replacement drill: the container it targets, the health it reported and its errors.
export type DrillReport = {container: Str, health: Map[Any]?, errors: List[Str]}

## The shell script that runs one replacement container of mode under name, waits for its health and removes both on exit.
export pure drill_script(mode: Mode, nonce: Str) -> Result[Str, adapters.AdapterError] {
  if !rx"^[0-9a-f]{12}$".matches(nonce) {
    return Err(adapters.failed(f"{mode.container}: replacement drill nonce {check.quote(nonce)} is not 12 hex digits"))
  }
  let container_name = f"discover-drill-{nonce}"
  let directory = f"/home/josh/.work/{container_name}"
  var variables = table_or_empty(check.optional(mode.descriptor, "vars"))
  let hq = check.python_str(check.optional(variables, "HQ_HOST"))
  variables["SPACE_NAME"] = f"replacement-workerd-drill-{nonce}"
  var descriptor = mode.descriptor
  descriptor["vars"] = variables
  guard let document = pyjson.compact(descriptor) else { |error|
    return Err(adapters.failed(f"{mode.container}: replacement drill descriptor: {error.message}"))
  }
  let header = transport.quote(f"Host: {hq}")
  let inspect = "'{{(index (index .NetworkSettings.Ports \"8080/tcp\") 0).HostPort}}'"
  let lines = [
    "set -eu",
    f"name={transport.quote(container_name)}",
    f"dir={transport.quote(directory)}",
    "cleanup() { docker rm -f \"$name\" >/dev/null 2>&1 || true; rm -rf \"$dir\"; }",
    "interrupt() { cleanup; trap - \"$1\"; kill -s \"$1\" \"$$\"; }",
    "trap cleanup EXIT",
    "trap 'interrupt HUP' HUP",
    "trap 'interrupt INT' INT",
    "trap 'interrupt TERM' TERM",
    "mkdir -p \"$dir\"",
    "cat > \"$dir/wrangler.json\" <<'IAC_DISCOVER'",
    document,
    "IAC_DISCOVER",
    "chmod 644 \"$dir/wrangler.json\"",
    f"docker run -d --name \"$name\" --label \"iac.discover.drill={nonce}\" --read-only --cap-drop ALL --security-opt no-new-privileges --user {transport.quote(mode.user)} --tmpfs /tmp:rw,noexec,nosuid,nodev --tmpfs /state:rw,uid=65532,gid=65532 --publish 127.0.0.1::8080 --mount type=bind,src={transport.quote(mode.release_path)},dst=/app,readonly --mount type=bind,src=\"$dir/wrangler.json\",dst=/app/wrangler.json,readonly --mount type=bind,src={CA_CERTIFICATE},dst={CA_CERTIFICATE},readonly {transport.quote(mode.image)} /app/workerd serve --experimental --data-dir /state -s http=0.0.0.0:8080 /app/wrangler.json >/dev/null",
    "port=$(docker inspect --format " + inspect + " \"$name\")",
    "attempt=0",
    "body=",
    "while [ \"$attempt\" -lt 30 ]; do",
    f"  body=$(curl -fsS --max-time 2 -H {header} \"http://127.0.0.1:$port/healthz\" 2>/dev/null) && break",
    "  attempt=$((attempt + 1))",
    "  sleep 0.5",
    "done",
    "if [ -z \"$body\" ]; then",
    "  docker logs \"$name\" >&2 || true",
    "  exit 1",
    "fi",
    "printf '%s\\n' \"$body\"",
  ]
  Ok(lines.join("\n") + "\n")
}

## Read a drill's health output against the mode it replaced.
export pure drill_outcome(mode: Mode, stdout: Str) -> DrillReport {
  guard let document = json.decode(stdout) else {
    return DrillReport(container: mode.container, health: null, errors: [f"{mode.container}: replacement drill returned invalid JSON"])
  }
  match document {
    reported_raw is Map[Any] => {
      let reported = tables.tabled(reported_raw)
      if check.optional(reported, "ok") != true {
        return DrillReport(container: mode.container, health: reported, errors: [f"{mode.container}: replacement drill ok {shown(reported, "ok")}, expected True"])
      }
      if check.optional(reported, "release") != mode.release {
        return DrillReport(container: mode.container, health: reported, errors: [f"{mode.container}: replacement drill release {shown(reported, "release")}, expected {check.quote(mode.release)}"])
      }
      DrillReport(container: mode.container, health: reported, errors: [])
    }
    else => DrillReport(container: mode.container, health: null, errors: [f"{mode.container}: replacement drill is not an object"])
  }
}

## Run the effectful replacement drill for one mode on threadripper: one container and one directory, both removed on exit.
export proc drill(loaded: inventory.Inventory, reach: adapters.Runner, nonce: Str, mode_name = "wine") [env, fs, process, time, error] -> DrillReport {
  guard let contract = load_contract(loaded.root) else { |error|
    return DrillReport(container: mode_name, health: null, errors: [error.message])
  }
  guard let host = loaded.hosts.get(HOST) else {
    return DrillReport(container: mode_name, health: null, errors: [f"{HOST}: host is not in the inventory"])
  }
  guard let mode = contract.modes.get(mode_name) else {
    return DrillReport(container: mode_name, health: null, errors: [f"{mode_name}: no such discover mode"])
  }
  guard let script = drill_script(mode, nonce) else { |error|
    return DrillReport(container: mode.container, health: null, errors: [error.message])
  }
  guard let result = reach(loaded.hosts, host, script) else { |error|
    return DrillReport(container: mode.container, health: null, errors: [f"{mode.container}: replacement drill failed ({error.message})"])
  }
  drill_outcome(mode, result.stdout)
}
