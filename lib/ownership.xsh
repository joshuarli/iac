##! Per-scope ownership state and the disposable operation record, from `inventory/ownership.toml`.

use check
use inventory

## The ownership file, relative to the checkout.
export const FILE = "inventory/ownership.toml"
const SCOPE_KEYS = ["production", "inventoried", "parity_verified", "delegation_integrated", "operation_exercised", "evidence"]
const OPERATION_KEYS = ["scope", "production", "exercised", "evidence"]
const EVIDENCE = rx"^(inventory|receipt|render|sibling|deployment|recovery|docs):[^\s]+$"
const NO_CHANGE = "receipt:no-change:"

## How far iac owns one scope.
export type Scope = {
  id: Str,
  production: Bool,
  inventoried: Bool,
  parity_verified: Bool,
  delegation_integrated: Bool,
  operation_exercised: Bool,
  evidence: List[Str],
}

## One exercised or prepared operation.
export type Operation = {id: Str, scope: Str, production: Bool, exercised: Bool, evidence: List[Str]}

## Every scope's ownership and the recorded operations.
export type Ownership = {scopes: List[Scope], operations: List[Operation]}

## The furthest ownership state a scope has reached.
export pure scope_state(scope: Scope) -> Str {
  if scope.operation_exercised {
    "exercised"
  } else if scope.delegation_integrated {
    "delegated"
  } else if scope.parity_verified {
    "parity"
  } else if scope.inventoried {
    "inventoried"
  } else {
    "none"
  }
}

## Whether an operation ran or is only prepared.
export pure operation_state(operation: Operation) -> Str {
  if operation.exercised { "exercised" } else { "prepared" }
}

pure fail(location: Str, detail: Str) -> check.RecordError {
  check.invalid(FILE, location, detail)
}

pure any_starts(evidence: List[Str], prefixes: List[Str]) -> Bool {
  for item in evidence {
    for prefix in prefixes {
      if item.starts_with(prefix) {
        return true
      }
    }
  }
  false
}

pure references(value: Any, location: Str) -> Result[List[Str], check.RecordError] {
  let detail = "expected a non-empty array of evidence references"
  let raw = check.array(value, FILE, location, detail)?
  if raw.is_empty() {
    return Err(fail(location, detail))
  }
  var found: List[Str] = []
  for index in range(raw.len()) {
    let item = match raw[index] {
      text is Str => text
      else => ""
    }
    if !EVIDENCE.matches(item) {
      return Err(fail(
        f"{location}[{index}]",
        "expected a reference such as inventory:..., receipt:..., render:..., sibling:..., deployment:..., recovery:... or docs:...",
      ))
    }
    found += [item]
  }
  Ok(found)
}

pure flag(raw: Map[Any], key: Str, location: Str) -> Result[Bool, check.RecordError] {
  check.boolean(check.optional(raw, key), f"{location}.{key}", FILE)
}

pure parse_scope(name: Str, raw: Map[Any], loaded: inventory.Inventory) -> Result[Scope, check.RecordError] {
  let location = f"scopes.{name}"
  for key in SCOPE_KEYS {
    let _ = check.required(raw, key, location, FILE)?
  }
  check.known(raw, SCOPE_KEYS, location, FILE)?
  let production = flag(raw, "production", location)?
  let inventoried = flag(raw, "inventoried", location)?
  let parity = flag(raw, "parity_verified", location)?
  let delegation = flag(raw, "delegation_integrated", location)?
  let exercised = flag(raw, "operation_exercised", location)?
  let evidence = references(check.optional(raw, "evidence"), f"{location}.evidence")?
  guard let scope = loaded.scopes.get(name) else {
    return Err(fail(f"{location}.production", "does not match the inventory scope's production_apply"))
  }
  if production != scope.production_apply {
    return Err(fail(f"{location}.production", "does not match the inventory scope's production_apply"))
  }
  if parity and !inventoried {
    return Err(fail(f"{location}.parity_verified", "parity requires inventoried"))
  }
  if delegation and !parity {
    return Err(fail(f"{location}.delegation_integrated", "delegation requires parity"))
  }
  if exercised and !delegation {
    return Err(fail(f"{location}.operation_exercised", "an exercised operation requires delegation"))
  }
  if inventoried and !any_starts(evidence, ["inventory:"]) {
    return Err(fail(f"{location}.evidence", "inventoried requires an inventory: reference"))
  }
  if parity and !any_starts(evidence, [NO_CHANGE, "render:", "deployment:"]) {
    return Err(fail(f"{location}.evidence", "parity requires a receipt:no-change:, render: or deployment: reference"))
  }
  if delegation and !any_starts(evidence, ["sibling:"]) {
    return Err(fail(f"{location}.evidence", "delegation requires a sibling: reference"))
  }
  if exercised and !production {
    return Err(fail(f"{location}.operation_exercised", "a non-production scope cannot claim an exercised operation"))
  }
  if exercised and any_starts(evidence, [NO_CHANGE]) {
    return Err(fail(f"{location}.operation_exercised", "a no-change receipt cannot set operation_exercised"))
  }
  if exercised and !any_starts(evidence, ["deployment:"]) {
    return Err(fail(f"{location}.evidence", "an exercised operation requires deployment: evidence"))
  }
  Ok(Scope(
    id: name,
    production:,
    inventoried:,
    parity_verified: parity,
    delegation_integrated: delegation,
    operation_exercised: exercised,
    evidence:,
  ))
}

pure parse_operation(name: Str, raw: Map[Any], loaded: inventory.Inventory) -> Result[Operation, check.RecordError] {
  let location = f"operations.{name}"
  for key in OPERATION_KEYS {
    let _ = check.required(raw, key, location, FILE)?
  }
  check.known(raw, OPERATION_KEYS, location, FILE)?
  let scope = match check.optional(raw, "scope") {
    text is Str => text
    else => ""
  }
  if scope == "" {
    return Err(fail(f"{location}.scope", "expected a non-empty scope id"))
  }
  if scope not in loaded.scopes.keys() {
    return Err(fail(f"{location}.scope", f"unknown scope {check.quote(scope)}"))
  }
  let production = flag(raw, "production", location)?
  let exercised = flag(raw, "exercised", location)?
  let evidence = references(check.optional(raw, "evidence"), f"{location}.evidence")?
  if exercised and !any_starts(evidence, ["deployment:"]) {
    return Err(fail(f"{location}.evidence", "an exercised operation requires deployment: evidence"))
  }
  if exercised and !any_starts(evidence, ["recovery:"]) {
    return Err(fail(f"{location}.evidence", "an exercised operation requires recovery: evidence"))
  }
  if any_starts(evidence, [NO_CHANGE]) {
    return Err(fail(f"{location}.evidence", "a no-change receipt cannot exercise an operation"))
  }
  Ok(Operation(id: name, scope:, production:, exercised:, evidence:))
}

## Validate an ownership document against the inventory.
export pure parse(document: Map[Any], loaded: inventory.Inventory) -> Result[Ownership, check.RecordError] {
  check.known(document, ["schema", "scopes", "operations"], "document", FILE)?
  if !check.has(document, "schema") {
    return Err(fail("schema", "missing required field"))
  }
  let schema = check.integer(check.optional(document, "schema"), "schema", FILE)?
  if schema != 1 {
    return Err(fail("schema", f"unsupported schema {schema}"))
  }
  let raw_scopes = check.table(check.optional(document, "scopes"), FILE, "scopes", detail: "expected a table of scope records")?
  let wanted = loaded.scopes.keys()
  let present = raw_scopes.keys()
  let missing = [name for name in wanted if name not in present]
  let unknown = [name for name in present if name not in wanted]
  if !missing.is_empty() or !unknown.is_empty() {
    var detail: List[Str] = []
    if !missing.is_empty() {
      detail += ["missing " + missing.join(", ")]
    }
    if !unknown.is_empty() {
      detail += ["unknown " + unknown.join(", ")]
    }
    return Err(fail("scopes", detail.join("; ")))
  }
  let raw_operations = check.table(
    check.optional(document, "operations"), FILE, "operations", detail: "expected a table of operation records",
  )?
  var scopes: List[Scope] = []
  for name in present {
    let raw = check.table(raw_scopes.get(name) ?? null, FILE, f"scopes.{name}")?
    scopes += [parse_scope(name, raw, loaded)?]
  }
  var operations: List[Operation] = []
  for name in raw_operations.keys() {
    let raw = check.table(raw_operations.get(name) ?? null, FILE, f"operations.{name}")?
    operations += [parse_operation(name, raw, loaded)?]
  }
  Ok(Ownership(scopes:, operations:))
}

## Load `inventory/ownership.toml` from the checkout.
export proc load(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[Ownership, check.RecordError] {
  let document = check.read_toml(fp"{root}/{FILE}", FILE)?
  parse(document, loaded)
}

## One scope's ownership as JSON.
export pure scope_json(scope: Scope) -> Map[Any] {
  {
    id: scope.id,
    production: scope.production,
    inventoried: scope.inventoried,
    parity_verified: scope.parity_verified,
    delegation_integrated: scope.delegation_integrated,
    operation_exercised: scope.operation_exercised,
    state: scope_state(scope),
    evidence: scope.evidence,
  }
}

## An ownership record as JSON.
export pure to_json(owned: Ownership) -> Map[Any] {
  {
    schema: 1,
    scopes: [scope_json(scope) for scope in owned.scopes],
    operations: [
      {
        id: operation.id,
        scope: operation.scope,
        production: operation.production,
        exercised: operation.exercised,
        state: operation_state(operation),
        evidence: operation.evidence,
      } for operation in owned.operations
    ],
  }
}

pure yes(flag: Bool) -> Str {
  if flag { "yes" } else { "no" }
}

## The ownership section of `iac status`.
export pure render_text(owned: Ownership) -> Str {
  var lines = ["ownership:"]
  for scope in owned.scopes {
    let production = if scope.production { "production" } else { "non-production" }
    lines += [
      "  " + check.pad(scope.id, 20) + " " + check.pad(production, 15) + " inventoried=" + yes(scope.inventoried) + " parity="
        + yes(scope.parity_verified) + " delegation=" + yes(scope.delegation_integrated) + " exercised="
        + yes(scope.operation_exercised) + " state=" + scope_state(scope),
    ]
  }
  if !owned.operations.is_empty() {
    lines += ["operations:"]
    for operation in owned.operations {
      let production = if operation.production { "production" } else { "non-production" }
      lines += [
        "  " + operation.scope + "." + check.pad(operation.id, 20) + " " + check.pad(production, 15) + " exercised="
          + yes(operation.exercised) + " state=" + operation_state(operation),
      ]
    }
  }
  lines.join("\n")
}
