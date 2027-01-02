##! Deployment records: targets, schema-2 artifact descriptors and the workload records under `inventory/workloads/`.

use check
use inventory

## The descriptor and workload schema version.
export const SCHEMA = 2
const LEGACY_SCHEMA = 1
## A native release: a file tree with an executable entry.
export const NATIVE = "native"
## A container release: a digest-pinned image driven by an activator.
export const CONTAINER = "container"
## The one environment that refuses disposable targets and needs confirmation.
export const PRODUCTION = "production"
## The longest restart timeout a record may give, in seconds.
export const RESTART_TIMEOUT_MAX = 3600

const IDENT = rx"^[a-z][a-z0-9-]*$"
const SHA256 = rx"^[0-9a-f]{64}$"
const REVISION = rx"^[0-9a-f]{40}$"
## A 12-hex release id: the source revision prefix.
export const RELEASE = rx"^[0-9a-f]{12}$"
const SERVICE = rx"^[a-z0-9][a-z0-9_-]*(\.[a-z0-9][a-z0-9_-]*)?$"
const MODE = rx"^[0-7]{4}$"
const VARIABLE = rx"^[A-Z][A-Z0-9_]*$"
const SECRET_NAME = rx"(^|_)(SECRET|TOKEN|PASSWORD|CREDENTIAL|PRIVATE_KEY)(_|$)"
const IMAGE = rx"^[a-z0-9]+([._/-][a-z0-9]+)*@sha256:[0-9a-f]{64}$"
const CONTAINER_NAME = rx"^[a-zA-Z0-9][a-zA-Z0-9_.-]*$"
const ACCOUNT = rx"^[a-z_][a-z0-9_-]{0,31}$"
const SAFE_PATH = rx"^/[A-Za-z0-9._/-]+$"
const PLACEHOLDER = rx"\{[a-z_]+\}"
const JSON_KEY = rx"^[A-Za-z_][A-Za-z0-9_]*$"
const ISO_TIME = rx"^([0-9]{4})-([0-9]{2})-([0-9]{2})([T ]([0-9]{2})(:([0-9]{2})(:([0-9]{2})([.,][0-9]{1,6})?)?)?(Z|[+-][0-9]{2}(:?[0-9]{2}(:?[0-9]{2}([.][0-9]{1,6})?)?)?)?)?$"

const TARGET_KEYS = ["workload", "environment", "host", "disposable"]
const WORKLOAD_KEYS = ["schema", "workload", "environments"]
const ENV_OPTIONAL_KEYS = ["artifact", "marker", "backup", "restart", "restart_on_release", "account", "secret"]
const ENV_NATIVE_KEYS = ["name", "host", "disposable", "kind", "probe", "artifact", "marker", "backup", "root", "services", "retain", "config", "restart", "restart_on_release", "account", "secret"]
const ENV_CONTAINER_KEYS = ["name", "host", "disposable", "kind", "probe", "artifact", "marker", "backup", "mode", "container", "port", "health_host", "install_root", "staging_root", "activator", "mounts"]
const ACCOUNT_KEYS = ["name", "home"]
const SECRET_KEYS = ["path", "owner", "mode"]
const SELECTED_KEYS = ["release", "sha256", "descriptor"]
const MARKER_KEYS = ["service"]
const ACTIVATOR_VALUES = ["mode", "release", "stage", "image", "image_id"]
const PROBE_VALUES = ["port", "health_host", "release"]
const CONFIG_KEYS = ["path", "mode", "content"]
const PROBE_KEYS = ["command", "expect", "timeout", "release_field"]
const BACKUP_KEYS = ["path", "export", "restore", "timeout"]
const RESTART_KEYS = ["command", "timeout"]
const DESCRIPTOR_KEYS = ["schema", "workload", "environment", "kind", "source_revision", "release", "archive", "tree_sha256", "files", "entry", "values", "built_at"]
const ARCHIVE_KEYS = ["path", "sha256", "bytes"]
const FILE_KEYS = ["path", "mode", "sha256", "bytes"]
const LINK_KEYS = ["path", "link"]
const ENTRY_KEYS = ["executable", "image", "user"]
const VALUES_KEYS = ["vars", "secrets"]

## One deployment target: a workload environment placed on a managed host.
export type Target = {workload: Str, environment: Str, host: Str, disposable: Bool}

## One entry of a release tree; a link carries its target and the digest of the target text.
export type DescriptorFile = {path: Str, mode: Str, sha256: Str, bytes: Int, link: Str?}

## A validated schema-2 artifact descriptor.
export type Descriptor = {
  descriptor_path: Str,
  workload: Str,
  environment: Str,
  kind: Str,
  source_revision: Str,
  release: Str,
  archive_path: Str,
  archive_sha256: Str,
  archive_bytes: Int,
  tree_sha256: Str,
  files: List[DescriptorFile],
  executable: Str?,
  image: Str?,
  user: Str?,
  variables: Map[Str],
  secrets: List[Str],
  built_at: Str,
}

## A readiness probe: a command whose output must contain the expected text.
export type Probe = {command: Str, expect: Str, timeout: Int, release_field: Str?}

## A rendered configuration file outside the release root.
export type ConfigFile = {path: Str, content: Str, mode: Str}

## Application-state backup: export writes path on the target and restore reads it back; settle runs after the restored release passes its probe. The local store holds the newest keep backups, or all of them when keep is null.
export type Backup = {path: Str, export: Str, restore: Str, timeout: Int, settle: Str?, keep: Int?}

## A replacement for the service manager restart: command runs with {service} set to the quoted service name, bounded by timeout seconds.
export type Restart = {command: Str, timeout: Int}

## A system user and group of the same name the services run as.
export type Account = {name: Str, home: Str}

## A file the host operator provides; the record names its path, owner and mode, never its content.
export type SecretFile = {path: Str, owner: Str, mode: Str}

## The committed artifact choice for one environment.
export type Selected = {release: Str, sha256: Str, descriptor: Str}

## A native workload environment.
export type Desired = {
  target: Target,
  root: Str,
  services: List[Str],
  config: List[ConfigFile],
  probe: Probe,
  retain: Int,
  selected: Selected?,
  marker_service: Str?,
  backup: Backup?,
  restart: Restart?,
  restart_on_release: Bool,
  account: Account?,
  secrets: List[SecretFile],
}

## A container workload environment.
export type ContainerDesired = {
  target: Target,
  mode: Str,
  container: Str,
  port: Int,
  health_host: Str,
  install_root: Str,
  staging_root: Str,
  activator: List[Str],
  mounts: List[Str],
  probe: Probe,
  selected: Selected?,
  marker_service: Str?,
  backup: Backup?,
}

## One environment of a workload record.
export enum Workload {
  Native(Desired),
  Container(ContainerDesired),
}

## The operator label of a target: workload:environment@host.
export pure label(target: Target) -> Str {
  f"{target.workload}:{target.environment}@{target.host}"
}

## The operator label of a descriptor: workload:environment#release.
export pure descriptor_label(descriptor: Descriptor) -> Str {
  f"{descriptor.workload}:{descriptor.environment}#{descriptor.release}"
}

## The target of a workload environment.
export pure workload_target(workload: Workload) -> Target {
  match workload {
    Native(desired) => desired.target
    Container(desired) => desired.target
  }
}

## The kind name of a workload environment.
export pure workload_kind(workload: Workload) -> Str {
  match workload {
    Native(_) => NATIVE
    Container(_) => CONTAINER
  }
}

pure fail(file: Str, location: Str, detail: Str) -> check.RecordError {
  check.invalid(file, location, detail)
}

pure text(value: Any, location: Str, file: Str) -> Result[Str, check.RecordError] {
  check.string(value, location, file)
}

pure count(value: Any, location: Str, file: Str, minimum = 0) -> Result[Int, check.RecordError] {
  let detail = f"expected an integer of at least {minimum}"
  let number = match value {
    found is Int => found
    else => {
      return Err(fail(file, location, detail))
    }
  }
  if number < minimum {
    return Err(fail(file, location, detail))
  }
  Ok(number)
}

pure all_required(table: Map[Any], keys: List[Str], location: Str, file: Str) -> Result[Unit, check.RecordError] {
  for key in keys {
    let _ = check.required(table, key, location, file)?
  }
  Ok()
}

pure field(table: Map[Any], key: Str) -> Any {
  check.optional(table, key)
}

pure relative_path(value: Any, location: Str, file: Str) -> Result[Str, check.RecordError] {
  let found = text(value, location, file)?
  if found.starts_with("/") {
    return Err(fail(file, location, "expected a relative path"))
  }
  for part in found.split("/") {
    if part in ["", ".", ".."] {
      return Err(fail(file, location, "path contains an empty, current or parent component"))
    }
  }
  if "\\" in found or "\t" in found or "\n" in found {
    return Err(fail(file, location, "path contains a control or separator character"))
  }
  Ok(found)
}

pure relative_link(value: Any, location: Str, file: Str) -> Result[Str, check.RecordError] {
  let found = text(value, location, file)?
  if found.starts_with("/") {
    return Err(fail(file, location, "expected a relative path"))
  }
  for part in found.split("/") {
    if part in ["", "."] {
      return Err(fail(file, location, "path contains an empty or current component"))
    }
  }
  if "\\" in found or "\t" in found or "\n" in found {
    return Err(fail(file, location, "path contains a control or separator character"))
  }
  Ok(found)
}

pure parent_of(entry: Str) -> Str {
  let parts = entry.split("/")
  if parts.len() < 2 {
    return ""
  }
  parts[..-1].join("/")
}

# The tree path a link resolves to, or null when it climbs out of the tree.
pure resolve_link(entry: Str, target: Str) -> Str? {
  var parts: List[Str] = []
  for part in (parent_of(entry) + "/" + target).split("/") {
    if part == "" or part == "." {
      continue
    }
    if part == ".." {
      if parts.len() == 0 {
        return null
      }
      parts = parts[..-1]
    } else {
      parts += [part]
    }
  }
  parts.join("/")
}

## Digest of a release tree: one line per entry, sorted by path.
export pure tree_sha256(files: List[DescriptorFile]) -> Str {
  var lines = ""
  for item in files |> sort-by { |e| e.path } {
    if item.link == null {
      lines += f"{item.mode} {item.bytes} {item.sha256} {item.path}\n"
    } else {
      let target = item.link
      lines += f"l {target} {item.path}\n"
    }
  }
  hash.sha256(bytes.from_text(lines)).hex()
}

## Check that a workload environment may deploy to a host of the inventory.
export pure resolve_target(workload: Str, environment: Str, host: Str, disposable: Bool, inv: inventory.Inventory, file = "target") -> Result[Target, check.RecordError] {
  if !IDENT.matches(workload) {
    return Err(fail(file, "workload", "expected a lower-case workload id"))
  }
  if !IDENT.matches(environment) {
    return Err(fail(file, "environment", "expected a lower-case environment id"))
  }
  if environment == PRODUCTION and disposable {
    return Err(fail(file, "disposable", "a production target must not be disposable"))
  }
  guard let found = inv.hosts.get(host) else {
    return Err(fail(file, "host", f"unknown host {check.quote(host)}"))
  }
  if !found.managed {
    return Err(fail(file, "host", f"host {check.quote(host)} is not managed"))
  }
  let resources = inv.resources.values()
  let scoped = workload in inv.scopes.keys()
  let owned = [item.id for item in resources if item.owner == workload] |> sort()
  if !scoped and owned.len() == 0 {
    return Err(fail(file, "workload", f"unknown workload {check.quote(workload)}"))
  }
  if scoped and owned.len() > 0 {
    let in_scope = [item.id for item in resources if item.scope == workload] |> sort()
    if in_scope != owned {
      return Err(fail(file, "workload", f"workload {check.quote(workload)} names both a scope and an owner"))
    }
  }
  let served = [item for item in resources if item.host == host and (item.scope == workload or item.owner == workload)]
  if served.len() == 0 {
    return Err(fail(file, "host", f"host {check.quote(host)} serves no {check.quote(workload)} resource"))
  }
  Ok(Target(workload:, environment:, host:, disposable:))
}

## Read a target table: workload, environment, host and disposable.
export pure load_target(record: Any, inv: inventory.Inventory, file = "target") -> Result[Target, check.RecordError] {
  let table = check.table(record, file, "target")?
  check.known(table, TARGET_KEYS, "target", file)?
  all_required(table, TARGET_KEYS, "target", file)?
  resolve_target(
    text(field(table, "workload"), "target.workload", file)?,
    text(field(table, "environment"), "target.environment", file)?,
    text(field(table, "host"), "target.host", file)?,
    check.boolean(field(table, "disposable"), "target.disposable", file)?,
    inv,
    file:,
  )
}

## Read a target TOML file.
export proc read_toml_target(source: Path, inv: inventory.Inventory) [fs, error] -> Result[Target, check.RecordError] {
  let file = source.display()
  let raw = check.read_text(source, file)?
  let data = match toml.decode(raw) {
    Ok(found) => found
    Err(error) => {
      return Err(fail(file, "document", f"invalid TOML: {error.message}"))
    }
  }
  load_target(data, inv, file:)
}

pure descriptor_file(raw: Any, location: Str, file: Str, seen: List[Str]) -> Result[DescriptorFile, check.RecordError] {
  let entry = check.table(raw, file, location)?
  if check.has(entry, "link") {
    check.known(entry, LINK_KEYS, location, file)?
    all_required(entry, LINK_KEYS, location, file)?
    let entry_path = relative_path(field(entry, "path"), f"{location}.path", file)?
    if entry_path in seen {
      return Err(fail(file, f"{location}.path", f"duplicate file {check.quote(entry_path)}"))
    }
    let target = relative_link(field(entry, "link"), f"{location}.link", file)?
    let encoded = bytes.from_text(target)
    return Ok(DescriptorFile(path: entry_path, mode: "0777", sha256: hash.sha256(encoded).hex(), bytes: encoded.len(), link: target))
  }
  check.known(entry, FILE_KEYS, location, file)?
  all_required(entry, FILE_KEYS, location, file)?
  let entry_path = relative_path(field(entry, "path"), f"{location}.path", file)?
  if entry_path in seen {
    return Err(fail(file, f"{location}.path", f"duplicate file {check.quote(entry_path)}"))
  }
  let mode = text(field(entry, "mode"), f"{location}.mode", file)?
  if !MODE.matches(mode) {
    return Err(fail(file, f"{location}.mode", "expected a four-digit octal mode"))
  }
  let digest = text(field(entry, "sha256"), f"{location}.sha256", file)?
  if !SHA256.matches(digest) {
    return Err(fail(file, f"{location}.sha256", "expected a 64-hex digest"))
  }
  Ok(DescriptorFile(path: entry_path, mode:, sha256: digest, bytes: count(field(entry, "bytes"), f"{location}.bytes", file)?, link: null))
}

# Whether the owner-execute bit of a four-digit octal mode is set.
pure owner_executable(mode: Str) -> Bool {
  mode.byte_slice(1, length: 1) in ["1", "3", "5", "7"]
}

# Whether text is an ISO 8601 date, optionally with a time and UTC offset, whose date and time fields are in range.
proc iso_timestamp(value: Str) [time] -> Bool {
  if !ISO_TIME.matches(value) {
    return false
  }
  let parts = ISO_TIME.captures(value)
  let year = parts[1].parse_int() ?? 0
  let month = parts[2].parse_int() ?? 0
  let day = parts[3].parse_int() ?? 0
  if month < 1 or month > 12 or day < 1 {
    return false
  }
  let hour = (parts.get(5) ?? "").parse_int() ?? 0
  let minute = (parts.get(7) ?? "").parse_int() ?? 0
  let second = (parts.get(9) ?? "").parse_int() ?? 0
  if hour > 23 or minute > 59 or second > 59 {
    return false
  }
  time.from_calendar(year, month, day, utc: true) is Ok(_)
}

## Read and validate a schema-2 artifact descriptor.
export proc load_descriptor(source: Path) [fs, time, error] -> Result[Descriptor, check.RecordError] {
  let file = source.display()
  let raw = check.read_text(source, file)?
  let decoded = match json.decode(raw) {
    Ok(found) => found
    Err(CodecError.Syntax {line, column, message, ..}) => {
      if line != null and column != null {
        return Err(fail(file, f"line {line}, column {column}", f"invalid JSON: {message}"))
      }
      return Err(fail(file, "document", f"invalid JSON: {message}"))
    }
    Err(error) => {
      return Err(fail(file, "document", f"invalid JSON: {error.message}"))
    }
  }
  let document = check.table(decoded, file, "document")?
  check.known(document, DESCRIPTOR_KEYS, "document", file)?
  let schema = check.required(document, "schema", "document", file)?
  if schema == LEGACY_SCHEMA {
    return Err(fail(file, "schema", "schema 1 is the legacy descriptor format; use the canonical schema 2 descriptor"))
  }
  if schema != SCHEMA {
    return Err(fail(file, "schema", f"unsupported schema {check.repr(schema)}"))
  }
  all_required(document, DESCRIPTOR_KEYS, "document", file)?

  let workload = text(field(document, "workload"), "workload", file)?
  if !IDENT.matches(workload) {
    return Err(fail(file, "workload", "expected a lower-case workload id"))
  }
  let environment = text(field(document, "environment"), "environment", file)?
  if !IDENT.matches(environment) {
    return Err(fail(file, "environment", "expected a lower-case environment id"))
  }
  let kind = text(field(document, "kind"), "kind", file)?
  if kind not in [NATIVE, CONTAINER] {
    return Err(fail(file, "kind", "expected 'native' or 'container'"))
  }
  let source_revision = text(field(document, "source_revision"), "source_revision", file)?
  if !REVISION.matches(source_revision) {
    return Err(fail(file, "source_revision", "expected a 40-hex revision"))
  }
  let release = text(field(document, "release"), "release", file)?
  if !RELEASE.matches(release) {
    return Err(fail(file, "release", "expected a 12-hex release"))
  }
  if source_revision.byte_slice(0, length: 12) != release {
    return Err(fail(file, "release", "release must be the source revision prefix"))
  }

  let archive_table = check.table(field(document, "archive"), file, "archive")?
  check.known(archive_table, ARCHIVE_KEYS, "archive", file)?
  all_required(archive_table, ARCHIVE_KEYS, "archive", file)?
  let archive_path = relative_path(field(archive_table, "path"), "archive.path", file)?
  let archive_sha256 = text(field(archive_table, "sha256"), "archive.sha256", file)?
  if !SHA256.matches(archive_sha256) {
    return Err(fail(file, "archive.sha256", "expected a 64-hex digest"))
  }
  let archive_bytes = count(field(archive_table, "bytes"), "archive.bytes", file, minimum: 1)?

  let tree_digest = text(field(document, "tree_sha256"), "tree_sha256", file)?
  if !SHA256.matches(tree_digest) {
    return Err(fail(file, "tree_sha256", "expected a 64-hex digest"))
  }

  let raw_files = check.array(field(document, "files"), file, "files", "expected an array")?
  var files: List[DescriptorFile] = []
  var seen: List[Str] = []
  for index in range(raw_files.len()) {
    let item = descriptor_file(raw_files[index], f"files[{index}]", file, seen)?
    files += [item]
    seen += [item.path]
  }
  var inside = seen
  for entry_path in seen {
    var parent = parent_of(entry_path)
    while parent != "" {
      inside += [parent]
      parent = parent_of(parent)
    }
  }
  for item in files {
    if item.link != null and (resolve_link(item.path, item.link ?? "") ?? "\u{0}outside") not in inside {
      return Err(fail(file, "files", f"link {check.quote(item.path)} points outside the listed tree"))
    }
  }
  if kind == NATIVE and files.len() == 0 {
    return Err(fail(file, "files", "a native artifact carries at least one file"))
  }
  if tree_sha256(files) != tree_digest {
    return Err(fail(file, "tree_sha256", "tree digest does not match the listed files"))
  }

  let entry = check.table(field(document, "entry"), file, "entry")?
  check.known(entry, ENTRY_KEYS, "entry", file)?
  var executable: Str? = null
  var image: Str? = null
  var image_user: Str? = null
  if kind == NATIVE {
    if check.has(entry, "image") or check.has(entry, "user") {
      return Err(fail(file, "entry", "a native artifact names an executable, not an image"))
    }
    let found = relative_path(check.required(entry, "executable", "entry", file)?, "entry.executable", file)?
    let candidates = [item for item in files if item.path == found]
    if candidates.len() == 0 {
      return Err(fail(file, "entry.executable", f"{check.quote(found)} is not in files"))
    }
    if candidates[0].link != null {
      return Err(fail(file, "entry.executable", f"{check.quote(found)} is a link, not a file"))
    }
    if !owner_executable(candidates[0].mode) {
      return Err(fail(file, "entry.executable", f"{check.quote(found)} is not executable"))
    }
    executable = found
  } else {
    if check.has(entry, "executable") {
      return Err(fail(file, "entry", "a container artifact names an image, not an executable"))
    }
    let found = text(check.required(entry, "image", "entry", file)?, "entry.image", file)?
    if !IMAGE.matches(found) {
      return Err(fail(file, "entry.image", "expected a digest-pinned image"))
    }
    image = found
    image_user = text(check.required(entry, "user", "entry", file)?, "entry.user", file)?
  }

  let values = check.table(field(document, "values"), file, "values")?
  check.known(values, VALUES_KEYS, "values", file)?
  all_required(values, VALUES_KEYS, "values", file)?
  let raw_variables = check.table(field(values, "vars"), file, "values.vars")?
  var variables: Map[Str] = {}
  for name in raw_variables.keys() {
    if !VARIABLE.matches(name) {
      return Err(fail(file, f"values.vars.{name}", "expected an upper-case variable name"))
    }
    match field(raw_variables, name) {
      value is Str => {
        variables[name] = value
      }
      else => {
        return Err(fail(file, f"values.vars.{name}", "expected a string"))
      }
    }
  }
  let raw_secrets = check.array(field(values, "secrets"), file, "values.secrets", "expected an array")?
  var secrets: List[Str] = []
  for index in range(raw_secrets.len()) {
    let name = text(raw_secrets[index], f"values.secrets[{index}]", file)?
    if name in secrets {
      return Err(fail(file, f"values.secrets[{index}]", f"duplicate secret name {check.quote(name)}"))
    }
    if name in variables.keys() {
      return Err(fail(file, f"values.vars.{name}", "must not carry a secret value"))
    }
    secrets += [name]
  }
  for name in variables.keys() {
    if SECRET_NAME.matches(name) {
      return Err(fail(file, f"values.vars.{name}", "must not carry a secret value"))
    }
  }

  let built_at = text(field(document, "built_at"), "built_at", file)?
  if !iso_timestamp(built_at) {
    return Err(fail(file, "built_at", "expected an ISO timestamp"))
  }

  Ok(Descriptor(
    descriptor_path: file, workload:, environment:, kind:, source_revision:, release:, archive_path:, archive_sha256:,
    archive_bytes:, tree_sha256: tree_digest, files:, executable:, image:, user: image_user, variables:, secrets:, built_at:,
  ))
}

## Refuse a descriptor built for another workload or environment than the target.
export pure bind(descriptor: Descriptor, target: Target) -> Result[Unit, check.RecordError] {
  if descriptor.workload != target.workload {
    return Err(fail(descriptor.descriptor_path, "workload", f"{check.quote(descriptor.workload)} does not match the deployment target {check.quote(target.workload)}"))
  }
  if descriptor.environment != target.environment {
    return Err(fail(descriptor.descriptor_path, "environment", f"{check.quote(descriptor.environment)} does not match the deployment target {check.quote(target.environment)}"))
  }
  Ok()
}

## Refuse an archive whose digest or size differs from its descriptor.
export pure verify_archive(descriptor: Descriptor, digest: Str, size: Int) -> Result[Unit, check.RecordError] {
  if digest != descriptor.archive_sha256 {
    return Err(fail(descriptor.descriptor_path, "archive.sha256", "archive digest does not match the descriptor"))
  }
  if size != descriptor.archive_bytes {
    return Err(fail(descriptor.descriptor_path, "archive.bytes", "archive size does not match the descriptor"))
  }
  Ok()
}

pure absolute(value: Any, location: Str, file: Str, below = false) -> Result[Str, check.RecordError] {
  let found = text(value, location, file)?
  if !found.starts_with("/") or "//" in found {
    return Err(fail(file, location, "expected an absolute path without empty components"))
  }
  let parts = [part for part in found.split("/") if part != ""]
  for part in parts {
    if part in [".", ".."] {
      return Err(fail(file, location, "path must not contain dot components"))
    }
  }
  if below and parts.len() < 2 {
    return Err(fail(file, location, "path must name a directory below a base"))
  }
  Ok(found)
}

pure placeholders(value: Str, allowed: List[Str], location: Str, file: Str) -> Result[Str, check.RecordError] {
  for found in PLACEHOLDER.find(value) {
    let name = found.text.byte_slice(1, length: found.text.byte_len() - 2)
    if name not in allowed {
      return Err(fail(file, location, "unknown placeholder {" + name + "}"))
    }
  }
  let rest = PLACEHOLDER.replace(value, with: "")
  if "{" in rest or "}" in rest {
    return Err(fail(file, location, "unbalanced placeholder braces"))
  }
  Ok(value)
}

pure activator(raw: Any, location: Str, file: Str) -> Result[List[Str], check.RecordError] {
  let items = check.array(raw, file, location, "expected an array")?
  if items.len() == 0 {
    return Err(fail(file, location, "activator must name at least one argument"))
  }
  var out: List[Str] = []
  for index in range(items.len()) {
    let where = f"{location}[{index}]"
    out += [placeholders(text(items[index], where, file)?, ACTIVATOR_VALUES, where, file)?]
  }
  Ok(out)
}

pure mounts(raw: Any, location: Str, file: Str) -> Result[List[Str], check.RecordError] {
  let items = check.array(raw, file, location, "expected an array")?
  if items.len() == 0 {
    return Err(fail(file, location, "mounts must name at least one destination"))
  }
  var out: List[Str] = []
  for index in range(items.len()) {
    let found = absolute(items[index], f"{location}[{index}]", file)?
    if found in out {
      return Err(fail(file, f"{location}[{index}]", f"duplicate mount {check.quote(found)}"))
    }
    out += [found]
  }
  Ok(out)
}

## Check a container environment's identifiers, port and roots.
export pure check_container(desired: ContainerDesired, file = "workload") -> Result[Unit, check.RecordError] {
  if !IDENT.matches(desired.mode) {
    return Err(fail(file, "mode", f"mode {check.quote(desired.mode)} is not a valid lower-case id"))
  }
  if !CONTAINER_NAME.matches(desired.container) {
    return Err(fail(file, "container", f"container {check.quote(desired.container)} is not a valid container name"))
  }
  if desired.port < 1 or desired.port > 65535 {
    return Err(fail(file, "port", "port must be a TCP port"))
  }
  if desired.install_root == desired.staging_root {
    return Err(fail(file, "staging_root", "staging root must differ from the install root"))
  }
  let _ = absolute(desired.install_root, "install_root", file, below: true)?
  let _ = absolute(desired.staging_root, "staging_root", file, below: true)?
  for mount in desired.mounts {
    let _ = absolute(mount, "mounts", file)?
  }
  Ok()
}

pure trim_slash(value: Str) -> Str {
  var out = value
  while out.ends_with("/") {
    out = out.byte_slice(0, length: out.byte_len() - 1)
  }
  out
}

# Whether content names ROOT/current as a whole path component, so it runs from the release tree.
pure reads_release_tree(root: Str, content: Str) -> Bool {
  let needle = trim_slash(root) + "/current"
  var rest = content
  while true {
    guard let at = rest.find(needle) else {
      return false
    }
    let after = at + needle.byte_len()
    let next = rest.byte_slice(after, length: 1)
    if !rx"^[A-Za-z0-9._-]$".matches(next) {
      return true
    }
    rest = rest.byte_slice(after, length: rest.byte_len() - after)
  }
  false
}

## Check a native environment's root, services, configuration, retention and restart.
export pure check_desired(desired: Desired, file = "workload") -> Result[Unit, check.RecordError] {
  let root = desired.root
  if !root.starts_with("/") or "//" in root {
    return Err(fail(file, "root", "root must be an absolute path without empty components"))
  }
  let parts = [part for part in root.split("/") if part != ""]
  for part in parts {
    if part in [".", ".."] {
      return Err(fail(file, "root", "root must not contain dot components"))
    }
  }
  if parts.len() < 2 {
    return Err(fail(file, "root", "root must name a workload directory below a base"))
  }
  for service in desired.services {
    if !SERVICE.matches(service) {
      return Err(fail(file, "services", f"service {check.quote(service)} is not a valid service name"))
    }
  }
  let base = trim_slash(root)
  for entry in desired.config {
    if !entry.path.starts_with("/") {
      return Err(fail(file, "config.path", f"config {check.quote(entry.path)} must be absolute"))
    }
    for part in entry.path.split("/") {
      if part in [".", ".."] {
        return Err(fail(file, "config.path", f"config {check.quote(entry.path)} contains an empty or parent component"))
      }
    }
    if entry.path == root or entry.path.starts_with(base + "/") {
      return Err(fail(file, "config.path", f"config {check.quote(entry.path)} must live outside the release root"))
    }
    if !MODE.matches(entry.mode) {
      return Err(fail(file, "config.mode", f"config {check.quote(entry.path)} needs a four-digit octal mode"))
    }
    if !desired.restart_on_release and reads_release_tree(root, entry.content) {
      return Err(fail(
        file,
        "restart_on_release",
        f"config {check.quote(entry.path)} runs from {base}/current, so a release change must restart its services; remove restart_on_release = false",
      ))
    }
  }
  if desired.retain < 1 {
    return Err(fail(file, "retain", "retain must keep at least the current release"))
  }
  if desired.restart != null {
    let restart = desired.restart ?? Restart(command: "", timeout: 0)
    if "{service}" not in restart.command {
      return Err(fail(file, "restart.command", "restart command must contain {service}"))
    }
    if restart.timeout < 1 or restart.timeout > RESTART_TIMEOUT_MAX {
      return Err(fail(file, "restart.timeout", f"restart timeout must be 1 to {RESTART_TIMEOUT_MAX} seconds"))
    }
  }
  Ok()
}

pure probe(raw: Any, location: Str, file: Str, allowed: List[Str]?) -> Result[Probe, check.RecordError] {
  let table = check.table(raw, file, location)?
  check.known(table, PROBE_KEYS, location, file)?
  all_required(table, ["command", "expect", "timeout"], location, file)?
  var command = text(field(table, "command"), f"{location}.command", file)?
  if allowed != null {
    command = placeholders(command, allowed ?? [], f"{location}.command", file)?
  }
  let expect = text(field(table, "expect"), f"{location}.expect", file)?
  let timeout = count(field(table, "timeout"), f"{location}.timeout", file, minimum: 1)?
  var release_field: Str? = null
  if field(table, "release_field") != null {
    let found = text(field(table, "release_field"), f"{location}.release_field", file)?
    if !JSON_KEY.matches(found) {
      return Err(fail(file, f"{location}.release_field", "release field must be a JSON key"))
    }
    release_field = found
  }
  Ok(Probe(command:, expect:, timeout:, release_field:))
}

pure config_file(raw: Any, location: Str, file: Str) -> Result[ConfigFile, check.RecordError] {
  let table = check.table(raw, file, location)?
  check.known(table, CONFIG_KEYS, location, file)?
  all_required(table, CONFIG_KEYS, location, file)?
  let config_path = text(field(table, "path"), f"{location}.path", file)?
  if !config_path.starts_with("/") {
    return Err(fail(file, f"{location}.path", "config path must be absolute"))
  }
  let mode = text(field(table, "mode"), f"{location}.mode", file)?
  if !MODE.matches(mode) {
    return Err(fail(file, f"{location}.mode", "expected a four-digit octal mode"))
  }
  match field(table, "content") {
    content is Str => Ok(ConfigFile(path: config_path, content:, mode:))
    else => Err(fail(file, f"{location}.content", "expected a string"))
  }
}

pure backup(raw: Any, location: Str, file: Str) -> Result[Backup?, check.RecordError] {
  if raw == null {
    return Ok(null)
  }
  let table = check.table(raw, file, location)?
  check.known(table, BACKUP_KEYS + ["settle", "keep"], location, file)?
  all_required(table, BACKUP_KEYS, location, file)?
  let backup_path = text(field(table, "path"), f"{location}.path", file)?
  let bad = [part for part in backup_path.byte_slice(1, length: backup_path.byte_len() - 1).split("/") if part in ["", ".", ".."]]
  if !backup_path.starts_with("/") or "'" in backup_path or bad.len() > 0 {
    return Err(fail(file, f"{location}.path", "expected an absolute path without quotes or empty, current or parent components"))
  }
  let export_command = text(field(table, "export"), f"{location}.export", file)?
  let restore = text(field(table, "restore"), f"{location}.restore", file)?
  let timeout = count(field(table, "timeout"), f"{location}.timeout", file, minimum: 1)?
  var settle: Str? = null
  if check.has(table, "settle") {
    settle = text(field(table, "settle"), f"{location}.settle", file)?
  }
  var keep: Int? = null
  if check.has(table, "keep") {
    keep = count(field(table, "keep"), f"{location}.keep", file, minimum: 1)?
  }
  Ok(Backup(path: backup_path, export: export_command, restore:, timeout:, settle:, keep:))
}

pure restart(raw: Any, location: Str, file: Str) -> Result[Restart?, check.RecordError] {
  if raw == null {
    return Ok(null)
  }
  let table = check.table(raw, file, location)?
  check.known(table, RESTART_KEYS, location, file)?
  all_required(table, RESTART_KEYS, location, file)?
  let command = placeholders(text(field(table, "command"), f"{location}.command", file)?, ["service"], f"{location}.command", file)?
  if "{service}" not in command {
    return Err(fail(file, f"{location}.command", "restart command must contain {service}"))
  }
  let timeout = count(field(table, "timeout"), f"{location}.timeout", file, minimum: 1)?
  if timeout > RESTART_TIMEOUT_MAX {
    return Err(fail(file, f"{location}.timeout", f"expected an integer of at most {RESTART_TIMEOUT_MAX}"))
  }
  Ok(Restart(command:, timeout:))
}

pure account(raw: Any, location: Str, file: Str) -> Result[Account?, check.RecordError] {
  if raw == null {
    return Ok(null)
  }
  let table = check.table(raw, file, location)?
  check.known(table, ACCOUNT_KEYS, location, file)?
  let name = text(check.required(table, "name", location, file)?, f"{location}.name", file)?
  if !ACCOUNT.matches(name) {
    return Err(fail(file, f"{location}.name", "expected a lower-case account name of at most 32 characters"))
  }
  let home = absolute(check.required(table, "home", location, file)?, f"{location}.home", file)?
  if !SAFE_PATH.matches(home) {
    return Err(fail(file, f"{location}.home", "expected letters, digits, '.', '_', '-' and '/' only"))
  }
  Ok(Account(name:, home:))
}

pure secret_files(raw: Any, location: Str, file: Str) -> Result[List[SecretFile], check.RecordError] {
  if raw == null {
    return Ok([])
  }
  let items = check.array(raw, file, location, "expected an array")?
  var secrets: List[SecretFile] = []
  for index in range(items.len()) {
    let where = f"{location}[{index}]"
    let table = check.table(items[index], file, where)?
    check.known(table, SECRET_KEYS, where, file)?
    let secret_path = absolute(check.required(table, "path", where, file)?, f"{where}.path", file, below: true)?
    if !SAFE_PATH.matches(secret_path) {
      return Err(fail(file, f"{where}.path", "expected letters, digits, '.', '_', '-' and '/' only"))
    }
    let owner = text(check.required(table, "owner", where, file)?, f"{where}.owner", file)?
    let colon = owner.find(":")
    let owner_user = if colon == null { owner } else { owner.byte_slice(0, length: colon ?? 0) }
    let owner_group = if colon == null { "" } else { owner.byte_slice((colon ?? 0) + 1, length: owner.byte_len() - (colon ?? 0) - 1) }
    if !ACCOUNT.matches(owner_user) or !ACCOUNT.matches(owner_group) {
      return Err(fail(file, f"{where}.owner", "expected USER:GROUP"))
    }
    let mode = text(check.required(table, "mode", where, file)?, f"{where}.mode", file)?
    if !MODE.matches(mode) or !mode.ends_with("0") {
      return Err(fail(file, f"{where}.mode", "expected a four-digit octal mode with no access for others"))
    }
    secrets += [SecretFile(path: secret_path, owner:, mode:)]
  }
  let paths = [secret.path for secret in secrets]
  if paths.to_set().len() != paths.len() {
    return Err(fail(file, location, "each secret path appears once"))
  }
  Ok(secrets)
}

pure selected(raw: Any, location: Str, file: Str) -> Result[Selected?, check.RecordError] {
  if raw == null {
    return Ok(null)
  }
  let table = check.table(raw, file, location)?
  check.known(table, SELECTED_KEYS, location, file)?
  let release = text(check.required(table, "release", location, file)?, f"{location}.release", file)?
  let digest = text(check.required(table, "sha256", location, file)?, f"{location}.sha256", file)?
  let descriptor = text(check.required(table, "descriptor", location, file)?, f"{location}.descriptor", file)?
  if !RELEASE.matches(release) {
    return Err(fail(file, f"{location}.release", "expected a 12-hex release"))
  }
  if !SHA256.matches(digest) {
    return Err(fail(file, f"{location}.sha256", "expected the archive's 64-hex digest"))
  }
  if !SHA256.matches(descriptor) {
    return Err(fail(file, f"{location}.descriptor", "expected the 64-hex digest of artifact.json"))
  }
  Ok(Selected(release:, sha256: digest, descriptor:))
}

pure marker_service(raw: Any, location: Str, file: Str) -> Result[Str?, check.RecordError] {
  if raw == null {
    return Ok(null)
  }
  let table = check.table(raw, file, location)?
  check.known(table, MARKER_KEYS, location, file)?
  let service = text(check.required(table, "service", location, file)?, f"{location}.service", file)?
  if !IDENT.matches(service) {
    return Err(fail(file, f"{location}.service", "expected a lower-case Stats service name"))
  }
  Ok(service)
}

## The path of a workload record in a checkout.
export pure workload_path(root: Path, name: Str) -> Path {
  fp"{root}/inventory/workloads/{name}.toml"
}

proc workload_document(root: Path, name: Str) [fs, error] -> Result[Map[Any], check.RecordError] {
  let source = workload_path(root, name)
  let file = source.display()
  let raw = check.read_text(source, file)?
  let data = match toml.decode(raw) {
    Ok(found) => found
    Err(CodecError.Syntax {line, column, message, ..}) => {
      if line != null and column != null {
        return Err(fail(file, "document", f"invalid TOML: {message} (at line {line}, column {column})"))
      }
      return Err(fail(file, "document", f"invalid TOML: {message}"))
    }
    Err(error) => {
      return Err(fail(file, "document", f"invalid TOML: {error.message}"))
    }
  }
  let document = check.table(data, file, "document")?
  check.known(document, WORKLOAD_KEYS, "document", file)?
  all_required(document, WORKLOAD_KEYS, "document", file)?
  let schema = field(document, "schema")
  if schema != SCHEMA {
    return Err(fail(file, "schema", f"unsupported schema {check.repr(schema)}"))
  }
  let workload = text(field(document, "workload"), "workload", file)?
  if workload != name {
    return Err(fail(file, "workload", f"workload {check.quote(workload)} does not match file {check.quote(name)}"))
  }
  Ok(document)
}

# The environment names a read workload record declares, in document order.
proc environment_names(document: Map[Any], file: Str) [error] -> Result[List[Str], check.RecordError] {
  let environments = check.array(field(document, "environments"), file, "environments", "expected an array")?
  var names: List[Str] = []
  for raw in environments {
    if raw is Map[Any] {
      let table = check.table(raw, file, "environments")?
      names += [check.python_str(field(table, "name"))]
    }
  }
  Ok(names)
}

## The environment names a workload record declares, in document order.
export proc workload_environments(root: Path, name: Str) [fs, error] -> Result[List[Str], check.RecordError] {
  environment_names(workload_document(root, name)?, workload_path(root, name).display())
}

## Load and check one environment of a workload record.
export proc load_workload(root: Path, name: Str, environment: Str, inv: inventory.Inventory) [fs, error] -> Result[Workload, check.RecordError] {
  workload_environment(workload_document(root, name)?, workload_path(root, name).display(), name, environment, inv)
}

## A workload record read and checked once, to load its environments from.
export type WorkloadFile = {name: Str, file: Str, document: Map[Any]}

## Read a workload record once.
export proc read_workload(root: Path, name: Str) [fs, error] -> Result[WorkloadFile, check.RecordError] {
  Ok(WorkloadFile(name:, file: workload_path(root, name).display(), document: workload_document(root, name)?))
}

## The environment names of a record already read, in document order.
export proc environments_of(record: WorkloadFile) [error] -> Result[List[Str], check.RecordError] {
  environment_names(record.document, record.file)
}

## Load and check one environment of a record already read.
export proc load_environment(record: WorkloadFile, environment: Str, inv: inventory.Inventory) [fs, error] -> Result[Workload, check.RecordError] {
  workload_environment(record.document, record.file, record.name, environment, inv)
}

proc workload_environment(document: Map[Any], file: Str, name: Str, environment: Str, inv: inventory.Inventory) [fs, error] -> Result[Workload, check.RecordError] {
  let environments = check.array(field(document, "environments"), file, "environments", "expected an array")?
  var matches: List[Map[Any]] = []
  for raw in environments {
    if raw is Map[Any] {
      let table = check.table(raw, file, "environments")?
      if field(table, "name") == environment {
        matches += [table]
      }
    }
  }
  if matches.len() != 1 {
    return Err(fail(file, "environments", f"expected exactly one {check.quote(environment)} environment"))
  }
  let record = matches[0]
  let location = "environments"
  let kind = text(check.required(record, "kind", location, file)?, f"{location}.kind", file)?
  let allowed = match kind {
    "native" => ENV_NATIVE_KEYS
    "container" => ENV_CONTAINER_KEYS
    else => {
      return Err(fail(file, f"{location}.kind", "expected 'native' or 'container'"))
    }
  }
  check.known(record, allowed, location, file)?
  all_required(record, [key for key in allowed if key not in ENV_OPTIONAL_KEYS], location, file)?
  let chosen = selected(field(record, "artifact"), f"{location}.artifact", file)?
  let marker = marker_service(field(record, "marker"), f"{location}.marker", file)?
  let saved = backup(field(record, "backup"), f"{location}.backup", file)?
  let target = resolve_target(
    name,
    text(field(record, "name"), f"{location}.name", file)?,
    text(field(record, "host"), f"{location}.host", file)?,
    check.boolean(field(record, "disposable"), f"{location}.disposable", file)?,
    inv,
    file:,
  )?
  if kind == NATIVE {
    let checked_probe = probe(field(record, "probe"), f"{location}.probe", file, null)?
    var services: List[Str] = []
    let raw_services = check.array(field(record, "services"), file, f"{location}.services", "expected an array")?
    for index in range(raw_services.len()) {
      services += [text(raw_services[index], f"{location}.services[{index}]", file)?]
    }
    var config: List[ConfigFile] = []
    let raw_config = check.array(field(record, "config"), file, f"{location}.config", "expected an array")?
    for index in range(raw_config.len()) {
      config += [config_file(raw_config[index], f"{location}.config[{index}]", file)?]
    }
    let root_text = text(field(record, "root"), f"{location}.root", file)?
    let retain = count(field(record, "retain"), f"{location}.retain", file, minimum: 1)?
    let checked_restart = restart(field(record, "restart"), f"{location}.restart", file)?
    let on_release = if check.has(record, "restart_on_release") {
      check.boolean(field(record, "restart_on_release"), f"{location}.restart_on_release", file)?
    } else {
      true
    }
    let checked_account = account(field(record, "account"), f"{location}.account", file)?
    let secrets = secret_files(field(record, "secret"), f"{location}.secret", file)?
    let desired = Desired(
      target:, root: root_text, services:, config:, probe: checked_probe, retain:, selected: chosen, marker_service: marker,
      backup: saved, restart: checked_restart, restart_on_release: on_release, account: checked_account, secrets:,
    )
    let configured = [entry.path for entry in config]
    for index in range(secrets.len()) {
      if secrets[index].path in configured {
        return Err(fail(file, f"{location}.secret[{index}].path", "a secret cannot also be a rendered config file"))
      }
    }
    check_desired(desired, file:)?
    return Ok(Native(desired))
  }
  let port = count(field(record, "port"), f"{location}.port", file, minimum: 1)?
  let health_host = text(field(record, "health_host"), f"{location}.health_host", file)?
  let raw_probe = probe(field(record, "probe"), f"{location}.probe", file, PROBE_VALUES)?
  let checked_probe = Probe(
    command: raw_probe.command.replace("{port}", with: f"{port}").replace("{health_host}", with: health_host),
    expect: raw_probe.expect,
    timeout: raw_probe.timeout,
    release_field: raw_probe.release_field,
  )
  let desired = ContainerDesired(
    target:,
    mode: text(field(record, "mode"), f"{location}.mode", file)?,
    container: text(field(record, "container"), f"{location}.container", file)?,
    port:,
    health_host:,
    install_root: absolute(field(record, "install_root"), f"{location}.install_root", file, below: true)?,
    staging_root: absolute(field(record, "staging_root"), f"{location}.staging_root", file, below: true)?,
    activator: activator(field(record, "activator"), f"{location}.activator", file)?,
    mounts: mounts(field(record, "mounts"), f"{location}.mounts", file)?,
    probe: checked_probe,
    selected: chosen,
    marker_service: marker,
    backup: saved,
  )
  check_container(desired, file:)?
  Ok(Container(desired))
}
