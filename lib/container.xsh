##! The container backend of the release lifecycle: the application's activator replaces the container, and the engine verifies, retains and reverts its releases.

use check
use inventory
use lifecycle
use records
use transport

const ACTIVATOR_VALUES = ["mode", "release", "stage", "image", "image_id"]
const LOOPBACK = ["127.0.0.1", "::1"]

## What a container target runs: its container id, start time and image.
export type Observed = {id: Str?, started_at: Str?, image_id: Str?}

## A container deploy: the artifact, the container it replaces and how the activator runs.
export type Plan = {
  target: records.Target,
  descriptor: records.Descriptor,
  run: Str,
  observed: Observed,
  mode: Str,
  container: Str,
  port: Int,
  health_host: Str,
  install_root: Str,
  staging_root: Str,
  activator: List[Str],
  mounts: List[Str],
  probe: records.Probe,
  retain: Int,
}

## What docker inspect reports of one container.
export type Facts = {name: Str, id: Str, image_id: Str, user: Any, running: Bool, started_at: Any, mounts: List[Str], ports: Map[Any]}

## A container target and how its activator runs.
export type Context = {
  store: lifecycle.Store,
  host: inventory.Host,
  target: records.Target,
  mode: Str,
  container: Str,
  port: Int,
  install_root: Str,
  staging_root: Str,
  activator: List[Str],
  mounts: List[Str],
  probe: records.Probe,
  retain: Int,
}

## A container observation as messages show it: {'id': 'ID', 'started_at': 'TIME', 'image_id': 'IMAGE'}, with None for an absent value.
export pure observed_repr(observed: Observed) -> Str {
  f"{{'id': {optional_repr(observed.id)}, 'started_at': {optional_repr(observed.started_at)}, 'image_id': {optional_repr(observed.image_id)}}}"
}

pure optional_repr(value: Str?) -> Str {
  guard let found = value else {
    return "None"
  }
  check.quote(found)
}

## The JSON form of a container observation.
export pure observed_json(observed: Observed) -> Map[Any] {
  {id: observed.id, started_at: observed.started_at, image_id: observed.image_id}
}

## The docker inspect object of a container, or null when it is absent.
export proc inspect(link: lifecycle.Link, host: inventory.Host, name: Str) [env, fs, process, time, error] -> Result[Map[Any]?, lifecycle.LifecycleError] {
  parse_inspect(host, lifecycle.run_on(link, host, inspect_script(name))?)
}

## The script that prints the docker inspect JSON of a container, or the word absent.
export pure inspect_script(name: Str) -> Str {
  let quoted = transport.quote(name)
  f"set -eu\nif docker inspect {quoted} >/dev/null 2>&1; then docker inspect {quoted}; else printf absent; fi\n"
}

## The docker inspect object an inspect script printed, or null when the container is absent.
export pure parse_inspect(host: inventory.Host, out: Str) -> Result[Map[Any]?, lifecycle.LifecycleError] {
  if out.trim() == "absent" {
    return Ok(null)
  }
  guard let document = json.decode(out) else { |error|
    return Err(lifecycle.failure(host.id, f"docker inspect returned no JSON: {error.message}"))
  }
  let listed = lifecycle.items(document)
  if !(document is List[Any]) or listed.len() != 1 {
    return Err(lifecycle.failure(host.id, "docker inspect did not return one container object"))
  }
  guard let found = lifecycle.table_of(listed[0]) else {
    return Err(lifecycle.failure(host.id, "docker inspect did not return one container object"))
  }
  Ok(found)
}

# The text of a value that counts as set (lifecycle.truthy), or "".
pure text_or_blank(value: Any) -> Str {
  if lifecycle.truthy(value) {
    return check.python_str(value)
  }
  ""
}

## The facts a deploy compares, from a docker inspect object.
export pure facts(document: Map[Any]?) -> Facts? {
  guard let raw = document else {
    return null
  }
  let state = lifecycle.table_of(lifecycle.field(raw, "State")) ?? {}
  let config = lifecycle.table_of(lifecycle.field(raw, "Config")) ?? {}
  let network = lifecycle.table_of(lifecycle.field(raw, "NetworkSettings")) ?? {}
  var mounts: List[Str] = []
  for item in lifecycle.tables(lifecycle.field(raw, "Mounts")) {
    guard let destination = lifecycle.field_text(item, "Destination") else {
      continue
    }
    if destination not in mounts {
      mounts += [destination]
    }
  }
  var name = text_or_blank(lifecycle.field(raw, "Name"))
  while name.starts_with("/") {
    name = name.byte_slice(1, length: name.byte_len() - 1)
  }
  Facts(
    name:,
    id: text_or_blank(lifecycle.field(raw, "Id")),
    image_id: text_or_blank(lifecycle.field(raw, "Image")),
    user: lifecycle.field(config, "User"),
    running: lifecycle.truthy(lifecycle.field(state, "Running")),
    started_at: lifecycle.field(state, "StartedAt"),
    mounts:,
    ports: lifecycle.table_of(lifecycle.field(network, "Ports")) ?? {},
  )
}

## The observation of a container's facts.
export pure observed_of(found: Facts?) -> Observed {
  guard let present = found else {
    return Observed(id: null, started_at: null, image_id: null)
  }
  Observed(id: present.id, started_at: lifecycle.text_of(present.started_at), image_id: present.image_id)
}

## What a container target runs now.
export proc observe(link: lifecycle.Link, host: inventory.Host, name: Str) [env, fs, process, time, error] -> Result[Observed, lifecycle.LifecycleError] {
  Ok(observed_of(facts(inspect(link, host, name)?)))
}

# The id of an image on the target, or null when it is absent.
proc image_id(link: lifecycle.Link, host: inventory.Host, image: Str) [env, fs, process, time, error] -> Result[Str?, lifecycle.LifecycleError] {
  let quoted = transport.quote(image)
  let out = lifecycle.run_on(link, host, f"set -eu\nif docker image inspect {quoted} >/dev/null 2>&1; then docker image inspect {quoted} --format '" + "{{.Id}}" + f"'; else printf absent; fi\n")?.trim()
  if out == "absent" or out == "" {
    return Ok(null)
  }
  Ok(out)
}

# Every way a running container differs from the release it should run.
pure problems(ctx: Context, found: Facts?, wanted_image: Str, wanted_user: Str?) -> List[Str] {
  guard let present = found else {
    return ["container is absent"]
  }
  var out: List[Str] = []
  if !present.running {
    out += ["container is not running"]
  }
  if present.name != ctx.container {
    out += [f"container name is {check.quote(present.name)}"]
  }
  if present.image_id != wanted_image {
    out += ["container image does not match the descriptor"]
  }
  if present.user != wanted_user {
    out += [f"container user is {check.repr(present.user)}"]
  }
  for destination in ctx.mounts {
    if destination not in present.mounts {
      out += [f"mount {destination} is absent"]
    }
  }
  var published = false
  for key in present.ports.keys() {
    for binding in lifecycle.tables(lifecycle.field(present.ports, key)) {
      if lifecycle.field(binding, "HostPort") == f"{ctx.port}" and (lifecycle.field_text(binding, "HostIp") ?? "") in LOOPBACK {
        published = true
      }
    }
  }
  if !published {
    out += [f"loopback port {ctx.port} is not published"]
  }
  out
}

## The placeholder names of an activator argument, in order.
export pure placeholders(item: Str) -> List[Str] {
  var names: List[Str] = []
  var rest = item
  while true {
    guard let open = rest.find("{") else {
      return names
    }
    let tail = lifecycle.after(rest, "{")
    guard let close = tail.find("}") else {
      return names
    }
    let name = tail.byte_slice(0, length: close)
    if name != "" and name.trim() == name and name.lower() == name and [c for c in name if !(c >= "a" and c <= "z") and c != "_"].len() == 0 {
      names += [name]
      rest = tail.byte_slice(close + 1, length: tail.byte_len() - close - 1)
    } else {
      rest = tail
    }
  }
  names
}

# Substitute every known placeholder of one activator argument in one pass.
pure substitute(item: Str, values: Map[Str]) -> Str {
  var out = ""
  var rest = item
  while true {
    guard let open = rest.find("{") else {
      return out + rest
    }
    let head = rest.byte_slice(0, length: open)
    let tail = rest.byte_slice(open + 1, length: rest.byte_len() - open - 1)
    guard let close = tail.find("}") else {
      return out + rest
    }
    let name = tail.byte_slice(0, length: close)
    if name in values.keys() {
      out += head + (values.get(name) ?? "")
      rest = tail.byte_slice(close + 1, length: tail.byte_len() - close - 1)
    } else {
      out += head + "{"
      rest = tail
    }
  }
  out
}

## The activator argv for a release.
export pure argv(ctx: Context, release: Str, stage: Str, image: Str, wanted_image: Str) -> List[Str] {
  let values: Map[Str] = {mode: ctx.mode, release: release, stage: stage, image: image, image_id: wanted_image}
  [substitute(item, values) for item in ctx.activator]
}

## Where a container target retains a release's verified stage.
export pure retained_stage(ctx: Context, release: Str) -> Str {
  f"{ctx.staging_root}/releases/{release}"
}

# The outcome of one activation: the journal with the observation after it, and the problem that failed it.
type Activation = {journal: Map[Any], problem: Str?}

# Run the activator for a release and verify the container; the journal records what runs after it.
proc activate(ctx: Context, start: Map[Any], release: Str, stage: Str, image: Str, wanted_user: Str?) [env, fs, process, time, error] -> Result[Activation, lifecycle.LifecycleError] {
  let link = ctx.store.link
  guard let wanted_image = image_id(link, ctx.host, image)? else {
    return Ok(Activation(journal: start, problem: f"selected image {image} is absent on the target"))
  }
  match link.run(link.hosts, ctx.host, transport.join(argv(ctx, release, stage, image, wanted_image)), lifecycle.CONTAINER_TIMEOUT, null) {
    Ok(_) => {}
    Err(error) => {
      return Ok(Activation(journal: start, problem: f"activation failed: {error.message}"))
    }
  }
  let found = facts(inspect(link, ctx.host, ctx.container)?)
  var listed = problems(ctx, found, wanted_image, wanted_user)
  guard let problem = lifecycle.probe_error(link, ctx.host, ctx.probe, release)? else {
    return Ok(activated(start, found, listed))
  }
  listed += [problem]
  Ok(activated(start, found, listed))
}

pure activated(start: Map[Any], found: Facts?, listed: List[Str]) -> Activation {
  var document = start
  document["after"] = observed_json(observed_of(found))
  Activation(journal: document, problem: if listed.len() > 0 { listed.join("; ") } else { null })
}

# A journal step and the failure that stopped it.
type Step = {journal: Map[Any], result: Str, failure: lifecycle.LifecycleError?}

pure unstep(step: Step) -> Result[Str, lifecycle.LifecycleError] {
  guard let failed = step.failure else {
    return Ok(step.result)
  }
  Err(failed)
}

pure stepped(document: Map[Any], outcome: Result[Str, lifecycle.LifecycleError]) -> Step {
  match outcome {
    Ok(result) => Step(journal: document, result:, failure: null)
    Err(error) => Step(journal: document, result: "", failure: error)
  }
}

# Return the target to the container it ran before this run; before_id is null when no container ran.
proc revert(ctx: Context, start: Map[Any], before_id: Str?) [env, fs, process, time, error] -> Result[Step, lifecycle.LifecycleError] {
  let store = ctx.store
  let link = store.link
  var document = start
  let previous = lifecycle.field_text(document, "previous")
  let outcome = try {
    let after = facts(inspect(link, ctx.host, ctx.container)?)
    var kept = false
    if before_id != null and after != null {
      let present = after ?? Facts(name: "", id: "", image_id: "", user: null, running: false, started_at: null, mounts: [], ports: {})
      if present.id == before_id and present.running {
        kept = previous == null or lifecycle.probe_error(link, ctx.host, ctx.probe, previous)? == null
      }
    }
    var result = ""
    if kept {
      document = lifecycle.marked(document, "reverted", {})
      lifecycle.write_journal(store, document)?
      result = "rolled-back"
    } else {
      let record = if lifecycle.truthy(lifecycle.field(document, "previous")) { lifecycle.release_record(store, previous ?? "")? } else { null }
      if record == null {
        document = lifecycle.note_error(store, document, "rollback: no verified record of the previous release is retained")?
        result = if before_id != null { "rollback-failed" } else { "failed" }
      } else {
        let kept_record = record ?? {}
        let release = previous ?? ""
        document = lifecycle.marked(document, "reverting", {})
        lifecycle.write_journal(store, document)?
        let stage = retained_stage(ctx, release)
        match lifecycle.verify_tree(link, ctx.host, check.python_str(lifecycle.field(kept_record, "manifest")), stage, store.state_dir, store.label) {
          Ok(_) => {
            let activation = activate(ctx, document, release, stage, check.python_str(lifecycle.field(kept_record, "image")), lifecycle.field_text(kept_record, "user"))?
            document = activation.journal
            if activation.problem != null {
              document = lifecycle.note_error(store, document, f"rollback: {activation.problem ?? ""}")?
              result = "rollback-failed"
            } else {
              let restarted: List[Any] = [ctx.container]
              document = lifecycle.marked(document, "reverted", {restarted: restarted})
              lifecycle.write_journal(store, document)?
              result = "rolled-back"
            }
          }
          Err(error) => {
            if lifecycle.is_fault(error) {
              Err(error)?
            }
            document = lifecycle.note_error(store, document, f"rollback: {lifecycle.detail(error)}")?
            result = "rollback-failed"
          }
        }
      }
    }
    result
  }
  Ok(stepped(document, outcome))
}

# A release id names one tree, image and user; refuse to replace a retained stage of that id with different ones.
proc refuse_rewrite(ctx: Context, plan: Plan, manifest: Str) [env, fs, process, time, error] -> Result[Unit, lifecycle.LifecycleError] {
  let release = plan.descriptor.release
  guard let record = lifecycle.release_record(ctx.store, release)? else {
    return Ok()
  }
  if lifecycle.field(record, "manifest") == manifest and lifecycle.field(record, "image") == plan.descriptor.image and lifecycle.field(record, "user") == plan.descriptor.user {
    return Ok()
  }
  if lifecycle.release_present(ctx.store.link, ctx.host, ctx.staging_root, release)? {
    let recorded = check.python_str(lifecycle.field(record, "tree_sha256"))[..12]
    return Err(lifecycle.failure(records.label(plan.target), f"release {release} is already retained from a different tree, image or user (recorded tree {recorded}, artifact tree {plan.descriptor.tree_sha256[..12]}); build from a new revision instead of redeploying the same release id"))
  }
  Ok()
}

# Keep the first verified stage of a release; a byte-identical redeploy discards its own stage instead.
proc retain_stage(ctx: Context, release: Str, stage: Str, manifest: Str) [env, fs, process, time, error] -> Result[Unit, lifecycle.LifecycleError] {
  let link = ctx.store.link
  let retained = retained_stage(ctx, release)
  if lifecycle.release_present(link, ctx.host, ctx.staging_root, release)? {
    match lifecycle.verify_tree(link, ctx.host, manifest, retained, ctx.store.state_dir, ctx.store.label) {
      Ok(_) => {
        let _ = lifecycle.run_on(link, ctx.host, f"set -eu\nrm -rf {stage}\n")?
        return Ok()
      }
      Err(error) => {
        if lifecycle.is_fault(error) {
          return Err(error)
        }
      }
    }
  }
  let _ = lifecycle.run_on(link, ctx.host, f"set -eu\nmkdir -p {ctx.staging_root}/releases\nrm -rf {retained}\nmv {stage} {retained}\n")?
  Ok()
}

# Remove retained stages past the newest retain, keeping the named ones.
proc retain(ctx: Context, keep: List[Str]) [env, fs, process, time, error] -> Result[Unit, lifecycle.LifecycleError] {
  let link = ctx.store.link
  let root = f"{ctx.staging_root}/releases"
  let out = lifecycle.run_on(link, ctx.host, f"set -eu\nls -1t {root} 2>/dev/null || true\n")?
  let names = [line.trim() for line in out.lines() if records.RELEASE.matches(line.trim())]
  var kept: List[Str] = []
  for item in keep {
    if item not in kept {
      kept += [item]
    }
  }
  for name in names {
    if kept.len() >= ctx.retain or name in kept {
      continue
    }
    kept += [name]
  }
  for name in names {
    if name not in kept {
      let _ = lifecycle.run_on(link, ctx.host, f"set -eu\nrm -rf {root}/{name} {root}/{name}.manifest {lifecycle.state_directory(ctx.install_root)}/artifacts/{name}\n")?
    }
  }
  Ok()
}

## The release a running workload reports through its probe; null when it names none or cannot be read.
export proc probe_release(link: lifecycle.Link, host: inventory.Host, probe: records.Probe) [env, fs, process, time, error] -> Result[Str?, lifecycle.LifecycleError] {
  if probe.release_field == null {
    return Ok(null)
  }
  match link.run(link.hosts, host, probe.command.replace("{release}", with: ""), probe.timeout, null) {
    Ok(result) => Ok(reported_release(probe, result.stdout))
    Err(_) => Ok(null)
  }
}

## What one call read from a container target: its state files, observation, reported release and why its probe fails.
export type Read = {files: Map[Map[Any]], observed: Observed, release: Str?, health: Str?}

## Read a container target's state files, observation and probe in one call, each part failing as its own call would have; the one probe run answers both the reported release and the health, so it may not name a release.
export proc read(link: lifecycle.Link, host: inventory.Host, desired: records.ContainerDesired) [env, fs, process, time, error] -> Result[Read, lifecycle.LifecycleError] {
  if "{release}" in desired.probe.command {
    return Err(lifecycle.failure(records.label(desired.target), "a container probe cannot name {release}; status reads the target in one call"))
  }
  let directory = lifecycle.state_directory(desired.install_root)
  let ran = lifecycle.batch(link, host, [
    lifecycle.part("state", lifecycle.state_script(directory)),
    lifecycle.part("inspect", inspect_script(desired.container)),
    lifecycle.part("probe", desired.probe.command, seconds: desired.probe.timeout, required: false),
  ])?
  let files = lifecycle.state_files(host, directory, lifecycle.completed(host, ran, 0)?)?
  let found = facts(parse_inspect(host, lifecycle.completed(host, ran, 1)?)?)
  var release: Str? = null
  if ran.len() > 2 and ran[2].failure == null {
    release = reported_release(desired.probe, ran[2].stdout)
  }
  Ok(Read(files:, observed: observed_of(found), release:, health: lifecycle.probe_health(desired.probe, release, ran, 2)))
}

## The release a probe's output names in its release field; null when it names none.
export pure reported_release(probe: records.Probe, out: Str) -> Str? {
  guard let release_field = probe.release_field else {
    return null
  }
  let lines = [line for line in out.lines() if line.trim() != ""]
  if lines.len() == 0 {
    return null
  }
  guard let document = json.decode(lines[lines.len() - 1]) else {
    return null
  }
  guard let table = lifecycle.table_of(document) else {
    return null
  }
  guard let value = lifecycle.field_text(table, release_field) else {
    return null
  }
  if records.RELEASE.matches(value) {
    return value
  }
  null
}

# The release a present container reports.
proc live_release(ctx: Context, found: Facts?) [env, fs, process, time, error] -> Result[Str?, lifecycle.LifecycleError] {
  if found == null {
    return Ok(null)
  }
  probe_release(ctx.store.link, ctx.host, ctx.probe)
}

## The container context of a workload environment.
export pure context(store: lifecycle.Store, host: inventory.Host, desired: records.ContainerDesired) -> Context {
  Context(store:, host:, target: desired.target, mode: desired.mode, container: desired.container, port: desired.port, install_root: desired.install_root, staging_root: desired.staging_root, activator: desired.activator, mounts: desired.mounts, probe: desired.probe, retain: lifecycle.RETAIN_CONTAINER)
}

pure plan_context(store: lifecycle.Store, host: inventory.Host, plan: Plan) -> Context {
  Context(store:, host:, target: plan.target, mode: plan.mode, container: plan.container, port: plan.port, install_root: plan.install_root, staging_root: plan.staging_root, activator: plan.activator, mounts: plan.mounts, probe: plan.probe, retain: plan.retain)
}

# Check a container plan before anything touches the target.
proc check_plan(plan: Plan, bundle: Path) [fs, error] -> Result[Unit, lifecycle.LifecycleError] {
  let label = records.label(plan.target)
  lifecycle.check_run(plan.run, label)?
  match records.bind(plan.descriptor, plan.target) {
    Ok(_) => {}
    Err(error) => {
      return Err(lifecycle.failure(label, lifecycle.record_detail(error)))
    }
  }
  if plan.descriptor.kind != records.CONTAINER {
    return Err(lifecycle.failure(label, f"kind {check.quote(plan.descriptor.kind)} is not a container artifact"))
  }
  let desired = records.ContainerDesired(
    target: plan.target,
    mode: plan.mode,
    container: plan.container,
    port: plan.port,
    health_host: plan.health_host,
    install_root: plan.install_root,
    staging_root: plan.staging_root,
    activator: plan.activator,
    mounts: plan.mounts,
    probe: plan.probe,
    selected: null,
    marker_service: null,
    backup: null,
  )
  match records.check_container(desired, label) {
    Ok(_) => {}
    Err(error) => {
      return Err(lifecycle.failure(label, lifecycle.record_detail(error)))
    }
  }
  var index = 0
  for item in plan.activator {
    for name in placeholders(item) {
      if name not in ACTIVATOR_VALUES {
        return Err(lifecycle.failure(label, f"activator[{index}] has an unknown placeholder " + "{" + name + "}"))
      }
    }
    index += 1
  }
  lifecycle.check_archive(plan.descriptor, bundle, label)
}

# Finish a container run this controller left unsettled; return how it settled, or null.
proc settle_interrupted(ctx: Context, takeover: Str?) [env, fs, process, time, error] -> Result[Str?, lifecycle.LifecycleError] {
  let store = ctx.store
  let link = store.link
  var document = lifecycle.journal(store)?
  if !lifecycle.unsettled(document) {
    return Ok(null)
  }
  let run_id = check.python_str(lifecycle.field(document, "run"))
  let held = lifecycle.acquire(link, ctx.host, ctx.install_root, run_id, store.state_dir, takeover)?
  defer {
    let _ = lifecycle.release_lock(link, ctx.host, ctx.install_root, run_id, store.state_dir, held)
  }
  let steps = lifecycle.strings(lifecycle.field(document, "steps"))
  let kind = lifecycle.field(document, "kind")
  let outcome = try {
    var result = "abandoned"
    if "healthy" in steps {
      result = if kind == "deploy" { "deployed" } else { "rolled-back" }
    } else if "mutating" in steps {
      let before = lifecycle.table_of(lifecycle.field(document, "before")) ?? {}
      let before_id = if lifecycle.truthy(lifecycle.field(before, "id")) { check.python_str(lifecycle.field(before, "id")) } else { null }
      let step = revert(ctx, document, before_id)?
      document = step.journal
      result = lifecycle.reverted(kind, unstep(step)?)
    }
    document = lifecycle.note_error(store, document, f"interrupted run settled as {result}")?
    lifecycle.write_receipt(store, lifecycle.journal_receipt(store, document, result, null))?
    document = lifecycle.settle_journal(store, document, result)?
    if result == "rollback-failed" {
      Err(lifecycle.failure(store.label, f"interrupted run {run_id} could not be rolled back; inspect the target"))?
    }
    result
  }
  match outcome {
    Ok(result) => Ok(result)
    Err(error) => Err(error)
  }
}

## Settle a container target's interrupted run; return how it settled, or null.
export proc settle(link: lifecycle.Link, host: inventory.Host, desired: records.ContainerDesired, state_dir: Path, takeover: Str? = null) [env, fs, process, time, error] -> Result[Str?, lifecycle.LifecycleError] {
  let store = lifecycle.attach(lifecycle.new_store(link, state_dir, records.label(desired.target)), host, desired.install_root)?
  settle_interrupted(context(store, host, desired), takeover)
}

# Finish a run with its result, or record the failure that stopped it and finish it as failed.
proc close(store: lifecycle.Store, document: Map[Any], outcome: Result[Str, lifecycle.LifecycleError], markers: lifecycle.Markers) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, lifecycle.LifecycleError] {
  match outcome {
    Ok(result) => lifecycle.finish(store, document, result, markers)
    Err(error) => {
      if lifecycle.is_fault(error) {
        return Err(error)
      }
      let noted = lifecycle.note_error(store, document, lifecycle.detail(error))?
      lifecycle.finish(store, noted, "failed", markers)
    }
  }
}

## Deploy a container plan: stage and verify the tree, run the activator, verify the container and its probe, and revert on failure.
export proc deploy(link: lifecycle.Link, host: inventory.Host, plan: Plan, bundle: Path, state_dir: Path, markers: lifecycle.Markers) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, lifecycle.LifecycleError] {
  let label = records.label(plan.target)
  let unbound = lifecycle.new_store(link, state_dir, label)
  let release = plan.descriptor.release
  match check_plan(plan, bundle) {
    Ok(_) => {}
    Err(error) => {
      return lifecycle.refuse(unbound, plan.run, release, error)
    }
  }
  guard let store = lifecycle.attach(unbound, host, plan.install_root) else { |error|
    return lifecycle.refuse(unbound, plan.run, release, error)
  }
  let ctx = plan_context(store, host, plan)
  let locked = try {
    let _ = settle_interrupted(ctx, null)?
    lifecycle.acquire(link, host, plan.install_root, plan.run, state_dir)?
  }
  let held = match locked {
    Ok(lock) => lock
    Err(error) => {
      return lifecycle.refuse(store, plan.run, release, error)
    }
  }
  let run_root = f"{plan.staging_root}/{plan.run}"
  defer {
    let _ = lifecycle.release_lock(link, host, plan.install_root, plan.run, state_dir, held)
  }
  defer {
    let _ = lifecycle.run_on(link, host, f"set -eu\nrm -rf {run_root}\n")
  }
  var document: Map[Any] = {schema: lifecycle.SCHEMA, run: plan.run, kind: "deploy", release: release, steps: [], markers: markers.service != null}
  let manifest = lifecycle.manifest_text(plan.descriptor.files)
  let image = plan.descriptor.image ?? ""
  let outcome = try {
    document = lifecycle.marked(document, "locked", {})
    lifecycle.write_journal(store, document)?
    let before = facts(inspect(link, host, plan.container)?)
    let seen = observed_of(before)
    if seen != plan.observed {
      Err(lifecycle.failure(label, f"observed state changed since the plan: planned {observed_repr(plan.observed)}, found {observed_repr(seen)}"))?
    }
    document = lifecycle.marked(document, "read", {previous: live_release(ctx, before)?, before: observed_json(seen)})
    lifecycle.write_journal(store, document)?
    refuse_rewrite(ctx, plan, manifest)?
    let stage = f"{run_root}/stage"
    let _ = lifecycle.run_on(link, host, f"set -eu\nmkdir -p {plan.staging_root}\nrm -rf {run_root}\nmkdir -p {stage}\n")?
    match link.upload(link.hosts, host, bundle, f"{run_root}/archive", transport.COMMAND_TIMEOUT) {
      Ok(_) => {}
      Err(error) => {
        Err(lifecycle.failure(label, f"archive upload failed: {error.message}"))?
      }
    }
    let staged = lifecycle.run_on(link, host, f"set -eu\nsha256sum < {run_root}/archive | cut -d' ' -f1\n")?.trim()
    let size = lifecycle.parse_size(lifecycle.run_on(link, host, f"set -eu\nwc -c < {run_root}/archive\n")?, label, "staged archive has no readable size")?
    match records.verify_archive(plan.descriptor, staged, size) {
      Ok(_) => {}
      Err(error) => {
        Err(lifecycle.failure(label, f"staged archive failed verification: {error.message}"))?
      }
    }
    let _ = lifecycle.run_on(link, host, f"set -eu\ntar -xf {run_root}/archive -C {stage}\n")?
    lifecycle.verify_tree(link, host, manifest, stage, state_dir, label)?
    if image_id(link, host, image)? == null {
      Err(lifecycle.failure(label, f"selected image {image} is absent on the target"))?
    }
    document = lifecycle.marked(document, "staged", {})
    lifecycle.write_journal(store, document)?
    document = lifecycle.marked(document, "mutating", {})
    lifecycle.write_journal(store, document)?
    let activation = activate(ctx, document, release, stage, image, plan.descriptor.user)?
    document = activation.journal
    var result = ""
    if activation.problem != null {
      document = lifecycle.note_error(store, document, activation.problem ?? "")?
      let before_id = if before != null { (before ?? blank()).id } else { null }
      let step = revert(ctx, document, before_id)?
      document = step.journal
      result = unstep(step)?
      if result != "failed" {
        let previous = if lifecycle.truthy(lifecycle.field(document, "previous")) { check.python_str(lifecycle.field(document, "previous")) } else { "" }
        document = lifecycle.activate_log(store, document, previous, "deploy", result, false)?
        lifecycle.write_journal(store, document)?
      }
    } else {
      let after = lifecycle.table_of(lifecycle.field(document, "after")) ?? {}
      let unchanged = if before != null { lifecycle.field(after, "id") == (before ?? blank()).id and lifecycle.field(after, "started_at") == (before ?? blank()).started_at } else { false }
      if unchanged {
        result = "no-op"
      } else {
        result = "deployed"
        let restarted: List[Any] = [plan.container]
        document = lifecycle.marked(document, "healthy", {restarted: restarted})
        lifecycle.write_journal(store, document)?
        document = lifecycle.activate_log(store, document, release, "deploy", "deployed", true)?
        lifecycle.write_journal(store, document)?
      }
      retain_stage(ctx, release, stage, manifest)?
      lifecycle.retain_artifact(link, host, plan.install_root, plan.descriptor, f"{run_root}/archive")?
      let record: Map[Any] = {
        schema: lifecycle.SCHEMA,
        kind: records.CONTAINER,
        release: release,
        source_revision: plan.descriptor.source_revision,
        tree_sha256: plan.descriptor.tree_sha256,
        manifest: manifest,
        image: plan.descriptor.image,
        user: plan.descriptor.user,
      }
      lifecycle.record_release(store, record)?
      var keep = [release]
      if lifecycle.truthy(lifecycle.field(document, "previous")) {
        keep += [check.python_str(lifecycle.field(document, "previous"))]
      }
      retain(ctx, keep)?
      document = lifecycle.marked(document, result, {})
      lifecycle.write_journal(store, document)?
    }
    result
  }
  close(store, document, outcome, markers)
}

pure blank() -> Facts {
  Facts(name: "", id: "", image_id: "", user: null, running: false, started_at: null, mounts: [], ports: {})
}

## Roll a container target back to a retained release, or to the verified previous one.
export proc rollback(link: lifecycle.Link, host: inventory.Host, desired: records.ContainerDesired, state_dir: Path, run_id: Str, observed: Observed, release: Str?, markers: lifecycle.Markers) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, lifecycle.LifecycleError] {
  let label = records.label(desired.target)
  let unbound = lifecycle.new_store(link, state_dir, label)
  var store = unbound
  var chosen = release
  var record: Map[Any] = {}
  let checked = try {
    lifecycle.check_run(run_id, label)?
    store = lifecycle.attach(unbound, host, desired.install_root)?
    if chosen == null {
      chosen = lifecycle.previous_release(store, probe_release(link, host, desired.probe)?)?
      if chosen == null {
        Err(lifecycle.failure(label, "no verified previous release is recorded; name the release to roll back to"))?
      }
    }
    let target = chosen ?? ""
    let found = lifecycle.release_record(store, target)?
    if found == null or lifecycle.field(found ?? {}, "kind") != records.CONTAINER {
      Err(lifecycle.failure(label, f"release {target} has no verified record from an earlier deploy"))?
    }
    record = found ?? {}
    let _ = settle_interrupted(context(store, host, desired), null)?
    if probe_release(link, host, desired.probe)? == null {
      Err(lifecycle.failure(label, "cannot read the running release from the probe; a rollback needs it to revert"))?
    }
    lifecycle.acquire(link, host, desired.install_root, run_id, state_dir)?
  }
  let held = match checked {
    Ok(lock) => lock
    Err(error) => {
      return lifecycle.refuse(store, run_id, chosen ?? "", error)
    }
  }
  defer {
    let _ = lifecycle.release_lock(link, host, desired.install_root, run_id, state_dir, held)
  }
  let target = chosen ?? ""
  let ctx = context(store, host, desired)
  var document: Map[Any] = {schema: lifecycle.SCHEMA, run: run_id, kind: "rollback", release: target, steps: [], markers: markers.service != null}
  let outcome = try {
    document = lifecycle.marked(document, "locked", {})
    lifecycle.write_journal(store, document)?
    let before = facts(inspect(link, host, desired.container)?)
    let seen = observed_of(before)
    if seen != observed {
      Err(lifecycle.failure(label, f"observed state changed since the plan: planned {observed_repr(observed)}, found {observed_repr(seen)}"))?
    }
    document = lifecycle.marked(document, "read", {previous: live_release(ctx, before)?})
    lifecycle.write_journal(store, document)?
    if lifecycle.field(document, "previous") == target {
      Err(lifecycle.failure(label, f"release {target} is already current"))?
    }
    let stage = retained_stage(ctx, target)
    lifecycle.verify_tree(link, host, check.python_str(lifecycle.field(record, "manifest")), stage, state_dir, label)?
    document = lifecycle.marked(document, "verified", {})
    lifecycle.write_journal(store, document)?
    document = lifecycle.marked(document, "mutating", {})
    lifecycle.write_journal(store, document)?
    let activation = activate(ctx, document, target, stage, check.python_str(lifecycle.field(record, "image")), lifecycle.field_text(record, "user"))?
    document = activation.journal
    var result = "rolled-back"
    if activation.problem != null {
      document = lifecycle.note_error(store, document, activation.problem ?? "")?
      let before_id = if before != null { (before ?? blank()).id } else { null }
      let step = revert(ctx, document, before_id)?
      document = step.journal
      let reverted = unstep(step)?
      let previous = if lifecycle.truthy(lifecycle.field(document, "previous")) { check.python_str(lifecycle.field(document, "previous")) } else { "" }
      document = lifecycle.activate_log(store, document, previous, "rollback", reverted, false)?
      lifecycle.write_journal(store, document)?
      result = lifecycle.reverted("rollback", reverted)
    } else {
      let restarted: List[Any] = [desired.container]
      document = lifecycle.marked(document, "healthy", {restarted: restarted})
      lifecycle.write_journal(store, document)?
      document = lifecycle.activate_log(store, document, target, "rollback", "rolled-back", true)?
      lifecycle.write_journal(store, document)?
    }
    result
  }
  close(store, document, outcome, markers)
}
