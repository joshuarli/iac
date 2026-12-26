##! Host snapshots: the observation records a host prints, their schema and the snapshot files under `.work/`.

use check
use files
use inventory
use observe_linux
use flags
use options
use pyjson
use report
use stamp
use transport

## The snapshot schema version.
export const SCHEMA = 1
const SHA256 = rx"^[0-9a-f]{64}$"
const MODE = rx"^[0-7]{4}$"
const ENV_NAME = rx"^[A-Za-z_][A-Za-z0-9_]*$"
const IMAGE_ID = rx"^sha256:[0-9a-f]{64}$"
const LABEL = rx"^[A-Za-z]{1,3}$"
const STATES = ["started", "stopped", "crashed", "starting", "stopping", "inactive", "unknown"]
const TRANSPORTS = ["ssh", "ssh_config", "guest_ssh", "local"]
const TOP_KEYS = ["schema", "host", "transport", "observed_at", "system", "services", "files", "secret_files", "containers"]
const SYSTEM_KEYS = ["hostname", "kernel", "os", "init", "boot_id", "uptime_seconds", "uid", "elevation"]
const SERVICE_KEYS = ["name", "runlevel", "state"]
const FILE_KEYS = ["path", "sha256", "mode", "owner", "group", "size"]
const SECRET_KEYS = ["path", "mode", "owner", "group", "names"]
const CONTAINER_KEYS = ["name", "image", "image_id", "state", "started_at", "user", "ports", "mounts", "env_names"]
const MOUNT_KEYS = ["source", "destination", "rw"]

## The system facts of one host.
export type System = {
  hostname: Str,
  kernel: Str,
  os: Str,
  init: Str,
  boot_id: Str,
  uptime_seconds: Int,
  uid: Int,
  elevation: Str,
}

## One init service in one runlevel.
export type Service = {name: Str, runlevel: Str, state: Str}

## One observed file with its digest.
export type FileRecord = {path: Str, sha256: Str, mode: Str, owner: Str, group: Str, size: Int}

## One file that holds secrets: names only, never values.
export type SecretFile = {path: Str, mode: Str, owner: Str, group: Str, names: List[Str]}

## One container mount.
export type Mount = {source: Str, destination: Str, rw: Bool}

## One running container.
export type Container = {
  name: Str,
  image: Str,
  image_id: Str,
  state: Str,
  started_at: Str,
  user: Str,
  ports: List[Str],
  mounts: List[Mount],
  env_names: List[Str],
}

## One host's snapshot.
export type Snapshot = {
  schema: Int,
  host: Str,
  transport: Str,
  observed_at: Str,
  system: System,
  services: List[Service],
  files: List[FileRecord],
  secret_files: List[SecretFile],
  containers: List[Container],
}

## The counts of one snapshot.
export type Summary = {host: Str, services: Int, files: Int, secret_files: Int, containers: Int}

pure fail(source: Str, location: Str, detail: Str) -> check.RecordError {
  check.invalid(source, location, detail)
}

pure text(value: Any, location: Str, source: Str) -> Result[Str, check.RecordError] {
  check.string(value, location, source)
}

pure count(value: Any, location: Str, source: Str) -> Result[Int, check.RecordError] {
  let number = check.integer(value, location, source, detail: "expected a non-negative integer")?
  if number < 0 {
    return Err(fail(source, location, "expected a non-negative integer"))
  }
  Ok(number)
}

pure mode_text(value: Any, location: Str, source: Str) -> Result[Str, check.RecordError] {
  let mode = text(value, location, source)?
  if !MODE.matches(mode) {
    return Err(fail(source, location, "expected a four-digit octal mode"))
  }
  Ok(mode)
}

pure item(raw: Map[Any], key: Str) -> Any {
  check.optional(raw, key)
}

pure all_required(raw: Map[Any], keys: List[Str], location: Str, source: Str) -> Result[Unit, check.RecordError] {
  for key in keys {
    let _ = check.required(raw, key, location, source)?
  }
  Ok()
}

proc timestamp(value: Any, location: Str, source: Str) [time, error] -> Result[Str, check.RecordError] {
  let moment = text(value, location, source)?
  if !stamp.shaped(moment) {
    return Err(fail(source, location, "expected a UTC timestamp like 2026-11-30T12:00:00Z"))
  }
  if stamp.parse(moment) == null {
    return Err(fail(source, location, "invalid timestamp"))
  }
  Ok(moment)
}

pure absolute_path(value: Any, location: Str, source: Str) -> Result[Str, check.RecordError] {
  let path_text = text(value, location, source)?
  if !path_text.starts_with("/") {
    return Err(fail(source, location, "expected an absolute path"))
  }
  if "\t" in path_text or "\n" in path_text {
    return Err(fail(source, location, "path contains a control character"))
  }
  Ok(path_text)
}

pure env_names(value: Any, location: Str, source: Str) -> Result[List[Str], check.RecordError] {
  let raw = check.array(value, source, location, "expected an array")?
  var names: List[Str] = []
  for index in range(raw.len()) {
    let name = text(raw[index], f"{location}[{index}]", source)?
    if !ENV_NAME.matches(name) {
      return Err(fail(source, f"{location}[{index}]", "expected an environment variable name"))
    }
    if name in names {
      return Err(fail(source, f"{location}[{index}]", f"duplicate name {check.quote(name)}"))
    }
    names += [name]
  }
  Ok(names)
}

pure checked_table(raw: Any, keys: List[Str], location: Str, source: Str) -> Result[Map[Any], check.RecordError] {
  let table = check.table(raw, source, location)?
  check.known(table, keys, location, source)?
  all_required(table, keys, location, source)?
  Ok(table)
}

pure validate_system(raw: Any, source: Str) -> Result[Unit, check.RecordError] {
  let facts = checked_table(raw, SYSTEM_KEYS, "system", source)?
  for key in ["hostname", "kernel", "os", "init", "boot_id", "elevation"] {
    let _ = text(item(facts, key), f"system.{key}", source)?
  }
  let _ = count(item(facts, "uptime_seconds"), "system.uptime_seconds", source)?
  let _ = count(item(facts, "uid"), "system.uid", source)?
  Ok()
}

pure validate_services(raw: Any, source: Str) -> Result[Unit, check.RecordError] {
  let services = check.array(raw, source, "services", "expected an array")?
  var seen: List[Str] = []
  for index in range(services.len()) {
    let location = f"services[{index}]"
    let service = checked_table(services[index], SERVICE_KEYS, location, source)?
    let name = text(item(service, "name"), f"{location}.name", source)?
    let runlevel = text(item(service, "runlevel"), f"{location}.runlevel", source)?
    let state = text(item(service, "state"), f"{location}.state", source)?
    if state not in STATES {
      return Err(fail(source, f"{location}.state", f"unsupported state {check.quote(state)}"))
    }
    let pair = name + "\t" + runlevel
    if pair in seen {
      return Err(fail(source, location, f"duplicate service {check.quote(name)} in {check.quote(runlevel)}"))
    }
    seen += [pair]
  }
  Ok()
}

pure validate_files(files_raw: Any, secrets_raw: Any, source: Str) -> Result[Unit, check.RecordError] {
  let files = check.array(files_raw, source, "files", "expected an array")?
  var seen: List[Str] = []
  for index in range(files.len()) {
    let location = f"files[{index}]"
    let entry = checked_table(files[index], FILE_KEYS, location, source)?
    let path_text = absolute_path(item(entry, "path"), f"{location}.path", source)?
    if path_text in seen {
      return Err(fail(source, location, f"duplicate path {check.quote(path_text)}"))
    }
    seen += [path_text]
    let digest = text(item(entry, "sha256"), f"{location}.sha256", source)?
    if !SHA256.matches(digest) {
      return Err(fail(source, f"{location}.sha256", "expected a 64-hex digest"))
    }
    let _ = mode_text(item(entry, "mode"), f"{location}.mode", source)?
    let _ = text(item(entry, "owner"), f"{location}.owner", source)?
    let _ = text(item(entry, "group"), f"{location}.group", source)?
    let _ = count(item(entry, "size"), f"{location}.size", source)?
  }
  let secrets = check.array(secrets_raw, source, "secret_files", "expected an array")?
  for index in range(secrets.len()) {
    let location = f"secret_files[{index}]"
    let entry = checked_table(secrets[index], SECRET_KEYS, location, source)?
    let path_text = absolute_path(item(entry, "path"), f"{location}.path", source)?
    if path_text in seen {
      return Err(fail(source, location, f"duplicate path {check.quote(path_text)}"))
    }
    seen += [path_text]
    let _ = mode_text(item(entry, "mode"), f"{location}.mode", source)?
    let _ = text(item(entry, "owner"), f"{location}.owner", source)?
    let _ = text(item(entry, "group"), f"{location}.group", source)?
    let _ = env_names(item(entry, "names"), f"{location}.names", source)?
  }
  Ok()
}

proc validate_containers(raw: Any, source: Str) [time, error] -> Result[Unit, check.RecordError] {
  let containers = check.array(raw, source, "containers", "expected an array")?
  var seen: List[Str] = []
  for index in range(containers.len()) {
    let location = f"containers[{index}]"
    let entry = checked_table(containers[index], CONTAINER_KEYS, location, source)?
    let name = text(item(entry, "name"), f"{location}.name", source)?
    if name in seen {
      return Err(fail(source, location, f"duplicate container {check.quote(name)}"))
    }
    seen += [name]
    let _ = text(item(entry, "image"), f"{location}.image", source)?
    let image_id = text(item(entry, "image_id"), f"{location}.image_id", source)?
    if !IMAGE_ID.matches(image_id) {
      return Err(fail(source, f"{location}.image_id", "expected a sha256 image id"))
    }
    let _ = text(item(entry, "state"), f"{location}.state", source)?
    let _ = text(item(entry, "started_at"), f"{location}.started_at", source)?
    match item(entry, "user") {
      user_text is Str => {}
      else => {
        return Err(fail(source, f"{location}.user", "expected a string"))
      }
    }
    let ports = check.array(item(entry, "ports"), source, f"{location}.ports", "expected an array")?
    for port_index in range(ports.len()) {
      let _ = text(ports[port_index], f"{location}.ports[{port_index}]", source)?
    }
    let mounts = check.array(item(entry, "mounts"), source, f"{location}.mounts", "expected an array")?
    for mount_index in range(mounts.len()) {
      let mount_location = f"{location}.mounts[{mount_index}]"
      let record = checked_table(mounts[mount_index], MOUNT_KEYS, mount_location, source)?
      let _ = text(item(record, "source"), f"{mount_location}.source", source)?
      let _ = text(item(record, "destination"), f"{mount_location}.destination", source)?
      let _ = check.boolean(item(record, "rw"), f"{mount_location}.rw", source)?
    }
    let _ = env_names(item(entry, "env_names"), f"{location}.env_names", source)?
  }
  Ok()
}

## Check a decoded snapshot against the schema, naming the first violation.
export proc validate(document: Any, source: Str) [time, error] -> Result[Unit, check.RecordError] {
  let data = checked_table(document, TOP_KEYS, "document", source)?
  let schema = check.integer(item(data, "schema"), "schema", source)?
  if schema != SCHEMA {
    return Err(fail(source, "schema", f"unsupported schema {schema}"))
  }
  let host = text(item(data, "host"), "host", source)?
  if !inventory.HOST_ID.matches(host) {
    return Err(fail(source, "host", "expected a host id"))
  }
  let transport_name = text(item(data, "transport"), "transport", source)?
  if transport_name not in TRANSPORTS {
    return Err(fail(source, "transport", f"unsupported transport {check.quote(transport_name)}"))
  }
  let _ = timestamp(item(data, "observed_at"), "observed_at", source)?
  validate_system(item(data, "system"), source)?
  validate_services(item(data, "services"), source)?
  validate_files(item(data, "files"), item(data, "secret_files"), source)?
  validate_containers(item(data, "containers"), source)?
  Ok()
}

# The decoded form of a snapshot, as a file would hold it.
pure as_document(snapshot: Snapshot, source: Str) -> Result[Any, check.RecordError] {
  let encoded = match json.encode(snapshot) {
    Ok(found) => found
    Err(error) => {
      return Err(fail(source, "document", error.message))
    }
  }
  match json.decode(encoded) {
    Ok(found) => Ok(found)
    Err(error) => Err(fail(source, "document", error.message))
  }
}

# One tagged record line of the observation script's output.
enum Tag { HostFact, ServiceRow, FileRow, SecretRow, SecretNameRow, ContainerRow, MountRow, EnvRow, PortRow }

pure tag_of(label: Str) -> Tag? {
  match label {
    "S" => HostFact
    "V" => ServiceRow
    "F" => FileRow
    "E" | "X" => SecretRow
    "e" => SecretNameRow
    "C" => ContainerRow
    "M" => MountRow
    "N" => EnvRow
    "P" => PortRow
    else => null
  }
}

pure record(source: Str, fields: List[Str], width: Int, location: Str) -> Result[List[Str], check.RecordError] {
  if fields.len() != width {
    return Err(fail(source, location, f"malformed observation record ({fields.len()} fields)"))
  }
  Ok(fields)
}

pure zero_fill(mode: Str) -> Str {
  var out = mode
  while out.byte_len() < 4 {
    out = "0" + out
  }
  out
}

pure bare_name(name: Str) -> Str {
  var out = name
  while out.starts_with("/") {
    out = out.byte_slice(1, length: out.byte_len() - 1)
  }
  out
}

pure sorted_names(names: List[Str]) -> List[Str] {
  names |> sort()
}

## Build a snapshot from the observation script's output.
export proc parse(host_id: Str, transport_name: Str, stdout: Str, observed_at: Str, elevation = "unknown") [time, error] -> Result[Snapshot, check.RecordError] {
  let source = host_id
  var reported: Map[Str] = {}
  var services: Map[Service] = {}
  var recorded: Map[FileRecord] = {}
  var secret_meta: Map[SecretFile] = {}
  var secret_names: Map[List[Str]] = {}
  var containers: Map[Container] = {}
  var ports: Map[List[Str]] = {}
  for line in stdout.lines() {
    if line == "" {
      continue
    }
    let head = line.byte_slice(0, length: 2)
    let fields = if head in ["C|", "M|", "N|", "P|"] { line.split("|") } else { line.split("\t") }
    let label = fields[0]
    guard let tag = tag_of(label) else {
      let shown = if LABEL.matches(label) { label } else { "<redacted>" }
      return Err(fail(source, "record", f"unknown record type {check.quote(shown)}"))
    }
    match tag {
      HostFact => {
        let found = record(source, fields, 3, "system")?
        if found[1] in reported.keys() {
          return Err(fail(source, "system", f"duplicate {found[1]}"))
        }
        reported[found[1]] = found[2]
      }
      ServiceRow => {
        let named = if fields.len() > 1 { fields[1] } else { "?" }
        let found = record(source, fields, 4, f"service {named}")?
        let pair = found[1] + "\t" + found[2]
        if let Ok(_) = services.get(pair) {
          return Err(fail(source, "service", "duplicate service record"))
        }
        services[pair] = Service(name: found[1], runlevel: found[2], state: found[3])
      }
      FileRow => {
        let found = record(source, fields, 7, "file")?
        guard let length = found[5].parse_int() else {
          return Err(fail(source, "file", "invalid file size"))
        }
        if let Ok(_) = recorded.get(found[1]) {
          return Err(fail(source, "file", "duplicate file record"))
        }
        recorded[found[1]] = FileRecord(
          path: found[1], sha256: found[6], mode: zero_fill(found[2]), owner: found[3], group: found[4], size: length,
        )
      }
      SecretRow => {
        let found = record(source, fields, 5, "secret file")?
        if found[1] in secret_meta.keys() {
          return Err(fail(source, "secret file", f"duplicate path {check.quote(found[1])}"))
        }
        secret_meta[found[1]] = SecretFile(path: found[1], mode: zero_fill(found[2]), owner: found[3], group: found[4], names: [])
        if found[1] not in secret_names.keys() {
          secret_names[found[1]] = []
        }
      }
      SecretNameRow => {
        let found = record(source, fields, 3, "secret name")?
        secret_names[found[1]] = (secret_names.get(found[1]) ?? []) + [found[2]]
      }
      ContainerRow => {
        let found = record(source, fields, 7, "container")?
        let name = bare_name(found[1])
        if let Ok(_) = containers.get(name) {
          return Err(fail(source, "container", "duplicate container record"))
        }
        containers[name] = Container(
          name:, image: found[2], image_id: found[3], state: found[4], started_at: found[5], user: found[6], ports: [], mounts: [], env_names: [],
        )
      }
      MountRow => {
        let found = record(source, fields, 5, "mount")?
        guard let current = containers.get(bare_name(found[1])) else {
          return Err(fail(source, "mount", f"unknown container {check.quote(found[1])}"))
        }
        if found[2] == "" or found[3] == "" {
          continue
        }
        if found[4] not in ["true", "false"] {
          return Err(fail(source, "mount", "invalid mount rw flag"))
        }
        let mount = Mount(source: found[2], destination: found[3], rw: found[4] == "true")
        containers[bare_name(found[1])] = {...current, mounts: current.mounts + [mount]}
      }
      EnvRow => {
        let found = record(source, fields, 3, "container environment")?
        guard let current = containers.get(bare_name(found[1])) else {
          return Err(fail(source, "environment", f"unknown container {check.quote(found[1])}"))
        }
        if found[2] not in current.env_names {
          containers[bare_name(found[1])] = {...current, env_names: current.env_names + [found[2]]}
        }
      }
      PortRow => {
        let found = record(source, fields, 3, "container ports")?
        if found[2] != "" {
          let name = bare_name(found[1])
          ports[name] = (ports.get(name) ?? []) + [found[2]]
        }
      }
    }
  }
  for {key: name, value: mapping} in ports {
    guard let current = containers.get(name) else {
      return Err(fail(source, "ports", f"unknown container {check.quote(name)}"))
    }
    containers[name] = {...current, ports: mapping}
  }
  for path_text in secret_names.keys() {
    if path_text not in secret_meta.keys() {
      return Err(fail(source, "secret name", f"no secret file record for {check.quote(path_text)}"))
    }
  }
  var secrets: List[SecretFile] = []
  for {key: path_text, value: meta} in secret_meta {
    secrets += [{...meta, names: sorted_names(secret_names.get(path_text) ?? [])}]
  }
  var reported_any: Map[Any] = {}
  for {key: fact, value: reading} in reported {
    reported_any[fact] = reading
  }
  reported_any["elevation"] = elevation
  for key in ["uptime_seconds", "uid"] {
    guard let raw = reported.get(key) else {
      return Err(fail(source, "system", f"missing {key}"))
    }
    guard let number = raw.parse_int() else {
      return Err(fail(source, "system", f"{key} is not an integer"))
    }
    reported_any[key] = number
  }
  let facts = System(
    hostname: reported.get("hostname") ?? "",
    kernel: reported.get("kernel") ?? "",
    os: reported.get("os") ?? "",
    init: reported.get("init") ?? "",
    boot_id: reported.get("boot_id") ?? "",
    uptime_seconds: (reported.get("uptime_seconds") ?? "0").parse_int() ?? 0,
    uid: (reported.get("uid") ?? "0").parse_int() ?? 0,
    elevation:,
  )
  let snapshot = Snapshot(
    schema: SCHEMA,
    host: host_id,
    transport: transport_name,
    observed_at:,
    system: facts,
    services: [entry for entry in services.values()],
    files: [entry for entry in recorded.values()],
    secret_files: secrets,
    containers: [entry for entry in containers.values()],
  )
  var document = check.table(as_document(snapshot, source)?, source, "document")?
  document["system"] = reported_any
  validate(document, source)?
  Ok(snapshot)
}

## The counts of a snapshot.
export pure summary(snapshot: Snapshot) -> Summary {
  Summary(
    host: snapshot.host,
    services: snapshot.services.len(),
    files: snapshot.files.len(),
    secret_files: snapshot.secret_files.len(),
    containers: snapshot.containers.len(),
  )
}

## Run the observation script on a host and parse what it printed.
export proc collect(hosts: Map[inventory.Host], host: inventory.Host) [env, fs, process, time, error] -> Result[Snapshot, check.RecordError] {
  let observed_at = match stamp.now() {
    Ok(found) => found
    Err(error) => {
      return Err(fail(host.id, "time", error.message))
    }
  }
  match transport.command(hosts, host, observe_linux.SCRIPT) {
    Ok(result) => parse(host.id, host.transport, result.stdout, observed_at, host.elevate)
    Err(error) => Err(fail(host.id, "transport", error.message))
  }
}

## Resolve a snapshot directory and require it to lie under `.work/` of the checkout.
export proc work_directory(root: Path, out: Path) [fs, error] -> Result[Path, Error] {
  let work = files.resolve(fp"{root}/.work")?
  let resolved = files.resolve(out)?
  if resolved != work and !files.below(resolved, work) {
    return Err(fail(out.display(), "out", "snapshots must stay under .work/"))
  }
  Ok(resolved)
}

## Write a snapshot to `HOST.json` under a directory below `.work/`.
export proc write(root: Path, out: Path, snapshot: Snapshot) [env, fs, process, time, error] -> Result[Path, Error] {
  validate(as_document(snapshot, snapshot.host)?, snapshot.host)?
  let directory = work_directory(root, out)?
  files.private_directory(directory)?
  let settled = work_directory(root, directory)?
  let body = pyjson.pretty(snapshot)? + "\n"
  Ok(files.write_atomic(settled, f"{snapshot.host}.json", body)?)
}

## Read and check a snapshot file.
export proc read(source: Path) [fs, time, error] -> Result[Snapshot, check.RecordError] {
  let file = source.display()
  guard let raw = source.read_bytes() else { |error|
    if error is NotFound {
      return Err(fail(file, "file", "missing snapshot"))
    }
    return Err(fail(file, "file", check.os_detail(error.message)))
  }
  guard let body = raw.utf8() else {
    return Err(fail(file, "file", "snapshot is not UTF-8"))
  }
  let document = match json.decode(body) {
    Ok(found) => found
    Err(CodecError.Syntax {line, column, message, ..}) => {
      if line != null and column != null {
        return Err(fail(file, f"line {line}, column {column}", f"invalid JSON: {message}"))
      }
      return Err(fail(file, "document", f"invalid JSON: {message}"))
    }
    Err(error) => {
      return Err(fail(file, "document", error.message))
    }
  }
  validate(document, file)?
  match document.require(Snapshot) {
    Ok(snapshot) => Ok(snapshot)
    Err(error) => Err(fail(file, "document", error.message))
  }
}

## The `--json` output of `observe`.
export pure summaries_json(items: List[Summary]) -> Result[Str, Error] {
  if items.is_empty() {
    return Ok("{\n  \"ok\": true,\n  \"snapshots\": []\n}")
  }
  var entries: List[Str] = []
  for item in items {
    entries += [
      "    {\n      \"host\": " + pyjson.compact(item.host)? + ",\n      \"services\": " + f"{item.services}"
        + ",\n      \"files\": " + f"{item.files}" + ",\n      \"secret_files\": " + f"{item.secret_files}"
        + ",\n      \"containers\": " + f"{item.containers}" + "\n    }",
    ]
  }
  Ok("{\n  \"ok\": true,\n  \"snapshots\": [\n" + entries.join(",\n") + "\n  ]\n}")
}

## One summary as a line of text.
export pure summary_text(item: Summary) -> Str {
  f"{item.host}: {item.services} services, {item.files} files, {item.secret_files} secret files, {item.containers} containers"
}

## The first violated usage rule of `observe`, or null.
export pure misuse(parsed: options.Args) -> Str? {
  if flags.given(parsed.obs) or parsed.verify or flags.given(parsed.scope) or flags.given(parsed.plan) or flags.given(parsed.state) {
    return "only --host, --out, --check and --json are valid with observe"
  }
  null
}

pure refusal(message: Str) -> Str {
  f"iac: error: {message}\nRun 'iac -h' for usage."
}

# A snapshot gathered for one host, from its file or from the host itself.
proc gathered(loaded: inventory.Inventory, host: inventory.Host, directory: Path, root: Path, check_only: Bool) [env, fs, process, time, error] -> Result[Summary, Error] {
  if check_only {
    let target = fp"{directory}/{host.id}.json"
    let snapshot = read(target)?
    if snapshot.host != host.id {
      return Err(fail(target.display(), "host", f"expected {check.quote(host.id)}, found {check.quote(snapshot.host)}"))
    }
    return Ok(summary(snapshot))
  }
  let snapshot = collect(loaded.hosts, host)?
  let _ = write(root, directory, snapshot)?
  Ok(summary(snapshot))
}

## `observe`: snapshot the managed hosts, or with `--check` validate the existing snapshots.
export proc command(loaded: inventory.Inventory, root: Path, parsed: options.Args) [env, fs, process, time, error] -> report.Output {
  let managed = [name for {key: name, value: host} in loaded.hosts if host.managed]
  let selected = if parsed.host.is_empty() { managed } else { parsed.host }
  let unknown = [name for name in selected if name not in loaded.hosts.keys()]
  if !unknown.is_empty() {
    return report.refused(2, [refusal(f"unknown host {check.quote(unknown[0])}")])
  }
  let unmanaged = [name for name in selected if name not in managed]
  if !unmanaged.is_empty() {
    return report.refused(2, [refusal(f"host {check.quote(unmanaged[0])} is not managed")])
  }
  let requested = if flags.given(parsed.out) { fp"{parsed.out ?? ""}" } else { fp".work/obs" }
  let output = if requested.display().starts_with("/") { requested } else { fp"{root}/{requested}" }
  let directory = match work_directory(root, output) {
    Ok(found) => found
    Err(error) => {
      return report.refused(1, [error.message])
    }
  }
  var summaries: List[Summary] = []
  var errors: List[Str] = []
  for name in selected {
    guard let host = loaded.hosts.get(name) else {
      continue
    }
    match gathered(loaded, host, directory, root, parsed.check) {
      Ok(found) => {
        summaries += [found]
      }
      Err(error) => {
        errors += [error.message]
      }
    }
  }
  if !errors.is_empty() {
    return report.refused(1, errors)
  }
  if parsed.json {
    return match summaries_json(summaries) {
      Ok(body) => report.printed([body])
      Err(error) => report.refused(1, [error.message])
    }
  }
  report.printed([summary_text(item) for item in summaries])
}
