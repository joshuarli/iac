##! Application-state backup and restore of a workload target under its target lock.

use check
use container
use inventory
use lifecycle
use records
use transport

## What a target ran when it was planned: a native or a container observation.
export enum Observation {
  NativeState(lifecycle.Observed),
  ContainerState(container.Observed),
}

## One kept backup.
export type BackupRecord = {target: Str, run: Str, digest: Str, release: Str, path: Path}

## The JSON form of a backup record.
export pure backup_json(record: BackupRecord) -> Map[Any] {
  {target: record.target, run: record.run, digest: record.digest, release: record.release, path: record.path.display()}
}

# A command run while the services are stopped; what names it in a failure, or null for a plain target command.
type Action = {script: Str, timeout: Int, what: Str?}

# The directory that keeps a target's backups.
pure backup_dir(store: lifecycle.Store) -> Path {
  fp"{store.state_dir}/backups/{store.name}"
}

# The sha256 of a local file.
proc file_digest(source: Path) [fs, error] -> Result[Str, lifecycle.LifecycleError] {
  match hash.sha256(source) {
    Ok(digest) => Ok(digest.hex())
    Err(error) => Err(lifecycle.fault(error.message))
  }
}

# The sha256 of a path on the target.
proc target_digest(link: lifecycle.Link, host: inventory.Host, where: Str) [env, fs, process, time, error] -> Result[Str, lifecycle.LifecycleError] {
  let out = lifecycle.run_on(link, host, f"set -eu\nsha256sum < {transport.quote(where)} | cut -d' ' -f1\n")?.trim()
  if !lifecycle.SHA256.matches(out) {
    return Err(lifecycle.failure(host.id, f"{check.quote(where)} has no readable digest"))
  }
  Ok(out)
}

# The release this controller last made live: the newest activation, which a revert records as the release it restored.
proc recorded_release(store: lifecycle.Store) [fs, error] -> Result[Str?, lifecycle.LifecycleError] {
  let entries = lifecycle.activations(store)?
  var index = entries.len() - 1
  while index >= 0 {
    let entry = entries[index]
    index -= 1
    guard let release = lifecycle.field_text(entry, "release") else {
      continue
    }
    if records.RELEASE.matches(release) {
      return Ok(release)
    }
  }
  Ok(null)
}

# Under the target lock: confirm the observed state and return the live release.
proc held_release(link: lifecycle.Link, host: inventory.Host, workload: records.Workload, observed: Observation, label: Str, store: lifecycle.Store) [env, fs, process, time, error] -> Result[Str, lifecycle.LifecycleError] {
  var release: Str? = null
  match workload {
    records.Container(desired) => {
      let found = container.facts(container.inspect(link, host, desired.container)?)
      let same = match observed {
        ContainerState(planned) => found != null and container.observed_of(found) == planned
        NativeState(_) => false
      }
      if !same {
        return Err(lifecycle.failure(label, "observed state changed since the plan"))
      }
      release = container.probe_release(link, host, desired.probe)?
      if release == null {
        release = recorded_release(store)?
      }
    }
    records.Native(desired) => {
      let planned = match observed {
        NativeState(found) => found
        ContainerState(_) => {
          return Err(lifecycle.failure(label, "a native target needs a native observation"))
        }
      }
      let now = lifecycle.observe(link, host, desired.root, desired.config)?
      if now != planned {
        return Err(lifecycle.failure(label, f"observed state changed since the plan: planned {lifecycle.observed_repr(planned)}, found {lifecycle.observed_repr(now)}"))
      }
      release = now.current
    }
  }
  guard let live = release else {
    return Err(lifecycle.failure(label, "no live release to back up or restore"))
  }
  Ok(live)
}

# Run commands with the native services stopped; every stopped service is started again, and the first error wins.
proc with_services_stopped(link: lifecycle.Link, host: inventory.Host, workload: records.Workload, label: Str, actions: List[Action]) [env, fs, process, time, error] -> Result[Unit, lifecycle.LifecycleError] {
  let names = match workload {
    records.Native(desired) => desired.services
    records.Container(_) => []
  }
  var stopped: List[Str] = []
  var waiting: List[Str] = []
  defer {
    for service in waiting {
      let _ = lifecycle.run_on(link, host, lifecycle.starting(f"rc-service {service} start"))
    }
  }
  let acted = try {
    for service in names {
      let _ = lifecycle.run_on(link, host, f"set -eu\nrc-service {service} stop\n")?
      stopped += [service]
      waiting += [service]
    }
    for action in actions {
      guard let what = action.what else {
        let _ = lifecycle.run_on(link, host, action.script, timeout: action.timeout)?
        continue
      }
      match link.run(link.hosts, host, action.script, action.timeout, null) {
        Ok(_) => {}
        Err(error) => {
          Err(lifecycle.failure(label, f"{what} failed: {error.message}"))?
        }
      }
    }
  }
  var failures: List[lifecycle.LifecycleError] = []
  for service in stopped {
    waiting = [name for name in waiting if name != service]
    match lifecycle.run_on(link, host, lifecycle.starting(f"rc-service {service} start")) {
      Ok(_) => {}
      Err(error) => {
        failures += [error]
      }
    }
  }
  match acted {
    Ok(_) => {}
    Err(error) => {
      return Err(error)
    }
  }
  if failures.len() > 0 {
    return Err(failures[0])
  }
  Ok()
}

# Run one target command, naming what failed.
proc run_named(link: lifecycle.Link, host: inventory.Host, script: Str, timeout: Int, label: Str, what: Str) [env, fs, process, time, error] -> Result[Unit, lifecycle.LifecycleError] {
  match link.run(link.hosts, host, script, timeout, null) {
    Ok(_) => Ok()
    Err(error) => Err(lifecycle.failure(label, f"{what} failed: {error.message}"))
  }
}

## Where a workload's lifecycle lock and state live on its target.
export pure lock_root(workload: records.Workload) -> Str {
  match workload {
    records.Native(desired) => desired.root
    records.Container(desired) => desired.install_root
  }
}

## The backup a workload environment declares, or null.
export pure workload_backup(workload: records.Workload) -> records.Backup? {
  match workload {
    records.Native(desired) => desired.backup
    records.Container(desired) => desired.backup
  }
}

## The readiness probe of a workload environment.
export pure workload_probe(workload: records.Workload) -> records.Probe {
  match workload {
    records.Native(desired) => desired.probe
    records.Container(desired) => desired.probe
  }
}

## Export application state on the target and keep a digest-verified copy in the local store.
export proc backup(link: lifecycle.Link, host: inventory.Host, workload: records.Workload, state_dir: Path, run_id: Str, observed: Observation) [env, fs, process, time, error] -> Result[BackupRecord, lifecycle.LifecycleError] {
  let label = records.label(records.workload_target(workload))
  lifecycle.check_run(run_id, label)?
  guard let spec = workload_backup(workload) else {
    return Err(lifecycle.failure(label, "the workload record declares no backup"))
  }
  let root = lock_root(workload)
  let store = lifecycle.attach(lifecycle.new_store(link, state_dir, label), host, root)?
  let held = lifecycle.acquire(link, host, root, run_id, state_dir)?
  defer {
    let _ = lifecycle.release_lock(link, host, root, run_id, state_dir, held)
  }
  let release = held_release(link, host, workload, observed, label, store)?
  let exporting = Action(script: f"umask 077\n{spec.export}\nchmod 600 {transport.quote(spec.path)}\n", timeout: spec.timeout, what: "export")
  with_services_stopped(link, host, workload, label, [exporting])?
  let digest = target_digest(link, host, spec.path)?
  let directory = backup_dir(store)
  lifecycle.private_dir(directory)?
  let partial = fp"{directory}/.{digest}.{lifecycle.token(4)?}"
  let kept = fp"{directory}/{digest}"
  defer {
    let _ = partial.remove()
  }
  let fetched = try {
    match link.download(link.hosts, host, spec.path, partial, spec.timeout) {
      Ok(_) => {}
      Err(error) => {
        Err(lifecycle.failure(label, f"backup download failed: {error.message}"))?
      }
    }
    if file_digest(partial)? != digest {
      Err(lifecycle.failure(label, "the downloaded backup does not match the target digest"))?
    }
    match partial.rename(to: kept, overwrite: true) {
      Ok(_) => {}
      Err(error) => {
        Err(lifecycle.fault(error.message))?
      }
    }
  }
  match fetched {
    Ok(_) => {}
    Err(error) => {
      return Err(error)
    }
  }
  lifecycle.await_probe(link, host, workload_probe(workload), release, label)?
  let index_path = fp"{directory.parent()}/{store.name}.json"
  var index = lifecycle.read_json(index_path)?
  let entry: Map[Any] = {run: run_id, digest: digest, release: release}
  let recorded: List[Any] = lifecycle.items(lifecycle.field(index, "backups")) + [entry]
  index["backups"] = recorded
  let _ = lifecycle.atomic_json(directory.parent(), f"{store.name}.json", index)?
  let listed: List[Any] = newest(recorded, spec.keep)
  if listed.len() < recorded.len() {
    drop_unlisted(directory, recorded, listed)?
    index["backups"] = listed
    let _ = lifecycle.atomic_json(directory.parent(), f"{store.name}.json", index)?
  }
  Ok(BackupRecord(target: label, run: run_id, digest:, release:, path: kept))
}

# The last keep entries, or all of them without a limit.
pure newest(entries: List[Any], keep: Int?) -> List[Any] {
  guard let limit = keep else {
    return entries
  }
  if entries.len() <= limit {
    return entries
  }
  entries[entries.len() - limit..]
}

pure digests(entries: List[Any]) -> List[Str] {
  [lifecycle.field_text(lifecycle.table_of(entry) ?? {}, "digest") ?? "" for entry in entries]
}

# Delete the stored copies of recorded backups the index no longer lists; equal backups share one copy.
proc drop_unlisted(directory: Path, recorded: List[Any], listed: List[Any]) [fs, error] -> Result[Unit, lifecycle.LifecycleError] {
  let wanted = digests(listed)
  for digest in digests(recorded) {
    if !lifecycle.SHA256.matches(digest) or digest in wanted {
      continue
    }
    if let Err(error) = fp"{directory}/{digest}".remove() {
      if !(error is NotFound) {
        return Err(lifecycle.fault(f"the new backup is stored, but the old copy {digest} was not deleted: {error.message}"))
      }
    }
  }
  Ok()
}

## The backups the local store keeps for a target, oldest first.
export proc backups(link: lifecycle.Link, state_dir: Path, label: Str) [fs, error] -> Result[List[Any], lifecycle.LifecycleError] {
  let store = lifecycle.new_store(link, state_dir, label)
  let index = lifecycle.read_json(fp"{store.state_dir}/backups/{store.name}.json")?
  Ok(lifecycle.items(lifecycle.field(index, "backups")))
}

## Upload a stored backup, verify it on the target, restore it and probe the live release; return the release.
export proc restore(link: lifecycle.Link, host: inventory.Host, workload: records.Workload, state_dir: Path, run_id: Str, observed: Observation, digest: Str) [env, fs, process, time, error] -> Result[Str, lifecycle.LifecycleError] {
  let label = records.label(records.workload_target(workload))
  lifecycle.check_run(run_id, label)?
  guard let spec = workload_backup(workload) else {
    return Err(lifecycle.failure(label, "the workload record declares no backup"))
  }
  if !lifecycle.SHA256.matches(digest) {
    return Err(lifecycle.failure(label, "a backup is named by its 64-hex digest"))
  }
  let unbound = lifecycle.new_store(link, state_dir, label)
  let local = fp"{backup_dir(unbound)}/{digest}"
  if !(local.is_file() ?? false) or file_digest(local)? != digest {
    return Err(lifecycle.failure(label, f"backup {digest[..12]} is not in the local store or failed verification"))
  }
  let root = lock_root(workload)
  let store = lifecycle.attach(unbound, host, root)?
  let held = lifecycle.acquire(link, host, root, run_id, state_dir)?
  defer {
    let _ = lifecycle.release_lock(link, host, root, run_id, state_dir, held)
  }
  let release = held_release(link, host, workload, observed, label, store)?
  let staged = f"{spec.path}.iac-{run_id}"
  match link.upload(link.hosts, host, local, staged, spec.timeout) {
    Ok(_) => {}
    Err(error) => {
      let _ = lifecycle.run_on(link, host, f"rm -f {transport.quote(staged)}\n")?
      return Err(lifecycle.failure(label, f"backup upload failed: {error.message}"))
    }
  }
  let _ = lifecycle.run_on(link, host, f"set -eu\nchmod 600 {transport.quote(staged)}\n")?
  if target_digest(link, host, staged)? != digest {
    let _ = lifecycle.run_on(link, host, f"rm -f {transport.quote(staged)}\n")?
    return Err(lifecycle.failure(label, "the uploaded backup does not match its digest"))
  }
  let put_back = [
    Action(script: f"set -eu\nmv -f {transport.quote(staged)} {transport.quote(spec.path)}\n", timeout: transport.COMMAND_TIMEOUT, what: null),
    Action(script: spec.restore, timeout: spec.timeout, what: "restore"),
  ]
  with_services_stopped(link, host, workload, label, put_back)?
  lifecycle.await_probe(link, host, workload_probe(workload), release, label)?
  guard let settle = spec.settle else {
    return Ok(release)
  }
  run_named(link, host, settle, spec.timeout, label, "settle")?
  Ok(release)
}
