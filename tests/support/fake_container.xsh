##! A file-backed fake container target for container lifecycle tests; its state lives in the JSON file IAC_FAKE_TARGET names, so a nested controller process sees the same target.

use container
use fake_target
use inventory
use lifecycle
use records
use transport

## The image every container deploy of the fixtures selects.
export const IMAGE = "registry.example.com/app@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

## The image id the target reports for that image.
export const IMAGE_ID = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

## The user the fixtures' containers run as.
export const USER = "65532:65532"

## The container the fixtures deploy.
export const CONTAINER = "discover-iac-preview-workerd"

## The loopback port the container publishes.
export const PORT = 18466

## The directories the fixtures' containers mount.
export const MOUNTS = ["/app", "/app/wrangler.json", "/state", "/etc/ssl/certs/ca-certificates.crt"]

## The activator the fixtures run: the target's fake runs it as the application's activator.
export const ACTIVATOR = ["node", "{stage}/activate.mjs", "{mode}", "{release}", "{stage}"]

## The probe the fixtures use; it reads the running release from its JSON answer.
export const PROBE = records.Probe(command: "curl -fsS -H 'Host: hq-iac-preview.17166969.xyz' http://127.0.0.1:18466/healthz", expect: "\"ok\":true", timeout: 10, release_field: "release")

## The backup the fixtures declare.
export const BACKUP = records.Backup(path: "/state/app.db", export: "export-state", restore: "import-state", timeout: 5, settle: null, keep: null)

## The install root of the fixtures' target.
export const INSTALL_ROOT = "/home/josh/.work/discover-iac-preview"

## The staging root of the fixtures' target.
export const STAGING_ROOT = "/home/josh/.cache/discover-iac-preview"

## A fresh target state for the container a plan deploys: the image is present, the probe answers and no container runs.
export pure blank(plan: container.Plan) -> Map[Any] {
  let shape: Map[Any] = {container: plan.container, mounts: plan.mounts, port: plan.port}
  {
    plan: shape,
    container: null,
    release: null,
    activation: "deploy",
    probe_output: "live",
    probe_override: null,
    corrupt_tree: false,
    image_present: true,
    image_id: IMAGE_ID,
    wrong_image: null,
    drop_mounts: [],
    no_mounts_for: [],
    fail_activation_for: [],
    activations: 0,
    retained: [],
    lock: null,
    owner: null,
    state_files: {},
    blobs: {},
    calls: [],
    crash_on: null,
    dead: false,
    emitted: [],
    emit_mode: "ok",
    now_ms: 0,
    pauses: [],
  }
}

pure appended(state: Map[Any], key: Str, value: Any) -> Map[Any] {
  var out = state
  out[key] = lifecycle.items(lifecycle.field(state, key)) + [value]
  out
}

pure put(state: Map[Any], key: Str, name: Str, value: Any) -> Map[Any] {
  var inner = fake_target.table(state, key)
  inner[name] = value
  var out = state
  out[key] = inner
  out
}

pure dropped(state: Map[Any], key: Str, name: Str) -> Map[Any] {
  var out = state
  out[key] = fake_target.table(state, key).remove(name)
  out
}

pure after_first(textual: Str, marker: Str) -> Str {
  guard let at = textual.find(marker) else {
    return ""
  }
  textual.byte_slice(at + marker.byte_len(), length: textual.byte_len() - at - marker.byte_len())
}

pure before_first(textual: Str, marker: Str) -> Str {
  guard let at = textual.find(marker) else {
    return textual
  }
  textual.byte_slice(0, length: at)
}

pure first_word(textual: Str) -> Str {
  let found = textual.words()
  if found.is_empty() { "" } else { found[0] }
}

pure unquoted(word: Str) -> Str {
  if word.byte_len() >= 2 and word.starts_with("'") and word.ends_with("'") {
    return word.byte_slice(1, length: word.byte_len() - 2)
  }
  word
}

pure shell_words(textual: Str) -> List[Str] {
  [unquoted(word) for word in textual.words()]
}

pure rstrip(textual: Str) -> Str {
  var out = textual
  while out.ends_with("\n") or out.ends_with(" ") or out.ends_with("\t") {
    out = out.byte_slice(0, length: out.byte_len() - 1)
  }
  out
}

pure without_suffix(textual: Str, suffix: Str) -> Str {
  if textual.ends_with(suffix) { textual.byte_slice(0, length: textual.byte_len() - suffix.byte_len()) } else { textual }
}

pure or_else(value: Any, fallback: Any) -> Any {
  if value == null { fallback } else { value }
}

pure serial_of(count: Int) -> Str {
  if count < 10 { f"0{count}" } else { f"{count}" }
}

pure mounts_of(plan: Map[Any], hidden: List[Str]) -> List[Any] {
  var out: List[Any] = []
  for destination in fake_target.names(plan, "mounts") {
    if destination not in hidden {
      let mount: Map[Any] = {Destination: destination, Source: "/src" + destination, Type: "bind"}
      out += [mount]
    }
  }
  out
}

## The state after the target started a container for a release: its serial names the container and its start time.
export pure made(state: Map[Any], release: Str, serial: Str) -> Map[Any] {
  let plan = fake_target.table(state, "plan")
  var shown = mounts_of(plan, fake_target.names(state, "drop_mounts"))
  if release in fake_target.names(state, "no_mounts_for") {
    shown = []
  }
  let binding: Map[Any] = {HostIp: "127.0.0.1", HostPort: f"{lifecycle.int_of(lifecycle.field(plan, "port"))}"}
  let ports: Map[Any] = {"8080/tcp": [binding]}
  let config: Map[Any] = {User: USER}
  let running: Map[Any] = {Running: true, StartedAt: f"2026-12-12T00:00:{serial}Z"}
  let network: Map[Any] = {Ports: ports}
  let document: Map[Any] = {
    Name: "/" + (fake_target.text(plan, "container") ?? ""),
    Id: "id-" + serial,
    Image: fake_target.text(state, "wrong_image") ?? fake_target.text(state, "image_id") ?? "",
    Config: config,
    State: running,
    Mounts: shown,
    NetworkSettings: network,
  }
  var out = state
  out["container"] = document
  out["release"] = release
  out
}

## Start a container for a release on the fake target, as an earlier run of an activator would have.
export proc seed(release: Str, serial: Str) [env, fs, error] -> Result[Unit, Error] {
  fake_target.save(made(fake_target.load()?, release, serial))
}

## Set one field of the fake target's state.
export proc update(key: Str, value: Any) [env, fs, error] -> Result[Unit, Error] {
  fake_target.update(key, value)
}

proc load_for(host: inventory.Host) [env, fs, error] -> Result[Map[Any], transport.TransportError] {
  match fake_target.load() {
    Ok(state) => Ok(state)
    Err(error) => Err(transport.failed(host.id, f"fake target state: {error.message}"))
  }
}

proc save_for(host: inventory.Host, state: Map[Any]) [env, fs, error] -> Result[Unit, transport.TransportError] {
  match fake_target.save(state) {
    Ok(_) => Ok()
    Err(error) => Err(transport.failed(host.id, f"fake target state: {error.message}"))
  }
}

proc write_for(host: inventory.Host, destination: Path, data: Bytes) [fs, error] -> Result[Unit, transport.TransportError] {
  match destination.write(data) {
    Ok(_) => Ok()
    Err(error) => Err(transport.failed(host.id, error.message))
  }
}

pure state_script(state: Map[Any], script: Str, stdin: Str?) -> Map[Any] {
  var out = state
  out["state_out"] = ""
  if "cat > " in script and stdin != null {
    let where = without_suffix(first_word(after_first(script, "cat > ")), ".new")
    return put(out, "state_files", where, fake_target.encoded(bytes.from_text(stdin ?? "")))
  }
  if "for f in journal.json" in script {
    let directory = first_word(after_first(script, "cd "))
    var lines: List[Str] = []
    for {key: where, value: kept} in fake_target.table(out, "state_files") {
      if where.starts_with(directory + "/") {
        let name = where.byte_slice(directory.byte_len() + 1, length: where.byte_len() - directory.byte_len() - 1)
        if name == "journal.json" or name == "activations.json" or (name.starts_with("releases/") and name.ends_with(".json")) {
          lines += [f"{name} {rstrip(fake_target.decoded(kept).utf8() ?? "")}"]
        }
      }
    }
    out["state_out"] = if lines.is_empty() { "" } else { lines.join("\n") + "\n" }
    return out
  }
  if "sha256sum < " in script and "artifact.json" in script {
    let where = first_word(after_first(script, "sha256sum < "))
    let kept = lifecycle.field(fake_target.table(out, "state_files"), where)
    out["state_out"] = if kept == null { "missing" } else { lifecycle.sha256_hex(fake_target.decoded(kept)) + "\n" }
    return out
  }
  if script.starts_with("set -eu\nmv -f ") {
    let words = shell_words(after_first(script, "mv -f "))
    let kept = lifecycle.field(fake_target.table(out, "state_files"), words[0])
    out = dropped(out, "state_files", words[0])
    return put(out, "state_files", words[1], kept)
  }
  if "cp " in script and "mkdir -p" in script {
    let words = shell_words(before_first(after_first(script, "cp "), " ||"))
    let blob = or_else(lifecycle.field(fake_target.table(out, "blobs"), words[0]), fake_target.encoded(bytes.from_text("")))
    return put(out, "state_files", without_suffix(words[1], ".new"), blob)
  }
  if script.starts_with("set -eu\nrm -rf ") {
    for gone in shell_words(after_first(script, "rm -rf ")) {
      for known in fake_target.table(out, "state_files").keys() {
        if known == gone or known.starts_with(gone + "/") {
          out = dropped(out, "state_files", known)
        }
      }
    }
  }
  out
}

type Handled = {state: Map[Any], stdout: Str, failure: Str?}

pure answer(state: Map[Any], stdout: Str) -> Handled {
  Handled(state:, stdout:, failure: null)
}

pure failure(state: Map[Any], detail: Str) -> Handled {
  Handled(state:, stdout: "", failure: detail)
}

pure handle(state: Map[Any], script: Str) -> Handled {
  var target = state
  let lock = fake_target.text(target, "lock")
  if "deploy/lock" in script and "rmdir" in script {
    if lock != null and f"'{lock ?? ""}'" in script {
      target["lock"] = null
    }
    return answer(target, "")
  }
  if "mkdir" in script and "deploy/lock" in script {
    let run_id = before_first(after_first(script, "printf '%s' '"), "'")
    let owner = unquoted(before_first(after_first(script, "lock/run\n  printf '%s' "), " > "))
    if lock != null and lock != run_id {
      return answer(target, "held\n")
    }
    if lock == run_id {
      return answer(target, "resumed\n" + (fake_target.text(target, "owner") ?? ""))
    }
    target["lock"] = run_id
    target["owner"] = owner
    return answer(target, "locked\n")
  }
  if "deploy/lock/owner" in script and script.starts_with("set -eu\nprintf ") {
    target["owner"] = unquoted(before_first(after_first(script, "printf '%s' "), " > "))
    return answer(target, "")
  }
  if "docker image inspect" in script {
    if lifecycle.truthy(lifecycle.field(target, "image_present")) {
      return answer(target, (fake_target.text(target, "image_id") ?? "") + "\n")
    }
    return answer(target, "absent\n")
  }
  if "docker inspect" in script {
    let present = lifecycle.field(target, "container")
    if present == null {
      return answer(target, "absent\n")
    }
    let listed: List[Any] = [present]
    return answer(target, (json.encode(listed) ?? "") + "\n")
  }
  if "while read -r kind a b c" in script {
    if lifecycle.truthy(lifecycle.field(target, "corrupt_tree")) {
      return failure(target, "command exited 4: digest activate.mjs")
    }
    return answer(target, "verified\n")
  }
  if "tar -xf" in script {
    return answer(target, "")
  }
  let blobs = fake_target.table(target, "blobs")
  if "sha256sum <" in script {
    let where = unquoted(first_word(after_first(script, "sha256sum <")))
    let blob = lifecycle.field(blobs, where)
    if blob == null {
      return failure(target, f"no uploaded file {where}")
    }
    return answer(target, lifecycle.sha256_hex(fake_target.decoded(blob)) + "\n")
  }
  if "wc -c <" in script {
    let where = unquoted(first_word(after_first(script, "wc -c <")))
    let blob = lifecycle.field(blobs, where)
    if blob == null {
      return failure(target, f"no uploaded file {where}")
    }
    return answer(target, f"{fake_target.decoded(blob).len()}\n")
  }
  if "activate.mjs" in script {
    let count = lifecycle.int_of(lifecycle.field(target, "activations")) + 1
    target["activations"] = count
    let words = script.words()
    let release = if words.len() > 3 { words[3] } else { "" }
    if release in fake_target.names(target, "fail_activation_for") {
      return failure(target, "command exited 1: activator refused")
    }
    let mode = fake_target.text(target, "activation") ?? "deploy"
    if mode == "deploy" {
      return answer(made(target, release, serial_of(count + 1)), "")
    }
    if mode == "noop" {
      return answer(target, "")
    }
    if mode == "fail-restore" {
      return failure(target, "command exited 1: candidate failed")
    }
    if mode == "fail-lost" {
      target["container"] = null
      return failure(target, "command exited 1: candidate failed")
    }
    return failure(target, f"unknown activation {mode}")
  }
  let retained = fake_target.names(target, "retained")
  if "if [ -d " in script and "/releases/" in script {
    let release = before_first(first_word(after_first(script, "/releases/")), "]")
    return answer(target, if release in retained { "present\n" } else { "absent\n" })
  }
  if "/releases\nrm -rf " in script and "\nmv " in script {
    let parts = rstrip(script).split("/")
    target["retained"] = retained + [parts[parts.len() - 1].trim()]
    return answer(target, "")
  }
  if "ls -1t " in script {
    var newest: List[Str] = []
    var at = retained.len() - 1
    while at >= 0 {
      newest += [retained[at]]
      at -= 1
    }
    return answer(target, newest.join("\n") + "\n")
  }
  if script.starts_with("set -eu\nrm -rf ") and "/releases/" in script {
    let release = first_word(after_first(script, "/releases/"))
    target["retained"] = [name for name in retained if name != release]
    return answer(target, "")
  }
  if script.starts_with("set -eu\nrm -rf ") or script.starts_with("set -eu\nmkdir -p ") {
    return answer(target, "")
  }
  if script.starts_with("set -eu\nchmod 600 ") {
    return answer(target, "")
  }
  if script.starts_with("set -eu\nmv -f ") {
    let words = shell_words(after_first(script, "mv -f "))
    let blob = lifecycle.field(blobs, words[0])
    target = dropped(target, "blobs", words[0])
    return answer(put(target, "blobs", words[1], blob), "")
  }
  if script == "import-state" {
    target["probe_output"] = "live"
    return answer(target, "")
  }
  if "curl -fsS" in script {
    let override = fake_target.text(target, "probe_override")
    if override != null {
      return answer(target, (override ?? "") + "\n")
    }
    if fake_target.text(target, "probe_output") == null or lifecycle.field(target, "container") == null {
      return failure(target, "command exited 1: probe refused")
    }
    let body: Map[Any] = {ok: true, release: fake_target.text(target, "release")}
    return answer(target, (json.encode(body) ?? "") + "\n")
  }
  failure(target, f"unexpected script: {check_repr(script)}")
}

pure check_repr(script: Str) -> Str {
  let head = if script.count_chars() > 80 { script[..80] } else { script }
  "'" + head.replace("\n", with: "\\n") + "'"
}

## Run a script on the fake container target; a batch runs as its parts.
export proc run_script(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if fake_target.is_batch(script) {
    return fake_target.run_batch(run_script, hosts, host, script)
  }
  var state = load_for(host)?
  if lifecycle.truthy(lifecycle.field(state, "dead")) {
    return Err(transport.failed(host.id, "the controller crashed"))
  }
  let crash = fake_target.text(state, "crash_on")
  if crash != null and (crash ?? "") in script {
    state["dead"] = true
    save_for(host, state)?
    exit fake_target.CRASHED
  }
  if "/deploy/state" in script {
    state = state_script(state, script, stdin)
    if !script.starts_with("set -eu\nrm -rf ") {
      save_for(host, state)?
      return Ok(transport.CommandResult(stdout: fake_target.text(state, "state_out") ?? "", stderr: ""))
    }
  }
  state = appended(state, "calls", script)
  let handled = handle(state, script)
  save_for(host, handled.state)?
  match handled.failure {
    null => Ok(transport.CommandResult(stdout: handled.stdout, stderr: ""))
    detail => Err(transport.failed(host.id, detail ?? ""))
  }
}

## Count one transport call in the file IAC_FAKE_TALLY names, then run the script on the fake container target.
export proc counted_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if let Err(error) = fake_target.count_call() {
    return Err(transport.failed(host.id, error.message))
  }
  run_script(hosts, host, script, timeout, stdin)
}

## A link to the fake container target that counts its transport calls.
export pure counted_link() -> lifecycle.Link {
  lifecycle.Link(hosts: {}, run: counted_run, upload: upload, download: download, clock: fake_target.clock, pause: fake_target.pause, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
}

## Upload a local file to the fake container target.
export proc upload(hosts: Map[inventory.Host], host: inventory.Host, source: Path, destination: Str, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  var state = load_for(host)?
  if lifecycle.truthy(lifecycle.field(state, "dead")) {
    return Err(transport.failed(host.id, "the controller crashed"))
  }
  guard let data = source.read_bytes() else { |error|
    return Err(transport.failed(host.id, error.message))
  }
  state = appended(state, "calls", f"upload {destination}")
  save_for(host, put(state, "blobs", destination, fake_target.encoded(data)))?
  Ok()
}

## Download a file from the fake container target.
export proc download(hosts: Map[inventory.Host], host: inventory.Host, source: Str, destination: Path, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  let state = load_for(host)?
  if lifecycle.truthy(lifecycle.field(state, "dead")) {
    return Err(transport.failed(host.id, "the controller crashed"))
  }
  let blob = lifecycle.field(fake_target.table(state, "blobs"), source)
  if blob == null {
    return Err(transport.failed(host.id, "command exited 1: no such file"))
  }
  write_for(host, destination, fake_target.decoded(blob))?
  Ok()
}

## A link to the fake container target.
export pure link() -> lifecycle.Link {
  lifecycle.Link(hosts: {}, run: run_script, upload: upload, download: download, clock: fake_target.clock, pause: fake_target.pause, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
}

## The marker sink of the fixtures' Stats service; the state's emit_mode makes it deliver, reject or stay pending.
export pure markers() -> lifecycle.Markers {
  lifecycle.Markers(service: "discover", origin: "http://stats.invalid", emit: fake_target.emit)
}

## A container deploy plan of the fixtures' target for one descriptor.
export proc make_plan(descriptor: records.Descriptor, run_id = "run-1", activator: List[Str] = ACTIVATOR) [fs, error] -> Result[container.Plan, Error] {
  let inv = inventory.load(fs.cwd()?)?
  let target = records.resolve_target("discover", "iac-preview", "threadripper", true, inv)?
  Ok(container.Plan(
    target:,
    descriptor:,
    run: run_id,
    observed: container.Observed(id: null, started_at: null, image_id: null),
    mode: "iac-preview",
    container: CONTAINER,
    port: PORT,
    health_host: "hq-iac-preview.17166969.xyz",
    install_root: INSTALL_ROOT,
    staging_root: STAGING_ROOT,
    activator:,
    mounts: MOUNTS,
    probe: PROBE,
    retain: lifecycle.RETAIN_CONTAINER,
  ))
}

## The workload record a plan deploys; backup declares the state the record backs up.
export pure desired_of(plan: container.Plan, backup: records.Backup? = null) -> records.ContainerDesired {
  records.ContainerDesired(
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
    backup:,
  )
}

## What the fake target runs now, as a plan observes it.
export proc observed() [env, fs, error] -> Result[container.Observed, Error] {
  let state = fake_target.load()?
  guard let present = lifecycle.table_of(lifecycle.field(state, "container")) else {
    return Ok(container.Observed(id: null, started_at: null, image_id: null))
  }
  let running = lifecycle.table_of(lifecycle.field(present, "State")) ?? {}
  Ok(container.Observed(id: lifecycle.field_text(present, "Id"), started_at: lifecycle.field_text(running, "StartedAt"), image_id: lifecycle.field_text(present, "Image")))
}

## A plan bound to what the fake target runs now.
export proc bound(plan: container.Plan) [env, fs, error] -> Result[container.Plan, Error] {
  Ok({...plan, observed: observed()?})
}

## Deploy a plan to the fake container target as the operator would: bound to what it runs now.
export proc deploy(plan: container.Plan, bundle: Path, state_dir: Path, markers: lifecycle.Markers) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, Error] {
  Ok(container.deploy(link(), fake_target.host(), bound(plan)?, bundle, state_dir, markers)?)
}

## The fixture of a container release: a descriptor and archive under directory; the archive bytes name the release and its entries.
export proc fixture(directory: Path, release: Str, entries: List[Map[Any]], environment = "iac-preview") [fs, time, error] -> Result[fake_target.Fixture, Error] {
  directory.mkdir(parents: true)?
  let bundle = fp"{directory}/release.tar.gz"
  let data = bytes.from_text(f"archive {release} {json.encode(entries)?}")
  bundle.write(data)?
  let packed: Map[Any] = {path: "release.tar.gz", sha256: lifecycle.sha256_hex(data), bytes: data.len()}
  let entry: Map[Any] = {image: IMAGE, user: USER}
  let values: Map[Any] = {vars: {}, secrets: []}
  let document: Map[Any] = {
    schema: 2,
    workload: "discover",
    environment: environment,
    kind: "container",
    source_revision: release + "aaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    release: release,
    archive: packed,
    tree_sha256: fake_target.tree_digest(entries),
    files: entries,
    entry: entry,
    values: values,
    built_at: "2026-12-12T00:00:00Z",
  }
  let where = fp"{directory}/artifact.json"
  where.write(json.encode(document)?)?
  match records.load_descriptor(where) {
    Ok(descriptor) => Ok(fake_target.Fixture(descriptor:, bundle:))
    Err(error) => Err(error.failure(error.message))
  }
}

## A fixture written earlier.
export proc fixture_at(directory: Path) [fs, time, error] -> Result[fake_target.Fixture, Error] {
  match records.load_descriptor(fp"{directory}/artifact.json") {
    Ok(descriptor) => Ok(fake_target.Fixture(descriptor:, bundle: fp"{directory}/release.tar.gz"))
    Err(error) => Err(error.failure(error.message))
  }
}

## A nested controller: deploy the container fixture under FIXTURE as RUN with STATE as its state directory, until the target crashes it.
export proc crash_deploy(argv: List[Str]) [env, fs, net, process, time, error] -> Result[Unit, Error] {
  let state_dir = fp"{argv[0]}"
  let found = fixture_at(fp"{argv[1]}")?
  let plan = make_plan(found.descriptor, argv[2])?
  let _ = deploy(plan, found.bundle, state_dir, lifecycle.no_markers())?
  Ok()
}
