##! The resource ledger and its coverage check against host snapshots.

use check
use fnmatch
use flags
use inventory
use observe
use options
use ownership
use pyjson
use records
use report

## The transient container classes file, relative to the checkout.
export const TRANSIENT = "inventory/transient.toml"
const TRANSIENT_KEYS = ["schema", "classes"]
const TRANSIENT_CLASS_KEYS = ["docker_generated_names", "hosts", "id", "names", "owner", "reason"]
const DOCKER_GENERATED = rx"^[a-z]+_[a-z]+[0-9]*$"
const GLOB_PREFIX = rx"^[A-Za-z0-9][A-Za-z0-9._-]"
const BASE_SERVICES = ["acpid", "bootmisc", "cgroups", "chronyd", "cloud-config", "cloud-final", "cloud-init", "cloud-init-hotplugd", "cloud-init-local", "containerd", "crond", "ctrs", "devfs", "dmesg", "docker", "earlyoom", "fsck", "hostname", "hwclock", "hwdrivers", "killprocs", "loadkmap", "local", "localmount", "mdev", "modules", "mount-ro", "net-online", "netmount", "networking", "ntpd", "numlock", "osclock", "procfs", "rdate", "rfkill", "root", "rsyncd", "runsvdir", "s6-svscan", "save-keymaps", "save-termencoding", "savecache", "seedrng", "sshd", "staticroute", "swap", "swclock", "sysctl", "sysfs", "sysfsconf", "syslog", "tailscale", "termencoding", "unbound", "user", "watchdog"]

## A container left out of the coverage check, with why.
export type Exclusion = {host: Str, container: Str, reason: Str}

## The ledger, the services and containers left uncovered, and whether the ledger holds.
export type Report = {
  resources: List[inventory.Resource],
  legacy: List[inventory.Resource],
  exclusions: List[Exclusion],
  errors: List[Str],
  ownership: ownership.Ownership?,
}

## A class of short-lived build or probe containers that are never deployed workloads.
export type TransientClass = {
  id: Str,
  hosts: List[Str],
  names: List[Str],
  docker_generated_names: Bool,
  owner: Str,
  reason: Str,
}

type Evidence = {host: Str, kind: Str, name: Str}

type Covered = {owned: List[Str], errors: List[Str]}

## Whether a report found no gap.
export pure ok(report: Report) -> Bool {
  report.errors.is_empty()
}

pure transient_error(location: Str, detail: Str) -> check.RecordError {
  check.invalid(TRANSIENT, location, detail)
}

pure non_blank(value: Any) -> Bool {
  match value {
    text is Str => text.trim() != ""
    else => false
  }
}

pure parse_class(raw: Any, index: Int, loaded: inventory.Inventory) -> Result[TransientClass, check.RecordError] {
  let location = f"classes[{index}]"
  if !(raw is Map[Any]) {
    return Err(transient_error(location, "expected exactly the keys " + TRANSIENT_CLASS_KEYS.join(", ")))
  }
  let table = check.table(raw, TRANSIENT, location)?
  if table.keys() != TRANSIENT_CLASS_KEYS {
    return Err(transient_error(location, "expected exactly the keys " + TRANSIENT_CLASS_KEYS.join(", ")))
  }
  let hosts_error = transient_error(f"{location}.hosts", "expected inventory host ids")
  let raw_hosts = match check.optional(table, "hosts") {
    found is List[Any] => found
    else => {
      return Err(hosts_error)
    }
  }
  var hosts: List[Str] = []
  for host in raw_hosts {
    match host {
      name is Str => {
        if name not in loaded.hosts.keys() {
          return Err(hosts_error)
        }
        hosts += [name]
      }
      else => {
        return Err(hosts_error)
      }
    }
  }
  if hosts.is_empty() {
    return Err(hosts_error)
  }
  let names_error = transient_error(f"{location}.names", "expected name globs that start with at least two literal characters")
  let raw_names = match check.optional(table, "names") {
    found is List[Any] => found
    else => {
      return Err(names_error)
    }
  }
  var names: List[Str] = []
  for entry in raw_names {
    match entry {
      pattern is Str => {
        if !GLOB_PREFIX.matches(pattern) {
          return Err(names_error)
        }
        names += [pattern]
      }
      else => {
        return Err(names_error)
      }
    }
  }
  let generated = match check.optional(table, "docker_generated_names") {
    flag is Bool => flag
    else => {
      return Err(transient_error(f"{location}.docker_generated_names", "expected a boolean"))
    }
  }
  for key in ["id", "owner", "reason"] {
    if !non_blank(check.optional(table, key)) {
      return Err(transient_error(f"{location}.{key}", "expected a non-empty string"))
    }
  }
  Ok(TransientClass(
    id: check.python_str(check.optional(table, "id")),
    hosts:,
    names:,
    docker_generated_names: generated,
    owner: check.python_str(check.optional(table, "owner")),
    reason: check.python_str(check.optional(table, "reason")),
  ))
}

## Load the classes of short-lived containers; a missing file declares none.
export proc load_transient(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[TransientClass], check.RecordError] {
  let source = fp"{root}/{TRANSIENT}"
  guard let raw = source.read_bytes() else { |error|
    if error is NotFound {
      return Ok([])
    }
    return Err(transient_error("document", error.message))
  }
  guard let body = raw.utf8() else {
    return Err(transient_error("document", "invalid UTF-8"))
  }
  let document = match toml.decode(body) {
    Ok(found) => found
    Err(error) => {
      return Err(transient_error("document", error.message))
    }
  }
  let shape = "expected schema = 1 and a [[classes]] array"
  if !(document is Map[Any]) {
    return Err(transient_error("document", shape))
  }
  let table = check.table(document, TRANSIENT, "document")?
  for key in table.keys() {
    if key not in TRANSIENT_KEYS {
      return Err(transient_error("document", shape))
    }
  }
  let schema = match check.optional(table, "schema") {
    number is Int => number
    else => 0
  }
  let listed = match check.optional(table, "classes") {
    found is List[Any] => found
    else => {
      return Err(transient_error("document", shape))
    }
  }
  if schema != 1 {
    return Err(transient_error("document", shape))
  }
  var classes: List[TransientClass] = []
  for index in range(listed.len()) {
    classes += [parse_class(listed[index], index, loaded)?]
  }
  Ok(classes)
}

## Whether a class covers a container: its host, no published ports, and a matching name.
export pure transient_matches(candidate: TransientClass, host: Str, container: observe.Container) -> Bool {
  if host not in candidate.hosts or !container.ports.is_empty() {
    return false
  }
  if candidate.docker_generated_names and DOCKER_GENERATED.matches(container.name) {
    return true
  }
  for pattern in candidate.names {
    if fnmatch.case(container.name, pattern) {
      return true
    }
  }
  false
}

pure parse_evidence(resource: inventory.Resource) -> Result[Evidence, check.RecordError] {
  let parts = resource.evidence.split(":", maxsplit: 3)
  if parts.len() != 4 or parts[0] != "obs" {
    return Err(check.invalid(resource.id, "evidence", "expected obs:HOST:KIND:NAME"))
  }
  Ok(Evidence(host: parts[1], kind: parts[2], name: parts[3]))
}

proc workload_files(root: Path) [fs, error] -> Result[List[Str]] {
  let directory = fp"{root}/inventory/workloads"
  if !(directory.is_dir() ?? false) {
    return Ok([])
  }
  let names = [entry.name for entry in fs.children(directory)? if entry.name.ends_with(".toml")]
  Ok([name.byte_slice(0, length: name.byte_len() - 5) for name in names |> sort()])
}

# The (host, container) pairs the workload records deploy; a record that fails to load adds its message to errors.
proc workload_containers(root: Path, loaded: inventory.Inventory, errors: List[Str]) [fs, error] -> Result[Covered] {
  var owned: List[Str] = []
  var found = errors
  for name in workload_files(root)? {
    let outcome = try {
      let record = records.read_workload(root, name)?
      for environment in records.environments_of(record)? {
        match records.load_environment(record, environment, loaded)? {
          records.Container(desired) => {
            owned += [desired.target.host + "\t" + "container" + "\t" + desired.container]
          }
          records.Native(_) => {}
        }
      }
    }
    match outcome {
      Ok(_) => {}
      Err(error) => {
        found += [error.message]
      }
    }
  }
  Ok(Covered(owned:, errors: found))
}

pure sorted_resources(loaded: inventory.Inventory) -> List[inventory.Resource] {
  loaded.resources.values()
}

pure legacy_of(resources: List[inventory.Resource]) -> List[inventory.Resource] {
  [resource for resource in resources if resource.legacy_writer != null and resource.legacy_writer != ""]
}

## The ledger without a coverage check.
export pure ledger(loaded: inventory.Inventory, owned: ownership.Ownership?) -> Report {
  let resources = sorted_resources(loaded)
  Report(resources:, legacy: legacy_of(resources), exclusions: [], errors: [], ownership: owned)
}

pure key_of(host: Str, kind: Str, name: Str) -> Str {
  host + "\t" + kind + "\t" + name
}

## Check every ledger entry and every live service and container against the host snapshots.
export proc inspect(loaded: inventory.Inventory, observations: Path, owned: ownership.Ownership?) [env, fs, process, time, error] -> Result[Report, Error] {
  var errors: List[Str] = []
  var exclusions: List[Exclusion] = []
  let resources = sorted_resources(loaded)
  let legacy = legacy_of(resources)
  let found = workload_containers(loaded.root, loaded, errors)?
  var recorded = found.owned
  errors = found.errors
  var transient: List[TransientClass] = []
  match load_transient(loaded.root, loaded) {
    Ok(classes) => {
      transient = classes
    }
    Err(error) => {
      errors += [error.message]
    }
  }
  for resource in resources {
    match parse_evidence(resource) {
      Ok(evidence) => {
        if evidence.host != resource.host or evidence.kind != resource.kind or evidence.name != resource.name {
          errors += [f"{resource.id}: evidence {check.quote(resource.evidence)} does not match the record"]
        }
        recorded += [key_of(resource.host, resource.kind, resource.name)]
      }
      Err(error) => {
        errors += [error.message]
        recorded += [key_of(resource.host, resource.kind, resource.name)]
      }
    }
  }
  var hosts_seen: List[Str] = loaded.hosts.keys()
  for resource in resources {
    if resource.host not in hosts_seen {
      hosts_seen += [resource.host]
    }
  }
  var snapshots: Map[observe.Snapshot] = {}
  for name in hosts_seen |> sort() {
    guard let host = loaded.hosts.get(name) else {
      continue
    }
    if !host.managed {
      continue
    }
    match observe.read(fp"{observations}/{name}.json") {
      Ok(snapshot) => {
        snapshots[name] = snapshot
      }
      Err(error) => {
        errors += [error.message]
      }
    }
  }
  for {key: host, value: snapshot} in snapshots {
    let service_names = [service.name for service in snapshot.services]
    let container_names = [container.name for container in snapshot.containers]
    for resource in resources {
      if resource.host != host {
        continue
      }
      match parse_evidence(resource) {
        Ok(evidence) => {
          let names = if evidence.kind == "service" { service_names } else if evidence.kind == "container" { container_names } else { [] }
          if evidence.name not in names {
            errors += [f"{resource.id}: {evidence.kind} {check.quote(evidence.name)} is absent from the {host} snapshot"]
          }
        }
        Err(_) => {}
      }
    }
    for service_name in service_names |> sort() |> unique-by { |item| item } {
      if service_name in BASE_SERVICES {
        continue
      }
      if key_of(host, "service", service_name) not in recorded {
        errors += [f"{host}: service {check.quote(service_name)} has no ledger entry"]
      }
    }
    for container in snapshot.containers {
      if key_of(host, "container", container.name) in recorded {
        continue
      }
      let matched = [candidate for candidate in transient if transient_matches(candidate, host, container)]
      if !matched.is_empty() {
        exclusions += [
          Exclusion(
            host:, container: container.name, reason: f"transient {matched[0].id} ({matched[0].owner}): {matched[0].reason}",
          ),
        ]
        continue
      }
      errors += [f"{host}: container {check.quote(container.name)} has no ledger entry"]
    }
  }
  Ok(Report(resources:, legacy:, exclusions:, errors:, ownership: owned))
}

## A report as JSON.
export pure report_json(report: Report) -> Map[Any] {
  var data: Map[Any] = {
    ok: ok(report),
    resources: report.resources.len(),
    legacy_writers: report.legacy.len(),
    exclusions: report.exclusions,
    errors: report.errors,
  }
  if report.ownership != null {
    data["ownership"] = ownership.to_json(report.ownership ?? ownership.Ownership(scopes: [], operations: []))
  }
  data
}

## A report as text: the ledger by scope, the exclusions, the ownership states and the counts.
export pure render_text(report: Report) -> Str {
  var lines: List[Str] = []
  var scopes: List[Str] = []
  for resource in report.resources {
    if resource.scope not in scopes {
      scopes += [resource.scope]
    }
  }
  for scope in scopes |> sort() {
    lines += [f"{scope}:"]
    for resource in report.resources {
      if resource.scope != scope {
        continue
      }
      var legacy = ""
      if resource.legacy_writer != null and resource.legacy_writer != "" {
        legacy = f" legacy {resource.legacy_writer ?? ""} ({resource.removal_item ?? "None"})"
      }
      lines += [
        "  " + check.pad(resource.id, 40) + " " + check.pad(resource.kind, 9) + " " + check.pad(resource.host, 18) + " "
          + check.pad(resource.state, 10) + " " + resource.writer + legacy,
      ]
    }
  }
  if !report.exclusions.is_empty() {
    lines += ["", "exclusions:"]
    for exclusion in report.exclusions {
      lines += [f"  excluded {exclusion.container} on {exclusion.host}: {exclusion.reason}"]
    }
  }
  if report.ownership != null {
    lines += ["", ownership.render_text(report.ownership ?? ownership.Ownership(scopes: [], operations: []))]
  }
  lines += ["", f"resources: {report.resources.len()}; legacy writers: {report.legacy.len()}"]
  lines.join("\n")
}

## The first violated usage rule of `status` without a workload, or null.
export pure misuse(parsed: options.Args) -> Str? {
  if !parsed.host.is_empty() or flags.given(parsed.out) or parsed.verify or flags.given(parsed.scope) or flags.given(parsed.plan) or flags.given(parsed.state) {
    return "only --check, --obs and --json are valid with status"
  }
  if flags.given(parsed.obs) and !parsed.check {
    return "--obs requires --check"
  }
  null
}

## `status`: print the ledger, or with `--check` compare it with the snapshots and fail on any gap.
export proc command(loaded: inventory.Inventory, root: Path, parsed: options.Args, owned: ownership.Ownership?) [env, fs, process, time, error] -> report.Output {
  var found = ledger(loaded, owned)
  if parsed.check {
    let requested = if flags.given(parsed.obs) { fp"{parsed.obs ?? ""}" } else { fp".work/obs" }
    let observations = if requested.display().starts_with("/") { requested } else { fp"{root}/{requested}" }
    let directory = match observe.work_directory(root, observations) {
      Ok(settled) => settled
      Err(error) => {
        return report.refused(1, [error.message])
      }
    }
    found = match inspect(loaded, directory, owned) {
      Ok(inspected) => inspected
      Err(error) => {
        return report.refused(1, [error.message])
      }
    }
  }
  let body = if parsed.json {
    match pyjson.pretty(report_json(found)) {
      Ok(text) => text
      Err(error) => {
        return report.refused(1, [error.message])
      }
    }
  } else {
    render_text(found)
  }
  if parsed.check and !ok(found) {
    return report.Output(code: 1, out: [body], err: [f"iac: {error}" for error in found.errors])
  }
  report.printed([body])
}
