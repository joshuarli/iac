##! The committed inventory: hosts, scopes and the resource ledger under `inventory/`.

use check

## The inventory schema version.
export const SCHEMA = 1
## A host or scope id.
export const HOST_ID = rx"^[a-z][a-z0-9-]*$"
const RESOURCE_ID = rx"^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*$"
## A full 40-hex Git revision.
export const REVISION = rx"^[0-9a-f]{40}$"

const HOST_KINDS = ["host", "vm", "workstation", "external"]
const TRANSPORTS = ["ssh", "ssh_config", "guest_ssh", "local", "docker", "unknown"]
const INITS = ["openrc", "systemd", "launchd", "none", "unknown"]
const ELEVATIONS = ["doas", "sudo", "root", "none", "unknown"]
const SCOPE_KINDS = ["deployment", "control", "inventory"]
const LIFECYCLES = ["static", "ephemeral"]
const RECONCILERS = ["usr", "checkouts"]
const SIZE = rx"^[1-9][0-9]*[KMGT]$"
const RESOURCE_KINDS = ["service", "container"]
const RESOURCE_STATES = ["active", "standby", "parked", "retired", "unverified"]
const HOST_KEYS = [
  "lifecycle", "retiring", "reconcile", "memory_reserved", "cpu_lanes", "disk_free_min", "kind", "managed", "transport", "init", "elevate", "tailnet", "placement", "cloud", "provisioner", "ssh", "ssh_config",
  "ssh_host", "port", "key_reference", "known_hosts_reference", "host_key_alias", "runner", "jump", "container",
]
const PROVISIONER_KEYS = ["profile", "revision"]
const SCOPE_KEYS = ["kind", "description", "hosts", "production_apply"]
const RESOURCE_KEYS = [
  "id", "kind", "host", "name", "owner", "writer", "legacy_writer", "removal_item", "state", "apply", "evidence",
]
const TRANSPORT_FIELDS = ["ssh", "ssh_config", "ssh_host", "port", "key_reference", "known_hosts_reference", "host_key_alias", "runner", "jump", "container"]

## One host, VM or workstation and how iac reaches it.
export type Host = {
  id: Str,
  lifecycle: Str,
  retiring: Bool,
  reconcile: List[Str],
  memory_reserved: Str?,
  cpu_lanes: Int?,
  disk_free_min: Str?,
  kind: Str,
  managed: Bool,
  transport: Str,
  init: Str,
  elevate: Str,
  tailnet: Str?,
  placement: Str?,
  provisioner_profile: Str,
  provisioner_revision: Str,
  ssh: Str?,
  ssh_config: Str?,
  ssh_host: Str?,
  port: Int?,
  key_reference: Str?,
  known_hosts_reference: Str?,
  host_key_alias: Str?,
  runner: Str?,
  jump: Str?,
  container: Str?,
  cloud: Str?,
}

## A deployment, control or inventory scope and its hosts.
export type Scope = {id: Str, kind: Str, description: Str, hosts: List[Str], production_apply: Bool}

## One ledger entry: a live service or container with its owner, writer and state.
export type Resource = {
  id: Str,
  scope: Str,
  kind: Str,
  host: Str,
  name: Str,
  owner: Str,
  writer: Str,
  legacy_writer: Str?,
  removal_item: Str?,
  state: Str,
  apply: Bool,
  evidence: Str,
}

## The validated inventory of one checkout.
export type Inventory = {root: Path, hosts: Map[Host], scopes: Map[Scope], resources: Map[Resource]}

# The fields a transport kind accepts.
pure transport_fields(transport: Str) -> List[Str] {
  match transport {
    "ssh" => ["ssh"]
    "ssh_config" => ["ssh_config", "ssh_host"]
    "guest_ssh" => ["port", "key_reference", "known_hosts_reference", "host_key_alias", "runner", "jump"]
    "docker" => ["container"]
    else => []
  }
}

# The fields a transport kind requires.
pure transport_required(transport: Str) -> List[Str] {
  [field for field in transport_fields(transport) if field != "jump"]
}

## Whether text is a dotted-quad IPv4 address: four decimal octets of at most 255, none with a leading zero.
export pure ipv4(text: Str) -> Bool {
  let parts = text.split(".")
  if parts.len() != 4 {
    return false
  }
  for part in parts {
    if !rx"^[0-9]{1,3}$".matches(part) {
      return false
    }
    if part.byte_len() > 1 and part.starts_with("0") {
      return false
    }
    if (part.parse_int() ?? 256) > 255 {
      return false
    }
  }
  true
}

## The display path of a file under the checkout.
export pure display(file: Path, root: Path) -> Str {
  file.relative_to(root).display()
}

proc toml_files(directory: Path) [fs, error] -> Result[List[Path]] {
  Ok([entry.path for entry in fs.children(directory)? if entry.kind == "file" and entry.name.ends_with(".toml")] |> sort())
}

pure optional_string(raw: Map[Any], key: Str, location: Str, file: Str) -> Result[Str?, check.RecordError] {
  if !check.has(raw, key) {
    return Ok(null)
  }
  Ok(check.string(check.optional(raw, key), f"{location}.{key}", file)?)
}

pure one_of(value: Str, allowed: List[Str], location: Str, file: Str, noun: Str) -> Result[Str, check.RecordError] {
  if value not in allowed {
    return Err(check.invalid(file, location, f"unsupported {noun} {check.quote(value)}"))
  }
  Ok(value)
}

# What usr keeps current on a host: its own configuration and the catalogued checkouts.
pure parse_reconcile(raw: Map[Any], lifecycle: Str, retiring: Bool, location: Str, file: Str) -> Result[List[Str], check.RecordError] {
  if !check.has(raw, "reconcile") {
    return Ok([])
  }
  let items = check.array(check.optional(raw, "reconcile"), file, f"{location}.reconcile", "expected an array of what usr keeps current")?
  var found: List[Str] = []
  for item in items {
    let value = one_of(check.string(item, f"{location}.reconcile", file)?, RECONCILERS, f"{location}.reconcile", file, "reconciler")?
    if value in found {
      return Err(check.invalid(file, f"{location}.reconcile", f"duplicate reconciler {check.quote(value)}"))
    }
    found += [value]
  }
  if !found.is_empty() and lifecycle != "static" {
    return Err(check.invalid(file, f"{location}.reconcile", "only a static host is kept current"))
  }
  if !found.is_empty() and retiring {
    return Err(check.invalid(file, f"{location}.reconcile", "a retiring host is not kept current"))
  }
  if !found.is_empty() and !check.has(raw, "tailnet") {
    return Err(check.invalid(file, f"{location}.reconcile", "usr reaches a host over the tailnet, so it needs a tailnet address"))
  }
  Ok(found)
}

pure optional_size(raw: Map[Any], key: Str, location: Str, file: Str) -> Result[Str?, check.RecordError] {
  let size = optional_string(raw, key, location, file)?
  if size != null and !SIZE.matches(size) {
    return Err(check.invalid(file, f"{location}.{key}", "expected a size in K, M, G or T, such as 448M"))
  }
  Ok(size)
}

# The memory agent work leaves to the host; declared together with the CPU lanes or not at all.
pure parse_memory_reserved(raw: Map[Any], location: Str, file: Str) -> Result[Str?, check.RecordError] {
  let reserved = optional_size(raw, "memory_reserved", location, file)?
  if reserved == null and check.has(raw, "cpu_lanes") {
    return Err(check.invalid(file, f"{location}.memory_reserved", "required with cpu_lanes"))
  }
  Ok(reserved)
}

pure parse_cpu_lanes(raw: Map[Any], location: Str, file: Str) -> Result[Int?, check.RecordError] {
  if !check.has(raw, "cpu_lanes") {
    if check.has(raw, "memory_reserved") {
      return Err(check.invalid(file, f"{location}.cpu_lanes", "required with memory_reserved"))
    }
    return Ok(null)
  }
  let lanes = check.integer(check.optional(raw, "cpu_lanes"), f"{location}.cpu_lanes", file)?
  if lanes < 1 {
    return Err(check.invalid(file, f"{location}.cpu_lanes", "expected at least one lane"))
  }
  Ok(lanes)
}

pure parse_host(name: Str, raw: Map[Any], file: Str) -> Result[Host, check.RecordError] {
  let location = f"hosts.{name}"
  for key in ["lifecycle", "kind", "managed", "transport", "init", "elevate", "provisioner"] {
    let _ = check.required(raw, key, location, file)?
  }
  check.known(raw, HOST_KEYS, location, file)?
  let lifecycle = one_of(
    check.string(check.optional(raw, "lifecycle"), f"{location}.lifecycle", file)?, LIFECYCLES, f"{location}.lifecycle", file, "lifecycle",
  )?
  let retiring = if check.has(raw, "retiring") { check.boolean(check.optional(raw, "retiring"), f"{location}.retiring", file)? } else { false }
  let reconcile = parse_reconcile(raw, lifecycle, retiring, location, file)?
  let kind = one_of(check.string(check.optional(raw, "kind"), f"{location}.kind", file)?, HOST_KINDS, f"{location}.kind", file, "kind")?
  let managed = check.boolean(check.optional(raw, "managed"), f"{location}.managed", file)?
  let transport = one_of(
    check.string(check.optional(raw, "transport"), f"{location}.transport", file)?, TRANSPORTS, f"{location}.transport", file, "transport",
  )?
  let init = one_of(check.string(check.optional(raw, "init"), f"{location}.init", file)?, INITS, f"{location}.init", file, "init")?
  let elevate = one_of(
    check.string(check.optional(raw, "elevate"), f"{location}.elevate", file)?, ELEVATIONS, f"{location}.elevate", file, "elevation",
  )?
  if managed {
    for pair in [["transport", transport], ["init", init], ["elevate", elevate]] {
      if pair[1] == "unknown" {
        return Err(check.invalid(file, f"{location}.{pair[0]}", "managed hosts need a known value"))
      }
    }
  }
  let provisioner = check.table(check.optional(raw, "provisioner"), file, f"{location}.provisioner")?
  check.known(provisioner, PROVISIONER_KEYS, f"{location}.provisioner", file)?
  let profile = check.string(check.required(provisioner, "profile", f"{location}.provisioner", file)?, f"{location}.provisioner.profile", file)?
  let revision = check.string(check.required(provisioner, "revision", f"{location}.provisioner", file)?, f"{location}.provisioner.revision", file)?
  if revision != "unknown" and !REVISION.matches(revision) {
    return Err(check.invalid(file, f"{location}.provisioner.revision", "expected a full 40-hex revision or 'unknown'"))
  }
  if profile != "vm" and revision == "unknown" {
    return Err(check.invalid(file, f"{location}.provisioner.revision", f"profile {check.quote(profile)} needs a pinned revision"))
  }
  let allowed = transport_fields(transport)
  for field in TRANSPORT_FIELDS {
    if check.has(raw, field) and field not in allowed {
      return Err(check.invalid(file, f"{location}.{field}", f"not valid for transport {check.quote(transport)}"))
    }
  }
  for field in transport_required(transport) {
    let _ = check.required(raw, field, location, file)?
  }
  var port: Int? = null
  if transport == "guest_ssh" {
    let value = check.integer(check.optional(raw, "port"), f"{location}.port", file, detail: "expected a port between 1 and 65535")?
    if value < 1 or value > 65535 {
      return Err(check.invalid(file, f"{location}.port", "expected a port between 1 and 65535"))
    }
    port = value
  }
  let tailnet = optional_string(raw, "tailnet", location, file)?
  if tailnet != null {
    if !ipv4(tailnet) {
      return Err(check.invalid(file, f"{location}.tailnet", "expected an IPv4 address"))
    }
  } else if kind in ["host", "workstation"] {
    return Err(check.invalid(file, f"{location}.tailnet", "missing required field"))
  }
  let placement = optional_string(raw, "placement", location, file)?
  let runner = optional_string(raw, "runner", location, file)?
  let jump = optional_string(raw, "jump", location, file)?
  if transport == "guest_ssh" and placement == null {
    return Err(check.invalid(file, f"{location}.placement", "guest_ssh needs a placement host"))
  }
  if transport == "guest_ssh" and jump == null and runner != placement {
    return Err(check.invalid(file, f"{location}.jump", "required when the runner differs from placement"))
  }
  let cloud = optional_string(raw, "cloud", location, file)?
  if kind == "vm" and placement == null and cloud == null {
    return Err(check.invalid(file, f"{location}.placement", "virtual machines need a placement host or a cloud declaration"))
  }
  if cloud != null {
    if kind != "vm" {
      return Err(check.invalid(file, f"{location}.cloud", "only virtual machines are declared in the cloud"))
    }
    if placement != null {
      return Err(check.invalid(file, f"{location}.cloud", "a virtual machine has a placement host or a cloud declaration, not both"))
    }
    if !HOST_ID.matches(cloud) {
      return Err(check.invalid(file, f"{location}.cloud", "expected the name of a file under inventory/cloud, without .toml"))
    }
  }
  Ok(Host(
    id: name,
    lifecycle:,
    retiring:,
    reconcile:,
    memory_reserved: parse_memory_reserved(raw, location, file)?,
    cpu_lanes: parse_cpu_lanes(raw, location, file)?,
    disk_free_min: optional_size(raw, "disk_free_min", location, file)?,
    kind:,
    managed:,
    transport:,
    init:,
    elevate:,
    tailnet:,
    placement:,
    provisioner_profile: profile,
    provisioner_revision: revision,
    ssh: optional_string(raw, "ssh", location, file)?,
    ssh_config: optional_string(raw, "ssh_config", location, file)?,
    ssh_host: optional_string(raw, "ssh_host", location, file)?,
    port:,
    key_reference: optional_string(raw, "key_reference", location, file)?,
    known_hosts_reference: optional_string(raw, "known_hosts_reference", location, file)?,
    host_key_alias: optional_string(raw, "host_key_alias", location, file)?,
    runner:,
    jump:,
    container: optional_string(raw, "container", location, file)?,
    cloud:,
  ))
}

## Validate `hosts.toml`.
export pure parse_hosts(data: Map[Any], file: Str) -> Result[Map[Host], check.RecordError] {
  check.schema(data, ["hosts"], file)?
  let raw_hosts = check.table(check.optional(data, "hosts"), file, "hosts", detail: "expected a table of hosts")?
  if raw_hosts.is_empty() {
    return Err(check.invalid(file, "hosts", "at least one host is required"))
  }
  var hosts: Map[Host] = {}
  for name in raw_hosts.keys() {
    let location = f"hosts.{name}"
    if !HOST_ID.matches(name) {
      return Err(check.invalid(file, location, "host id must match ^[a-z][a-z0-9-]*$"))
    }
    let raw = check.table(raw_hosts.get(name) ?? null, file, location)?
    hosts[name] = parse_host(name, raw, file)?
  }
  for {key: name, value: host} in hosts {
    if host.placement != null {
      guard let target = hosts.get(host.placement) else {
        return Err(check.invalid(file, f"hosts.{name}.placement", f"unknown host {check.quote(host.placement)}"))
      }
      if target.id == host.id {
        return Err(check.invalid(file, f"hosts.{name}.placement", "a host cannot be placed on itself"))
      }
      if target.kind != "host" {
        return Err(check.invalid(file, f"hosts.{name}.placement", "placement must reference a host"))
      }
    }
  }
  for {key: name, value: host} in hosts {
    if host.runner != null {
      guard let runner = hosts.get(host.runner) else {
        return Err(check.invalid(file, f"hosts.{name}.runner", f"unknown host {check.quote(host.runner)}"))
      }
      if runner.id == host.id {
        return Err(check.invalid(file, f"hosts.{name}.runner", "a host cannot run itself"))
      }
      if runner.transport != "ssh" and runner.transport != "local" {
        return Err(check.invalid(file, f"hosts.{name}.runner", "runner must use direct ssh or the local shell"))
      }
    }
    if host.jump != null {
      guard let jump = hosts.get(host.jump) else {
        return Err(check.invalid(file, f"hosts.{name}.jump", f"unknown host {check.quote(host.jump)}"))
      }
      if jump.id == host.id {
        return Err(check.invalid(file, f"hosts.{name}.jump", "a host cannot jump through itself"))
      }
      if jump.kind != "host" {
        return Err(check.invalid(file, f"hosts.{name}.jump", "jump must reference a host"))
      }
    }
  }
  Ok(hosts)
}

## Validate `scopes.toml` against the hosts.
export pure parse_scopes(data: Map[Any], file: Str, hosts: Map[Host]) -> Result[Map[Scope], check.RecordError] {
  check.schema(data, ["scopes"], file)?
  let raw_scopes = check.table(check.optional(data, "scopes"), file, "scopes", detail: "expected a table of scopes")?
  if raw_scopes.is_empty() {
    return Err(check.invalid(file, "scopes", "at least one scope is required"))
  }
  var scopes: Map[Scope] = {}
  for name in raw_scopes.keys() {
    let location = f"scopes.{name}"
    if !HOST_ID.matches(name) {
      return Err(check.invalid(file, location, "scope id must match ^[a-z][a-z0-9-]*$"))
    }
    let raw = check.table(raw_scopes.get(name) ?? null, file, location)?
    for key in ["kind", "description", "hosts", "production_apply"] {
      let _ = check.required(raw, key, location, file)?
    }
    check.known(raw, SCOPE_KEYS, location, file)?
    let kind = check.string(check.optional(raw, "kind"), f"{location}.kind", file)?
    if kind not in SCOPE_KINDS {
      return Err(check.invalid(file, f"{location}.kind", f"unsupported scope kind {check.quote(kind)}"))
    }
    let description = check.string(check.optional(raw, "description"), f"{location}.description", file)?
    let production_apply = check.boolean(check.optional(raw, "production_apply"), f"{location}.production_apply", file)?
    if kind == "deployment" and !production_apply {
      return Err(check.invalid(file, f"{location}.production_apply", "deployment scopes must allow apply"))
    }
    if kind != "deployment" and production_apply {
      return Err(check.invalid(file, f"{location}.production_apply", f"{kind} scopes cannot apply"))
    }
    let raw_members = check.array(check.optional(raw, "hosts"), file, f"{location}.hosts", "expected an array of host ids")?
    if kind == "deployment" and raw_members.is_empty() {
      return Err(check.invalid(file, f"{location}.hosts", "deployment scopes need at least one host"))
    }
    var members: List[Str] = []
    for index in range(raw_members.len()) {
      let member = match raw_members[index] {
        text is Str => text
        else => ""
      }
      if member == "" {
        return Err(check.invalid(file, f"{location}.hosts", f"item {index} must be a host id"))
      }
      if member in members {
        return Err(check.invalid(file, f"{location}.hosts", f"duplicate host {check.quote(member)}"))
      }
      guard let host = hosts.get(member) else {
        return Err(check.invalid(file, f"{location}.hosts", f"unknown host {check.quote(member)}"))
      }
      if !host.managed {
        return Err(check.invalid(file, f"{location}.hosts", f"unmanaged host {check.quote(member)} cannot be in a scope"))
      }
      members += [member]
    }
    scopes[name] = Scope(id: name, kind:, description:, hosts: members, production_apply:)
  }
  Ok(scopes)
}

pure parse_resource(
  raw: Map[Any], location: Str, file: Str, scope: Scope, hosts: Map[Host], known: Map[Resource],
) -> Result[Resource, check.RecordError] {
  for key in ["id", "kind", "host", "name", "owner", "writer", "state", "apply", "evidence"] {
    let _ = check.required(raw, key, location, file)?
  }
  check.known(raw, RESOURCE_KEYS, location, file)?
  let id = check.string(check.optional(raw, "id"), f"{location}.id", file)?
  if !RESOURCE_ID.matches(id) {
    return Err(check.invalid(file, f"{location}.id", "resource id must be scope/name"))
  }
  if id in known.keys() {
    return Err(check.invalid(file, f"{location}.id", f"duplicate resource id {check.quote(id)}"))
  }
  if !id.starts_with(f"{scope.id}/") {
    return Err(check.invalid(file, f"{location}.id", f"resource id must start with {check.quote(scope.id)}"))
  }
  let kind = check.string(check.optional(raw, "kind"), f"{location}.kind", file)?
  if kind not in RESOURCE_KINDS {
    return Err(check.invalid(file, f"{location}.kind", f"unsupported resource kind {check.quote(kind)}"))
  }
  let host = check.string(check.optional(raw, "host"), f"{location}.host", file)?
  if host not in hosts.keys() {
    return Err(check.invalid(file, f"{location}.host", f"unknown host {check.quote(host)}"))
  }
  if host not in scope.hosts {
    return Err(check.invalid(file, f"{location}.host", f"host {check.quote(host)} is not in scope {check.quote(scope.id)}"))
  }
  let name = check.string(check.optional(raw, "name"), f"{location}.name", file)?
  for other in known.values() {
    if other.host == host and other.kind == kind and other.name == name {
      return Err(check.invalid(file, f"{location}.name", f"duplicate {kind} {check.quote(name)} on {check.quote(host)}"))
    }
  }
  let owner = check.string(check.optional(raw, "owner"), f"{location}.owner", file)?
  let writer = check.string(check.optional(raw, "writer"), f"{location}.writer", file)?
  let state = check.string(check.optional(raw, "state"), f"{location}.state", file)?
  if state not in RESOURCE_STATES {
    return Err(check.invalid(file, f"{location}.state", f"unsupported state {check.quote(state)}"))
  }
  let apply = check.boolean(check.optional(raw, "apply"), f"{location}.apply", file)?
  if scope.kind == "deployment" and state == "active" and !apply {
    return Err(check.invalid(file, f"{location}.apply", "active deployment resources must apply"))
  }
  if (scope.kind != "deployment" or state != "active") and apply {
    return Err(check.invalid(file, f"{location}.apply", f"{state} {scope.kind} resources cannot apply"))
  }
  let evidence = check.string(check.optional(raw, "evidence"), f"{location}.evidence", file)?
  let legacy_writer = optional_string(raw, "legacy_writer", location, file)?
  let removal_item = optional_string(raw, "removal_item", location, file)?
  if legacy_writer == null and removal_item != null {
    return Err(check.invalid(file, f"{location}.removal_item", "a removal item needs a legacy writer"))
  }
  if legacy_writer != null and removal_item == null {
    return Err(check.invalid(file, f"{location}.removal_item", "a legacy writer needs its removal item"))
  }
  Ok(Resource(id:, scope: scope.id, kind:, host:, name:, owner:, writer:, legacy_writer:, removal_item:, state:, apply:, evidence:))
}

## Validate one ledger file's resources, adding them to those already known.
export pure parse_resources(
  data: Map[Any], file: Str, hosts: Map[Host], scopes: Map[Scope], known: Map[Resource],
) -> Result[Map[Resource], check.RecordError] {
  check.schema(data, ["resources", "scope"], file)?
  let scope_id = check.string(check.required(data, "scope", "document", file)?, "scope", file)?
  guard let scope = scopes.get(scope_id) else {
    return Err(check.invalid(file, "scope", f"unknown scope {check.quote(scope_id)}"))
  }
  let raw_resources = check.array(check.optional(data, "resources"), file, "resources", "expected an array of resources")?
  var resources = known
  for index in range(raw_resources.len()) {
    let location = f"resources[{index}]"
    let raw = check.table(raw_resources[index], file, location)?
    let resource = parse_resource(raw, location, file, scope, hosts, resources)?
    resources[resource.id] = resource
  }
  Ok(resources)
}

## Load and validate the inventory of the checkout at root.
export proc load(root: Path) [fs, error] -> Result[Inventory, check.RecordError] {
  let directory = fp"{root}/inventory"
  if !(directory.is_dir() ?? false) {
    return Err(check.invalid(display(directory, root), "directory", "missing inventory directory"))
  }
  let hosts_file = display(fp"{directory}/hosts.toml", root)
  let scopes_file = display(fp"{directory}/scopes.toml", root)
  let hosts = parse_hosts(check.read_toml(fp"{directory}/hosts.toml", hosts_file)?, hosts_file)?
  for {key: name, value: host} in hosts {
    if host.cloud != null and !(fp"{directory}/cloud/{host.cloud}.toml".is_file() ?? false) {
      return Err(check.invalid(hosts_file, f"hosts.{name}.cloud", f"there is no inventory/cloud/{host.cloud}.toml"))
    }
  }
  let scopes = parse_scopes(check.read_toml(fp"{directory}/scopes.toml", scopes_file)?, scopes_file, hosts)?
  var resources: Map[Resource] = {}
  let services = fp"{directory}/services"
  if services.is_dir() ?? false {
    guard let files = toml_files(services) else { |error|
      return Err(check.invalid(display(services, root), "directory", error.message))
    }
    for source in files {
      let file = display(source, root)
      resources = parse_resources(check.read_toml(source, file)?, file, hosts, scopes, resources)?
    }
  }
  let covered = [member for scope in scopes.values() for member in scope.hosts]
  for {key: name, value: host} in hosts {
    if host.managed and name not in covered {
      return Err(check.invalid(scopes_file, "scopes", f"managed host {check.quote(name)} is in no scope"))
    }
  }
  Ok(Inventory(root:, hosts:, scopes:, resources:))
}

## The tailnet address of every host that has one.
export pure host_map(inventory: Inventory) -> Map[Str] {
  var hosts: Map[Str] = {}
  for {key: name, value: host} in inventory.hosts {
    if host.tailnet != null {
      hosts[name] = host.tailnet
    }
  }
  hosts
}

## A host's place in the fleet: whether it lasts, whether it is on its way out, what usr keeps current there, and the limits on agent work.
export type Standing = {
  name: Str, tailnet: Str?, lifecycle: Str, retiring: Bool, reconcile: List[Str], memory_reserved: Str?, cpu_lanes: Int?,
  disk_free_min: Str?,
}

## The standing of one host.
export pure standing(host: Host) -> Standing {
  Standing(
    name: host.id, tailnet: host.tailnet, lifecycle: host.lifecycle, retiring: host.retiring, reconcile: host.reconcile,
    memory_reserved: host.memory_reserved, cpu_lanes: host.cpu_lanes, disk_free_min: host.disk_free_min,
  )
}

## How iac reaches a host, in one line.
export pure transport_detail(host: Host) -> Str {
  let address = host.ssh ?? ""
  let config = host.ssh_config ?? ""
  let alias = host.ssh_host ?? ""
  let runner = host.runner ?? ""
  let port = host.port ?? 0
  let container = host.container ?? ""
  match host.transport {
    "ssh" => f"ssh {address}"
    "ssh_config" => f"ssh -F {config} {alias}"
    "guest_ssh" => if host.jump == null { f"guest-ssh {runner} loopback:{port}" } else { f"guest-ssh {runner} -> {host.jump}:{port}" }
    "docker" => f"docker {container}"
    else => host.transport
  }
}

pure optional_field(document: Map[Any], key: Str, value: Str?) -> Map[Any] {
  var out = document
  if value != null {
    out[key] = value
  }
  out
}

## A host as the JSON object the inventory command and identity digests use.
export pure host_json(host: Host) -> Map[Any] {
  var document: Map[Any] = {
    id: host.id,
    kind: host.kind,
    managed: host.managed,
    transport: host.transport,
    init: host.init,
    elevate: host.elevate,
    tailnet: host.tailnet,
    placement: host.placement,
    provisioner_profile: host.provisioner_profile,
    provisioner_revision: host.provisioner_revision,
    ssh: host.ssh,
    ssh_config: host.ssh_config,
    ssh_host: host.ssh_host,
    port: host.port,
    key_reference: host.key_reference,
    known_hosts_reference: host.known_hosts_reference,
    host_key_alias: host.host_key_alias,
    runner: host.runner,
    jump: host.jump,
  }
  optional_field(optional_field(document, "container", host.container), "cloud", host.cloud)
}

## A host as "inventory --json" and "host list --json" show it: how iac reaches it, and its standing in the fleet.
export pure entry_json(host: Host) -> Map[Any] {
  host_json(host).set("lifecycle", host.lifecycle).set("retiring", host.retiring).set("reconcile", host.reconcile)
    .set("memory_reserved", host.memory_reserved).set("cpu_lanes", host.cpu_lanes).set("disk_free_min", host.disk_free_min)
}

## A resource as the JSON object the inventory command and identity digests use.
export pure resource_json(resource: Resource) -> Map[Any] {
  let document: Map[Any] = {
    id: resource.id,
    scope: resource.scope,
    kind: resource.kind,
    host: resource.host,
    name: resource.name,
    owner: resource.owner,
    writer: resource.writer,
    legacy_writer: resource.legacy_writer,
    removal_item: resource.removal_item,
    state: resource.state,
    apply: resource.apply,
    evidence: resource.evidence,
  }
  document
}
