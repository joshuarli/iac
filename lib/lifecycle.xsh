##! The release lifecycle of one target: the target lock and run claim, the journal kept on the target and the controller, install, atomic switch, revert and settle.

use check
use files
use inventory
use records
use transport

## The schema of every lifecycle state file.
export const SCHEMA = 2
## A safe run identity.
export const RUN = rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$"
## Seconds an activator may run.
export const CONTAINER_TIMEOUT = 600
## Releases a container target retains.
export const RETAIN_CONTAINER = 2
## Milliseconds between readiness probes of a restarted service.
export const PROBE_RETRY_MS = 2000
## A sha256 digest in hex.
export const SHA256 = rx"^[0-9a-f]{64}$"
## Every result that settles a journal.
export const SETTLED = ["deployed", "no-op", "recovered", "rolled-back", "rollback-failed", "failed", "abandoned", "superseded"]
const HEX = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
const PLACEHOLDER = rx"\{([a-z_]+)\}"

## A lifecycle step that failed at a location; a fault is a local state or IO failure that no lifecycle step recovers from.
export error LifecycleError = Failed(location: Str, detail: Str, message: Str) | Fault(message: Str)

## The failure of one location.
export pure failure(location: Str, detail: Str) -> LifecycleError {
  LifecycleError.Failed(location:, detail:, message: f"{location}: {detail}")
}

## A local state or IO failure.
export pure fault(message: Str) -> LifecycleError {
  LifecycleError.Fault(message:)
}

## What failed, without its location; a fault's whole message.
export pure detail(error: LifecycleError) -> Str {
  match error {
    LifecycleError.Failed {detail, ..} => detail
    LifecycleError.Fault {message} => message
  }
}

## Whether an error is a local fault rather than a failure of a lifecycle step.
export pure is_fault(error: LifecycleError) -> Bool {
  match error {
    LifecycleError.Fault {..} => true
    LifecycleError.Failed {..} => false
  }
}

## Run a script on a host with a timeout in seconds and optional stdin text.
export type Run = proc(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError]
## Copy a local file to an absolute path on a host.
export type Upload = proc(hosts: Map[inventory.Host], host: inventory.Host, source: Path, destination: Str, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError]
## Copy an absolute path of a host to a local file.
export type Download = proc(hosts: Map[inventory.Host], host: inventory.Host, source: Str, destination: Path, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError]
## Read a monotonic clock in milliseconds.
export type Clock = proc() [env, fs, process, time, error] -> Result[Int, Error]
## Wait a number of milliseconds.
export type Pause = proc(ms: Int) [env, fs, process, time, error] -> Result[Unit, Error]

## How the engine reaches targets and time.
export type Link = {hosts: Map[inventory.Host], run: Run, upload: Upload, download: Download, clock: Clock, pause: Pause, probe_retry_ms: Int}

## Run a script through the host transport.
export proc remote_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  transport.command(hosts, host, script, timeout:, stdin:)
}

## Upload through the host transport.
export proc remote_upload(hosts: Map[inventory.Host], host: inventory.Host, source: Path, destination: Str, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  transport.upload(hosts, host, source, destination, timeout:)
}

## Download through the host transport.
export proc remote_download(hosts: Map[inventory.Host], host: inventory.Host, source: Str, destination: Path, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  transport.download(hosts, host, source, destination, timeout:)
}

## The process monotonic clock in milliseconds.
export proc monotonic_ms() [env, fs, process, time, error] -> Result[Int, Error] {
  Ok(time.monotonic()? / 1000000)
}

## Sleep for a number of milliseconds.
export proc sleep_ms(ms: Int) [env, fs, process, time, error] -> Result[Unit, Error] {
  time.sleep(time.millis(ms))
}

## The production link: the host transport and the process clock.
export pure production(hosts: Map[inventory.Host]) -> Link {
  Link(hosts:, run: remote_run, upload: remote_upload, download: remote_download, clock: monotonic_ms, pause: sleep_ms, probe_retry_ms: PROBE_RETRY_MS)
}

## One Stats deploy marker.
export type Marker = {id: Str, version: Str, message: Str, at_ms: Int}

## Stats refused a marker for good, or it could not be delivered now.
export error MarkerError = Rejected(message: Str) | Undelivered(message: Str)

## Deliver one marker to the Stats origin for a service.
export type Emit = proc(service: Str, origin: Str, marker: Marker) [env, fs, net, process, time, error] -> Result[Unit, MarkerError]

## The marker emitter of a workload; a null service emits nothing.
export type Markers = {service: Str?, origin: Str, emit: Emit}

## A marker emitter that never sends.
export proc no_emit(service: Str, origin: Str, marker: Marker) [env, fs, net, process, time, error] -> Result[Unit, MarkerError] {
  Err(MarkerError.Undelivered(message: "no marker service"))
}

## No marker service.
export pure no_markers() -> Markers {
  Markers(service: null, origin: "", emit: no_emit)
}

## Counts of one marker synchronisation.
export type MarkerCounts = {recorded: Int, pending: Int, rejected: Int}

## A run's receipt.
export type Receipt = {target: Str, run: Str, release: Str, result: Str, previous: Str?, restarted: List[Str], marker: Str?, errors: List[Str]}

## The JSON form of a receipt.
export pure receipt_json(receipt: Receipt) -> Map[Any] {
  {
    schema: SCHEMA,
    target: receipt.target,
    run: receipt.run,
    release: receipt.release,
    result: receipt.result,
    previous: receipt.previous,
    restarted: receipt.restarted,
    marker: receipt.marker,
    errors: receipt.errors,
  }
}

## The digest of one config file as observed on the target.
export type ConfigDigest = {path: Str, digest: Str}

## What a native target runs: its current release and its config digests, sorted by path.
export type Observed = {current: Str?, configs: List[ConfigDigest]}

## A native deploy: the artifact, where it goes and how its services run.
export type Plan = {
  target: records.Target,
  descriptor: records.Descriptor,
  root: Str,
  run: Str,
  observed: Observed,
  services: List[Str],
  config: List[records.ConfigFile],
  probe: records.Probe,
  retain: Int,
  restart: records.Restart?,
  restart_on_release: Bool,
  account: records.Account?,
  secrets: List[records.SecretFile],
}

## Where a store mirrors its state on the target.
export type Remote = {host: inventory.Host, directory: Str}

## Lifecycle state of one target: kept on the target under ROOT/deploy/state and cached in the controller's state directory.
export type Store = {link: Link, state_dir: Path, label: Str, name: Str, remote: Remote?}

# A journal mutation and the failure that stopped it, so the caller keeps the journal a failed step left.
type Step = {journal: Map[Any], result: Str, failure: LifecycleError?}

pure stepped(journal: Map[Any], outcome: Result[Str, LifecycleError]) -> Step {
  match outcome {
    Ok(result) => Step(journal:, result:, failure: null)
    Err(error) => Step(journal:, result: "", failure: error)
  }
}

pure unstep(step: Step) -> Result[Str, LifecycleError] {
  guard let failed = step.failure else {
    return Ok(step.result)
  }
  Err(failed)
}

## An observation as messages show it: {'current': 'RELEASE', 'configs': {'PATH': 'DIGEST'}}, with None for no current release.
export pure observed_repr(observed: Observed) -> Str {
  let configs = [f"{check.quote(item.path)}: {check.quote(item.digest)}" for item in observed.configs].join(", ")
  f"{{'current': {optional_repr(observed.current)}, 'configs': {{{configs}}}}}"
}

pure optional_repr(value: Str?) -> Str {
  guard let found = value else {
    return "None"
  }
  check.quote(found)
}

## The JSON form of an observation.
export pure observed_json(observed: Observed) -> Map[Any] {
  var configs: Map[Any] = {}
  for item in observed.configs {
    configs[item.path] = item.digest
  }
  {current: observed.current, configs: configs}
}

## Fail a run identity that is not safe.
export pure check_run(run_id: Str, label: Str) -> Result[Unit, LifecycleError] {
  if !RUN.matches(run_id) {
    return Err(failure(label, f"run {check.quote(run_id)} is not a safe run identity"))
  }
  Ok()
}

## A new run identity: the UTC time to the microsecond and 8 random hex digits.
export proc new_run() [fs, time, error] -> Result[Str, LifecycleError] {
  guard let stamp = time.format(time.now() * 1000000, "%Y%m%dT%H%M%S%6NZ", utc: true) else { |error|
    return Err(fault(error.message))
  }
  let suffix = token(4)?
  Ok(f"{stamp}-{suffix}")
}

## Random bytes in hex, from the kernel's random source.
export proc token(count: Int) [fs, error] -> Result[Str, LifecycleError] {
  guard let raw = p"/dev/urandom".read_prefix(count) else { |error|
    return Err(fault(error.message))
  }
  Ok([HEX[octet / 16] + HEX[octet % 16] for octet in raw].join(""))
}

## The text before the first separator, or all of it when the separator is absent.
export pure before(text: Str, separator: Str) -> Str {
  guard let at = text.find(separator) else {
    return text
  }
  text.byte_slice(0, length: at)
}

## The text after the first separator, or "" when the separator is absent.
export pure after(text: Str, separator: Str) -> Str {
  guard let at = text.find(separator) else {
    return ""
  }
  let start = at + separator.byte_len()
  text.byte_slice(start, length: text.byte_len() - start)
}

## Everything before the last slash, or the whole text when it has none.
export pure dirname(where: Str) -> Str {
  let parts = where.split("/")
  if parts.len() < 2 {
    return where
  }
  parts[..parts.len() - 1].join("/")
}

pure zero_pad(text: Str, width: Int) -> Str {
  var out = text
  while out.count_chars() < width {
    out = "0" + out
  }
  out
}

## A JSON value as text, or null.
export pure text_of(value: Any) -> Str? {
  match value {
    found is Str => found
    else => null
  }
}

## A JSON value as a list, or empty.
export pure items(value: Any) -> List[Any] {
  match value {
    found is List[Any] => found
    else => []
  }
}

## A JSON value as an object, or null.
export pure table_of(value: Any) -> Map[Any]? {
  if value is Map[Any] {
    match value.require(Map[Any]) {
      Ok(found) => {
        return found
      }
      Err(_) => {
        return null
      }
    }
  }
  null
}

## The objects of a JSON list.
export pure tables(value: Any) -> List[Map[Any]] {
  var out: List[Map[Any]] = []
  for item in items(value) {
    guard let found = table_of(item) else {
      continue
    }
    out += [found]
  }
  out
}

## A key of a JSON object, or null.
export pure field(document: Map[Any], key: Str) -> Any {
  document.get(key) ?? null
}

## A key of a JSON object as text, or null.
export pure field_text(document: Map[Any], key: Str) -> Str? {
  text_of(field(document, key))
}

## Each item of a JSON list as text, as check.python_str writes it.
export pure strings(value: Any) -> List[Str] {
  [check.python_str(item) for item in items(value)]
}

## Whether a JSON value counts as set: false for null, false, 0 and an empty string, list or object.
export pure truthy(value: Any) -> Bool {
  if value == null {
    return false
  }
  match value {
    flag is Bool => flag
    number is Int => number != 0
    found is Str => found != ""
    else => {
      if value is List[Any] {
        return items(value).len() > 0
      }
      if value is Map[Any] {
        return (table_of(value) ?? {}).keys().len() > 0
      }
      true
    }
  }
}

pure code_point(scalar: Str) -> Int {
  let size = scalar.byte_len()
  let first = scalar.byte_at(0) ?? 0
  if size == 1 {
    return first
  }
  let second = (scalar.byte_at(1) ?? 0) % 64
  if size == 2 {
    return first % 32 * 64 + second
  }
  let third = (scalar.byte_at(2) ?? 0) % 64
  if size == 3 {
    return first % 16 * 4096 + second * 64 + third
  }
  first % 8 * 262144 + second * 4096 + third * 64 + (scalar.byte_at(3) ?? 0) % 64
}

pure hex4(number: Int) -> Str {
  HEX[number / 4096 % 16] + HEX[number / 256 % 16] + HEX[number / 16 % 16] + HEX[number % 16]
}

## Escape every scalar of encoded JSON outside printable ASCII as \uXXXX, with a surrogate pair above U+FFFF.
export pure ascii(encoded: Str) -> Str {
  if encoded.byte_len() == encoded.count_chars() and "\u{7f}" not in encoded {
    return encoded
  }
  var parts: List[Str] = []
  for scalar in encoded {
    let point = code_point(scalar)
    if point < 127 {
      parts += [scalar]
    } else if point < 65536 {
      parts += ["\\u" + hex4(point)]
    } else {
      let offset = point - 65536
      parts += ["\\u" + hex4(55296 + offset / 1024) + "\\u" + hex4(56320 + offset % 1024)]
    }
  }
  parts.join("")
}

## One line of compact sorted JSON, as the target copy of each state file is written.
export pure compact(document: Any) -> Result[Str, LifecycleError] {
  match json.encode(document) {
    Ok(found) => Ok(ascii(found) + "\n")
    Err(error) => Err(fault(f"cannot encode state: {error.message}"))
  }
}

## Indented sorted JSON, as the controller writes state files and receipts.
export pure pretty(document: Any) -> Result[Str, LifecycleError] {
  match json.encode(document, pretty: true) {
    Ok(found) => Ok(ascii(found) + "\n")
    Err(error) => Err(fault(f"cannot encode state: {error.message}"))
  }
}

## Create a directory and its parents; a directory this call creates is private.
export proc private_dir(directory: Path) [fs, error] -> Result[Unit, LifecycleError] {
  if directory.is_dir() ?? false {
    return Ok()
  }
  match directory.mkdir(parents: true) {
    Ok(_) => {}
    Err(error) => {
      if !(directory.is_dir() ?? false) {
        return Err(fault(error.message))
      }
      return Ok()
    }
  }
  match directory.chmod(448) {
    Ok(_) => Ok()
    Err(error) => Err(fault(error.message))
  }
}

## Write data to directory/name through a synced private temporary file and an atomic rename.
export proc atomic_bytes(directory: Path, name: Str, data: Bytes) [fs, process, error] -> Result[Path, LifecycleError] {
  private_dir(directory)?
  guard let pid = process.current_pid() else { |error|
    return Err(fault(error.message))
  }
  let temporary = fp"{directory}/.{name}.{pid}.{token(8)?}.tmp"
  let destination = fp"{directory}/{name}"
  errdefer {
    let _ = temporary.remove()
  }
  let written = try {
    temporary.write(data, mode: 384)?
    fs.fsync(temporary, durability: .Barrier)?
    temporary.rename(to: destination, overwrite: true)?
    fs.fsync(directory, durability: .Barrier)?
  }
  match written {
    Ok(_) => Ok(destination)
    Err(error) => Err(fault(error.message))
  }
}

## Write a JSON document as the controller's indented state file.
export proc atomic_json(directory: Path, name: Str, document: Any) [fs, process, error] -> Result[Path, LifecycleError] {
  atomic_bytes(directory, name, bytes.from_text(pretty(document)?))
}

## Read a JSON object; a missing, undecodable or non-object file reads as empty.
export proc read_json(source: Path) [fs, error] -> Result[Map[Any], LifecycleError] {
  guard let raw = source.read_bytes() else { |error|
    if error is NotFound {
      return Ok({})
    }
    return Err(fault(error.message))
  }
  guard let decoded = raw.utf8() else {
    return Ok({})
  }
  guard let document = json.decode(decoded) else {
    return Ok({})
  }
  Ok(table_of(document) ?? {})
}

proc write_json(target: Path, document: Map[Any]) [fs, process, error] -> Result[Unit, LifecycleError] {
  let _ = atomic_json(target.parent(), target.name(), document)?
  Ok()
}

## A JSON integer, or 0.
export pure int_of(value: Any) -> Int {
  match value {
    number is Int => number
    else => 0
  }
}

## A key of a JSON object as check.python_str writes it, or "" when the key is absent.
export pure text_or_empty(document: Map[Any], key: Str) -> Str {
  if check.has(document, key) {
    return check.python_str(field(document, key))
  }
  ""
}

## A store for one target label, not yet bound to the target.
export pure new_store(link: Link, state_dir: Path, label: Str) -> Store {
  Store(link:, state_dir:, label:, name: label.replace(":", with: "_").replace("@", with: "_").replace("/", with: "_"), remote: null)
}

## Where a target keeps its lifecycle state.
export pure state_directory(root: Str) -> Str {
  f"{root}/deploy/state"
}

## Write one state file on the target through a temporary file and a rename.
export proc mirror(store: Store, relative: Str, document: Map[Any]) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  guard let remote = store.remote else {
    return Ok()
  }
  let target = f"{remote.directory}/{relative}"
  let script = f"set -eu\numask 077\nmkdir -p {dirname(target)}\ncat > {target}.new || " + "{ " + f"rm -f {target}.new; exit 1; " + "}" + f"\nmv -f {target}.new {target}\n"
  let text = compact(document)?
  match store.link.run(store.link.hosts, remote.host, script, transport.COMMAND_TIMEOUT, text) {
    Ok(_) => Ok()
    Err(error) => Err(failure(store.label, f"cannot record {relative} on the target: {error.message}"))
  }
}

## The controller's copy of the journal.
export pure journal_path(store: Store) -> Path {
  fp"{store.state_dir}/{store.name}.json"
}

## The journal of the target's last run, or an empty one.
export proc journal(store: Store) [fs, error] -> Result[Map[Any], LifecycleError] {
  read_json(journal_path(store))
}

## Record the journal on the target, then the controller; a required write fails when the target copy fails.
export proc write_journal(store: Store, document: Map[Any], required = true) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  match mirror(store, "journal.json", document) {
    Ok(_) => write_json(journal_path(store), document)
    Err(error) => {
      write_json(journal_path(store), document)?
      if required or is_fault(error) {
        return Err(error)
      }
      Ok()
    }
  }
}

## The controller's record of a release.
export pure release_path(store: Store, release: Str) -> Path {
  fp"{store.state_dir}/releases/{store.name}/{release}.json"
}

## The verified record of a release, or null.
export proc release_record(store: Store, release: Str) [fs, error] -> Result[Map[Any]?, LifecycleError] {
  if !records.RELEASE.matches(release) {
    return Ok(null)
  }
  let record = read_json(release_path(store, release))?
  if field_text(record, "release") == release {
    return Ok(record)
  }
  Ok(null)
}

## Keep a release record on the target and the controller.
export proc record_release(store: Store, record: Map[Any]) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let release = check.python_str(field(record, "release"))
  mirror(store, f"releases/{release}.json", record)?
  write_json(release_path(store, release), record)
}

## The releases the controller holds records of, sorted.
export proc recorded_releases(store: Store) [fs, error] -> Result[List[Str], LifecycleError] {
  let directory = fp"{store.state_dir}/releases/{store.name}"
  match json_stems(directory) {
    Ok(names) => Ok(names)
    Err(is NotFound) => Ok([])
    Err(error) => Err(fault(error.message))
  }
}

proc json_stems(directory: Path) [fs, error] -> Result[List[Str], Error] {
  let names = [entry.name.byte_slice(0, length: entry.name.byte_len() - 5) for entry in fs.children(directory)? if entry.name.ends_with(".json")]
  Ok(names |> sort())
}

## The controller's activation log.
export pure activations_path(store: Store) -> Path {
  fp"{store.state_dir}/activations/{store.name}.json"
}

## Every recorded activation, oldest first.
export proc activations(store: Store) [fs, error] -> Result[List[Map[Any]], LifecycleError] {
  let document = read_json(activations_path(store))?
  Ok(tables(field(document, "activations")))
}

## Replace the activation log; the target copy is best effort, as attach pushes it at the next operation.
export proc write_activations(store: Store, entries: List[Map[Any]]) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let document: Map[Any] = {schema: SCHEMA, activations: entries}
  write_json(activations_path(store), document)?
  let mirrored = mirror(store, "activations.json", document)
  match mirrored {
    Ok(_) => {}
    Err(error) => {
      if is_fault(error) {
        return Err(error)
      }
    }
  }
  Ok()
}

## Write a run's receipt; a run without a safe identity gets a random one.
export proc write_receipt(store: Store, receipt: Receipt) [fs, process, error] -> Result[Unit, LifecycleError] {
  var run_id = receipt.run
  if !RUN.matches(run_id) {
    run_id = f"rejected-{token(4)?}"
  }
  let _ = atomic_json(store.state_dir, f"{store.name}.{run_id}.receipt", receipt_json(receipt))?
  Ok()
}

## A journal with step recorded once and facts set.
export pure marked(document: Map[Any], step: Str, facts: Map[Any]) -> Map[Any] {
  var out = document
  var steps = items(field(document, "steps"))
  if step not in strings(steps) {
    steps += [step]
  }
  out["steps"] = steps
  for key in facts.keys() {
    out[key] = field(facts, key)
  }
  out
}

## A journal with one more error.
export pure errored(document: Map[Any], message: Str) -> Map[Any] {
  var out = document
  out["errors"] = items(field(document, "errors")) + [message]
  out
}

## Record an error in the journal; the target copy is best effort.
export proc note_error(store: Store, document: Map[Any], message: Str) [env, fs, process, time, error] -> Result[Map[Any], LifecycleError] {
  let out = errored(document, message)
  write_journal(store, out, required: false)?
  Ok(out)
}

## Settle the journal with a result; the target copy is best effort.
export proc settle_journal(store: Store, document: Map[Any], result: Str) [env, fs, process, time, error] -> Result[Map[Any], LifecycleError] {
  var out = document
  out["result"] = result
  write_journal(store, out, required: false)?
  Ok(out)
}

## The receipt of a journal's run.
export pure journal_receipt(store: Store, document: Map[Any], result: Str, marker: Str?) -> Receipt {
  Receipt(
    target: store.label,
    run: check.python_str(field(document, "run")),
    release: text_or_empty(document, "release"),
    result:,
    previous: field_text(document, "previous"),
    restarted: strings(field(document, "restarted")),
    marker:,
    errors: strings(field(document, "errors")),
  )
}

## Settle the run, send pending markers and write its receipt.
export proc finish(store: Store, document: Map[Any], result: Str, markers: Markers) [env, fs, net, process, time, error] -> Result[Receipt, LifecycleError] {
  let settled = settle_journal(store, document, result)?
  if markers.service != null {
    let _ = sync_markers(store, markers)?
  }
  var marker: Str? = null
  for item in activations(store)? {
    if field(item, "id") == field(settled, "run") and field(item, "marker") != "none" {
      marker = check.python_str(field(item, "marker"))
    }
  }
  let receipt = journal_receipt(store, settled, result, marker)
  write_receipt(store, receipt)?
  Ok(receipt)
}

## The receipt of a run refused before it touched the target.
export proc early(store: Store, run_id: Str, release: Str, message: Str) [fs, process, error] -> Result[Receipt, LifecycleError] {
  let receipt = Receipt(target: store.label, run: run_id, release:, result: "failed", previous: null, restarted: [], marker: null, errors: [message])
  write_receipt(store, receipt)?
  Ok(receipt)
}

## Refuse a run early on a failure; a fault stops the operation.
export proc refuse(store: Store, run_id: Str, release: Str, error: LifecycleError) [fs, process, error] -> Result[Receipt, LifecycleError] {
  if is_fault(error) {
    return Err(error)
  }
  early(store, run_id, release, detail(error))
}

## Log what runs after this run; only a healthy activation of a workload with markers queues a Stats marker. The caller writes the returned journal.
export proc activate_log(store: Store, document: Map[Any], release: Str, kind: Str, result: Str, queue: Bool) [env, fs, process, time, error] -> Result[Map[Any], LifecycleError] {
  let run_id = field(document, "run")
  var entries: List[Map[Any]] = [item for item in activations(store)? if field(item, "id") != run_id]
  let wants = if check.has(document, "markers") { truthy(field(document, "markers")) } else { true }
  let state = if queue and wants { "pending" } else { "none" }
  let entry: Map[Any] = {
    id: run_id,
    release: release,
    previous: field(document, "previous"),
    kind: kind,
    result: result,
    at_ms: time.now(),
    marker: state,
  }
  entries += [entry]
  write_activations(store, entries)?
  var out = document
  out["activation"] = run_id
  Ok(out)
}

## The Stats marker id of an activation: letters, digits and ._:- only, one per run.
export pure marker_id(label: Str, run_id: Str) -> Str {
  let workload_environment = before(label, "@")
  let host = after(label, "@")
  let environment = after(workload_environment, ":")
  f"{environment}:{host}:{run_id}"[..128]
}

## Send every pending marker in order; a marker Stats refuses is settled as rejected, and an undelivered one holds the rest.
export proc sync_markers(store: Store, markers: Markers) [env, fs, net, process, time, error] -> Result[MarkerCounts, LifecycleError] {
  var entries = activations(store)?
  var recorded = 0
  var pending = 0
  var rejected = 0
  var blocked = false
  var index = -1
  while index + 1 < entries.len() {
    index += 1
    var entry = entries[index]
    if field(entry, "marker") != "pending" {
      continue
    }
    if blocked {
      pending += 1
      continue
    }
    let release = check.python_str(field(entry, "release"))
    let at_ms = int_of(field(entry, "at_ms"))
    let marker = Marker(
      id: marker_id(store.label, check.python_str(field(entry, "id"))),
      version: release,
      message: f"iac {check.python_str(field(entry, "kind"))} {release}",
      at_ms:,
    )
    match markers.emit(markers.service ?? "", markers.origin, marker) {
      Ok(_) => {
        entry["marker"] = "recorded"
        entry = entry.remove("marker_error")
        recorded += 1
      }
      Err(MarkerError.Rejected {message}) => {
        entry["marker"] = "rejected"
        entry["marker_error"] = message[..200]
        rejected += 1
      }
      Err(MarkerError.Undelivered {message}) => {
        entry["marker_error"] = message[..200]
        pending += 1
        blocked = true
      }
    }
    entries[index] = entry
  }
  write_activations(store, entries)?
  Ok(MarkerCounts(recorded:, pending:, rejected:))
}

## The release the newest activation of current replaced, when its record is still verified.
export proc previous_release(store: Store, current: Str?) [fs, error] -> Result[Str?, LifecycleError] {
  let entries = activations(store)?
  var index = entries.len() - 1
  while index >= 0 {
    let entry = entries[index]
    index -= 1
    if field(entry, "release") != current {
      continue
    }
    guard let previous = field_text(entry, "previous") else {
      continue
    }
    if previous != current and release_record(store, previous)? != null {
      return Ok(previous)
    }
  }
  Ok(null)
}

# Whether journal a ranks at or above b: the later run, then a settled one, then more steps, then more errors.
pure outranks(a: Map[Any], b: Map[Any]) -> Bool {
  let run_a = text_or_empty(a, "run")
  let run_b = text_or_empty(b, "run")
  if run_a != run_b {
    return run_a > run_b
  }
  let settled_a = check.has(a, "result")
  let settled_b = check.has(b, "result")
  if settled_a != settled_b {
    return settled_a
  }
  let steps_a = items(field(a, "steps")).len()
  let steps_b = items(field(b, "steps")).len()
  if steps_a != steps_b {
    return steps_a > steps_b
  }
  items(field(a, "errors")).len() >= items(field(b, "errors")).len()
}

type Ordered = {at: Int, id: Str}

## Union activations by id; a marker another controller recorded or Stats rejected stays settled.
export pure merge_activations(sources: List[List[Map[Any]]]) -> List[Map[Any]] {
  var merged: Map[Map[Any]] = {}
  for entries in sources {
    for entry in entries {
      guard let ident = field_text(entry, "id") else {
        continue
      }
      let replace = if ident in merged.keys() { field(merged.get(ident) ?? {}, "marker") == "pending" and field(entry, "marker") != "pending" } else { true }
      if replace {
        merged[ident] = entry
      }
    }
  }
  let values = [merged.get(key) ?? {} for key in merged.keys()]
  values |> sort-by { |entry| Ordered(at: int_of(field(entry, "at_ms")), id: field_text(entry, "id") ?? "") } |> collect()
}

## Run a script on a host; a transport failure is a failure of the host.
export proc run_on(link: Link, host: inventory.Host, script: Str, timeout = transport.COMMAND_TIMEOUT) [env, fs, process, time, error] -> Result[Str, LifecycleError] {
  match link.run(link.hosts, host, script, timeout, null) {
    Ok(result) => Ok(result.stdout)
    Err(error) => Err(failure(host.id, error.message))
  }
}

const BATCH_HEAD = r"""set -u
d=$(mktemp -d) || exit 70
trap 'rm -rf "$d"' EXIT
rel=
part() {
  if [ "$4" = 1 ]; then
    rest=$5; script=
    while :; do
      case $rest in
        *'{release}'*) script=$script${rest%%'{release}'*}$rel; rest=${rest#*'{release}'} ;;
        *) script=$script$rest; break ;;
      esac
    done
  else
    script=$5
  fi
  sh -c "$script" </dev/null >"$d/o" 2>"$d/e" &
  pid=$!
  wd=
  if [ "$2" -gt 0 ]; then
    ( sleep "$2"; : >"$d/t"; kill "$pid" ) >/dev/null 2>&1 &
    wd=$!
  fi
  wait "$pid"; code=$?
  if [ -n "$wd" ]; then kill "$wd" >/dev/null 2>&1; wait "$wd" >/dev/null 2>&1; fi
  if [ -e "$d/t" ]; then code=timeout; rm -f "$d/t"; fi
  printf '@@iac %s %s %s %s\n' "$1" "$code" "$(wc -c <"$d/o" | tr -d ' ')" "$(wc -c <"$d/e" | tr -d ' ')"
  cat "$d/o" "$d/e"
  printf '\n'
  if [ "$3" = 1 ] && [ "$code" = 0 ]; then
    link=; read -r link <"$d/o" || :
    case $link in releases/*) rel=${link#releases/} ;; *) rel= ;; esac
  fi
  [ "$code" = 0 ]
}
"""

## One script of a batch: what it runs, the seconds it may take (0 for the call's own limit), whether a failure stops the parts after it, whether its first output line names the release (releases/ID) later templated parts run for, and whether {release} in its script stands for that release.
export type Part = {name: Str, script: Str, seconds: Int, required: Bool, observes: Bool, templated: Bool}

## What one part of a batch printed, and the message its transport failure would have carried had it run alone.
export type Ran = {name: Str, stdout: Str, failure: Str?}

## A batch part that runs to the end of the call, stops the batch when it fails, and reads no release.
export pure part(name: Str, script: Str, seconds: Int = 0, required = true, observes = false, templated = false) -> Part {
  Part(name:, script:, seconds:, required:, observes:, templated:)
}

pure flag_of(value: Bool) -> Str {
  if value { "1" } else { "0" }
}

## Run several scripts in one call to the target, each as it would have run alone, and return what each printed; a part that fails and is required ends the batch there.
export proc batch(link: Link, host: inventory.Host, parts: List[Part]) [env, fs, process, time, error] -> Result[List[Ran], LifecycleError] {
  var lines = [BATCH_HEAD]
  var limit = transport.COMMAND_TIMEOUT
  for item in parts {
    limit += item.seconds
    let stop = if item.required { " || exit 0" } else { " || :" }
    lines += [f"part {transport.quote(item.name)} {item.seconds} {flag_of(item.observes)} {flag_of(item.templated)} {transport.quote(item.script)}{stop}\n"]
  }
  ran_parts(host, run_on(link, host, lines.join(""), timeout: limit)?, parts)
}

# The parts a batch script printed, in order, until its output ends.
pure ran_parts(host: inventory.Host, printed: Str, parts: List[Part]) -> Result[List[Ran], LifecycleError] {
  var out: List[Ran] = []
  var at = 0
  for item in parts {
    if at >= printed.byte_len() {
      return Ok(out)
    }
    let rest = printed.byte_slice(at, length: printed.byte_len() - at)
    guard let end = rest.find("\n") else {
      return Err(failure(host.id, "batch output is not framed"))
    }
    let head = rest.byte_slice(0, length: end).words()
    if head.len() != 5 or head[0] != "@@iac" or head[1] != item.name {
      return Err(failure(host.id, "batch output is not framed"))
    }
    guard let wrote = head[3].parse_int() else {
      return Err(failure(host.id, "batch output is not framed"))
    }
    guard let errored = head[4].parse_int() else {
      return Err(failure(host.id, "batch output is not framed"))
    }
    if rest.byte_len() < end + 2 + wrote + errored {
      return Err(failure(host.id, "batch output is not framed"))
    }
    let stdout = rest.byte_slice(end + 1, length: wrote)
    let stderr = rest.byte_slice(end + 1 + wrote, length: errored)
    var problem: Str? = null
    if head[2] == "timeout" {
      problem = transport.failed(host.id, transport.timeout_detail(item.seconds)).message
    } else if head[2] != "0" {
      guard let code = head[2].parse_int() else {
        return Err(failure(host.id, "batch output is not framed"))
      }
      problem = transport.failed(host.id, transport.exit_detail(code, stderr)).message
    }
    out += [Ran(name: item.name, stdout:, failure: problem)]
    at += end + 2 + wrote + errored
  }
  Ok(out)
}

## The output of a required part that ran, or the failure of the call it would have been.
export pure completed(host: inventory.Host, ran: List[Ran], index: Int) -> Result[Str, LifecycleError] {
  if ran.len() <= index {
    return Err(failure(host.id, "batch stopped before this part ran"))
  }
  if let message = ran[index].failure {
    return Err(failure(host.id, message))
  }
  Ok(ran[index].stdout)
}

## Why a probe part fails, or null when it passes release.
export pure probe_health(probe: records.Probe, release: Str?, ran: List[Ran], index: Int) -> Str? {
  if ran.len() <= index {
    return "readiness probe did not run"
  }
  if let message = ran[index].failure {
    return f"readiness probe failed: {message}"
  }
  probe_verdict(probe, release, ran[index].stdout)
}

## What one call read from a native target: its state files, what runs now, why its probe fails and what preparation stands in the way.
export type NativeRead = {files: Map[Map[Any]], observed: Observed, health: Str?, preparation: List[Str]}

## Read a native target's state files, observation, probe and preparation in one call, each part failing as its own call would have.
export proc read_native(link: Link, host: inventory.Host, desired: records.Desired) [env, fs, process, time, error] -> Result[NativeRead, LifecycleError] {
  let directory = state_directory(desired.root)
  var parts = [
    part("state", state_script(directory)),
    part("observe", current_script(desired.root, [entry.path for entry in desired.config]), observes: true),
    part("probe", desired.probe.command, seconds: desired.probe.timeout, required: false, templated: true),
  ]
  let prepare = prepare_script(desired.account, desired.secrets, false)
  if let script = prepare {
    parts += [part("prepare", script)]
  }
  let ran = batch(link, host, parts)?
  let files = state_files(host, directory, completed(host, ran, 0)?)?
  let observed = observed_config(parse_current(completed(host, ran, 1)?), desired.config)
  let health = probe_health(desired.probe, observed.current, ran, 2)
  var problems: List[Str] = []
  if prepare != null {
    problems = problem_lines(completed(host, ran, 3)?)
  }
  Ok(NativeRead(files:, observed:, health:, preparation: problems))
}

## The script that prints the target's state files.
export pure state_script(directory: Str) -> Str {
  f"set -eu\n[ -d {directory} ] || exit 0\ncd {directory}\nfor f in journal.json activations.json releases/*.json; do\n  [ -f \"$f\" ] || continue\n  printf '%s ' \"$f\"; cat \"$f\"\ndone\n"
}

# The target's state files by name.
proc read_remote(link: Link, host: inventory.Host, directory: Str) [env, fs, process, time, error] -> Result[Map[Map[Any]], LifecycleError] {
  state_files(host, directory, run_on(link, host, state_script(directory))?)
}

## The state files a state script printed.
export pure state_files(host: inventory.Host, directory: Str, out: Str) -> Result[Map[Map[Any]], LifecycleError] {
  var files: Map[Map[Any]] = {}
  for line in out.lines() {
    let name = before(line, " ")
    guard let document = json.decode(after(line, " ")) else { |error|
      return Err(failure(host.id, f"{directory}/{name} on the target is not JSON: {error.message}"))
    }
    guard let found = table_of(document) else {
      continue
    }
    files[name] = found
  }
  Ok(files)
}

## Bind a store to the target's state and reconcile the two copies: the target copy wins, and records only this controller holds are pushed to the target unless push is false.
export proc attach(store: Store, host: inventory.Host, root: Str, push = true) [env, fs, process, time, error] -> Result[Store, LifecycleError] {
  bind(store, host, root, read_remote(store.link, host, state_directory(root))?, push)
}

## Bind a store to state files already read from the target, as attach does.
export proc bind(store: Store, host: inventory.Host, root: Str, files: Map[Map[Any]], push = true) [env, fs, process, time, error] -> Result[Store, LifecycleError] {
  let directory = state_directory(root)
  let bound = Store(link: store.link, state_dir: store.state_dir, label: store.label, name: store.name, remote: if push { Remote(host:, directory:) } else { null })
  for name in files.keys() {
    let record = files.get(name) ?? {}
    guard let release = field_text(record, "release") else {
      continue
    }
    if name.starts_with("releases/") and records.RELEASE.matches(release) and name == f"releases/{release}.json" {
      let known = release_record(bound, release)?
      if known == null or known != record {
        write_json(release_path(bound, release), record)?
      }
    }
  }
  if push {
    for release in recorded_releases(bound)? {
      if f"releases/{release}.json" in files.keys() {
        continue
      }
      guard let record = release_record(bound, release)? else {
        continue
      }
      mirror(bound, f"releases/{release}.json", record)?
    }
  }
  let local = activations(bound)?
  let remote = tables(field(files.get("activations.json") ?? {}, "activations"))
  let merged = merge_activations([remote, local])
  if merged != local {
    let document: Map[Any] = {schema: SCHEMA, activations: merged}
    write_json(activations_path(bound), document)?
  }
  if push and merged != remote {
    let document: Map[Any] = {schema: SCHEMA, activations: merged}
    mirror(bound, "activations.json", document)?
  }
  let mine = journal(bound)?
  let theirs = files.get("journal.json") ?? {}
  if truthy(theirs) and (!truthy(mine) or outranks(theirs, mine)) {
    if theirs != mine {
      write_json(journal_path(bound), theirs)?
    }
  } else if truthy(mine) and push {
    mirror(bound, "journal.json", mine)?
  }
  Ok(bound)
}

## The sha256 of bytes in hex.
export pure sha256_hex(data: Bytes) -> Str {
  hash.sha256(data).hex()
}

## Upload bytes to a path on the target through the controller's upload cache.
export proc feed(link: Link, host: inventory.Host, state_dir: Path, destination: Str, data: Bytes) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let uploads = fp"{state_dir}/uploads"
  let digest = sha256_hex(data)
  let cached = fp"{uploads}/{digest}"
  let fresh = match cached.read_bytes() {
    Ok(kept) => sha256_hex(kept) != digest
    Err(is NotFound) => true
    Err(error) => {
      return Err(fault(error.message))
    }
  }
  if fresh {
    let _ = atomic_bytes(uploads, digest, data)?
  }
  match link.upload(link.hosts, host, cached, destination, transport.COMMAND_TIMEOUT) {
    Ok(_) => Ok()
    Err(error) => Err(failure(host.id, f"upload to {destination} failed: {error.message}"))
  }
}

## The claim file a controller process holds while it works on a run.
export pure claim_path(state_dir: Path, run_id: Str) -> Path {
  fp"{state_dir}/runs/{run_id}.lock"
}

# Take a file's exclusive lock without waiting, creating it private to the user; null while another open file holds it.
proc flock(where: Path) [fs, error] -> Result[FsLock?, LifecycleError] {
  if let Err(error) = files.prepare_lock(where) {
    return Err(fault(error.message))
  }
  match fs.lock(where, nonblocking: true) {
    Ok(lock) => Ok(lock)
    Err(is WouldBlock) => Ok(null)
    Err(error) => Err(fault(error.message))
  }
}

## Hold a run's claim for as long as this process works on the run; the kernel drops it when the process dies.
export proc claim(state_dir: Path, run_id: Str, label: Str) [fs, error] -> Result[FsLock, LifecycleError] {
  let where = claim_path(state_dir, run_id)
  match where.parent().mkdir(parents: true) {
    Ok(_) => {}
    Err(error) => {
      if !(where.parent().is_dir() ?? false) {
        return Err(fault(error.message))
      }
    }
  }
  guard let held = flock(where)? else {
    return Err(failure(label, f"run {run_id} is still active in another iac process on this controller"))
  }
  Ok(held)
}

## Release a claim, removing its file when the target lock was released.
export proc unclaim(held: FsLock, state_dir: Path, run_id: Str, remove: Bool) [fs, error] -> Result[Unit, LifecycleError] {
  match fs.unlock(held) {
    Ok(_) => {}
    Err(error) => {
      return Err(fault(error.message))
    }
  }
  if remove {
    match claim_path(state_dir, run_id).remove() {
      Ok(_) => {}
      Err(error) => {
        return Err(fault(error.message))
      }
    }
  }
  Ok()
}

# Who holds a run: the controller host name and its claim file.
proc owner(state_dir: Path, run_id: Str) [env, fs, error] -> Result[Str, LifecycleError] {
  guard let host = system.hostname() else { |error|
    return Err(fault(error.message))
  }
  guard let resolved = claim_path(state_dir, run_id).resolve() else { |error|
    return Err(fault(error.message))
  }
  Ok(f"{host}\n{resolved}")
}

# Refuse to settle a run unless its original process is proven gone or the operator takes it over by name.
proc prove_stopped(recorded: Str, state_dir: Path, run_id: Str, label: Str, takeover: Str?) [env, fs, error] -> Result[Unit, LifecycleError] {
  let host = before(recorded, "\n")
  let claimed = after(recorded, "\n")
  if takeover == run_id {
    return Ok()
  }
  guard let me = system.hostname() else { |error|
    return Err(fault(error.message))
  }
  if host == me and claimed != "" {
    guard let mine = claim_path(state_dir, run_id).resolve() else { |error|
      return Err(fault(error.message))
    }
    if claimed == mine.display() {
      return Ok()
    }
    let other = Path(claimed)
    guard let regular = other.is_file() else { |error|
      return Err(fault(error.message))
    }
    if regular {
      guard let held = flock(other)? else {
        return Err(failure(label, f"run {run_id} is still active in another iac process on this controller"))
      }
      match fs.unlock(held) {
        Ok(_) => {}
        Err(error) => {
          return Err(fault(error.message))
        }
      }
      return Ok()
    }
  }
  let who = if host != "" { f"controller {host}" } else { "an unrecorded controller" }
  Err(failure(label, f"interrupted run {run_id} belongs to {who}; once that controller has stopped, settle it with `iac settle {before(label, "@")} --takeover {run_id}`"))
}

## Take the target lock for a run and hold its claim; a lock the run already holds is resumed only once its original process is proven gone.
export proc acquire(link: Link, host: inventory.Host, root: Str, run_id: Str, state_dir: Path, takeover: Str? = null) [env, fs, process, time, error] -> Result[FsLock, LifecycleError] {
  let held = claim(state_dir, run_id, root)?
  errdefer {
    let _ = claim_path(state_dir, run_id).remove()
  }
  let locked = try {
    let quoted = transport.quote(owner(state_dir, run_id)?)
    let script = f"set -eu\nmkdir -p {root}/deploy\nif mkdir {root}/deploy/lock 2>/dev/null; then\n  printf '%s' '{run_id}' > {root}/deploy/lock/run\n  printf '%s' {quoted} > {root}/deploy/lock/owner\n  printf 'locked\\n'\nelse\n  holder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\n  if [ \"$holder\" = '{run_id}' ]; then printf 'resumed\\n'; cat {root}/deploy/lock/owner 2>/dev/null || true; else printf 'held\\n'; fi\nfi\n"
    let out = match link.run(link.hosts, host, script, transport.COMMAND_TIMEOUT, null) {
      Ok(result) => result.stdout
      Err(error) => Err(failure(root, error.message))?
    }
    let state = before(out, "\n")
    if state == "held" {
      Err(failure(root, "target lock is held by another run"))?
    }
    if state == "resumed" {
      prove_stopped(after(out, "\n"), state_dir, run_id, root, takeover)?
      let _ = run_on(link, host, f"set -eu\nprintf '%s' {quoted} > {root}/deploy/lock/owner\n")?
    }
  }
  match locked {
    Ok(_) => Ok(held)
    Err(error) => {
      let _ = unclaim(held, state_dir, run_id, true)
      Err(error)
    }
  }
}

## Release the target lock a run holds and its claim; the claim file stays when the target could not be reached.
export proc release_lock(link: Link, host: inventory.Host, root: Str, run_id: Str, state_dir: Path, held: FsLock) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let script = f"set -eu\nholder=$(cat {root}/deploy/lock/run 2>/dev/null || printf unknown)\nif [ \"$holder\" = '{run_id}' ]; then rm -f {root}/deploy/lock/run {root}/deploy/lock/owner; rmdir {root}/deploy/lock 2>/dev/null || true; fi\n"
  let released = link.run(link.hosts, host, script, transport.COMMAND_TIMEOUT, null) is Ok(_)
  unclaim(held, state_dir, run_id, released)
}

# The current release link and the digest of each config path.
proc read_current(link: Link, host: inventory.Host, root: Str, paths: List[Str]) [env, fs, process, time, error] -> Result[Observed, LifecycleError] {
  Ok(parse_current(run_on(link, host, current_script(root, paths))?))
}

## The script that prints the current release link and the digest of each path.
export pure current_script(root: Str, paths: List[Str]) -> Str {
  let wants = paths.join(" ")
  f"set -eu\nif [ -L {root}/current ]; then readlink {root}/current; else printf missing; fi\nprintf '\\n'\nfor path in {wants}; do\n  if [ -f \"$path\" ]; then digest=$(sha256sum < \"$path\" | cut -d' ' -f1); else digest=missing; fi\n  printf '%s %s\\n' \"$digest\" \"$path\"\ndone\n"
}

# The current release and config digests a current script printed.
pure parse_current(printed: Str) -> Observed {
  let out = printed.lines()
  let current_link = if out.len() > 0 { out[0].trim() } else { "missing" }
  var current: Str? = null
  if current_link.starts_with("releases/") {
    current = current_link.byte_slice(9, length: current_link.byte_len() - 9)
  }
  var digests: List[ConfigDigest] = []
  var index = 0
  while index + 1 < out.len() {
    index += 1
    let line = out[index]
    let found = after(line, " ").trim()
    if found != "" {
      digests = [item for item in digests if item.path != found] + [ConfigDigest(path: found, digest: before(line, " ").trim())]
    }
  }
  Observed(current:, configs: digests)
}

## What a native target runs now: its current release and the digest of each config file of the record.
export proc observe(link: Link, host: inventory.Host, root: Str, config: List[records.ConfigFile]) [env, fs, process, time, error] -> Result[Observed, LifecycleError] {
  Ok(observed_config(read_current(link, host, root, [entry.path for entry in config])?, config))
}

# An observation reduced to the record's config files, sorted by path, a file the target did not report as missing.
pure observed_config(found: Observed, config: List[records.ConfigFile]) -> Observed {
  var configs: List[ConfigDigest] = []
  for entry in config {
    let digest = [item.digest for item in found.configs if item.path == entry.path]
    configs += [ConfigDigest(path: entry.path, digest: if digest.len() > 0 { digest[0] } else { "missing" })]
  }
  Observed(current: found.current, configs: configs |> sort-by { |item| item.path } |> collect())
}

# Refuse a target whose state moved since the plan.
proc check_observed(link: Link, host: inventory.Host, root: Str, config: List[records.ConfigFile], planned: Observed, label: Str) [env, fs, process, time, error] -> Result[Observed, LifecycleError] {
  let now = observe(link, host, root, config)?
  if now != planned {
    return Err(failure(label, f"observed state changed since the plan: planned {observed_repr(planned)}, found {observed_repr(now)}"))
  }
  Ok(now)
}

## The manifest a target verifies a tree against: one line per file or link, sorted by path.
export pure manifest_text(files: List[records.DescriptorFile]) -> Str {
  var lines: List[Str] = []
  for item in files |> sort-by { |entry| entry.path } {
    guard let target = item.link else {
      lines += [f"{item.mode} {item.bytes} {item.sha256} {item.path}\n"]
      continue
    }
    lines += [f"l {target} {item.path}\n"]
  }
  lines.join("")
}

## Verify a tree on the target against a manifest.
export proc verify_tree(link: Link, host: inventory.Host, manifest: Str, tree: Str, state_dir: Path, label: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  feed(link, host, state_dir, f"{tree}.manifest", bytes.from_text(manifest))?
  let script = f"set -eu\nfail=0\nwhile read -r kind a b c; do\n  if [ \"$kind\" = l ]; then\n    target={tree}/\"$b\"\n    if [ ! -L \"$target\" ]; then printf \"absent %s\\n\" \"$b\"; fail=1; continue; fi\n    actual=$(readlink \"$target\")\n    if [ \"$actual\" != \"$a\" ]; then printf \"link %s\\n\" \"$b\"; fail=1; continue; fi\n    continue\n  fi\n  mode=$kind; bytes=$a; digest=$b; path=$c\n  target={tree}/\"$path\"\n  if [ ! -f \"$target\" ]; then printf \"absent %s\\n\" \"$path\"; fail=1; continue; fi\n  actual=$(sha256sum < \"$target\" | cut -d\" \" -f1)\n  if [ \"$actual\" != \"$digest\" ]; then printf \"digest %s\\n\" \"$path\"; fail=1; continue; fi\n  found=$(stat -c %a \"$target\")\n  want=$(printf \"%s\" \"$mode\" | sed \"s/^0*//\")\n  if [ \"$found\" != \"$want\" ]; then printf \"mode %s\\n\" \"$path\"; fail=1; fi\ndone < {tree}.manifest\nif [ \"$fail\" != 0 ]; then exit 4; fi\nprintf verified\n"
  let out = match run_on(link, host, script) {
    Ok(found) => found.trim()
    Err(error) => {
      return Err(failure(label, f"tree {tree} failed verification: {detail(error)}"))
    }
  }
  if out != "verified" {
    return Err(failure(label, f"tree {tree} failed verification: {out}"))
  }
  Ok()
}

## A size read from a target: the decimal integer its trimmed text holds.
export pure parse_size(text: Str, label: Str, what: Str) -> Result[Int, LifecycleError] {
  match text.trim().parse_int() {
    Ok(number) => Ok(number)
    Err(_) => Err(failure(label, f"{what}: invalid literal for int() with base 10: {check.quote(text.trim())}"))
  }
}

# Upload, verify and unpack the archive into the run's staging tree.
proc stage(link: Link, host: inventory.Host, plan: Plan, bundle: Path, state_dir: Path) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let staged = f"{plan.root}/staging/{plan.run}"
  let label = records.label(plan.target)
  let _ = run_on(link, host, f"set -eu\nmkdir -p {staged}\n")?
  match link.upload(link.hosts, host, bundle, f"{staged}/archive.tar.gz", transport.COMMAND_TIMEOUT) {
    Ok(_) => {}
    Err(error) => {
      return Err(failure(label, f"archive upload failed: {error.message}"))
    }
  }
  let digest = run_on(link, host, f"set -eu\nsha256sum < {staged}/archive.tar.gz | cut -d' ' -f1\n")?.trim()
  let size = parse_size(run_on(link, host, f"set -eu\nwc -c < {staged}/archive.tar.gz\n")?, label, "staged archive has no readable size")?
  match records.verify_archive(plan.descriptor, digest, size) {
    Ok(_) => {}
    Err(error) => {
      return Err(failure(label, f"staged archive failed verification: {error.message}"))
    }
  }
  let _ = run_on(link, host, f"set -eu\nrm -rf {staged}/tree\nmkdir -p {staged}/tree\ntar -xzf {staged}/archive.tar.gz -C {staged}/tree\n")?
  verify_tree(link, host, manifest_text(plan.descriptor.files), f"{staged}/tree", state_dir, label)
}

## Whether ROOT/releases/RELEASE exists on the target.
export proc release_present(link: Link, host: inventory.Host, root: Str, release: Str) [env, fs, process, time, error] -> Result[Bool, LifecycleError] {
  let target = f"{root}/releases/{release}"
  Ok(run_on(link, host, f"set -eu\nif [ -d {target} ]; then printf present; else printf absent; fi\n")?.trim() == "present")
}

# A release id names one set of bytes; refuse to replace the retained tree of that id with different ones.
proc refuse_rewrite(store: Store, host: inventory.Host, plan: Plan) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let release = plan.descriptor.release
  guard let record = release_record(store, release)? else {
    return Ok()
  }
  if field(record, "manifest") == manifest_text(plan.descriptor.files) {
    return Ok()
  }
  if release_present(store.link, host, plan.root, release)? {
    let recorded = check.python_str(field(record, "tree_sha256"))[..12]
    return Err(failure(records.label(plan.target), f"release {release} is already installed from different bytes (recorded tree {recorded}, artifact tree {plan.descriptor.tree_sha256[..12]}); build from a new revision instead of redeploying the same release id"))
  }
  Ok()
}

# Whether ROOT/releases/RELEASE is on the target and verifies against the descriptor's manifest; only a failed verification is false, a fault stops.
proc tree_intact(link: Link, host: inventory.Host, plan: Plan, state_dir: Path) [env, fs, process, time, error] -> Result[Bool, LifecycleError] {
  let release = plan.descriptor.release
  if !release_present(link, host, plan.root, release)? {
    return Ok(false)
  }
  match verify_tree(link, host, manifest_text(plan.descriptor.files), f"{plan.root}/releases/{release}", state_dir, records.label(plan.target)) {
    Ok(_) => Ok(true)
    Err(error) => {
      if is_fault(error) {
        return Err(error)
      }
      Ok(false)
    }
  }
}

# Install the staged archive as ROOT/releases/RELEASE unless an identical tree is already there; return whether it extracted.
proc install_tree(link: Link, host: inventory.Host, plan: Plan, state_dir: Path) [env, fs, process, time, error] -> Result[Bool, LifecycleError] {
  let root = plan.root
  let release = plan.descriptor.release
  let manifest = manifest_text(plan.descriptor.files)
  let target = f"{root}/releases/{release}"
  let label = records.label(plan.target)
  if tree_intact(link, host, plan, state_dir)? {
    return Ok(false)
  }
  let _ = run_on(link, host, f"set -eu\nrm -rf {target}\nmkdir -p {target}\ntar -xzf {root}/staging/{plan.run}/archive.tar.gz -C {target}\n")?
  verify_tree(link, host, manifest, target, state_dir, label)?
  Ok(true)
}

# The mode and content of a config file on the target, or null when it is missing.
proc read_config(link: Link, host: inventory.Host, where: Str) [env, fs, process, time, error] -> Result[Map[Any]?, LifecycleError] {
  let out = run_on(link, host, f"set -eu\nif [ -f {where} ]; then stat -L -c %a {where}; cat {where}; else printf missing; fi\n")?
  if out == "missing" {
    return Ok(null)
  }
  let saved: Map[Any] = {mode: zero_pad(before(out, "\n").trim(), 4), content: after(out, "\n")}
  Ok(saved)
}

# Replace a config file on the target with content and mode.
proc put_config(link: Link, host: inventory.Host, state_dir: Path, where: Str, mode: Str, content: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  feed(link, host, state_dir, f"{where}.new", bytes.from_text(content))?
  let _ = run_on(link, host, f"set -eu\nchmod {mode} {where}.new\nmv -f {where}.new {where}\n")?
  Ok()
}

# The backed-up paths in the order the run backed them up: config order first, then sorted as a journal read from disk is.
pure backup_order(backup: Map[Any], order: List[Str]) -> List[Str] {
  let keys = backup.keys()
  [item for item in order if item in keys] + [item for item in keys if item not in order]
}

# Restore every backed-up config file, newest backup first; a missing one is removed.
proc restore_config(link: Link, host: inventory.Host, state_dir: Path, backup: Map[Any], order: List[Str]) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let paths = backup_order(backup, order)
  var index = paths.len() - 1
  while index >= 0 {
    let where = paths[index]
    index -= 1
    let saved = field(backup, where)
    if saved == null {
      let _ = run_on(link, host, f"set -eu\nrm -f {where}\n")?
      continue
    }
    guard let table = table_of(saved) else {
      return Err(failure(where, "config backup is not a table"))
    }
    guard let content = field_text(table, "content") else {
      return Err(failure(where, "config backup is not a table"))
    }
    let mode = if check.has(table, "mode") { check.python_str(field(table, "mode")) } else { "0644" }
    put_config(link, host, state_dir, where, mode, content)?
  }
  Ok()
}

# Point ROOT/current at a release atomically, or remove it.
proc switch(link: Link, host: inventory.Host, root: Str, run_id: Str, release: Str?) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  guard let target = release else {
    let _ = run_on(link, host, f"set -eu\nif [ -L {root}/current ]; then rm -f {root}/current; fi\n")?
    return Ok()
  }
  let _ = run_on(link, host, f"set -eu\nif [ -e {root}/current ] && [ ! -L {root}/current ]; then exit 5; fi\nrm -f {root}/current.{run_id}\nln -s releases/{target} {root}/current.{run_id}\nmv -T {root}/current.{run_id} {root}/current\n")?
  Ok()
}

## Apply a service action to each service in order; a restart uses the record's restart command when it has one.
export proc services(link: Link, host: inventory.Host, names: List[Str], action: Str, restart: records.Restart? = null) [env, fs, process, time, error] -> Result[List[Str], LifecycleError] {
  var done: List[Str] = []
  for service in names {
    if action == "enable" {
      let _ = run_on(link, host, f"set -eu\nrc-update add {service} default\n")?
    } else if action == "restart" and restart != null {
      let custom = restart ?? records.Restart(command: "", timeout: 1)
      let command = custom.command.replace("{service}", with: transport.quote(service))
      let _ = run_on(link, host, f"set -eu\n{command}\n", timeout: custom.timeout)?
    } else {
      let _ = run_on(link, host, f"set -eu\nrc-service {service} {action}\n")?
    }
    done += [service]
  }
  Ok(done)
}

## Why a probe of release fails, or null when it passes.
export proc probe_error(link: Link, host: inventory.Host, probe: records.Probe, release: Str?, timeout: Int? = null) [env, fs, process, time, error] -> Result[Str?, LifecycleError] {
  let command = probe.command.replace("{release}", with: release ?? "")
  match link.run(link.hosts, host, command, timeout ?? probe.timeout, null) {
    Ok(result) => Ok(probe_verdict(probe, release, result.stdout))
    Err(error) => Ok(f"readiness probe failed: {error.message}")
  }
}

## Why the output of a probe of release fails it, or null when it passes.
export pure probe_verdict(probe: records.Probe, release: Str?, out: Str) -> Str? {
  if probe.expect not in out {
    return f"readiness probe missed {check.quote(probe.expect)}"
  }
  guard let release_field = probe.release_field else {
    return null
  }
  let lines = [line for line in out.lines() if line.trim() != ""]
  var found: Any = null
  if lines.len() > 0 {
    guard let document = json.decode(lines[lines.len() - 1]) else {
      return f"readiness probe is not JSON; cannot read {check.quote(release_field)}"
    }
    guard let table = table_of(document) else {
      return f"readiness probe {check.quote(release_field)} is None, not release {release ?? "None"}"
    }
    found = field(table, release_field)
    if found == release {
      return null
    }
  }
  f"readiness probe {check.quote(release_field)} is {check.repr(found)}, not release {release ?? "None"}"
}

# Fail when the probe of release fails.
proc check_probe(link: Link, host: inventory.Host, probe: records.Probe, release: Str?, label: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  guard let problem = probe_error(link, host, probe, release)? else {
    return Ok()
  }
  Err(failure(label, problem))
}

pure clock_failure(label: Str, error: Error) -> LifecycleError {
  fault(f"{label}: clock failed: {error.message}")
}

## Probe until healthy or until the probe's timeout has passed; a restarted service may take a while to answer.
export proc await_probe(link: Link, host: inventory.Host, probe: records.Probe, release: Str, label: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  guard let start = link.clock() else { |error|
    return Err(clock_failure(label, error))
  }
  let deadline = start + probe.timeout * 1000
  while true {
    guard let now = link.clock() else { |error|
      return Err(clock_failure(label, error))
    }
    let left = deadline - now
    let timeout = if left <= 0 { 1 } else { (left + 999) / 1000 }
    guard let problem = probe_error(link, host, probe, release, timeout: timeout)? else {
      return Ok()
    }
    guard let later = link.clock() else { |error|
      return Err(clock_failure(label, error))
    }
    if later + link.probe_retry_ms >= deadline {
      return Err(failure(label, problem))
    }
    match link.pause(link.probe_retry_ms) {
      Ok(_) => {}
      Err(error) => {
        return Err(clock_failure(label, error))
      }
    }
  }
  Ok()
}

# Move release to the end of ROOT/releases/order.
proc record_order(link: Link, host: inventory.Host, root: Str, release: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let _ = run_on(link, host, f"set -eu\norder={root}/releases/order\ntouch \"$order\"\ngrep -v \"^{release}$\" \"$order\" > \"$order.tmp\" || true\nprintf \"%s\\n\" \"{release}\" >> \"$order.tmp\"\nmv -f \"$order.tmp\" \"$order\"\n")?
  Ok()
}

# Remove every release past the newest retain, keeping the named ones.
proc prune(link: Link, host: inventory.Host, root: Str, retain: Int, keep: List[Str]) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let recorded = run_on(link, host, f"set -eu\ncat {root}/releases/order 2>/dev/null || true\n")?
  let ordered = [line.trim() for line in recorded.lines() if line.trim() != ""]
  var kept: List[Str] = []
  for item in keep {
    if item not in kept {
      kept += [item]
    }
  }
  var index = ordered.len() - 1
  while index >= 0 {
    let release = ordered[index]
    index -= 1
    if kept.len() >= retain or release in kept {
      continue
    }
    kept += [release]
  }
  for release in ordered {
    if release not in kept {
      let _ = run_on(link, host, f"set -eu\nrm -rf {root}/releases/{release} {root}/releases/{release}.manifest {state_directory(root)}/artifacts/{release}\n")?
    }
  }
  Ok()
}

# The descriptor file of an artifact as text.
proc descriptor_text(descriptor: records.Descriptor) [fs, error] -> Result[Str, LifecycleError] {
  guard let raw = Path(descriptor.descriptor_path).read_bytes() else { |error|
    return Err(fault(error.message))
  }
  guard let text = raw.utf8() else { |error|
    return Err(fault(f"{descriptor.descriptor_path}: {error.message}"))
  }
  Ok(text)
}

# Write the descriptor beside a retained archive on the target.
proc keep_descriptor(link: Link, host: inventory.Host, directory: Str, descriptor: records.Descriptor) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let text = descriptor_text(descriptor)?
  let script = f"set -eu\numask 077\ncat > {directory}/artifact.json.new || " + "{ " + f"rm -f {directory}/artifact.json.new; exit 1; " + "}" + f"\nmv -f {directory}/artifact.json.new {directory}/artifact.json\n"
  match link.run(link.hosts, host, script, transport.COMMAND_TIMEOUT, text) {
    Ok(_) => Ok()
    Err(error) => Err(failure(host.id, f"cannot keep the artifact of {descriptor.release} on the target: {error.message}"))
  }
}

## Keep the deployed descriptor and archive on the target, so a controller without them can fetch the release.
export proc retain_artifact(link: Link, host: inventory.Host, root: Str, descriptor: records.Descriptor, staged_archive: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let directory = f"{state_directory(root)}/artifacts/{descriptor.release}"
  let kept = transport.quote(f"{directory}/{descriptor.archive_path}")
  let _ = run_on(link, host, f"set -eu\numask 077\nmkdir -p $(dirname {kept})\ncp {staged_archive} {kept}.new || " + "{ " + f"rm -f {kept}.new; exit 1; " + "}" + f"\nmv -f {kept}.new {kept}\n")?
  keep_descriptor(link, host, directory, descriptor)
}

## Give the target a copy of an artifact it does not yet keep; return whether anything was written.
export proc keep_artifact(link: Link, host: inventory.Host, root: Str, descriptor: records.Descriptor, bundle: Path) [env, fs, process, time, error] -> Result[Bool, LifecycleError] {
  let directory = f"{state_directory(root)}/artifacts/{descriptor.release}"
  let wanted = sha256_hex(bytes.from_text(descriptor_text(descriptor)?))
  let kept = run_on(link, host, f"set -eu\nif [ -f {directory}/artifact.json ]; then sha256sum < {directory}/artifact.json | cut -d' ' -f1; else printf missing; fi\n")?.trim()
  if kept == wanted {
    return Ok(false)
  }
  let target = f"{directory}/{descriptor.archive_path}"
  let _ = run_on(link, host, f"set -eu\numask 077\nmkdir -p $(dirname {transport.quote(target)})\n")?
  match link.upload(link.hosts, host, bundle, f"{target}.new", transport.COMMAND_TIMEOUT) {
    Ok(_) => {}
    Err(error) => {
      let _ = link.run(link.hosts, host, f"rm -f {transport.quote(target + ".new")}\n", transport.COMMAND_TIMEOUT, null)
      return Err(failure(host.id, f"cannot copy the artifact of {descriptor.release} to the target: {error.message}"))
    }
  }
  let _ = run_on(link, host, f"set -eu\nmv -f {transport.quote(target + ".new")} {transport.quote(target)}\n")?
  keep_descriptor(link, host, directory, descriptor)?
  Ok(true)
}

## Download a release's retained descriptor and archive from its target into destination; the caller verifies them.
export proc fetch_artifact(link: Link, host: inventory.Host, root: Str, release: Str, destination: Path) [env, fs, process, time, error] -> Result[Path, LifecycleError] {
  if !records.RELEASE.matches(release) {
    return Err(failure(host.id, f"{check.quote(release)} is not a release"))
  }
  let directory = f"{state_directory(root)}/artifacts/{release}"
  match destination.mkdir(parents: true) {
    Ok(_) => {}
    Err(error) => {
      if !(destination.is_dir() ?? false) {
        return Err(fault(error.message))
      }
    }
  }
  let descriptor_file = fp"{destination}/artifact.json"
  match link.download(link.hosts, host, f"{directory}/artifact.json", descriptor_file, transport.COMMAND_TIMEOUT) {
    Ok(_) => {}
    Err(error) => {
      return Err(failure(host.id, f"release {release} has no artifact retained on the target: {error.message}"))
    }
  }
  let descriptor = match records.load_descriptor(descriptor_file) {
    Ok(found) => found
    Err(error) => {
      return Err(failure(host.id, f"the artifact retained for {release} is invalid: {record_detail(error)}"))
    }
  }
  let bundle = fp"{destination}/{descriptor.archive_path}"
  match bundle.parent().mkdir(parents: true) {
    Ok(_) => {}
    Err(error) => {
      if !(bundle.parent().is_dir() ?? false) {
        return Err(fault(error.message))
      }
    }
  }
  match link.download(link.hosts, host, f"{directory}/{descriptor.archive_path}", bundle, transport.COMMAND_TIMEOUT) {
    Ok(_) => Ok(destination)
    Err(error) => Err(failure(host.id, f"release {release} has no artifact retained on the target: {error.message}"))
  }
}

## Check the host preparation a record declares; with apply, create a missing account and secret directory. Return what still stands in the way.
export proc prepare(link: Link, host: inventory.Host, account: records.Account?, secrets: List[records.SecretFile], apply: Bool) [env, fs, process, time, error] -> Result[List[Str], LifecycleError] {
  guard let script = prepare_script(account, secrets, apply) else {
    return Ok([])
  }
  Ok(problem_lines(run_on(link, host, script)?))
}

## The script that checks, or with apply creates, the preparation a record declares; null when it declares none.
export pure prepare_script(account: records.Account?, secrets: List[records.SecretFile], apply: Bool) -> Str? {
  if account == null and secrets.len() == 0 {
    return null
  }
  var lines = ["set -eu"]
  guard let wanted = account else {
    return (lines + secret_lines(secrets, apply)).join("\n") + "\n"
  }
  let name = wanted.name
  lines += [
    f"if ! getent group {name} >/dev/null 2>&1; then",
    if apply { f"  addgroup -S {name}" } else { f"  echo 'group {name} is missing'" },
    "fi",
    f"if ! getent passwd {name} >/dev/null 2>&1; then",
    if apply { f"  adduser -S -D -H -h {wanted.home} -s /sbin/nologin -G {name} {name}" } else { f"  echo 'account {name} is missing'" },
    "fi",
  ]
  (lines + secret_lines(secrets, apply)).join("\n") + "\n"
}

pure secret_lines(secrets: List[records.SecretFile], apply: Bool) -> List[Str] {
  var lines: List[Str] = []
  for secret in secrets {
    let directory = dirname(secret.path)
    let group_name = after(secret.owner, ":")
    var octal = secret.mode
    while octal.starts_with("0") and octal.byte_len() > 1 {
      octal = octal.byte_slice(1, length: octal.byte_len() - 1)
    }
    let wanted = f"{secret.owner} {octal}"
    lines += [
      f"if [ ! -d {directory} ]; then",
      if apply { f"  mkdir -p {directory}; chown root:{group_name} {directory}; chmod 0750 {directory}" } else { f"  echo 'directory {directory} is missing'" },
      "fi",
      f"if [ ! -f {secret.path} ]; then",
      f"  echo 'secret {secret.path} is missing; provide it as {secret.owner} {secret.mode}'",
      "else",
      f"  found=$(stat -c '%U:%G %a' {secret.path})",
      f"  [ \"$found\" = '{wanted}' ] || echo \"secret {secret.path} is $found, not {secret.owner} {secret.mode}\"",
      "fi",
    ]
  }
  lines
}

## The problems a prepare script printed, one per line.
export pure problem_lines(out: Str) -> List[Str] {
  [line for line in out.lines() if line.trim() != ""]
}

# Prepare the host and fail on what still stands in the way.
proc prepared(link: Link, host: inventory.Host, account: records.Account?, secrets: List[records.SecretFile], label: Str) [env, fs, process, time, error] -> Result[Unit, LifecycleError] {
  let problems = prepare(link, host, account, secrets, true)?
  if problems.len() > 0 {
    return Err(failure(label, "host preparation is incomplete: " + problems.join("; ")))
  }
  Ok()
}

# Whether the controller's record of the plan's release is exactly what a deploy would write.
proc recorded_as(store: Store, plan: Plan) [fs, error] -> Result[Bool, LifecycleError] {
  guard let kept = release_record(store, plan.descriptor.release)? else {
    return Ok(false)
  }
  Ok(compact(kept)? == compact(native_release(plan))?)
}

# A native release's record: its revision, tree, manifest and config.
pure native_release(plan: Plan) -> Map[Any] {
  var files: List[Any] = []
  for entry in plan.config {
    let item: Map[Any] = {path: entry.path, mode: entry.mode, content: entry.content}
    files += [item]
  }
  {
    schema: SCHEMA,
    kind: records.NATIVE,
    release: plan.descriptor.release,
    source_revision: plan.descriptor.source_revision,
    tree_sha256: plan.descriptor.tree_sha256,
    manifest: manifest_text(plan.descriptor.files),
    config: files,
  }
}

# The config files of a release record.
pure record_config(record: Map[Any]) -> List[records.ConfigFile] {
  [records.ConfigFile(path: field_text(item, "path") ?? "", content: field_text(item, "content") ?? "", mode: field_text(item, "mode") ?? "") for item in tables(field(record, "config"))]
}

## The detail of a record error, without its file and location.
export pure record_detail(error: check.RecordError) -> Str {
  match error {
    check.RecordError.Invalid {detail, ..} => detail
  }
}

## A native target and how its services run.
export type Native = {
  store: Store,
  host: inventory.Host,
  root: Str,
  services: List[Str],
  probe: records.Probe,
  retain: Int,
  restart: records.Restart?,
  restart_on_release: Bool,
}

## The native context of a workload environment.
export pure native_context(store: Store, host: inventory.Host, desired: records.Desired) -> Native {
  Native(store:, host:, root: desired.root, services: desired.services, probe: desired.probe, retain: desired.retain, restart: desired.restart, restart_on_release: desired.restart_on_release)
}

# A journal that lists restarted services, empty before the first restart.
pure restarting(document: Map[Any]) -> Map[Any] {
  if check.has(document, "restarted") {
    return document
  }
  var out = document
  out["restarted"] = []
  out
}

# A journal that lists each restarted service once.
pure restarted_journal(document: Map[Any], done: List[Str]) -> Map[Any] {
  var restarted = items(field(document, "restarted"))
  for service in done {
    if service not in strings(restarted) {
      restarted += [service]
    }
  }
  var out = document
  out["restarted"] = restarted
  out
}

# Return the target to the release and config it had before this run mutated it.
proc revert(ctx: Native, start: Map[Any], order: List[Str]) [env, fs, process, time, error] -> Result[Step, LifecycleError] {
  let store = ctx.store
  let link = store.link
  var document = start
  let previous = field_text(document, "previous")
  let untouched = !ctx.restart_on_release and !truthy(field(document, "config_backup"))
  document = marked(document, "reverting", {})
  match write_journal(store, document) {
    Ok(_) => {}
    Err(error) => {
      return Ok(Step(journal: document, result: "", failure: error))
    }
  }
  let backup = table_of(field(document, "config_backup")) ?? {}
  let restored = try {
    if previous != null {
      let release = previous ?? ""
      let record = release_record(store, release)?
      if record == null {
        document = note_error(store, document, f"rollback: {release} has no verified record; restored the bytes that were running")?
      } else {
        verify_tree(link, ctx.host, check.python_str(field(record ?? {}, "manifest")), f"{ctx.root}/releases/{release}", store.state_dir, store.label)?
      }
    }
    restore_config(link, ctx.host, store.state_dir, backup, order)?
    switch(link, ctx.host, ctx.root, check.python_str(field(document, "run")), previous)?
    if previous == null {
      if !untouched {
        let saved = [key for key in backup.keys() if field(backup, key) != null]
        if truthy(field(document, "config_existed")) or saved.len() > 0 {
          document = restarting(document)
          document = restarted_journal(document, services(link, ctx.host, ctx.services, "restart", ctx.restart)?)
        } else {
          let _ = services(link, ctx.host, ctx.services, "stop")?
        }
      }
      document = marked(document, "reverted", {})
      write_journal(store, document)?
      "failed"
    } else {
      if !untouched {
        document = restarting(document)
        document = restarted_journal(document, services(link, ctx.host, ctx.services, "restart", ctx.restart)?)
      }
      check_probe(link, ctx.host, ctx.probe, previous, store.label)?
      ""
    }
  }
  match restored {
    Ok(result) => {
      if result != "" {
        return Ok(Step(journal: document, result:, failure: null))
      }
    }
    Err(error) => {
      if is_fault(error) {
        return Ok(Step(journal: document, result: "", failure: error))
      }
      let noted = try {
        document = note_error(store, document, f"rollback: {detail(error)}")?
        "rollback-failed"
      }
      return Ok(stepped(document, noted))
    }
  }
  document = marked(document, "reverted", {})
  let written = try {
    write_journal(store, document)?
    "rolled-back"
  }
  Ok(stepped(document, written))
}

## A revert to the prior live release completes a failed deploy, but it fails the rollback that asked for another release.
export pure reverted(kind: Any, result: Str) -> Str {
  if kind == "rollback" and result == "rolled-back" {
    return "failed"
  }
  result
}

# The release ROOT/current names on the target, or null.
proc current_release(link: Link, host: inventory.Host, root: Str) [env, fs, process, time, error] -> Result[Str?, LifecycleError] {
  let out = run_on(link, host, f"set -eu\nif [ -L {root}/current ]; then readlink {root}/current; else printf missing; fi\n")?.trim()
  if out.starts_with("releases/") {
    return Ok(out.byte_slice(9, length: out.byte_len() - 9))
  }
  Ok(null)
}

# Why an open journal no longer describes the target: a later run moved current somewhere this run never put it.
proc superseded(ctx: Native, document: Map[Any]) [env, fs, process, time, error] -> Result[Str?, LifecycleError] {
  let current = current_release(ctx.store.link, ctx.host, ctx.root)?
  if current == field(document, "release") or current == field(document, "previous") {
    return Ok(null)
  }
  let previous = if truthy(field(document, "previous")) { check.python_str(field(document, "previous")) } else { "missing" }
  Ok(f"current is {current ?? "missing"}, not {check.python_str(field(document, "release"))} or {previous}; a later run changed the target, so nothing was reverted")
}

## Whether a journal belongs to a run that has not settled.
export pure unsettled(document: Map[Any]) -> Bool {
  if field(document, "schema") != SCHEMA {
    return false
  }
  guard let result = field_text(document, "result") else {
    return truthy(field(document, "run"))
  }
  result not in SETTLED and truthy(field(document, "run"))
}

# Finish a run this controller left unsettled before a new run starts; return how it settled, or null.
proc settle_interrupted(ctx: Native, takeover: Str?) [env, fs, process, time, error] -> Result[Str?, LifecycleError] {
  let store = ctx.store
  let link = store.link
  var document = journal(store)?
  if !unsettled(document) {
    return Ok(null)
  }
  let run_id = check.python_str(field(document, "run"))
  let held = acquire(link, ctx.host, ctx.root, run_id, store.state_dir, takeover)?
  defer {
    let _ = release_lock(link, ctx.host, ctx.root, run_id, store.state_dir, held)
  }
  let steps = strings(field(document, "steps"))
  let mutated = "mutating" in steps
  let kind = field(document, "kind")
  let outcome = try {
    var result = "abandoned"
    if "healthy" in steps {
      result = if kind == "deploy" { "deployed" } else { "rolled-back" }
      if !truthy(field(document, "activation")) {
        let logged_kind = if check.has(document, "kind") { check.python_str(kind) } else { "deploy" }
        document = activate_log(store, document, text_or_empty(document, "release"), logged_kind, result, true)?
        write_journal(store, document)?
      }
    } else if mutated {
      let moved = superseded(ctx, document)?
      if moved != null {
        result = "superseded"
        document = note_error(store, document, moved ?? "")?
      } else {
        let step = revert(ctx, document, [])?
        document = step.journal
        result = unstep(step)?
        if result != "rollback-failed" and (kind == "deploy" or kind == "rollback") and (result != "failed" or field(document, "previous") != null) {
          let previous = if truthy(field(document, "previous")) { check.python_str(field(document, "previous")) } else { "" }
          document = activate_log(store, document, previous, check.python_str(kind), result, false)?
          write_journal(store, document)?
        }
        result = reverted(kind, result)
      }
    }
    document = note_error(store, document, f"interrupted run settled as {result}")?
    write_receipt(store, journal_receipt(store, document, result, null))?
    document = settle_journal(store, document, result)?
    if result == "rollback-failed" {
      Err(failure(store.label, f"interrupted run {run_id} could not be rolled back; inspect the target"))?
    }
    result
  }
  match outcome {
    Ok(result) => Ok(result)
    Err(error) => Err(error)
  }
}

## Settle a native target's interrupted run so the next plan observes the settled target; return how it settled, or null.
export proc settle_native(link: Link, host: inventory.Host, desired: records.Desired, state_dir: Path, takeover: Str? = null) [env, fs, process, time, error] -> Result[Str?, LifecycleError] {
  let store = attach(new_store(link, state_dir, records.label(desired.target)), host, desired.root)?
  settle_interrupted(native_context(store, host, desired), takeover)
}

# Mutate the target to release and config; revert on any failure after the first write.
proc apply(ctx: Native, start: Map[Any], release: Str, config: List[records.ConfigFile], found: List[ConfigDigest], kind: Str) [env, fs, process, time, error] -> Result[Step, LifecycleError] {
  let store = ctx.store
  let link = store.link
  var document = marked(start, "mutating", {})
  match write_journal(store, document) {
    Ok(_) => {}
    Err(error) => {
      return Ok(Step(journal: document, result: "", failure: error))
    }
  }
  let order = [entry.path for entry in config]
  let attempt = try {
    var backup = table_of(field(document, "config_backup")) ?? {}
    if !check.has(document, "config_backup") {
      document["config_backup"] = backup
    }
    if !check.has(document, "config_existed") {
      let existed: List[Any] = [item.path for item in found |> sort-by { |item| item.path } if item.digest != "missing"]
      document["config_existed"] = existed
    }
    var changed: List[Str] = []
    for entry in config {
      let digest = [item.digest for item in found if item.path == entry.path]
      if digest.len() > 0 and digest[digest.len() - 1] == sha256_hex(bytes.from_text(entry.content)) {
        continue
      }
      if entry.path not in backup.keys() {
        backup[entry.path] = read_config(link, ctx.host, entry.path)?
        document["config_backup"] = backup
        write_journal(store, document)?
      }
      put_config(link, ctx.host, store.state_dir, entry.path, entry.mode, entry.content)?
      changed += [entry.path]
    }
    document = marked(document, "configured", {configs_changed: changed})
    write_journal(store, document)?
    switch(link, ctx.host, ctx.root, check.python_str(field(document, "run")), release)?
    document = marked(document, "activated", {})
    write_journal(store, document)?
    let enabled = services(link, ctx.host, ctx.services, "enable")?
    document = marked(document, "enabled", {enabled: enabled})
    write_journal(store, document)?
    var restarted: List[Str] = []
    if ctx.restart_on_release or changed.len() > 0 {
      restarted = services(link, ctx.host, ctx.services, "restart", ctx.restart)?
    }
    document = marked(document, "restarted", {restarted: restarted})
    write_journal(store, document)?
    check_probe(link, ctx.host, ctx.probe, release, store.label)?
    ""
  }
  let healthy = if kind == "deploy" { "deployed" } else { "rolled-back" }
  match attempt {
    Ok(_) => {
      let finished = try {
        document = marked(document, "healthy", {})
        write_journal(store, document)?
        document = activate_log(store, document, release, kind, healthy, true)?
        write_journal(store, document)?
        healthy
      }
      Ok(stepped(document, finished))
    }
    Err(error) => {
      if is_fault(error) {
        return Ok(Step(journal: document, result: "", failure: error))
      }
      let finished = try {
        document = note_error(store, document, detail(error))?
        let step = revert(ctx, document, order)?
        document = step.journal
        let result = unstep(step)?
        if result != "failed" or field(document, "previous") != null {
          let previous = if truthy(field(document, "previous")) { check.python_str(field(document, "previous")) } else { "" }
          document = activate_log(store, document, previous, kind, result, false)?
          write_journal(store, document)?
        }
        reverted(kind, result)
      }
      Ok(stepped(document, finished))
    }
  }
}

# Check a native plan and its archive before anything touches the target.
proc check_plan(plan: Plan, bundle: Path) [fs, error] -> Result[Unit, LifecycleError] {
  let label = records.label(plan.target)
  check_run(plan.run, label)?
  let desired = records.Desired(
    target: plan.target,
    root: plan.root,
    services: plan.services,
    config: plan.config,
    probe: plan.probe,
    retain: plan.retain,
    selected: null,
    marker_service: null,
    backup: null,
    restart: plan.restart,
    restart_on_release: plan.restart_on_release,
    account: null,
    secrets: [],
  )
  let bound = try {
    records.bind(plan.descriptor, plan.target)?
    records.check_desired(desired, label)?
  }
  match bound {
    Ok(_) => {}
    Err(error) => {
      return Err(failure(label, record_detail(error)))
    }
  }
  if plan.descriptor.kind != records.NATIVE {
    return Err(failure(label, f"kind {check.quote(plan.descriptor.kind)} needs a container backend"))
  }
  check_archive(plan.descriptor, bundle, label)
}

## Verify a local archive against its descriptor.
export proc check_archive(descriptor: records.Descriptor, bundle: Path, label: Str) [fs, error] -> Result[Unit, LifecycleError] {
  guard let raw = bundle.read_bytes() else { |error|
    return Err(failure(label, f"cannot read the archive: {check.os_detail(error.message)}"))
  }
  match records.verify_archive(descriptor, sha256_hex(raw), raw.len()) {
    Ok(_) => Ok()
    Err(error) => Err(failure(label, f"selected archive failed verification: {error.message}"))
  }
}

## Deploy a native plan: stage, install, switch, restart and probe under the target lock, reverting on failure.
export proc deploy(link: Link, host: inventory.Host, plan: Plan, bundle: Path, state_dir: Path, markers: Markers) [env, fs, net, process, time, error] -> Result[Receipt, LifecycleError] {
  let label = records.label(plan.target)
  let unbound = new_store(link, state_dir, label)
  let release = plan.descriptor.release
  match check_plan(plan, bundle) {
    Ok(_) => {}
    Err(error) => {
      return refuse(unbound, plan.run, release, error)
    }
  }
  guard let store = attach(unbound, host, plan.root) else { |error|
    return refuse(unbound, plan.run, release, error)
  }
  let ctx = Native(store:, host:, root: plan.root, services: plan.services, probe: plan.probe, retain: plan.retain, restart: plan.restart, restart_on_release: plan.restart_on_release)
  match settle_interrupted(ctx, null) {
    Ok(_) => {}
    Err(error) => {
      return refuse(store, plan.run, release, error)
    }
  }
  var document: Map[Any] = {schema: SCHEMA, run: plan.run, kind: "deploy", release: release, steps: [], markers: markers.service != null}
  let held = match acquire(link, host, plan.root, plan.run, state_dir) {
    Ok(lock) => lock
    Err(error) => {
      return refuse(store, plan.run, release, error)
    }
  }
  defer {
    let _ = release_lock(link, host, plan.root, plan.run, state_dir, held)
  }
  let outcome = try {
    document = marked(document, "locked", {})
    write_journal(store, document)?
    let found = check_observed(link, host, plan.root, plan.config, plan.observed, label)?
    let current = found.current
    document = marked(document, "read", {previous: current})
    write_journal(store, document)?
    refuse_rewrite(store, host, plan)?
    prepared(link, host, plan.account, plan.secrets, label)?
    var unchanged = true
    for entry in plan.config {
      let digest = [item.digest for item in found.configs if item.path == entry.path]
      if digest.len() == 0 or digest[0] != sha256_hex(bytes.from_text(entry.content)) {
        unchanged = false
      }
    }
    # A release already current with its recorded bytes, config and tree needs no staging, record, order or retained copy.
    var resting = current == release and unchanged and recorded_as(store, plan)?
    if resting {
      resting = tree_intact(link, host, plan, state_dir)?
    }
    var reinstalled = false
    if !resting {
      stage(link, host, plan, bundle, state_dir)?
      document = marked(document, "staged", {})
      write_journal(store, document)?
      reinstalled = install_tree(link, host, plan, state_dir)?
      record_order(link, host, plan.root, release)?
      record_release(store, native_release(plan))?
      retain_artifact(link, host, plan.root, plan.descriptor, f"{plan.root}/staging/{plan.run}/archive.tar.gz")?
      document = marked(document, "installed", {})
      write_journal(store, document)?
    }
    var result = ""
    if resting or (current == release and unchanged and !reinstalled) {
      result = "no-op"
      if probe_error(link, host, plan.probe, release)? != null {
        let restarted = services(link, host, plan.services, "restart", plan.restart)?
        document = marked(document, "restarted", {restarted: restarted})
        write_journal(store, document)?
        check_probe(link, host, plan.probe, release, label)?
        result = "recovered"
      }
      if !resting {
        let _ = run_on(link, host, f"set -eu\nrm -rf {plan.root}/staging/{plan.run}\n")?
      }
      document = marked(document, result, {})
      write_journal(store, document)?
    } else {
      let step = apply(ctx, document, release, plan.config, found.configs, "deploy")?
      document = step.journal
      result = unstep(step)?
      if result == "deployed" {
        var keep = [release]
        if current != null and current != release {
          keep += [current ?? ""]
        }
        prune(link, host, plan.root, plan.retain, keep)?
        let _ = run_on(link, host, f"set -eu\nrm -rf {plan.root}/staging/{plan.run}\n")?
        document = marked(document, "pruned", {})
        write_journal(store, document)?
      }
    }
    result
  }
  close(store, document, outcome, markers)
}

# Finish a run with its result, or record the failure that stopped it and finish it as failed.
proc close(store: Store, document: Map[Any], outcome: Result[Str, LifecycleError], markers: Markers) [env, fs, net, process, time, error] -> Result[Receipt, LifecycleError] {
  match outcome {
    Ok(result) => finish(store, document, result, markers)
    Err(error) => {
      if is_fault(error) {
        return Err(error)
      }
      let noted = note_error(store, document, detail(error))?
      finish(store, noted, "failed", markers)
    }
  }
}

## Roll a native target back to a recorded release, or to the verified previous one.
export proc rollback(link: Link, host: inventory.Host, desired: records.Desired, state_dir: Path, run_id: Str, observed: Observed, release: Str?, markers: Markers) [env, fs, net, process, time, error] -> Result[Receipt, LifecycleError] {
  let label = records.label(desired.target)
  let unbound = new_store(link, state_dir, label)
  var store = unbound
  var chosen = release
  var record: Map[Any] = {}
  let checked = try {
    check_run(run_id, label)?
    match records.check_desired(desired, label) {
      Ok(_) => {}
      Err(error) => {
        Err(failure(label, record_detail(error)))?
      }
    }
    store = attach(unbound, host, desired.root)?
    if chosen == null {
      chosen = previous_release(store, observed.current)?
      if chosen == null {
        Err(failure(label, "no verified previous release is recorded; name the release to roll back to"))?
      }
    }
    let target = chosen ?? ""
    let found = release_record(store, target)?
    if found == null {
      Err(failure(label, f"release {target} has no verified record from an earlier deploy"))?
    }
    record = found ?? {}
  }
  match checked {
    Ok(_) => {}
    Err(error) => {
      return refuse(store, run_id, chosen ?? "", error)
    }
  }
  let target = chosen ?? ""
  let ctx = native_context(store, host, desired)
  let locked = try {
    let _ = settle_interrupted(ctx, null)?
    acquire(link, host, desired.root, run_id, state_dir)?
  }
  let held = match locked {
    Ok(lock) => lock
    Err(error) => {
      return refuse(store, run_id, target, error)
    }
  }
  defer {
    let _ = release_lock(link, host, desired.root, run_id, state_dir, held)
  }
  var document: Map[Any] = {schema: SCHEMA, run: run_id, kind: "rollback", release: target, steps: [], markers: markers.service != null}
  let outcome = try {
    document = marked(document, "locked", {})
    write_journal(store, document)?
    let config = record_config(record)
    var paths: List[Str] = []
    for entry in config + desired.config {
      if entry.path not in paths {
        paths += [entry.path]
      }
    }
    let found = check_observed(link, host, desired.root, desired.config, observed, label)?
    let digests = read_current(link, host, desired.root, paths |> sort())?
    document = marked(document, "read", {previous: found.current})
    write_journal(store, document)?
    if found.current == target {
      Err(failure(label, f"release {target} is already current"))?
    }
    prepared(link, host, desired.account, desired.secrets, label)?
    verify_tree(link, host, check.python_str(field(record, "manifest")), f"{desired.root}/releases/{target}", state_dir, label)?
    document = marked(document, "verified", {})
    write_journal(store, document)?
    let step = apply(ctx, document, target, config, digests.configs, "rollback")?
    document = step.journal
    unstep(step)?
  }
  close(store, document, outcome, markers)
}
