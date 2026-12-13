##! Disposable Alpine/OpenRC drill for the native lifecycle engine.
##!
##! Run with `make accept-life`. It starts a throwaway container, exercises the engine against real
##! BusyBox and OpenRC, crosses runs between the Python and XSH implementations, and removes the container.
##! It never contacts a managed host.

use backup
use inventory
use lifecycle
use operate
use package
use records
use transport

const CONTAINER = "iac-life-drill"
const IMAGE = "alpine:3.21"
const ROOT = "/opt/synth"
const LABEL = "synth:disposable@drill"
const RELEASE_A = "aaaaaaaaaaaa"
const RELEASE_B = "bbbbbbbbbbbb"
const RELEASE_C = "cccccccccccc"
const CRASHED = 70
const UNIT = "#!/sbin/openrc-run\ncommand=\"/opt/synth/current/synth\"\ncommand_background=\"yes\"\npidfile=\"/run/synth.pid\"\n"
const PROBE = records.Probe(
  command: "i=0; while [ $i -lt 20 ]; do if rc-service synth status >/dev/null 2>&1 && grep -q '\"release\":\"{release}\"' /run/synth.health; then break; fi; i=$((i + 1)); sleep 0.5; done; cat /run/synth.health",
  expect: "\"ok\":true",
  timeout: 20,
  release_field: "release",
)
const CONFIG = [
  records.ConfigFile(path: "/etc/init.d/synth", content: UNIT, mode: "0755"),
  records.ConfigFile(path: "/etc/synth.env", content: "PORT=8081\n", mode: "0644"),
]
const RESTART = records.Restart(command: "rc-service {service} restart && echo {service} >> /run/synth.restarts", timeout: 60)
const TARGET = records.Target(workload: "synth", environment: "disposable", host: "drill", disposable: true)
const BACKUP = records.Backup(
  path: "/var/lib/synth-backup.tar",
  export: "set -eu; tar -C /var/lib/synth -cf /var/lib/synth-backup.tar data",
  restore: "set -eu\nif [ -e /var/lib/synth/data.iac-previous ]; then echo 'unsettled restore' >&2; exit 1; fi\nrm -rf /var/lib/synth/data.iac-restore\nmkdir -m 0700 /var/lib/synth/data.iac-restore\ntar -C /var/lib/synth/data.iac-restore -xpf /var/lib/synth-backup.tar\nmv /var/lib/synth/data /var/lib/synth/data.iac-previous\nmv /var/lib/synth/data.iac-restore/data /var/lib/synth/data\nrm -rf /var/lib/synth/data.iac-restore\n",
  timeout: 60,
  settle: "rm -rf /var/lib/synth/data.iac-previous",
)

## A check that did not hold, or a drill step that could not run.
error DrillError = Failed(message: Str)

## A packaged release: its descriptor and archive.
type Built = {descriptor: records.Descriptor, bundle: Path}

# What the Python helper printed and how it exited.
type Helped = {code: Int, stdout: Str}

# The paths a drill run needs: the checkout, its scratch directory and the controller state directory.
type Drill = {root: Path, work: Path, state: Path}

pure failed(message: Str) -> DrillError {
  DrillError.Failed(message:)
}

pure host() -> inventory.Host {
  inventory.Host(
    id: "drill",
    kind: "external",
    managed: true,
    transport: "docker",
    init: "openrc",
    elevate: "none",
    tailnet: null,
    placement: null,
    provisioner_profile: "server",
    provisioner_revision: "dddddddddddddddddddddddddddddddddddddddd",
    ssh: null,
    ssh_config: null,
    ssh_host: null,
    port: null,
    key_reference: null,
    known_hosts_reference: null,
    host_key_alias: null,
    runner: null,
    jump: null,
    container: CONTAINER,
  )
}

pure desired() -> records.Desired {
  records.Desired(
    target: TARGET,
    root: ROOT,
    services: ["synth"],
    config: CONFIG,
    probe: PROBE,
    retain: 3,
    selected: null,
    marker_service: null,
    backup: BACKUP,
    restart: RESTART,
    restart_on_release: true,
    account: null,
    secrets: [],
  )
}

pure link() -> lifecycle.Link {
  lifecycle.production({})
}

pure markers() -> lifecycle.Markers {
  lifecycle.Markers(service: "synth", origin: "http://stats.invalid", emit: record_marker)
}

pure flag(value: Bool) -> Str {
  if value { "True" } else { "False" }
}

## Record a delivered marker as a JSON line in the file IAC_DRILL_MARKERS names.
proc record_marker(service: Str, origin: Str, marker: lifecycle.Marker) [env, fs, net, process, time, error] -> Result[Unit, lifecycle.MarkerError] {
  let sink = Path(env.get("IAC_DRILL_MARKERS") ?? "")
  let before = sink.read_text() ?? ""
  let line = json.encode([marker.id, marker.version, marker.message]) ?? "[]"
  match sink.write(before + line + "\n") {
    Ok(_) => Ok()
    Err(error) => Err(lifecycle.MarkerError.Undelivered(message: error.message))
  }
}

proc recorded_markers() [env, fs, error] -> Result[List[List[Str]], Error] {
  var found: List[List[Str]] = []
  for line in (Path(env.get("IAC_DRILL_MARKERS") ?? "").read_text() ?? "").lines() {
    if line.trim() != "" {
      found += [lifecycle.strings(json.decode(line)?)]
    }
  }
  Ok(found)
}

proc docker(args: List[Str], checked = true) [process, error] -> Result[Str, Error] {
  let result = run.capture --text docker @args
  if checked and !result.status.exited_with(0) {
    return Err(failed(f"docker {args.join(" ")} failed: {result.stderr.trim()}"))
  }
  Ok(result.stdout)
}

proc target(script: Str) [process, error] -> Result[Str, Error] {
  docker(["exec", CONTAINER, "sh", "-c", script])
}

proc current() [process, error] -> Result[Str, Error] {
  Ok(target("readlink /opt/synth/current")?.trim())
}

proc lock_state() [process, error] -> Result[Str, Error] {
  Ok(target("test -e /opt/synth/deploy/lock && echo held || echo free")?.trim())
}

proc check(name: Str, actual: Str, expected: Str, errors: List[Str] = []) [io, error] -> Result[Unit, Error] {
  print f"DRILL {name}: {actual}"
  for problem in errors {
    print f"DRILL   error: {problem}"
  }
  if actual != expected {
    return Err(failed(f"drill failed at {name}: {actual} != {expected}"))
  }
  Ok()
}

pure message_of(error: lifecycle.LifecycleError) -> Str {
  match error {
    lifecycle.LifecycleError.Failed {message, ..} => message
    lifecycle.LifecycleError.Fault {message} => message
  }
}

proc build(drill: Drill, release: Str, reports: Str? = null) [fs, time, error] -> Result[Built, Error] {
  let reported = reports ?? release
  let tree = fp"{drill.work}/tree-{release}-{lifecycle.token(4)?}"
  let out = fp"{drill.work}/out-{release}-{lifecycle.token(4)?}"
  tree.mkdir(parents: true)?
  out.mkdir(parents: true)?
  fp"{tree}/synth".write("#!/bin/sh\nprintf '" + "{\"ok\":true,\"release\":\"" + reported + "\"}" + "\\n' > /run/synth.health\nexec sleep 100000\n")?
  fp"{tree}/synth".chmod(493)?
  fp"{tree}/VERSION".write(release)?
  fp"{tree}/VERSION".chmod(420)?
  let request = package.Request(
    workload: records.Native(desired()),
    tree:,
    out:,
    revision: release + "aaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    executable: "synth",
    image: null,
    user: null,
    variables: [],
    secrets: [],
    built_at: null,
  )
  let descriptor = package.package(request)?
  Ok(Built(descriptor:, bundle: fp"{Path(descriptor.descriptor_path).parent()}/{descriptor.archive_path}"))
}

proc built_at(directory: Path) [fs, time, error] -> Result[Built, Error] {
  let descriptor = records.load_descriptor(fp"{directory}/artifact.json")?
  Ok(Built(descriptor:, bundle: fp"{directory}/{descriptor.archive_path}"))
}

proc plan_for(through: lifecycle.Link, built: Built, run_id: Str) [env, fs, process, time, error] -> Result[lifecycle.Plan, Error] {
  Ok(lifecycle.Plan(
    target: TARGET,
    descriptor: built.descriptor,
    root: ROOT,
    run: run_id,
    observed: lifecycle.observe(through, host(), ROOT, CONFIG)?,
    services: ["synth"],
    config: CONFIG,
    probe: PROBE,
    retain: 3,
    restart: RESTART,
    restart_on_release: true,
    account: null,
    secrets: [],
  ))
}

proc run_deploy(through: lifecycle.Link, built: Built, state: Path, sink: lifecycle.Markers = lifecycle.no_markers()) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, Error] {
  let _ = lifecycle.settle_native(through, host(), desired(), state)?
  Ok(lifecycle.deploy(through, host(), plan_for(through, built, lifecycle.new_run()?)?, built.bundle, state, sink)?)
}

proc observation() [env, fs, process, time, error] -> Result[backup.Observation, Error] {
  Ok(backup.NativeState(lifecycle.observe(link(), host(), ROOT, CONFIG)?))
}

## A link that crashes this process at the first script containing rc-update add; once crashed, every later step fails as a dead controller would.
proc crashing_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  let dead = Path(env.get("IAC_DRILL_DEAD") ?? "")
  if dead.exists() ?? false {
    return Err(transport.failed(host.id, "the controller crashed"))
  }
  if "rc-update add" in script {
    let _ = dead.write("crashed")
    exit CRASHED
  }
  lifecycle.remote_run(hosts, host, script, timeout, stdin)
}

## A link that pauses the first activation step until the gate file exists, so another process can race this run.
proc holding_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  let holding = Path(env.get("IAC_DRILL_HOLDING") ?? "")
  let gate = Path(env.get("IAC_DRILL_GATE") ?? "")
  if !(holding.exists() ?? false) and "rc-update add" in script {
    let _ = holding.write("holding")
    while !(gate.exists() ?? false) {
      time.sleep(time.millis(100))
    }
  }
  lifecycle.remote_run(hosts, host, script, timeout, stdin)
}

pure through(runner: lifecycle.Run) -> lifecycle.Link {
  lifecycle.Link(hosts: {}, run: runner, upload: lifecycle.remote_upload, download: lifecycle.remote_download, clock: lifecycle.monotonic_ms, pause: lifecycle.sleep_ms, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
}

proc wait_for(marker: Path, seconds: Int) [fs, time, error] -> Result[Bool, Error] {
  var waited = 0
  while !(marker.exists() ?? false) and waited < seconds * 20 {
    time.sleep(time.millis(50))
    waited += 1
  }
  Ok(marker.exists() ?? false)
}

# Child processes the drill starts: a racing controller, a held deploy and a crashing deploy.
proc child(argv: List[Str]) [env, fs, io, net, process, time, error] -> Result[Unit, Error] {
  let mode = argv[0]
  if mode == "--controller" {
    let index = argv[1]
    let race = Path(argv[5])
    let built = built_at(Path(argv[4]).parent())?
    let observed = lifecycle.observe(link(), host(), ROOT, CONFIG)?
    fp"{race}/ready-{index}".write("ready")?
    let _ = wait_for(fp"{race}/ready-0", 60)?
    let _ = wait_for(fp"{race}/ready-1", 60)?
    let bound = {...plan_for(link(), built, argv[2])?, observed: observed}
    let outcome = match lifecycle.deploy(link(), host(), bound, built.bundle, Path(argv[3]), lifecycle.no_markers()) {
      Ok(receipt) => receipt.result
      Err(error) => f"error: {message_of(error)}"
    }
    fp"{race}/result-{index}".write(outcome)?
    return Ok()
  }
  if mode == "--held-deploy" {
    let built = built_at(Path(argv[2]).parent())?
    env ({IAC_DRILL_GATE: argv[3], IAC_DRILL_HOLDING: argv[4]}) {
      let receipt: lifecycle.Receipt = run_deploy(through(holding_run), built, Path(argv[1]))?
      let result_file = Path(argv[5])
      result_file.write(receipt.result)?
    }?
    return Ok()
  }
  if mode == "--crash-deploy" {
    let built = built_at(Path(argv[2]).parent())?
    env ({IAC_DRILL_DEAD: argv[3]}) {
      let _ = run_deploy(through(crashing_run), built, Path(argv[1]))?
    }?
    return Err(failed("the crashing deploy did not crash"))
  }
  Err(failed(f"unknown drill mode {mode}"))
}

proc xsh_argv(drill: Drill, args: List[Str]) -> List[Str] {
  [fp"{drill.root}/bootstrap/pinned".display(), "xsh", fp"{drill.root}/tests/drills/life_native.xsh".display(), "--"] + args
}

## Run this drill as a child controller that crashes at activation; return its exit code.
proc crash_deploy(drill: Drill, built: Built, state: Path) [env, fs, process, time, error] -> Result[Int, Error] {
  let dead = fp"{drill.work}/dead-{lifecycle.token(4)?}"
  let argv = xsh_argv(drill, ["--crash-deploy", state.display(), built.descriptor.descriptor_path, dead.display()])
  let status = run.status sh @argv
  Ok(status.exit_code() ?? -1)
}

## Run the Python implementation's drill helper from the checkout.
proc python(drill: Drill, args: List[Str]) [env, fs, process, error] -> Result[Helped, Error] {
  let interpreter = env.get("PYTHON") ?? "python3"
  let root = drill.root.display()
  env ({PYTHONPATH: root, PYTHONDONTWRITEBYTECODE: "1"}) {
    let result = cd (drill.root) { run.capture --text $interpreter -m tests.drills.life_cross @args }?
    return Ok(Helped(code: result.status.exit_code() ?? -1, stdout: result.stdout))
  }?
  Err(failed("the Python helper did not run"))
}

proc receipt_result(state: Path, run_id: Str) [fs, error] -> Result[Str, Error] {
  let found = lifecycle.table_of(json.decode(fp"{state}/synth_disposable_drill.{run_id}.receipt".read_text()?)?) ?? {}
  Ok(lifecycle.field_text(found, "result") ?? "None")
}

proc start() [process, error] -> Result[Unit, Error] {
  let _ = docker(["rm", "-f", CONTAINER], checked: false)?
  let _ = docker(["run", "-d", "--init", "--name", CONTAINER, IMAGE, "sleep", "100000"])?
  let _ = target("apk add --no-cache openrc >/dev/null && mkdir -p /run/openrc && touch /run/openrc/softlevel && openrc sysinit >/dev/null 2>&1 || true")?
  Ok()
}

proc main(...argv: List[Str]) [env, fs, io, net, process, time, error] {
  if argv.len() > 0 and argv[0].starts_with("--") {
    if let Err(problem) = child(argv) {
      eprint $problem.message
      exit 1
    }
    return
  }
  let root = fs.cwd()?
  if !(fp"{root}/tests/drills/life_native.xsh".exists() ?? false) {
    eprint "life_native: run from the repository root"
    exit 2
  }
  fp"{root}/.work".mkdir(parents: true)?
  let work = fp"{root}/.work/life-drill-{lifecycle.token(4)?}"
  work.mkdir(parents: true)?
  defer {
    let _ = work.remove()
  }
  defer {
    let _ = docker(["rm", "-f", CONTAINER], checked: false)
  }
  let drill = Drill(root:, work:, state: fp"{work}/state")
  let outcome = try {
    start()?
    env ({IAC_DRILL_MARKERS: fp"{work}/markers.jsonl".display()}) {
      exercise(drill)?
    }?
  }
  if let Err(problem) = outcome {
    eprint $problem.message
    exit 1
  }
  print "DRILL done: every disposable-target check passed"
}

proc exercise(drill: Drill) [env, fs, io, net, process, time, error] -> Result[Unit, Error] {
  let state = drill.state
  let a = build(drill, RELEASE_A)?
  let b = build(drill, RELEASE_B)?
  let stale = build(drill, RELEASE_C, reports: RELEASE_B)?

  check("first-deploy", run_deploy(link(), a, state, sink: markers())?.result, "deployed")?
  let health = lifecycle.table_of(json.decode(target("cat /run/synth.health")?)?) ?? {}
  check("first-health", lifecycle.field_text(health, "release") ?? "None", RELEASE_A)?

  let _ = target("rm -f /tmp/missing; (while [ ! -e /tmp/stop ]; do readlink /opt/synth/current >/dev/null || echo x >> /tmp/missing; done) >/dev/null 2>&1 &")?
  let upgrade = run_deploy(link(), b, state, sink: markers())?
  let _ = target("touch /tmp/stop; sleep 1")?
  check("upgrade", upgrade.result, "deployed", errors: upgrade.errors)?
  check("switch-never-missing", target("cat /tmp/missing 2>/dev/null | wc -l")?.trim(), "0")?
  check("current-is-b", current()?, "releases/" + RELEASE_B)?

  let rejected = run_deploy(link(), stale, state, sink: markers())?
  check("stale-process-rolls-back", rejected.result, "rolled-back")?
  var stale_reason = false
  for problem in rejected.errors {
    if "not release " + RELEASE_C in problem {
      stale_reason = true
    }
  }
  check("stale-reason", flag(stale_reason), "True")?
  check("current-after-stale", current()?, "releases/" + RELEASE_B)?

  var runs = [lifecycle.new_run()?, lifecycle.new_run()?]
  if runs[0][..15] != runs[1][..15] {
    runs = [lifecycle.new_run()?, lifecycle.new_run()?]
  }
  let race = fp"{drill.work}/race"
  race.mkdir(parents: true)?
  let first = spawn run sh @(xsh_argv(drill, ["--controller", "0", runs[0], fp"{drill.work}/controller-0".display(), a.descriptor.descriptor_path, race.display()])) ?
  let second = spawn run sh @(xsh_argv(drill, ["--controller", "1", runs[1], fp"{drill.work}/controller-1".display(), a.descriptor.descriptor_path, race.display()])) ?
  let first_status = wait first?
  let second_status = wait second?
  let results = [fp"{race}/result-0".read_text() ?? "missing", fp"{race}/result-1".read_text() ?? "missing"]
  var raised: List[Str] = []
  for found in results {
    if found.starts_with("error") or found == "missing" {
      raised += [found]
    }
  }
  if !first_status.exited_with(0) or !second_status.exited_with(0) {
    raised += ["a controller process exited nonzero"]
  }
  check("controllers-raised-nothing", json.encode(raised)?, "[]")?
  check("same-second-runs-differ", flag(runs[0] != runs[1] and runs[0][..15] == runs[1][..15]), "True")?
  check("one-controller-wins", json.encode(results |> sort() |> collect())?, json.encode(["deployed", "failed"])?)?
  check("lock-released", lock_state()?, "free")?

  let rollback = lifecycle.rollback(link(), host(), desired(), state, lifecycle.new_run()?, lifecycle.observe(link(), host(), ROOT, CONFIG)?, RELEASE_B, markers())?
  check("rollback-to-b", rollback.result, "rolled-back")?
  let _ = target("printf tampered > /opt/synth/releases/" + RELEASE_A + "/VERSION")?
  let refused = lifecycle.rollback(link(), host(), desired(), state, lifecycle.new_run()?, lifecycle.observe(link(), host(), ROOT, CONFIG)?, RELEASE_A, markers())?
  check("tampered-rollback-refused", refused.result, "failed")?
  check("current-after-refusal", current()?, "releases/" + RELEASE_B)?

  check("crash-exit", f"{crash_deploy(drill, a, state)?}", f"{CRASHED}")?
  check("crash-left-lock", flag(target("cat /opt/synth/deploy/lock/run")?.trim() != ""), "True")?
  check("crash-left-a-linked", current()?, "releases/" + RELEASE_A)?
  let settled = run_deploy(link(), b, state, sink: markers())?
  check("next-run-settles-and-no-ops", settled.result, "no-op")?
  check("current-after-settle", current()?, "releases/" + RELEASE_B)?
  check("lock-free-after-settle", lock_state()?, "free")?

  let _ = target("mkdir -p /var/lib/synth/data && head -c 65536 /dev/urandom > /var/lib/synth/data/blob && printf v1 > /var/lib/synth/data/version")?
  let seeded = target("sha256sum /var/lib/synth/data/blob | cut -d' ' -f1")?.trim()
  let saved = backup.backup(link(), host(), records.Native(desired()), state, lifecycle.new_run()?, observation()?)?
  check("backup-copy-matches-target", saved.digest, target("sha256sum < /var/lib/synth-backup.tar | cut -d' ' -f1")?.trim())?
  check("backup-release", saved.release, RELEASE_B)?
  let _ = target("rm -rf /var/lib/synth/data /var/lib/synth-backup.tar && mkdir -p /var/lib/synth/data && printf lost > /var/lib/synth/data/version")?
  let restored = backup.restore(link(), host(), records.Native(desired()), state, lifecycle.new_run()?, observation()?, saved.digest)?
  check("restore-under-release", restored, RELEASE_B)?
  check("restored-version", target("cat /var/lib/synth/data/version")?.trim(), "v1")?
  check("restored-binary-blob", target("sha256sum /var/lib/synth/data/blob | cut -d' ' -f1")?.trim(), seeded)?
  check("backup-file-private", target("stat -c %a /var/lib/synth-backup.tar")?.trim(), "600")?
  check("settled-previous-removed", target("test -e /var/lib/synth/data.iac-previous && echo kept || echo gone")?.trim(), "gone")?
  let _ = target("mkdir /var/lib/synth/data.iac-previous && printf kept > /var/lib/synth/data.iac-previous/version")?
  let unsettled = match backup.restore(link(), host(), records.Native(desired()), state, lifecycle.new_run()?, observation()?, saved.digest) {
    Ok(_) => "restored"
    Err(error) => if "unsettled restore" in message_of(error) { "refused" } else { message_of(error) }
  }
  check("unsettled-restore-refused", unsettled, "refused")?
  check("unsettled-previous-kept", target("cat /var/lib/synth/data.iac-previous/version")?.trim(), "kept")?
  check("live-data-kept", target("cat /var/lib/synth/data/version")?.trim(), "v1")?
  let _ = target("rm -rf /var/lib/synth/data.iac-previous")?
  check("lock-free-after-restore", lock_state()?, "free")?

  let gate = fp"{drill.work}/release-held-deploy"
  let holding = fp"{drill.work}/held-deploy-holding"
  let held_result = fp"{drill.work}/held-deploy-result"
  let held = spawn run sh @(xsh_argv(drill, ["--held-deploy", state.display(), a.descriptor.descriptor_path, gate.display(), holding.display(), held_result.display()])) ?
  let raced = try {
    check("held-deploy-paused", if wait_for(holding, 120)? { "holding" } else { "not holding" }, "holding")?
    let outcome = match lifecycle.settle_native(link(), host(), desired(), state) {
      Ok(_) => "settled"
      Err(error) => if "still active in another iac process" in message_of(error) { "refused" } else { message_of(error) }
    }
    check("second-process-refuses-active-run", outcome, "refused")?
    check("active-run-kept-its-lock", flag(target("cat /opt/synth/deploy/lock/run")?.trim() != ""), "True")?
  }
  gate.write("go")?
  let held_status = wait held?
  raced?
  check("held-deploy-completes", if held_status.exited_with(0) { held_result.read_text() ?? "missing" } else { "exited nonzero" }, "deployed")?
  check("current-after-held-deploy", current()?, "releases/" + RELEASE_A)?

  fresh_controller(drill, b)?
  host_preparation()?
  cross_implementation(drill, a)?

  check("declared-restart-ran", flag(target("wc -l < /run/synth.restarts")?.trim() != "0"), "True")?
  let sent = recorded_markers()?
  var ids: List[Str] = []
  for item in sent {
    let parts = item[0].split(":")
    let run_id = parts[parts.len() - 1]
    if run_id not in ids {
      ids += [run_id]
    }
  }
  check("markers-unique", f"{sent.len()}", f"{ids.len()}")?
  let versions = [item[1] for item in sent]
  let leading = if versions.len() >= 3 { [versions[0], versions[1], versions[2]] } else { versions }
  check("markers-in-order", json.encode(leading)?, json.encode([RELEASE_A, RELEASE_B, RELEASE_B])?)?
  Ok()
}

## Recover from a state directory that has never seen this target, as a new controller would.
proc fresh_controller(drill: Drill, b: Built) [env, fs, io, net, process, time, error] -> Result[Unit, Error] {
  let fresh = fp"{drill.work}/fresh-controller"
  let store = lifecycle.attach(lifecycle.new_store(link(), fresh, LABEL), host(), ROOT, push: false)?
  check("fresh-sees-activations", flag(lifecycle.activations(store)?.len() > 0), "True")?
  let recorded = lifecycle.recorded_releases(store)?
  check("fresh-sees-release-records", flag(RELEASE_A in recorded and RELEASE_B in recorded), "True")?
  check("fresh-rollback-target", lifecycle.previous_release(store, RELEASE_A)? ?? "None", RELEASE_B)?

  let fetched = lifecycle.fetch_artifact(link(), host(), ROOT, RELEASE_B, fp"{drill.work}/fetched")?
  let imported = operate.import_artifact(fp"{drill.work}/fresh-store", fetched)?
  check("fetched-archive-digest", imported.archive_sha256, b.descriptor.archive_sha256)?
  check("fetched-descriptor-bytes", flag(Path(imported.descriptor_path).read_bytes()? == Path(b.descriptor.descriptor_path).read_bytes()?), "True")?

  let _ = crash_deploy(drill, b, drill.state)?
  let run_id = target("cat /opt/synth/deploy/lock/run")?.trim()
  let _ = target("printf 'lost-controller\\n/nowhere/runs/%s.lock' " + run_id + " > /opt/synth/deploy/lock/owner")?
  let refused = match lifecycle.settle_native(link(), host(), desired(), fresh) {
    Ok(_) => "settled"
    Err(error) => if "belongs to controller lost-controller" in message_of(error) { "refused" } else { message_of(error) }
  }
  check("fresh-refuses-unproven-run", refused, "refused")?
  check("fresh-takeover-settles", lifecycle.settle_native(link(), host(), desired(), fresh, takeover: run_id)? ?? "None", "rolled-back")?
  check("current-after-takeover", current()?, "releases/" + RELEASE_A)?
  check("lock-free-after-takeover", lock_state()?, "free")?

  let rolled = lifecycle.rollback(link(), host(), desired(), fresh, lifecycle.new_run()?, lifecycle.observe(link(), host(), ROOT, CONFIG)?, null, lifecycle.no_markers())?
  check("fresh-rollback", rolled.result, "rolled-back", errors: rolled.errors)?
  check("current-after-fresh-rollback", current()?, "releases/" + RELEASE_B)?
  let original = lifecycle.attach(lifecycle.new_store(link(), drill.state, LABEL), host(), ROOT, push: false)?
  let seen = lifecycle.activations(original)?
  let newest = if seen.is_empty() { "None" } else { lifecycle.field_text(seen[seen.len() - 1], "id") ?? "None" }
  check("original-adopts-fresh-runs", newest, rolled.run)?
  Ok()
}

## Exercise the declared account and secret checks against real BusyBox tools.
proc host_preparation() [env, fs, io, process, time, error] -> Result[Unit, Error] {
  let account = records.Account(name: "synthsvc", home: "/var/lib/synthsvc")
  let secret = records.SecretFile(path: "/etc/synthsvc/token.env", owner: "root:synthsvc", mode: "0640")
  let missing = "secret /etc/synthsvc/token.env is missing; provide it as root:synthsvc 0640"
  check("prepare-reports-missing", json.encode(lifecycle.prepare(link(), host(), account, [secret], false)?)?, json.encode(["group synthsvc is missing", "account synthsvc is missing", "directory /etc/synthsvc is missing", missing])?)?
  check("prepare-creates-account-and-directory", json.encode(lifecycle.prepare(link(), host(), account, [secret], true)?)?, json.encode([missing])?)?
  check("account-entry", target("getent passwd synthsvc | cut -d: -f6,7")?.trim(), "/var/lib/synthsvc:/sbin/nologin")?
  check("secret-directory", target("stat -c '%U:%G %a' /etc/synthsvc")?.trim(), "root:synthsvc 750")?
  let _ = target("printf 'TOKEN=x\\n' > /etc/synthsvc/token.env && chmod 0644 /etc/synthsvc/token.env")?
  check("prepare-reports-loose-secret", json.encode(lifecycle.prepare(link(), host(), account, [secret], true)?)?, json.encode(["secret /etc/synthsvc/token.env is root:root 644, not root:synthsvc 0640"])?)?
  let _ = target("chown root:synthsvc /etc/synthsvc/token.env && chmod 0640 /etc/synthsvc/token.env")?
  check("prepare-complete", json.encode(lifecycle.prepare(link(), host(), account, [secret], false)?)?, "[]")?
  Ok()
}

## Leave a run interrupted by one implementation and settle it with the other, both ways.
proc cross_implementation(drill: Drill, a: Built) [env, fs, io, net, process, time, error] -> Result[Unit, Error] {
  let before = current()?
  let crashed = python(drill, ["crash-deploy", drill.state.display(), a.descriptor.descriptor_path])?
  check("python-crash-exit", f"{crashed.code}", f"{CRASHED}")?
  let python_run = target("cat /opt/synth/deploy/lock/run")?.trim()
  check("python-crash-left-lock", flag(python_run != ""), "True")?
  check("python-crash-left-a-linked", current()?, "releases/" + RELEASE_A)?
  check("xsh-settles-python-run", lifecycle.settle_native(link(), host(), desired(), drill.state)? ?? "None", "rolled-back")?
  check("current-after-xsh-settle", current()?, before)?
  check("lock-free-after-xsh-settle", lock_state()?, "free")?
  check("xsh-receipt-for-python-run", receipt_result(drill.state, python_run)?, "rolled-back")?

  check("xsh-crash-exit", f"{crash_deploy(drill, a, drill.state)?}", f"{CRASHED}")?
  let xsh_run = target("cat /opt/synth/deploy/lock/run")?.trim()
  check("xsh-crash-left-lock", flag(xsh_run != ""), "True")?
  let settled = python(drill, ["settle", drill.state.display()])?
  check("python-settles-xsh-run", settled.stdout.trim(), "rolled-back")?
  check("current-after-python-settle", current()?, before)?
  check("lock-free-after-python-settle", lock_state()?, "free")?
  check("python-receipt-for-xsh-run", receipt_result(drill.state, xsh_run)?, "rolled-back")?
  Ok()
}
