##! The identity of a plan: every input it was computed from, so that a change to any of them makes the plan stale.

use adapters
use artifacts
use check
use inventory
use observe
use pyjson
use pyrepr
use stamp
use tables

## The version of the identity document.
export const SCHEMA = 1
## How old an observation may be, in seconds, when a plan is made or applied.
export const MAX_OBSERVATION_AGE_S = 300
const NANOSECONDS = 1000000000

## An input of a plan that cannot be read, or an identity document that is malformed.
export error IdentityError = Invalid(message: Str)

## Renders a scope's configuration files, or reports that the scope has none.
export type Renderer = proc(scope: Str, root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError]

## What an identity is computed from: the checkout's inventory, the snapshots, the implementation and the clock.
export type Inputs = {
  loaded: inventory.Inventory,
  observations: Path,
  revision: Str,
  home: Path,
  now: Int,
  max_age: Int,
  render: Renderer,
}

## One host's snapshot as the identity records it.
export type Observation = {host: Str, observed_at: Str, boot_id: Str}

## What the snapshots say about one service resource.
export type ServiceFact = {resource: Str, host: Str, name: Str, state: Str}

## What the snapshots say about one container resource.
export type ContainerFact = {resource: Str, host: Str, name: Str, image: Str, image_id: Str, state: Str, started_at: Str}

## What the snapshots say about one rendered file.
export type FileFact = {host: Str, path: Str, sha256: Str?, mode: Str?}

## What a scope should look like.
export type Desired = {
  scope: Str,
  resources: List[inventory.Resource],
  rendered: List[adapters.RenderedFile],
  inventory_sha256: Str,
  renderer: Str,
  configuration_sha256: Str,
  artifacts_sha256: Str,
}

## Everything a plan was computed from.
export type Identity = {
  scope: Str,
  revision: Str,
  tools_sha256: Str,
  inventory_sha256: Str,
  renderer: Str,
  configuration_sha256: Str,
  artifacts_sha256: Str,
  observations: List[Observation],
  services: List[ServiceFact],
  containers: List[ContainerFact],
  files: List[FileFact],
  observed_at: Str,
  max_age: Int,
}

type Configuration = {rendered: List[adapters.RenderedFile], renderer: Str, sha256: Str}

type Documents = {records: List[Observation], snapshots: Map[observe.Snapshot]}

## An identity error that names the place it was found.
export pure invalid(location: Str, message: Str) -> IdentityError {
  IdentityError.Invalid(f"{location}: {message}")
}

## The SHA-256 of a value's canonical JSON.
export pure digest_of(value: Any) -> Result[Str, IdentityError] {
  match pyjson.compact(value) {
    Ok(text) => Ok(hash.sha256(bytes.from_text(text)).hex())
    Err(failure) => Err(IdentityError.Invalid(failure.message), cause: failure)
  }
}

## The identity as the JSON document a plan carries.
export pure to_json(identity: Identity) -> Map[Any] {
  {
    schema: SCHEMA,
    scope: identity.scope,
    implementation: {revision: identity.revision, tools_sha256: identity.tools_sha256},
    desired: {
      inventory_sha256: identity.inventory_sha256,
      renderer: identity.renderer,
      configuration_sha256: identity.configuration_sha256,
      artifacts_sha256: identity.artifacts_sha256,
    },
    observations: identity.observations,
    services: identity.services,
    containers: identity.containers,
    files: identity.files,
    freshness: {observed_at: identity.observed_at, max_age_seconds: identity.max_age},
  }
}

## The SHA-256 of the identity's canonical JSON.
export pure digest(identity: Identity) -> Result[Str, IdentityError] {
  digest_of(to_json(identity))
}

# A decoded table, or why it is not one.
pure object_of(value: Any, location: Str, source: Str) -> Result[Map[Any], IdentityError] {
  guard let found = tables.table_of(value) else {
    return Err(invalid(source, f"{location} is not an object"))
  }
  Ok(found)
}

# The key of a table, or the complaint that it is missing.
pure member(table: Map[Any], key: Str, source: Str) -> Result[Any, IdentityError] {
  if !check.has(table, key) {
    return Err(invalid(source, f"{key} is missing"))
  }
  Ok(check.optional(table, key))
}

pure text_at(value: Any, location: Str, source: Str) -> Result[Str, IdentityError] {
  match value {
    found is Str => if found == "" { Err(invalid(source, f"{location} must be a non-empty string")) } else { Ok(found) }
    else => Err(invalid(source, f"{location} must be a non-empty string"))
  }
}

pure optional_text_at(value: Any, location: Str, source: Str) -> Result[Str?, IdentityError] {
  if value == null {
    return Ok(null)
  }
  Ok(text_at(value, location, source)?)
}

pure integer_at(value: Any, location: Str, source: Str) -> Result[Int, IdentityError] {
  match value {
    found is Int => if found < 0 { Err(invalid(source, f"{location} must be a non-negative integer")) } else { Ok(found) }
    else => Err(invalid(source, f"{location} must be a non-negative integer"))
  }
}

# An array whose every entry is an object.
pure objects_of(value: Any, location: Str, source: Str) -> Result[List[Map[Any]], IdentityError] {
  match value {
    items is List[Any] => {
      var entries: List[Map[Any]] = []
      var index = 0
      for item in items {
        guard let found = tables.table_of(item) else {
          return Err(invalid(source, f"{location}[{index}] is not an object"))
        }
        entries += [found]
        index += 1
      }
      Ok(entries)
    }
    else => Err(invalid(source, f"{location} is not an array"))
  }
}

pure text_member(table: Map[Any], key: Str, location: Str, source: Str) -> Result[Str, IdentityError] {
  text_at(member(table, key, source)?, f"{location}.{key}", source)
}

## Read an identity from the document a plan carries.
export proc from_json(document: Any, source: Str) [time, error] -> Result[Identity, IdentityError] {
  guard let table = tables.table_of(document) else {
    return Err(invalid(source, "identity is not an object"))
  }
  let found = check.optional(table, "schema")
  if found != SCHEMA {
    return Err(invalid(source, f"unsupported identity schema {pyrepr.show(found)}"))
  }
  let implementation = object_of(check.optional(table, "implementation"), "implementation", source)?
  let desired = object_of(check.optional(table, "desired"), "desired", source)?
  let freshness = object_of(check.optional(table, "freshness"), "freshness", source)?
  var observations: List[Observation] = []
  var index = 0
  for item in objects_of(member(table, "observations", source)?, "observations", source)? {
    let place = f"observations[{index}]"
    observations += [
      Observation(
        host: text_member(item, "host", place, source)?,
        observed_at: text_member(item, "observed_at", place, source)?,
        boot_id: text_member(item, "boot_id", place, source)?,
      ),
    ]
    index += 1
  }
  var services: List[ServiceFact] = []
  index = 0
  for item in objects_of(member(table, "services", source)?, "services", source)? {
    let place = f"services[{index}]"
    services += [
      ServiceFact(
        resource: text_member(item, "resource", place, source)?,
        host: text_member(item, "host", place, source)?,
        name: text_member(item, "name", place, source)?,
        state: text_member(item, "state", place, source)?,
      ),
    ]
    index += 1
  }
  var containers: List[ContainerFact] = []
  index = 0
  for item in objects_of(member(table, "containers", source)?, "containers", source)? {
    let place = f"containers[{index}]"
    containers += [
      ContainerFact(
        resource: text_member(item, "resource", place, source)?,
        host: text_member(item, "host", place, source)?,
        name: text_member(item, "name", place, source)?,
        image: text_member(item, "image", place, source)?,
        image_id: text_member(item, "image_id", place, source)?,
        state: text_member(item, "state", place, source)?,
        started_at: text_member(item, "started_at", place, source)?,
      ),
    ]
    index += 1
  }
  var files: List[FileFact] = []
  index = 0
  for item in objects_of(member(table, "files", source)?, "files", source)? {
    let place = f"files[{index}]"
    files += [
      FileFact(
        host: text_member(item, "host", place, source)?,
        path: text_member(item, "path", place, source)?,
        sha256: optional_text_at(member(item, "sha256", source)?, f"{place}.sha256", source)?,
        mode: optional_text_at(member(item, "mode", source)?, f"{place}.mode", source)?,
      ),
    ]
    index += 1
  }
  let observed_at = text_member(freshness, "observed_at", "freshness", source)?
  if stamp.parse(observed_at) == null {
    return Err(invalid(source, "freshness.observed_at is not a UTC timestamp"))
  }
  let max_age = integer_at(member(freshness, "max_age_seconds", source)?, "freshness.max_age_seconds", source)?
  Ok(
    Identity(
      scope: text_at(member(table, "scope", source)?, "scope", source)?,
      revision: text_member(implementation, "revision", "implementation", source)?,
      tools_sha256: text_member(implementation, "tools_sha256", "implementation", source)?,
      inventory_sha256: text_member(desired, "inventory_sha256", "desired", source)?,
      renderer: text_member(desired, "renderer", "desired", source)?,
      configuration_sha256: text_member(desired, "configuration_sha256", "desired", source)?,
      artifacts_sha256: text_member(desired, "artifacts_sha256", "desired", source)?,
      observations:,
      services:,
      containers:,
      files:,
      observed_at:,
      max_age:,
    ),
  )
}

## The complaint, if any, about how old a snapshot taken at `observed_at` is at `now` (nanoseconds since the epoch).
export proc freshness_errors(observed_at: Str, now: Int, max_age: Int) [time] -> List[Str] {
  guard let seconds = stamp.parse(observed_at) else {
    return ["observation has no valid observed_at"]
  }
  let age = now - seconds * NANOSECONDS
  if age > max_age * NANOSECONDS {
    return [f"observation is stale by {age / NANOSECONDS}s"]
  }
  if age < -60 * NANOSECONDS {
    return ["observation is in the future"]
  }
  []
}

## The SHA-256 of the implementation: the entry point and every module below `home`.
export proc tools_digest(home: Path) [fs, error] -> Result[Str, IdentityError] {
  var paths: List[Path] = []
  if fp"{home}/bin/iac.xsh".is_file() ?? false {
    paths += [fp"{home}/bin/iac.xsh"]
  }
  match fp"{home}/lib".rglob("*.xsh") {
    Ok(found) => {
      paths += found
    }
    Err(failure) => {
      return Err(invalid(f"{home}/lib", failure.message))
    }
  }
  var records: List[Any] = []
  let prefix = home.display().byte_len() + 1
  for item in paths |> sort-by { |entry| entry.display() } {
    guard let data = item.read_bytes() else { |failure|
      return Err(invalid(home.display(), failure.message))
    }
    let name = item.display()
    records += [[name.byte_slice(prefix, length: name.byte_len() - prefix), hash.sha256(data).hex()]]
  }
  if records.is_empty() {
    return Err(invalid(home.display(), "no implementation files"))
  }
  digest_of(records)
}

# The ledger entries of a scope, by id.
pure scoped(loaded: inventory.Inventory, scope: Str) -> Result[List[inventory.Resource], IdentityError] {
  if scope not in loaded.scopes.keys() {
    return Err(invalid(scope, "unknown scope"))
  }
  let resources = [item for item in loaded.resources.values() if item.scope == scope] |> sort-by .id
  if resources.is_empty() {
    return Err(invalid(scope, "scope has no resources"))
  }
  Ok(resources)
}

# The snapshot of each host the resources live on, checked against the file it came from.
proc documents(resources: List[inventory.Resource], directory: Path) [fs, time, error] -> Result[Documents, IdentityError] {
  var records: List[Observation] = []
  var snapshots: Map[observe.Snapshot] = {}
  let hosts = [item.host for item in resources] |> sort() |> unique-by { |name| name }
  for host in hosts {
    let snapshot = match observe.read(fp"{directory}/{host}.json") {
      Ok(found) => found
      Err(failure) => {
        return Err(invalid(host, failure.message))
      }
    }
    if snapshot.host != host {
      return Err(invalid(host, f"snapshot names host {check.quote(snapshot.host)}"))
    }
    records += [Observation(host:, observed_at: snapshot.observed_at, boot_id: snapshot.system.boot_id)]
    snapshots[host] = snapshot
  }
  Ok(Documents(records:, snapshots:))
}

pure inventory_digest(loaded: inventory.Inventory, scope: Str, resources: List[inventory.Resource]) -> Result[Str, IdentityError] {
  let names = [item.host for item in resources] |> sort() |> unique-by { |name| name }
  var hosts: List[Any] = []
  for name in names {
    match loaded.hosts.get(name) {
      Ok(host) => {
        hosts += [inventory.host_json(host)]
      }
      Err(_) => {
        return Err(invalid(scope, f"host {check.quote(name)} is not in the inventory"))
      }
    }
  }
  let scope_record = match loaded.scopes.get(scope) {
    Ok(found) => found
    Err(_) => {
      return Err(invalid(scope, "unknown scope"))
    }
  }
  digest_of({scope: scope_record, hosts: hosts, resources: [inventory.resource_json(item) for item in resources]})
}

# The rendered files in a stable order, with their digest and whether the scope has a renderer at all.
proc configured(scope: Str, inputs: Inputs) [fs, error] -> Result[Configuration, IdentityError] {
  match inputs.render(scope, inputs.loaded.root, inputs.loaded) {
    Ok(files) => {
      let ordered = files |> sort-by { |item| item.host + "\n" + item.path + "\n" + item.source }
      let entries = [
        {host: item.host, path: item.path, source: item.source, mode: item.mode, owner: item.owner, group: item.group, sha256: adapters.sha256(item)}
        for item in ordered
      ]
      Ok(Configuration(rendered: ordered, renderer: "present", sha256: digest_of(entries)?))
    }
    Err(adapters.AdapterError.NoRenderer {..}) => {
      let none: List[Any] = []
      Ok(Configuration(rendered: [], renderer: "absent", sha256: digest_of(none)?))
    }
    Err(failure) => Err(invalid(scope, failure.message))
  }
}

# The selected artifacts of the scope's owners.
proc selected_artifacts(inputs: Inputs, resources: List[inventory.Resource]) [fs, error] -> Result[List[artifacts.Artifact], IdentityError] {
  guard let all = artifacts.load(inputs.loaded.root, inputs.loaded.hosts) else { |failure|
    return Err(invalid("inventory/artifacts", failure.message))
  }
  let owners = [item.owner for item in resources]
  Ok([item for item in all if item.owner in owners])
}

## What the scope should look like: its ledger entries, rendered files and selected artifacts, each with a digest.
export proc desired(inputs: Inputs, scope: Str) [fs, error] -> Result[Desired, IdentityError] {
  let resources = scoped(inputs.loaded, scope)?
  let rendering = configured(scope, inputs)?
  let chosen = selected_artifacts(inputs, resources)?
  Ok(
    Desired(
      scope:,
      resources:,
      rendered: rendering.rendered,
      inventory_sha256: inventory_digest(inputs.loaded, scope, resources)?,
      renderer: rendering.renderer,
      configuration_sha256: rendering.sha256,
      artifacts_sha256: digest_of([item for item in chosen])?,
    ),
  )
}

pure service_facts(resources: List[inventory.Resource], snapshots: Map[observe.Snapshot]) -> List[ServiceFact] {
  var facts: List[ServiceFact] = []
  for item in resources {
    if item.kind != "service" {
      continue
    }
    guard let snapshot = snapshots.get(item.host) else {
      continue
    }
    let states = [entry.state for entry in snapshot.services if entry.name == item.name] |> sort() |> unique-by { |state| state }
    facts += [ServiceFact(resource: item.id, host: item.host, name: item.name, state: if states.is_empty() { "absent" } else { states.join(",") })]
  }
  facts
}

pure container_facts(resources: List[inventory.Resource], snapshots: Map[observe.Snapshot]) -> List[ContainerFact] {
  var facts: List[ContainerFact] = []
  for item in resources {
    if item.kind != "container" {
      continue
    }
    guard let snapshot = snapshots.get(item.host) else {
      continue
    }
    for entry in snapshot.containers {
      if entry.name == item.name {
        facts += [
          ContainerFact(
            resource: item.id,
            host: item.host,
            name: item.name,
            image: entry.image,
            image_id: entry.image_id,
            state: entry.state,
            started_at: entry.started_at,
          ),
        ]
        break
      }
    }
  }
  facts
}

# The snapshot's record of a file, if the host reported one.
pure observed_file(snapshots: Map[observe.Snapshot], host: Str, location: Str) -> observe.FileRecord? {
  guard let snapshot = snapshots.get(host) else {
    return null
  }
  for entry in snapshot.files {
    if entry.path == location {
      return entry
    }
  }
  null
}

pure file_facts(rendered: List[adapters.RenderedFile], snapshots: Map[observe.Snapshot]) -> List[FileFact] {
  var facts: List[FileFact] = []
  for item in rendered {
    let entry = observed_file(snapshots, item.host, item.path)
    facts += [FileFact(host: item.host, path: item.path, sha256: entry?.sha256, mode: entry?.mode)]
  }
  facts |> sort-by { |item| item.host + "\n" + item.path } |> unique-by { |item| item.host + "\n" + item.path }
}

## Compute the identity of a scope from the inventory, the snapshots and the implementation.
export proc compute(inputs: Inputs, scope: Str) [fs, time, error] -> Result[Identity, IdentityError] {
  let target = desired(inputs, scope)?
  let found = documents(target.resources, inputs.observations)?
  for record in found.records {
    let problems = freshness_errors(record.observed_at, inputs.now, inputs.max_age)
    if !problems.is_empty() {
      return Err(invalid(record.host, problems[0]))
    }
  }
  let oldest = found.records |> sort-by .observed_at
  Ok(
    Identity(
      scope:,
      revision: inputs.revision,
      tools_sha256: tools_digest(inputs.home)?,
      inventory_sha256: target.inventory_sha256,
      renderer: target.renderer,
      configuration_sha256: target.configuration_sha256,
      artifacts_sha256: target.artifacts_sha256,
      observations: found.records,
      services: service_facts(target.resources, found.snapshots),
      containers: container_facts(target.resources, found.snapshots),
      files: file_facts(target.rendered, found.snapshots),
      observed_at: oldest[0].observed_at,
      max_age: inputs.max_age,
    ),
  )
}
