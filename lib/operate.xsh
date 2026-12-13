##! Operator lifecycle commands addressed by workload id: deploy, rollback, settle, backup, restore and status.

use backup
use check
use container
use inventory
use lifecycle
use records

const TARGET = rx"^([a-z][a-z0-9-]*)(:([a-z][a-z0-9-]*))?$"

## A refusal the operator can fix; usage marks a wrong invocation (exit 2).
export error OperateError = Refused(usage: Bool, message: Str)

## A refusal of the command's state.
export pure refused(message: Str) -> OperateError {
  OperateError.Refused(usage: false, message:)
}

## A refusal of the invocation.
export pure misused(message: Str) -> OperateError {
  OperateError.Refused(usage: true, message:)
}

## Resolve WORKLOAD or WORKLOAD:ENVIRONMENT to its workload record; a workload with one environment needs no name.
export proc resolve(root: Path, inv: inventory.Inventory, spec: Str) [fs, error] -> Result[records.Workload, OperateError] {
  if !TARGET.matches(spec) {
    return Err(misused(f"{check.quote(spec)} is not WORKLOAD or WORKLOAD:ENVIRONMENT"))
  }
  let colon = spec.find(":")
  let workload = if colon == null { spec } else { spec.byte_slice(0, length: colon ?? 0) }
  var environment = if colon == null { "" } else { spec.byte_slice((colon ?? 0) + 1, length: spec.byte_len() - (colon ?? 0) - 1) }
  if colon == null {
    let names = match records.workload_environments(root, workload) {
      Ok(found) => found
      Err(error) => {
        return Err(refused(error.message))
      }
    }
    if names.len() != 1 {
      let choices = [f"{workload}:{name}" for name in names].join(", ")
      return Err(misused(f"{workload} has several environments; name one of {choices}"))
    }
    environment = names[0]
  }
  match records.load_workload(root, workload, environment, inv) {
    Ok(found) => Ok(found)
    Err(error) => Err(refused(error.message))
  }
}

const ORIGIN = rx"^https?://[A-Za-z0-9.-]+(:[0-9]+)?$"
const DEPLOYED = ["deployed", "no-op", "recovered"]
const ROLLED_BACK = ["rolled-back"]

## A finished deploy or rollback: its receipt, the notes for the operator and whether it reached the result the command wants.
export type Outcome = {receipt: lifecycle.Receipt, notes: List[Str], ok: Bool}

## What settle did: the result of the interrupted run it settled and the artifact release the target now keeps.
export type Settled = {result: Str?, kept: Str?}

## An unsettled run the local journal records, with the steps it finished.
export type Interrupted = {run: Str, steps: List[Str]}

## A target's live release, health, selection, journal, activations, retained releases and backups.
export type TargetStatus = {
  target: Str,
  kind: Str,
  production: Bool,
  release: Str?,
  health_error: Str?,
  preparation: List[Str],
  observed: Map[Any],
  selected: records.Selected?,
  in_progress: Interrupted?,
  activations: List[Map[Any]],
  pending_markers: Int,
  marker_service: Str?,
  rollback_to: Str?,
  recorded_releases: List[Str],
  backups: List[Any]?,
}

# The text of a lifecycle failure.
pure message_of(error: lifecycle.LifecycleError) -> Str {
  match error {
    lifecycle.LifecycleError.Failed {message, ..} => message
    lifecycle.LifecycleError.Fault {message} => message
  }
}

# A lifecycle failure as the refusal the operator reads.
pure failed(error: lifecycle.LifecycleError) -> OperateError {
  refused(message_of(error))
}

# A host error on a path as "[Errno N] STRERROR: 'PATH'", such as "[Errno 2] No such file or directory: 'PATH'".
pure os_message(message: Str, where: Str) -> Str {
  let marker = " (os error "
  guard let at = message.find(marker) else {
    return message
  }
  let rest = message.byte_slice(at + marker.byte_len(), length: message.byte_len() - at - marker.byte_len())
  let number = lifecycle.before(rest, ")")
  f"[Errno {number}] {check.os_detail(message)}: {check.quote(where)}"
}

# The first twelve characters, as a short digest.
pure short(text: Str) -> Str {
  if text.byte_len() > 12 { text.byte_slice(0, length: 12) } else { text }
}

pure selected_of(workload: records.Workload) -> records.Selected? {
  match workload {
    records.Native(desired) => desired.selected
    records.Container(desired) => desired.selected
  }
}

pure marker_service(workload: records.Workload) -> Str? {
  match workload {
    records.Native(desired) => desired.marker_service
    records.Container(desired) => desired.marker_service
  }
}

# Refuse a production target unless the operator confirmed it.
pure confirm(workload: records.Workload, yes: Bool) -> Result[Unit, OperateError] {
  let target = records.workload_target(workload)
  if !target.disposable and !yes {
    return Err(misused(f"{records.label(target)} is a production target; pass --yes to confirm"))
  }
  Ok()
}

# The host a workload environment is placed on.
pure placed(inv: inventory.Inventory, workload: records.Workload) -> Result[inventory.Host, OperateError] {
  let target = records.workload_target(workload)
  guard let host = inv.hosts.get(target.host) else {
    return Err(refused(f"{records.label(target)}: unknown host {check.quote(target.host)}"))
  }
  Ok(host)
}

# The store entry of an archive packaged for one workload environment.
pure entry(state: Path, sha256: Str, workload: Str, environment: Str) -> Path {
  fp"{state}/artifacts/{sha256}/{workload}.{environment}"
}

## The archive file a descriptor names beside itself.
export pure archive_of(descriptor: records.Descriptor) -> Path {
  fp"{Path(descriptor.descriptor_path).parent()}/{descriptor.archive_path}"
}

## The sha256 of a descriptor file's bytes, which a committed selection names.
export proc descriptor_sha256(descriptor: records.Descriptor) [fs, error] -> Result[Str, OperateError] {
  match hash.sha256(Path(descriptor.descriptor_path)) {
    Ok(digest) => Ok(digest.hex())
    Err(error) => Err(refused(os_message(error.message, descriptor.descriptor_path)))
  }
}

## The inventory line that selects a descriptor.
export proc selection_line(descriptor: records.Descriptor) [fs, error] -> Result[Str, OperateError] {
  let digest = descriptor_sha256(descriptor)?
  Ok(f"artifact = {{ release = \"{descriptor.release}\", sha256 = \"{descriptor.archive_sha256}\", descriptor = \"{digest}\" }}")
}

proc read_file(source: Path) [fs, error] -> Result[Bytes, OperateError] {
  match source.read_bytes() {
    Ok(data) => Ok(data)
    Err(error) => Err(refused(os_message(error.message, source.display())))
  }
}

proc verify(descriptor: records.Descriptor, bundle: Path) [fs, error] -> Result[Unit, OperateError] {
  let data = read_file(bundle)?
  match records.verify_archive(descriptor, lifecycle.sha256_hex(data), data.len()) {
    Ok(_) => Ok()
    Err(error) => Err(refused(f"artifact {descriptor.release} failed verification: {error.message}"))
  }
}

proc load(source: Path) [fs, time, error] -> Result[records.Descriptor, OperateError] {
  match records.load_descriptor(source) {
    Ok(found) => Ok(found)
    Err(error) => Err(refused(error.message))
  }
}

proc store_bytes(directory: Path, name: Str, data: Bytes) [fs, process, error] -> Result[Unit, OperateError] {
  match lifecycle.atomic_bytes(directory, name, data) {
    Ok(_) => Ok()
    Err(error) => Err(failed(error))
  }
}

proc random_suffix() [fs, error] -> Result[Str, OperateError] {
  match lifecycle.token(4) {
    Ok(found) => Ok(found)
    Err(error) => Err(failed(error))
  }
}

## Copy a verified descriptor and archive into the content-addressed store; return the stored descriptor.
export proc import_artifact(state: Path, source: Path) [fs, io, process, time, error] -> Result[records.Descriptor, OperateError] {
  let descriptor_path = if source.is_dir() ?? false { fp"{source}/artifact.json" } else { source }
  let found = load(descriptor_path)?
  verify(found, archive_of(found))?
  let selected = records.Selected(release: found.release, sha256: found.archive_sha256, descriptor: descriptor_sha256(found)?)
  let destination = entry(state, found.archive_sha256, found.workload, found.environment)
  if destination.is_dir() ?? false {
    match existing_entry(state, destination, selected, found) {
      Ok(stored) => {
        return refresh_descriptor(state, stored, found, descriptor_path, selected)
      }
      Err(_) => {
        if let Err(error) = destination.remove() {
          return Err(refused(os_message(error.message, destination.display())))
        }
      }
    }
  }
  let parent = destination.parent()
  if let Err(error) = parent.mkdir(parents: true) {
    if !(parent.is_dir() ?? false) {
      return Err(refused(os_message(error.message, parent.display())))
    }
  }
  let staging = fp"{parent}/.{destination.name()}.{random_suffix()?}"
  defer {
    let _ = staging.remove()
    let _ = parent.remove_dir()
  }
  store_bytes(staging, "artifact.json", read_file(descriptor_path)?)?
  let copy = fp"{staging}/{found.archive_path}"
  store_bytes(copy.parent(), copy.name(), read_file(archive_of(found))?)?
  if let Err(error) = staging.rename(to: destination) {
    if !(destination.is_dir() ?? false) {
      return Err(refused(os_message(error.message, staging.display())))
    }
  }
  stored_artifact(state, selected, found.workload, found.environment)
}

# The stored entry of an archive, checked against the descriptor it holds.
proc existing_entry(state: Path, destination: Path, selected: records.Selected, found: records.Descriptor) [fs, time, error] -> Result[records.Descriptor, OperateError] {
  let held = fp"{destination}/artifact.json"
  guard let digest = hash.sha256(held) else { |error|
    return Err(refused(os_message(error.message, held.display())))
  }
  stored_artifact(state, records.Selected(release: selected.release, sha256: selected.sha256, descriptor: digest.hex()), found.workload, found.environment)
}

# Keep the stored descriptor equal to the one being imported; the archive bytes are the same by digest.
proc refresh_descriptor(state: Path, stored: records.Descriptor, found: records.Descriptor, descriptor_path: Path, selected: records.Selected) [fs, io, process, time, error] -> Result[records.Descriptor, OperateError] {
  let document = read_file(descriptor_path)?
  let stored_path = Path(stored.descriptor_path)
  if read_file(stored_path)? == document {
    return Ok(stored)
  }
  let directory = stored_path.parent()
  let copy = fp"{directory}/{found.archive_path}"
  if !(copy.is_file() ?? false) {
    store_bytes(copy.parent(), copy.name(), read_file(archive_of(found))?)?
  }
  store_bytes(directory, "artifact.json", document)?
  eprint f"iac: replaced the stored descriptor of {found.workload}:{found.environment} {found.release} ({short(found.archive_sha256)}); the archive bytes are unchanged"
  stored_artifact(state, selected, found.workload, found.environment)
}

## The stored descriptor of an archive packaged for workload:environment; each environment keeps its own descriptor under the archive digest.
export proc stored_artifact(state: Path, selected: records.Selected, workload: Str, environment: Str) [fs, time, error] -> Result[records.Descriptor, OperateError] {
  let held = fp"{entry(state, selected.sha256, workload, environment)}/artifact.json"
  if !(held.is_file() ?? false) {
    return Err(refused(f"selected artifact {selected.release} ({short(selected.sha256)}) is not in the local store; import it with --artifact PATH"))
  }
  let found = load(held)?
  if found.release != selected.release or found.archive_sha256 != selected.sha256 {
    return Err(refused(f"stored artifact {short(selected.sha256)} does not match the selected release {selected.release}"))
  }
  let digest = descriptor_sha256(found)?
  if digest != selected.descriptor {
    return Err(refused(f"the stored descriptor of {workload}:{environment} {selected.release} ({short(digest)}) is not the selected descriptor {short(selected.descriptor)}; import the selected artifact with --artifact PATH or commit the new selection"))
  }
  verify(found, archive_of(found))?
  Ok(found)
}

## The selected artifact from the local store, fetched first from the target's retained copy when this controller lacks it.
export proc selected_artifact(state: Path, workload: records.Workload, host: inventory.Host, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[records.Descriptor, OperateError] {
  let target = records.workload_target(workload)
  guard let selected = selected_of(workload) else {
    return Err(refused(f"{records.label(target)} has no selected artifact"))
  }
  if !(fp"{entry(state, selected.sha256, target.workload, target.environment)}/artifact.json".is_file() ?? false) {
    let fetched = fp"{state}/fetched/{selected.release}.{random_suffix()?}"
    defer {
      let _ = fetched.remove()
    }
    if let Err(error) = lifecycle.fetch_artifact(link, host, backup.lock_root(workload), selected.release, fetched) {
      return Err(refused(f"selected artifact {selected.release} ({short(selected.sha256)}) is not in the local store and could not be fetched from {host.id}: {message_of(error)}; import it with --artifact PATH"))
    }
    let _ = import_artifact(state, fetched)?
  }
  stored_artifact(state, selected, target.workload, target.environment)
}

# The Stats origin the inventory records.
proc stats_origin(root: Path) [fs, error] -> Result[Str, OperateError] {
  let where = fp"{root}/inventory/shared/stats.toml"
  guard let text = where.read_text() else { |error|
    return Err(refused(f"{where}: {os_message(error.message, where.display())}"))
  }
  guard let decoded = toml.decode(text) else { |error|
    return Err(refused(f"{where}: {error.message}"))
  }
  let origin = lifecycle.field_text(lifecycle.table_of(decoded) ?? {}, "origin") ?? ""
  if !ORIGIN.matches(origin) {
    return Err(refused(f"{where}: origin must be an http(s) origin"))
  }
  Ok(origin)
}

## Where the Stats deploy credential of a service lives.
export proc credential_path(service: Str) [env] -> Path {
  fp"{env.get("HOME") ?? ""}/.config/iac/stats/{service}-deploy.json"
}

# JSON text of a decoded value with ", " and ": " separators and every character outside printable ASCII escaped as \uXXXX.
pure python_json(value: Any) -> Str {
  let table = lifecycle.table_of(value)
  if table != null {
    let pairs = [f"{lifecycle.ascii(json.encode(key) ?? "")}: {python_json(item)}" for {key, value: item} in table ?? {}]
    return "{" + pairs.join(", ") + "}"
  }
  let entries = lifecycle.items(value)
  if !entries.is_empty() {
    return "[" + [python_json(item) for item in entries].join(", ") + "]"
  }
  lifecycle.ascii(json.encode(value) ?? "null")
}

# How a Stats answer settles a marker: 200 and 201 deliver it, a client error other than 408 and 429 rejects it, anything else leaves it pending.
pure answered(status: Int) -> Result[Unit, lifecycle.MarkerError] {
  if status == 200 or status == 201 {
    return Ok()
  }
  if status >= 400 and status < 500 and status != 408 and status != 429 {
    return Err(lifecycle.MarkerError.Rejected(message: f"Stats refused the marker with {status}"))
  }
  Err(lifecycle.MarkerError.Undelivered(message: f"Stats answered {status}"))
}

## Post a marker to Stats with the service deploy credential; a failure leaves the marker pending.
export proc post_marker(service: Str, origin: Str, marker: lifecycle.Marker) [env, fs, net, process, time, error] -> Result[Unit, lifecycle.MarkerError] {
  let where = credential_path(service)
  if !(where.exists() ?? false) {
    return Err(lifecycle.MarkerError.Undelivered(message: f"Stats deploy credential {where} is missing"))
  }
  guard let text = where.read_text() else { |error|
    return Err(lifecycle.MarkerError.Undelivered(message: os_message(error.message, where.display())))
  }
  guard let decoded = json.decode(text) else { |error|
    return Err(lifecycle.MarkerError.Undelivered(message: error.message))
  }
  let credential = lifecycle.table_of(decoded) ?? {}
  let token = lifecycle.field_text(credential, "deployToken")
  let hosts = lifecycle.field(credential, "hostIds")
  if token == null or lifecycle.items(hosts).is_empty() {
    return Err(lifecycle.MarkerError.Undelivered(message: f"Stats deploy credential {where} has no deployToken and hostIds"))
  }
  let body = f"{{\"markerId\": {python_json(marker.id)}, \"version\": {python_json(marker.version)}, \"message\": {python_json(marker.message)}, \"hostIds\": {python_json(hosts)}, \"atMs\": {marker.at_ms}}}"
  let headers = [
    {name: "authorization", value: f"Bearer {token ?? ""}"},
    {name: "content-type", value: "application/json"},
    {name: "accept", value: "application/json"},
  ]
  match net.request({url: f"{origin}/ingest/services/{service}/deployments", method: "POST", headers: headers, body: bytes.from_text(body), timeout: 10s}) {
    Ok(response) => answered(response.status)
    Err(error) => Err(lifecycle.MarkerError.Undelivered(message: f"Stats is unreachable: {error.message}"))
  }
}

## The marker emitter of a workload environment: none without a Stats marker service.
export proc markers(root: Path, workload: records.Workload, emit: lifecycle.Emit) [fs, error] -> Result[lifecycle.Markers, OperateError] {
  guard let service = marker_service(workload) else {
    return Ok(lifecycle.no_markers())
  }
  let origin = stats_origin(root)?
  Ok(lifecycle.Markers(service:, origin:, emit:))
}

# Settle the target's interrupted run, if any; the result it was settled as.
proc settle_target(link: lifecycle.Link, host: inventory.Host, workload: records.Workload, state_dir: Path, takeover: Str?) [env, fs, process, time, error] -> Result[Str?, OperateError] {
  let settled = match workload {
    records.Native(desired) => lifecycle.settle_native(link, host, desired, state_dir, takeover: takeover)
    records.Container(desired) => container.settle(link, host, desired, state_dir, takeover: takeover)
  }
  match settled {
    Ok(result) => Ok(result)
    Err(error) => Err(failed(error))
  }
}

# What the target runs now.
proc observation(link: lifecycle.Link, host: inventory.Host, workload: records.Workload) [env, fs, process, time, error] -> Result[backup.Observation, OperateError] {
  match workload {
    records.Native(desired) => match lifecycle.observe(link, host, desired.root, desired.config) {
      Ok(found) => Ok(backup.NativeState(found))
      Err(error) => Err(failed(error))
    }
    records.Container(desired) => match container.observe(link, host, desired.container) {
      Ok(found) => Ok(backup.ContainerState(found))
      Err(error) => Err(failed(error))
    }
  }
}

proc new_run() [fs, time, error] -> Result[Str, OperateError] {
  match lifecycle.new_run() {
    Ok(found) => Ok(found)
    Err(error) => Err(failed(error))
  }
}

## The native deploy plan of a workload environment for one artifact.
export pure native_plan(desired: records.Desired, descriptor: records.Descriptor, run_id: Str, observed: lifecycle.Observed) -> lifecycle.Plan {
  lifecycle.Plan(
    target: desired.target,
    descriptor:,
    root: desired.root,
    run: run_id,
    observed:,
    services: desired.services,
    config: desired.config,
    probe: desired.probe,
    retain: desired.retain,
    restart: desired.restart,
    restart_on_release: desired.restart_on_release,
    account: desired.account,
    secrets: desired.secrets,
  )
}

## The container deploy plan of a workload environment for one artifact.
export pure container_plan(desired: records.ContainerDesired, descriptor: records.Descriptor, run_id: Str, observed: container.Observed) -> container.Plan {
  container.Plan(
    target: desired.target,
    descriptor:,
    run: run_id,
    observed:,
    mode: desired.mode,
    container: desired.container,
    port: desired.port,
    health_host: desired.health_host,
    install_root: desired.install_root,
    staging_root: desired.staging_root,
    activator: desired.activator,
    mounts: desired.mounts,
    probe: desired.probe,
    retain: lifecycle.RETAIN_CONTAINER,
  )
}

pure same_selection(chosen: records.Selected?, sha256: Str, digest: Str) -> Bool {
  guard let wanted = chosen else {
    return false
  }
  wanted.sha256 == sha256 and wanted.descriptor == digest
}

# The artifact a deploy installs: the one given, or the selected one.
proc deploy_artifact(state: Path, workload: records.Workload, host: inventory.Host, artifact: Path?, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[records.Descriptor, OperateError] {
  guard let source = artifact else {
    if selected_of(workload) == null {
      return Err(misused(f"{records.label(records.workload_target(workload))} has no selected artifact; pass --artifact PATH"))
    }
    return selected_artifact(state, workload, host, link)
  }
  import_artifact(state, source)
}

## Deploy WORKLOAD[:ENV]: the artifact given, or the selected one from the local store.
export proc deploy(root: Path, inv: inventory.Inventory, spec: Str, state: Path, artifact: Path?, yes: Bool, link: lifecycle.Link, emit: lifecycle.Emit) [env, fs, io, net, process, time, error] -> Result[Outcome, OperateError] {
  let workload = resolve(root, inv, spec)?
  deploy_workload(root, inv, workload, state, artifact, yes, link, emit)
}

## Deploy a resolved workload environment.
export proc deploy_workload(root: Path, inv: inventory.Inventory, workload: records.Workload, state: Path, artifact: Path?, yes: Bool, link: lifecycle.Link, emit: lifecycle.Emit) [env, fs, io, net, process, time, error] -> Result[Outcome, OperateError] {
  confirm(workload, yes)?
  let target = records.workload_target(workload)
  let host = placed(inv, workload)?
  let descriptor = deploy_artifact(state, workload, host, artifact, link)?
  var notes: List[Str] = []
  if artifact != null and !same_selection(selected_of(workload), descriptor.archive_sha256, descriptor_sha256(descriptor)?) {
    notes += [f"{records.label(target)} deploys {descriptor.release} by explicit --artifact; record it in inventory/workloads/{target.workload}.toml as {selection_line(descriptor)?}"]
  }
  let life = fp"{state}/lifecycle"
  let marking = markers(root, workload, emit)?
  let _ = settle_target(link, host, workload, life, null)?
  let run_id = new_run()?
  let bundle = archive_of(descriptor)
  let sent = match workload {
    records.Container(desired) => match container.observe(link, host, desired.container) {
      Ok(observed) => container.deploy(link, host, container_plan(desired, descriptor, run_id, observed), bundle, life, marking)
      Err(error) => Err(error)
    }
    records.Native(desired) => match lifecycle.observe(link, host, desired.root, desired.config) {
      Ok(observed) => lifecycle.deploy(link, host, native_plan(desired, descriptor, run_id, observed), bundle, life, marking)
      Err(error) => Err(error)
    }
  }
  match sent {
    Ok(receipt) => Ok(Outcome(receipt:, notes:, ok: receipt.result in DEPLOYED))
    Err(error) => Err(failed(error))
  }
}

## Roll WORKLOAD[:ENV] back to its verified previous release, or to the named one.
export proc rollback(root: Path, inv: inventory.Inventory, spec: Str, state: Path, release: Str?, yes: Bool, link: lifecycle.Link, emit: lifecycle.Emit) [env, fs, io, net, process, time, error] -> Result[Outcome, OperateError] {
  let workload = resolve(root, inv, spec)?
  confirm(workload, yes)?
  let host = placed(inv, workload)?
  let life = fp"{state}/lifecycle"
  let marking = markers(root, workload, emit)?
  let _ = settle_target(link, host, workload, life, null)?
  let run_id = new_run()?
  let sent = match workload {
    records.Container(desired) => match container.observe(link, host, desired.container) {
      Ok(observed) => container.rollback(link, host, desired, life, run_id, observed, release, marking)
      Err(error) => Err(error)
    }
    records.Native(desired) => match lifecycle.observe(link, host, desired.root, desired.config) {
      Ok(observed) => lifecycle.rollback(link, host, desired, life, run_id, observed, release, marking)
      Err(error) => Err(error)
    }
  }
  match sent {
    Ok(receipt) => Ok(Outcome(receipt:, notes: [], ok: receipt.result in ROLLED_BACK))
    Err(error) => Err(failed(error))
  }
}

## Settle the target's interrupted run and give the target the selected artifact this controller holds; takeover names a run whose controller the operator knows is gone.
export proc settle(root: Path, inv: inventory.Inventory, spec: Str, state: Path, takeover: Str?, yes: Bool, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[Settled, OperateError] {
  let named = takeover ?? ""
  if takeover != null and !lifecycle.RUN.matches(named) {
    return Err(misused(f"{check.quote(named)} is not a run identity"))
  }
  let workload = resolve(root, inv, spec)?
  confirm(workload, yes)?
  let target = records.workload_target(workload)
  let host = placed(inv, workload)?
  let result = settle_target(link, host, workload, fp"{state}/lifecycle", takeover)?
  guard let selected = selected_of(workload) else {
    return Ok(Settled(result:, kept: null))
  }
  if !(fp"{entry(state, selected.sha256, target.workload, target.environment)}/artifact.json".is_file() ?? false) {
    return Ok(Settled(result:, kept: null))
  }
  let descriptor = stored_artifact(state, selected, target.workload, target.environment)?
  match lifecycle.keep_artifact(link, host, backup.lock_root(workload), descriptor, archive_of(descriptor)) {
    Ok(given) => Ok(Settled(result:, kept: if given { descriptor.release } else { null }))
    Err(error) => Err(failed(error))
  }
}

## Back up WORKLOAD[:ENV]'s application state into the local store.
export proc backup_target(root: Path, inv: inventory.Inventory, spec: Str, state: Path, yes: Bool, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[backup.BackupRecord, OperateError] {
  let workload = resolve(root, inv, spec)?
  backup_workload(inv, workload, state, yes, link)
}

# Refuse a workload environment that declares no backup.
pure backed_up(workload: records.Workload) -> Result[Unit, OperateError] {
  if backup.workload_backup(workload) == null {
    let target = records.workload_target(workload)
    return Err(refused(f"{records.label(target)} declares no backup in inventory/workloads/{target.workload}.toml"))
  }
  Ok()
}

## Back up a resolved workload environment.
export proc backup_workload(inv: inventory.Inventory, workload: records.Workload, state: Path, yes: Bool, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[backup.BackupRecord, OperateError] {
  confirm(workload, yes)?
  backed_up(workload)?
  let host = placed(inv, workload)?
  let life = fp"{state}/lifecycle"
  let _ = settle_target(link, host, workload, life, null)?
  let run_id = new_run()?
  let observed = observation(link, host, workload)?
  match backup.backup(link, host, workload, life, run_id, observed) {
    Ok(record) => Ok(record)
    Err(error) => Err(failed(error))
  }
}

## Restore a stored backup of WORKLOAD[:ENV] by its digest; return the release that runs on it.
export proc restore(root: Path, inv: inventory.Inventory, spec: Str, state: Path, digest: Str, yes: Bool, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[Str, OperateError] {
  if !lifecycle.SHA256.matches(digest) {
    return Err(misused(f"{check.quote(digest)} is not a 64-hex backup digest"))
  }
  let workload = resolve(root, inv, spec)?
  restore_workload(inv, workload, state, digest, yes, link)
}

## Restore a stored backup of a resolved workload environment.
export proc restore_workload(inv: inventory.Inventory, workload: records.Workload, state: Path, digest: Str, yes: Bool, link: lifecycle.Link) [env, fs, io, process, time, error] -> Result[Str, OperateError] {
  confirm(workload, yes)?
  backed_up(workload)?
  let host = placed(inv, workload)?
  let life = fp"{state}/lifecycle"
  let _ = settle_target(link, host, workload, life, null)?
  let run_id = new_run()?
  let observed = observation(link, host, workload)?
  match backup.restore(link, host, workload, life, run_id, observed, digest) {
    Ok(release) => Ok(release)
    Err(error) => Err(failed(error))
  }
}

# The unsettled run a journal records, or null.
pure interrupted(journal: Map[Any]) -> Interrupted? {
  let result = lifecycle.field_text(journal, "result") ?? ""
  let run_id = lifecycle.field(journal, "run")
  if result in lifecycle.SETTLED or !lifecycle.truthy(run_id) or lifecycle.int_of(lifecycle.field(journal, "schema")) != lifecycle.SCHEMA {
    return null
  }
  Interrupted(run: check.python_str(run_id), steps: lifecycle.strings(lifecycle.field(journal, "steps")))
}

## Live release and health, the local journal, activations, pending markers and retained releases of WORKLOAD[:ENV].
export proc status(root: Path, inv: inventory.Inventory, spec: Str, state: Path, link: lifecycle.Link) [env, fs, process, time, error] -> Result[TargetStatus, OperateError] {
  let workload = resolve(root, inv, spec)?
  let target = records.workload_target(workload)
  let label = records.label(target)
  let host = placed(inv, workload)?
  let life = fp"{state}/lifecycle"
  guard let store = lifecycle.attach(lifecycle.new_store(link, life, label), host, backup.lock_root(workload), push: false) else { |error|
    return Err(failed(error))
  }
  var observed: Map[Any] = {}
  var live: Str? = null
  match workload {
    records.Container(desired) => {
      guard let found = container.observe(link, host, desired.container) else { |error|
        return Err(failed(error))
      }
      observed = container.observed_json(found)
      guard let release = container.probe_release(link, host, desired.probe) else { |error|
        return Err(failed(error))
      }
      live = release
    }
    records.Native(desired) => {
      guard let found = lifecycle.observe(link, host, desired.root, desired.config) else { |error|
        return Err(failed(error))
      }
      observed = lifecycle.observed_json(found)
      live = found.current
    }
  }
  guard let health = lifecycle.probe_error(link, host, backup.workload_probe(workload), live) else { |error|
    return Err(failed(error))
  }
  var preparation: List[Str] = []
  if let records.Native(desired) = workload {
    guard let problems = lifecycle.prepare(link, host, desired.account, desired.secrets, false) else { |error|
      return Err(failed(error))
    }
    preparation = problems
  }
  guard let activations = lifecycle.activations(store) else { |error|
    return Err(failed(error))
  }
  guard let journal = lifecycle.journal(store) else { |error|
    return Err(failed(error))
  }
  guard let retained = lifecycle.recorded_releases(store) else { |error|
    return Err(failed(error))
  }
  guard let rollback_to = lifecycle.previous_release(store, live) else { |error|
    return Err(failed(error))
  }
  var recent: List[Map[Any]] = []
  var index = if activations.len() > 5 { activations.len() - 5 } else { 0 }
  while index < activations.len() {
    recent += [activations[index]]
    index += 1
  }
  var pending = 0
  for item in activations {
    if lifecycle.field_text(item, "marker") == "pending" {
      pending += 1
    }
  }
  var kept: List[Any]? = null
  if backup.workload_backup(workload) != null {
    guard let taken = backup.backups(link, life, label) else { |error|
      return Err(failed(error))
    }
    var last: List[Any] = []
    var at = if taken.len() > 3 { taken.len() - 3 } else { 0 }
    while at < taken.len() {
      last += [taken[at]]
      at += 1
    }
    kept = last
  }
  Ok(TargetStatus(
    target: label,
    kind: records.workload_kind(workload),
    production: !target.disposable,
    release: live,
    health_error: health,
    preparation:,
    observed:,
    selected: selected_of(workload),
    in_progress: interrupted(journal),
    activations: recent,
    pending_markers: pending,
    marker_service: marker_service(workload),
    rollback_to:,
    recorded_releases: retained,
    backups: kept,
  ))
}

## The JSON document of a status.
export pure status_json(found: TargetStatus) -> Map[Any] {
  var document: Map[Any] = {
    target: found.target,
    kind: found.kind,
    production: found.production,
    release: found.release,
    healthy: found.health_error == null,
    health_error: found.health_error,
    preparation: found.preparation,
    observed: found.observed,
    selected: null,
    in_progress: null,
    activations: found.activations,
    pending_markers: found.pending_markers,
    marker_service: found.marker_service,
    rollback_to: found.rollback_to,
    recorded_releases: found.recorded_releases,
    backups: found.backups,
  }
  if let chosen = found.selected {
    let selection: Map[Any] = {release: chosen.release, sha256: chosen.sha256, descriptor: chosen.descriptor}
    document["selected"] = selection
  }
  if let unsettled = found.in_progress {
    let progress: Map[Any] = {run: unsettled.run, steps: unsettled.steps}
    document["in_progress"] = progress
  }
  document
}

## The operator text of a status.
export pure render_status(found: TargetStatus) -> Str {
  let production = if found.production { ", production" } else { "" }
  let release = found.release ?? ""
  let shown = if release == "" { "unknown" } else { release }
  let health = if found.health_error == null { "healthy" } else { f"unhealthy: {found.health_error ?? ""}" }
  var lines = [f"{found.target} ({found.kind}{production})", f"  release   {shown} ({health})"]
  if let chosen = found.selected {
    let running = if chosen.release == release and release != "" { "running" } else { "not running" }
    lines += [f"  selected  {chosen.release} ({running})"]
  } else {
    lines += ["  selected  none recorded"]
  }
  for problem in found.preparation {
    lines += [f"  prepare   {problem}"]
  }
  if let progress = found.in_progress {
    lines += [f"  interrupted run {progress.run}: {progress.steps.join(", ")}"]
  }
  let rollback_to = found.rollback_to ?? ""
  lines += [f"  rollback  {if rollback_to == "" { "no verified previous release" } else { rollback_to }}"]
  let service = found.marker_service ?? ""
  if service != "" {
    lines += [f"  markers   {found.pending_markers} pending for Stats service {service}"]
  }
  if let taken = found.backups {
    if taken.is_empty() {
      lines += ["  backup    none taken"]
    }
    var at = taken.len() - 1
    while at >= 0 {
      let item = lifecycle.table_of(taken[at]) ?? {}
      lines += [f"  backup    {check.python_str(lifecycle.field(item, "digest"))} of {check.python_str(lifecycle.field(item, "release"))} ({check.python_str(lifecycle.field(item, "run"))})"]
      at -= 1
    }
  }
  var index = found.activations.len() - 1
  while index >= 0 {
    let item = found.activations[index]
    lines += [f"  {check.python_str(lifecycle.field(item, "id"))}  {check.python_str(lifecycle.field(item, "kind"))} {check.python_str(lifecycle.field(item, "result"))} {check.python_str(lifecycle.field(item, "release"))} marker {check.python_str(lifecycle.field(item, "marker"))}"]
    index -= 1
  }
  lines.join("\n")
}
