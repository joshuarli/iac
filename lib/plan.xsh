##! A scope plan: the identity it was computed from and the changes it would make.

use check
use files
use identity
use inventory
use observe
use pyjson
use pyrepr
use tables

## The version of the plan document.
export const SCHEMA = 2

## A plan that cannot be built, written or read.
export error PlanError = Invalid(message: Str)

## One difference between the ledger and the snapshots.
export type Change = {resource: Str, detail: Str}

## What applying a scope would change, and what that was computed from.
export type Plan = {
  scope: Str,
  identity: identity.Identity,
  resources: List[Str],
  changes: List[Change],
}

## A plan error that names the place it was found.
export pure invalid(location: Str, message: Str) -> PlanError {
  PlanError.Invalid(f"{location}: {message}")
}

# The plan error for an identity error, which already names its place.
pure plan_error(failure: identity.IdentityError) -> PlanError {
  PlanError.Invalid(failure.message)
}

## Whether the plan has nothing to change.
export pure empty(plan: Plan) -> Bool {
  plan.changes.is_empty()
}

## The plan as the JSON document it is written as.
export pure to_json(plan: Plan) -> Map[Any] {
  {
    schema: SCHEMA,
    scope: plan.scope,
    revision: plan.identity.revision,
    evaluation: "offline-snapshot",
    identity: identity.to_json(plan.identity),
    resources: plan.resources,
    changes: plan.changes,
  }
}

## The SHA-256 of the plan's canonical JSON.
export pure digest(plan: Plan) -> Result[Str, PlanError] {
  match identity.digest_of(to_json(plan)) {
    Ok(found) => Ok(found)
    Err(failure) => Err(plan_error(failure))
  }
}

# The host, kind and name an evidence reference points at.
pure evidence_of(resource: inventory.Resource) -> Result[List[Str], PlanError] {
  let parts = resource.evidence.split(":", maxsplit: 3)
  if parts.len() != 4 or parts[0] != "obs" {
    return Err(invalid(resource.id, "evidence must be obs:HOST:KIND:NAME"))
  }
  Ok([parts[1], parts[2], parts[3]])
}

# The differences between the ledger's resources and what the snapshots show.
pure changes_of(resources: List[inventory.Resource], found: identity.Identity) -> Result[List[Change], PlanError] {
  var services: Map[identity.ServiceFact] = {}
  for fact in found.services {
    services[fact.resource] = fact
  }
  var containers: Map[identity.ContainerFact] = {}
  for fact in found.containers {
    containers[fact.resource] = fact
  }
  var changes: List[Change] = []
  for resource in resources {
    let evidence = evidence_of(resource)?
    if evidence[0] != resource.host or evidence[1] != resource.kind or evidence[2] != resource.name {
      return Err(invalid(resource.id, "evidence does not match the resource"))
    }
    if resource.state != "active" {
      changes += [Change(resource: resource.id, detail: f"state is {resource.state}")]
      continue
    }
    let name = check.quote(resource.name)
    if resource.kind == "service" {
      match services.get(resource.id) {
        Ok(fact) => {
          if fact.state == "absent" {
            changes += [Change(resource: resource.id, detail: f"service {name} is not observed")]
          } else if fact.state != "started" {
            changes += [Change(resource: resource.id, detail: f"service {name} is {fact.state}")]
          }
        }
        Err(_) => {
          changes += [Change(resource: resource.id, detail: f"service {name} is not observed")]
        }
      }
    } else {
      match containers.get(resource.id) {
        Ok(fact) => {
          if fact.state != "running" {
            changes += [Change(resource: resource.id, detail: f"container {name} is {fact.state}")]
          }
        }
        Err(_) => {
          changes += [Change(resource: resource.id, detail: f"container {name} is not observed")]
        }
      }
    }
  }
  Ok(changes)
}

## Build the plan for a scope from the snapshots in `inputs.observations`.
export proc build(inputs: identity.Inputs, scope: Str) [fs, time, error] -> Result[Plan, PlanError] {
  if scope not in inputs.loaded.scopes.keys() {
    return Err(invalid(scope, "unknown scope"))
  }
  let resources = [item for item in inputs.loaded.resources.values() if item.scope == scope] |> sort-by .id
  if resources.is_empty() {
    return Err(invalid(scope, "scope has no resources"))
  }
  guard let found = identity.compute(inputs, scope) else { |failure|
    return Err(plan_error(failure))
  }
  Ok(Plan(scope:, identity: found, resources: [item.id for item in resources], changes: changes_of(resources, found)?))
}

## Whether the inputs a plan was computed from have changed since, or can no longer be read.
export proc stale(plan: Plan, inputs: identity.Inputs) [fs, time, error] -> Bool {
  match identity.compute({...inputs, max_age: plan.identity.max_age}, plan.scope) {
    Ok(current) => current != plan.identity
    Err(_) => true
  }
}

## Write the plan to `SCOPE.json` under a directory below `.work/` and return where it went.
export proc write(root: Path, out: Path, plan: Plan) [env, fs, process, error] -> Result[Path, PlanError] {
  let directory = match observe.work_directory(root, out) {
    Ok(found) => found
    Err(failure) => {
      return Err(PlanError.Invalid(failure.message), cause: failure)
    }
  }
  let body = match pyjson.pretty(to_json(plan)) {
    Ok(text) => text + "\n"
    Err(failure) => {
      return Err(PlanError.Invalid(failure.message), cause: failure)
    }
  }
  match files.write_atomic(directory, f"{plan.scope}.json", body) {
    Ok(found) => Ok(found)
    Err(failure) => Err(PlanError.Invalid(failure.message), cause: failure)
  }
}

# The document of a plan file, or why it cannot be read.
proc document_of(source: Path) [fs, error] -> Result[Any, PlanError] {
  let place = source.display()
  if !(source.exists() ?? false) {
    return Err(invalid(place, "plan is missing"))
  }
  guard let raw = source.read_bytes() else { |failure|
    return Err(invalid(place, check.os_detail(failure.message)))
  }
  guard let body = raw.utf8() else {
    return Err(invalid(place, "plan is not UTF-8"))
  }
  match json.decode(body) {
    Ok(found) => Ok(found)
    Err(CodecError.Syntax {message, ..}) => Err(invalid(place, f"invalid JSON: {message}"))
    Err(failure) => Err(invalid(place, f"invalid JSON: {failure.message}"))
  }
}

# The changes of a plan document, each with a resource and a detail.
pure changes_in(items: List[Any], place: Str) -> Result[List[Change], PlanError] {
  var entries: List[Change] = []
  var index = 0
  for item in items {
    guard let table = tables.table_of(item) else {
      return Err(invalid(place, f"changes[{index}] is not a table"))
    }
    for key in ["resource", "detail"] {
      if !check.has(table, key) {
        return Err(invalid(place, f"changes[{index}].{key} is missing"))
      }
    }
    entries += [Change(resource: check.python_str(check.optional(table, "resource")), detail: check.python_str(check.optional(table, "detail")))]
    index += 1
  }
  Ok(entries)
}

## Read a plan file.
export proc load(source: Path) [fs, time, error] -> Result[Plan, PlanError] {
  let place = source.display()
  let document = document_of(source)?
  guard let table = tables.table_of(document) else {
    return Err(invalid(place, "plan is not an object"))
  }
  let schema = check.optional(table, "schema")
  if schema != SCHEMA {
    return Err(invalid(place, f"unsupported schema {pyrepr.show(schema)}"))
  }
  let scope = check.optional(table, "scope")
  let revision = check.optional(table, "revision")
  let resources = check.optional(table, "resources")
  let changes = check.optional(table, "changes")
  if !(scope is Str) or !(revision is Str) {
    return Err(invalid(place, "scope and revision must be strings"))
  }
  guard let names = check.array(resources, place, "resources", "") else {
    return Err(invalid(place, "resources and changes must be arrays"))
  }
  guard let items = check.array(changes, place, "changes", "") else {
    return Err(invalid(place, "resources and changes must be arrays"))
  }
  guard let found = identity.from_json(check.optional(table, "identity"), place) else { |failure|
    return Err(plan_error(failure))
  }
  if found.scope != scope or found.revision != revision {
    return Err(invalid(place, "plan scope or revision does not match its identity"))
  }
  Ok(Plan(scope: found.scope, identity: found, resources: [check.python_str(item) for item in names], changes: changes_in(items, place)?))
}
