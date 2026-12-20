##! Plan and apply changes to Google Cloud resources, as an experiment: only resources named `iac-trial-...` can be changed.
##!
##! What Google fills in by itself is recorded when a resource is made, so there is no table of its defaults here.
##! Each change is written down before it is sent, under an ID that Google also keeps. After a crash, `settle` asks
##! Google what became of it.

use files

## Why cloud resources could not be planned or changed.
export error CloudError = Invalid | Refused | Stale | Unsettled | Unfinished

## The kinds of resource that can be declared.
export enum Kind: Str { Network = "network", Firewall = "firewall" }
## What can be done to one.
export enum Action: Str { Create = "create", Update = "update", Delete = "delete" }

## What Google answered.
export type Response = {status: Int, body: Map[Any]}

## Send one request. An error means that nobody knows whether it arrived.
export type Call = proc(method: Str, url: Str, body: Map[Any]?) [env, fs, net, error] -> Result[Response, Error]
## Wait between two looks at a running operation.
export type Pause = proc(ms: Int) [env, fs, time, error] -> Result[Unit, Error]
## Called as each step of a change is complete, so that a test can stop there.
export type AfterStep = proc(step: Str) [env, fs, process, error] -> Result[Unit, Error]

## The outside world.
export type World = {call: Call, pause: Pause, after: AfterStep}

## The steps of one change, in order.
export const STEPS = ["intended", "sent", "finished", "recorded"]

## A resource as declared. Links to other resources are complete.
export type Resource = {kind: Kind, name: Str, fields: Map[Any]}
## Everything that should exist in a project, each resource after the ones it links to.
export type Declaration = {project: Str, resources: List[Resource]}

## A value that differs. Null means absent.
export type Change = {path: Str, from: Any, to: Any}

## One change to one resource. `id` is the resource's, and empty when it does not exist yet.
export type Step = {action: Action, kind: Kind, name: Str, id: Str, body: Map[Any], fields: Map[Any], changes: List[Change]}

## Something that changed although nobody declared it. It is only reported.
export type Drift = {kind: Kind, name: Str, changes: List[Change]}
## What would make Google match a declaration, and what else has changed.
export type Plan = {project: Str, steps: List[Step], drift: List[Drift]}

## A resource that was made here: the fields then declared, and everything Google then reported that can be chosen.
export type Recorded = {kind: Kind, name: Str, id: Str, fields: Map[Any], settled: Map[Any]}

## A change that was about to be sent, and the ID it was sent under.
export type Intent = {request: Str, step: Step}
## Everything made here, and the change that was interrupted, if any.
export type State = {project: Str, resources: List[Recorded], intent: Intent?}

const API = "https://compute.googleapis.com/compute/v1/"
const LINK = "https://www.googleapis.com/compute/v1/"
const PREFIX = "iac-trial-"
const NAME = rx"^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$"
const PROJECT = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"
const POLL_MS = 1000
const POLLS = 300

# What Google lets a patch change. Changing anything else would need a replacement, which is refused.
const CHANGEABLE: Map[List[Str]] = {
  network: ["routingConfig"],
  firewall: [
    "allowed", "denied", "description", "destinationRanges", "disabled", "logConfig", "priority", "sourceRanges",
    "sourceServiceAccounts", "sourceTags", "targetServiceAccounts", "targetTags",
  ],
}

# Whether a name is one this experiment may change, and is only a name once it is part of an address.
pure allowed(name: Str) -> Bool {
  NAME.matches(name) and name.starts_with(PREFIX)
}

pure collection(kind: Kind) -> Str {
  match kind {
    Network => "networks"
    Firewall => "firewalls"
  }
}

## How Google names a resource in another one's fields.
export pure link(project: Str, kind: Kind, name: Str) -> Str {
  f"{LINK}projects/{project}/global/{collection(kind)}/{name}"
}

pure address(project: Str, kind: Kind, name: Str) -> Str {
  f"{API}projects/{project}/global/{collection(kind)}/{name}"
}

## A JSON value as an object. Anything else is an object without fields.
export pure object(value: Any) -> Map[Any] {
  let none: Map[Any] = {}
  match value {
    fields is Map[Any] => fields
    else => none
  }
}

pure text(value: Any) -> Str {
  match value {
    found is Str => found
    else => ""
  }
}

pure canonical(value: Any) -> Str {
  match value {
    items is List[Any] => "[" + ([canonical(item) for item in items] |> sort).join(",") + "]"
    fields is Map[Any] => "{" + ([f"{name}:{canonical(inner)}" for {key: name, value: inner} in fields] |> sort).join(",") + "}"
    else => json.encode(value) ?? ""
  }
}

# Google leaves out a field that is false or empty. The order of a list means nothing in the kinds above.
pure same(want: Any, have: Any) -> Bool {
  canonical(want) == canonical(have) or (have == null and canonical(want) in ["false", "\"\"", "[]"])
}

## Where `have` departs from `want`. With `whole`, what only `have` has counts too.
export pure differences(want: Any, have: Any, whole: Bool, at: Str = "") -> List[Change] {
  if want is Map[Any] {
    let wanted = object(want)
    let found = object(have)
    var changes: List[Change] = []
    let extra = if whole { [name for name in found.keys() if name not in wanted] } else { [] }
    for name in wanted.keys() + extra {
      let path = if at == "" { name } else { f"{at}.{name}" }
      changes += differences(wanted.get(name) ?? null, found.get(name) ?? null, whole, at: path)
    }
    return changes
  }
  if same(want, have) or (whole and same(have, want)) { return [] }
  [Change(path: at, from: have, to: want)]
}

# A part of Google's API description: {type, output, fields, items}, as tools/cloud_schema.xsh writes it.
pure chosen(schema: Any, value: Any) -> Any {
  match value {
    fields is Map[Any] => {
      let known = object(object(schema).get("fields") ?? null)
      var kept: Map[Any] = {}
      for {key: name, value: inner} in fields {
        let part = known.get(name) ?? null
        if (object(part).get("output") ?? false) != true { kept[name] = chosen(part, inner) }
      }
      kept
    }
    items is List[Any] => [chosen(object(schema).get("items") ?? null, item) for item in items]
    else => value
  }
}

pure kind_of(value: Any) -> Str {
  match value {
    _found is Str => "string"
    _found is Bool => "boolean"
    _found is Int => "integer"
    _found is Float => "number"
    _found is List[Any] => "array"
    _found is Map[Any] => "object"
    else => "null"
  }
}

# What is wrong with a declared value, according to Google's description of it.
pure mistakes(schema: Any, value: Any, at: Str) -> List[Str] {
  let part = object(schema)
  let wanted = text(part.get("type") ?? null)
  if (part.get("output") ?? false) == true { return [f"{at}: only Google sets this"] }
  if kind_of(value) != wanted { return [f"{at}: must be {wanted}, not {kind_of(value)}"] }
  match value {
    fields is Map[Any] => {
      let known = object(part.get("fields") ?? null)
      var found: List[Str] = []
      for {key: name, value: inner} in fields {
        if name in known { found += mistakes(known.get(name) ?? null, inner, f"{at}.{name}") } else { found += [f"{at}.{name}: Google has no such field"] }
      }
      found
    }
    items is List[Any] => {
      var found: List[Str] = []
      for index, item in items { found += mistakes(part.get("items") ?? null, item, f"{at}[{index}]") }
      found
    }
    else => []
  }
}

type Written = {kind: Kind, name: Str, fields: Map[Any]}
type Document = {project: Str, resources: List[Written]}

# Replace each "@KIND/NAME" by the link to that resource.
pure linked(project: Str, names: List[Str], value: Any) -> Result[Any, CloudError] {
  match value {
    word is Str if word.starts_with("@") => {
      if word.byte_slice(1) not in names { return Err(CloudError.Invalid(f"{word} is not declared")) }
      let parts = word.byte_slice(1).split("/")
      Ok(link(project, parts[0].require(Kind) ?? Network, parts[1]))
    }
    fields is Map[Any] => {
      var out: Map[Any] = {}
      for {key: name, value: inner} in fields { out[name] = linked(project, names, inner)? }
      Ok(out)
    }
    items is List[Any] => {
      var out: List[Any] = []
      for item in items { out += [linked(project, names, item)?] }
      Ok(out)
    }
    else => Ok(value)
  }
}

## Read a declaration and check it against Google's description, without asking Google.
export pure declared(schema: Map[Any], body: Str) -> Result[Declaration, Error] {
  let document = toml.decode(body)?.require(Document)?
  let names = [f"{item.kind}/{item.name}" for item in document.resources]
  var resources: List[Resource] = []
  var found: List[Str] = if PROJECT.matches(document.project) { [] } else { [f"{document.project} is not a project ID"] }
  for index, item in document.resources {
    if names[index] in names[..index] { found += [f"{names[index]} is declared twice"] }
    if !allowed(item.name) { found += [f"{names[index]}: the name must start with {PREFIX}"] }
    if "name" in item.fields { found += [f"{names[index]}.name: belongs beside kind"] }
    let fields = object(linked(document.project, names, item.fields)?)
    found += mistakes(schema.get(f"{item.kind}") ?? null, fields, names[index])
    resources += [Resource(kind: item.kind, name: item.name, fields:)]
  }
  if !found.is_empty() { return Err(CloudError.Invalid(found.join("\n"))) }
  Ok(Declaration(project: document.project, resources: ordered(document.project, resources)?))
}

pure mentions(value: Any, wanted: Str) -> Bool {
  match value {
    word is Str => word == wanted
    fields is Map[Any] => true in [mentions(inner, wanted) for {key: _name, value: inner} in fields]
    items is List[Any] => true in [mentions(item, wanted) for item in items]
    else => false
  }
}

# Every resource after the ones that it links to.
pure ordered(project: Str, resources: List[Resource]) -> Result[List[Resource], CloudError] {
  var left = resources
  var done: List[Resource] = []
  while !left.is_empty() {
    let waiting = left
    let ready = [item for item in waiting if true not in [mentions(item.fields, link(project, other.kind, other.name)) for other in waiting]]
    if ready.is_empty() { return Err(CloudError.Invalid("the resources link to each other in a circle")) }
    done += ready
    left = [item for item in waiting if item not in ready]
  }
  Ok(done)
}

proc read(world: World, project: Str, kind: Kind, name: Str) -> Result[Map[Any]?, Error] {
  let reply = world.call("GET", address(project, kind, name), null)?
  match reply.status {
    200 => Ok(reply.body)
    404 => Ok(null)
    else => Err(CloudError.Refused(f"reading {kind} {name}: {reason(reply)}"))
  }
}

pure reason(reply: Response) -> Str {
  f"HTTP {reply.status} {text(object(reply.body.get("error") ?? null).get("message") ?? null)}".trim()
}

pure recorded_as(state: State, kind: Kind, name: Str) -> Recorded? {
  for item in state.resources { if item.kind == kind and item.name == name { return item } }
  null
}

pure top(path: Str) -> Str {
  path.split(".")[0]
}

# Whether a declaration decides the value at a path, or part of it.
pure decides(fields: Map[Any], path: Str) -> Bool {
  var here: Any = fields
  for part in path.split(".") {
    if !(here is Map[Any]) { return true }
    if part not in object(here) { return false }
    here = object(here).get(part) ?? null
  }
  true
}

## What would make Google match the declaration. Changes nothing.
export proc plan(world: World, schema: Map[Any], wanted: Declaration, state: State) -> Result[Plan, Error] {
  if state.intent != null { return Err(CloudError.Unsettled("an earlier change was interrupted; settle it first")) }
  var steps: List[Step] = []
  var drift: List[Drift] = []
  var problems: List[Str] = []
  for item in wanted.resources {
    let live = read(world, wanted.project, item.kind, item.name)?
    let known = recorded_as(state, item.kind, item.name)
    let label = f"{item.kind} {item.name}"
    if live == null {
      let body: Map[Any] = {...item.fields, name: item.name}
      steps += [Step(action: Create, kind: item.kind, name: item.name, id: "", body:, fields: item.fields, changes: [Change(path: field, from: null, to: inner) for {key: field, value: inner} in item.fields])]
      continue
    }
    let id = text(live.get("id") ?? null)
    if known == null {
      problems += [f"{label} exists, but was not made here"]
      continue
    }
    if known.id != id {
      problems += [f"{label} is not the one made here: someone replaced it"]
      continue
    }
    for gone in differences(known.fields, item.fields, false) {
      if gone.from == null { problems += [f"{label}: {gone.path} is no longer declared; declare the value it should have"] }
    }
    let changes = differences(item.fields, live, false)
    for change in changes {
      if top(change.path) not in (CHANGEABLE.get(f"{item.kind}") ?? []) { problems += [f"{label}: {change.path} cannot change without replacing it"] }
    }
    if !changes.is_empty() {
      var body: Map[Any] = {}
      for change in changes { body[top(change.path)] = item.fields.get(top(change.path)) ?? null }
      steps += [Step(action: Update, kind: item.kind, name: item.name, id:, body:, fields: item.fields, changes:)]
    }
    let undeclared = [
      Change(path: change.path, from: change.to, to: change.from)
      for change in differences(known.settled, chosen(schema.get(f"{item.kind}") ?? null, live), true)
      if !decides(item.fields, change.path)
    ]
    if !undeclared.is_empty() { drift += [Drift(kind: item.kind, name: item.name, changes: undeclared)] }
  }
  if !problems.is_empty() { return Err(CloudError.Refused(problems.join("\n"))) }
  let names = [f"{item.kind}/{item.name}" for item in wanted.resources]
  let surplus = [Resource(kind: item.kind, name: item.name, fields: item.fields) for item in state.resources if f"{item.kind}/{item.name}" not in names]
  # What links to a resource has to go before it.
  var i = surplus.len()
  let deleted = ordered(wanted.project, surplus)?
  while i > 0 {
    i -= 1
    let item = deleted[i]
    let known = recorded_as(state, item.kind, item.name)
    steps += [Step(action: Delete, kind: item.kind, name: item.name, id: if known == null { "" } else { known.id }, body: {}, fields: {}, changes: [])]
  }
  Ok(Plan(project: wanted.project, steps:, drift:))
}

## The state kept in a directory, or an empty one.
export proc load(directory: Path, project: Str) -> Result[State, Error] {
  let source = directory / "state.json"
  if !source.exists()? { return Ok(State(project:, resources: [], intent: null)) }
  let state = json.decode(source.read_text()?)?.require(State)?
  if state.project != project { return Err(CloudError.Invalid(f"the state is for project {state.project}, not {project}")) }
  Ok(state)
}

proc save(directory: Path, state: State) -> Result[State, Error] {
  let _ = files.write_atomic(directory, "state.json", json.encode(state, pretty: true)? + "\n")?
  Ok(state)
}

proc locked(directory: Path) -> Result[FsLock, Error] {
  files.private_directory(directory)?
  match fs.lock(directory / "lock", nonblocking: true) {
    Ok(held) => Ok(held)
    Err(is WouldBlock) => Err(CloudError.Unfinished("another command is changing these resources"))
    Err(failure) => Err(failure)
  }
}

# A random UUID, the form in which Google takes a request's ID.
proc request_id() -> Result[Str, Error] {
  let digits = hash.sha256(random.bytes(32)?).hex()
  Ok(f"{digits[0..8]}-{digits[8..12]}-4{digits[13..16]}-a{digits[17..20]}-{digits[20..32]}")
}

## Carry out exactly the reviewed plan. Refuses if the plan would be different now.
export proc apply(world: World, schema: Map[Any], wanted: Declaration, directory: Path, reviewed: Plan) -> Result[Unit, Error] {
  let _held = locked(directory)?
  var state = load(directory, wanted.project)?
  if json.encode(plan(world, schema, wanted, state)?)? != json.encode(reviewed)? { return Err(CloudError.Stale("something changed since this plan was made; plan again")) }
  for step in reviewed.steps {
    let intent = Intent(request: request_id()?, step:)
    state = save(directory, {...state, intent: intent})?
    world.after("intended")?
    state = carry_out(world, schema, directory, state, intent, false)?
  }
  Ok()
}

## Finish a change that was interrupted. Returns whether there was one.
export proc settle(world: World, schema: Map[Any], directory: Path, project: Str) -> Result[Bool, Error] {
  let _held = locked(directory)?
  let state = load(directory, project)?
  let intent = state.intent
  if intent == null { return Ok(false) }
  let _ = carry_out(world, schema, directory, state, intent, true)?
  Ok(true)
}

# The operation that Google started for a request, or null if the request never arrived.
proc started(world: World, project: Str, request: Str) -> Result[Map[Any]?, Error] {
  let reply = world.call("GET", f"{API}projects/{project}/global/operations?filter=clientOperationId%3D%22{request}%22", null)?
  if reply.status != 200 { return Err(CloudError.Unfinished(f"looking for the interrupted change: {reason(reply)}")) }
  match reply.body.get("items") ?? null {
    items is List[Any] if !items.is_empty() => Ok(object(items[0]))
    else => Ok(null)
  }
}

proc carry_out(world: World, schema: Map[Any], directory: Path, state: State, intent: Intent, resumed: Bool) -> Result[State, Error] {
  let step = intent.step
  let label = f"{step.action} {step.kind} {step.name}"
  let without = {...state, intent: null}
  let others = [item for item in state.resources if item.kind != step.kind or item.name != step.name]
  if !allowed(step.name) or (step.action == Create and text(step.body.get("name") ?? null) != step.name) { return Err(CloudError.Refused(f"{label}: this experiment changes only {PREFIX} resources")) }
  var operation = if resumed { started(world, state.project, intent.request)? } else { null }
  if operation == null {
    let live = if step.action == Create { null } else { read(world, state.project, step.kind, step.name)? }
    if live != null and text(live.get("id") ?? null) != step.id {
      let _ = save(directory, without)?
      return Err(CloudError.Refused(f"{label}: someone replaced it"))
    }
    if live == null and step.action == Delete { return save(directory, {...without, resources: others}) }
    let target = address(state.project, step.kind, step.name)
    # Google ignores a request whose ID it has already seen, so sending one again is safe.
    let reply = match step.action {
      Create => world.call("POST", f"{API}projects/{state.project}/global/{collection(step.kind)}?requestId={intent.request}", step.body)?
      Update => world.call("PATCH", f"{target}?requestId={intent.request}", step.body)?
      Delete => world.call("DELETE", f"{target}?requestId={intent.request}", null)?
    }
    if reply.status >= 400 and reply.status < 500 and reply.status != 408 {
      let _ = save(directory, without)?
      return Err(CloudError.Refused(f"{label}: {reason(reply)}"))
    }
    if reply.status != 200 { return Err(CloudError.Unfinished(f"{label}: {reason(reply)}; settle it")) }
    operation = reply.body
  }
  world.after("sent")?
  let finished = completed(world, state.project, object(operation), label)?
  world.after("finished")?
  let failed = object(finished.get("error") ?? null)
  if !failed.is_empty() {
    let _ = save(directory, without)?
    return Err(CloudError.Refused(f"{label}: {json.encode(failed)?}"))
  }
  if step.action == Delete {
    let done = save(directory, {...without, resources: others})?
    world.after("recorded")?
    return Ok(done)
  }
  let live = read(world, state.project, step.kind, step.name)?
  let id = text(finished.get("targetId") ?? null)
  if live == null or text(live.get("id") ?? null) != id {
    let _ = save(directory, without)?
    return Err(CloudError.Refused(f"{label}: it was done, but someone has removed or replaced it since"))
  }
  let settled = object(chosen(schema.get(f"{step.kind}") ?? null, live))
  let done = save(directory, {...without, resources: others + [Recorded(kind: step.kind, name: step.name, id:, fields: step.fields, settled:)]})?
  world.after("recorded")?
  Ok(done)
}

proc completed(world: World, project: Str, operation: Map[Any], label: Str) -> Result[Map[Any], Error] {
  var found = operation
  for _i in range(POLLS) {
    if text(found.get("status") ?? null) == "DONE" { return Ok(found) }
    world.pause(POLL_MS)?
    let reply = world.call("GET", f"{API}projects/{project}/global/operations/{text(found.get("name") ?? null)}", null)?
    if reply.status != 200 { return Err(CloudError.Unfinished(f"{label}: {reason(reply)}; settle it")) }
    found = reply.body
  }
  Err(CloudError.Unfinished(f"{label}: Google has not finished; settle it later"))
}

pure shown(value: Any) -> Str {
  if value == null { "nothing" } else { json.encode(value) ?? "" }
}

## The plan as text.
export pure render(plan: Plan) -> Str {
  var lines: List[Str] = []
  for step in plan.steps {
    lines += [f"{step.action} {step.kind} {step.name}"]
    for change in step.changes { lines += [f"  {change.path}: {shown(change.from)} -> {shown(change.to)}"] }
  }
  for item in plan.drift {
    lines += [f"not declared, but changed: {item.kind} {item.name}"]
    for change in item.changes { lines += [f"  {change.path}: {shown(change.from)} -> {shown(change.to)}"] }
  }
  if plan.steps.is_empty() { lines += ["nothing to change"] }
  lines.join("\n")
}
