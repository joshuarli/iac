use fake_target
use inventory
use lifecycle
use operate
use records
use transport

const RELEASE = "dddddddddddd"
const OTHER = "eeeeeeeeeeee"
const CONTENT = "#!/bin/sh\n"
const STATS_URL = "https://stats.17166969.xyz:18467/ingest/services/tansu/deployments"
const IMPORTER = "use operate\n\nproc main(...argv: List[Str]) [env, fs, io, process, time, error] {\n  let again = operate.import_artifact(fp\"{argv[0]}\", fp\"{argv[1]}\")?\n  print f\"built_at={again.built_at}\"\n  print f\"port={again.variables.get(\"PORT\") ?? \"\"}\"\n}\n"

type Context = {core_dir: Path, file: Path, name: Str, temp_root: Path, xsh_bin: Path}

type Header = {name: Str, value: Str}

type Work = {dir: Path, source: Path, state: Path, fake: Path}

proc workspace(dir: Path, files: List[Map[Any]] = []) [fs, error] -> Result[Work, Error] {
  let source = fp"{dir}/source"
  source.mkdir(parents: true)?
  let target = fake_target.blank(files)
  let fake = fp"{dir}/target.json"
  fake.write(json.encode(target)?)?
  Ok(Work(dir:, source:, state: fp"{dir}/state", fake:))
}

pure archive_sha(document: Map[Any]) -> Str {
  lifecycle.field_text(lifecycle.table_of(lifecycle.field(document, "archive")) ?? {}, "sha256") ?? ""
}

proc artifact(directory: Path, release: Str = RELEASE, workload: Str = "tansu", environment: Str = "production") [fs, time, error] -> Result[Map[Any], Error] {
  directory.mkdir(parents: true)?
  let packed_bytes = bytes.from_text("release archive\n")
  fp"{directory}/release.tar.gz".write(packed_bytes)?
  let content = bytes.from_text(CONTENT)
  let entry = fake_target.file_entry("tansu", "0755", lifecycle.sha256_hex(content), content.len())
  let packed: Map[Any] = {path: "release.tar.gz", sha256: lifecycle.sha256_hex(packed_bytes), bytes: packed_bytes.len()}
  let command: Map[Any] = {executable: "tansu"}
  let values: Map[Any] = {vars: {}, secrets: []}
  let document: Map[Any] = {
    schema: 2,
    workload: workload,
    environment: environment,
    kind: "native",
    source_revision: release + "aaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    release: release,
    archive: packed,
    tree_sha256: fake_target.tree_digest([entry]),
    files: [entry],
    entry: command,
    values: values,
    built_at: "2026-12-12T00:00:00Z",
  }
  fp"{directory}/artifact.json".write(json.encode(document)?)?
  Ok(document)
}

proc selection(directory: Path, document: Map[Any]) [fs, error] -> Result[records.Selected, Error] {
  let digest = hash.sha256(fp"{directory}/artifact.json")?.hex()
  Ok(records.Selected(release: lifecycle.field_text(document, "release") ?? "", sha256: archive_sha(document), descriptor: digest))
}

proc rewritten(directory: Path, changes: Map[Any]) [fs, error] -> Result[Map[Any], Error] {
  let where = fp"{directory}/artifact.json"
  var document = lifecycle.table_of(json.decode(where.read_text()?)?) ?? {}
  for {key, value} in changes {
    document[key] = value
  }
  where.write(json.encode(document)?)?
  Ok(document)
}

proc native_of(workload: records.Workload) [error] -> Result[records.Desired, Error] {
  match workload {
    records.Native(desired) => Ok(desired)
    records.Container(_) => Err(error.failure("expected a native workload"))
  }
}

proc host_of(inv: inventory.Inventory, desired: records.Desired) [error] -> Result[inventory.Host, Error] {
  guard let host = inv.hosts.get(desired.target.host) else {
    return Err(error.failure(f"unknown host {desired.target.host}"))
  }
  Ok(host)
}

proc contact(host: inventory.Host) [env, fs, error] -> Result[Unit, transport.TransportError] {
  match fake_target.update("contacted", true) {
    Ok(_) => Err(transport.failed(host.id, "contacted the target"))
    Err(error) => Err(transport.failed(host.id, f"contacted the target; the contact could not be recorded: {error.message}"))
  }
}

proc guard_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  contact(host)?
  Ok(transport.CommandResult(stdout: "", stderr: ""))
}

proc guard_upload(hosts: Map[inventory.Host], host: inventory.Host, source: Path, destination: Str, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  contact(host)
}

proc guard_download(hosts: Map[inventory.Host], host: inventory.Host, source: Str, destination: Path, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  contact(host)
}

pure sealed() -> lifecycle.Link {
  lifecycle.Link(hosts: {}, run: guard_run, upload: guard_upload, download: guard_download, clock: fake_target.clock, pause: fake_target.pause, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
}

proc contacted() [env, fs, error] -> Result[Bool, Error] {
  Ok(lifecycle.truthy(lifecycle.field(fake_target.load()?, "contacted")))
}

proc reimported(ctx: Context, work: Work, stderr: List[Str], stdout: List[Str]) [env, fs, error] -> Result[Str, Error] {
  let support = fp"{fs.cwd()?}/tests/support"
  let search = f"{support}:{env.get("PATH") ?? ""}"
  var seen = ""
  env ({PATH: search}) {
    let out = test.expect(ctx, IMPORTER, 0, args: [work.state.display(), work.source.display()], stderr:, stdout:, env: {PATH: search})?
    seen = out.stderr
  }?
  Ok(seen)
}

proc names_in(directory: Path) [fs, error] -> Result[List[Str], Error] {
  Ok([entry.name for entry in fs.children(directory)?] |> sort())
}

test single_environment_needs_no_name {
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let workload = operate.resolve(root, inv, "tansu")?
  assert records.label(records.workload_target(workload)) == "tansu:production@threadripper"
}

test several_environments_need_a_name {
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  if let Err(operate.OperateError.Refused {usage, message}) = operate.resolve(root, inv, "discover") {
    assert usage
    assert "discover:production" in message, message
  } else {
    test.fail("a workload with several environments resolved without a name")?
  }
  let production = operate.resolve(root, inv, "discover:production")?
  assert records.workload_target(production).environment == "production"
}

test malformed_target_is_usage {
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  if let Err(operate.OperateError.Refused {usage, ..}) = operate.resolve(root, inv, "Tansu/prod") {
    assert usage
  } else {
    test.fail("a malformed target resolved")?
  }
}

test unknown_workload_fails {
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  if let Err(operate.OperateError.Refused {usage, ..}) = operate.resolve(root, inv, "nope") {
    assert !usage
  } else {
    test.fail("an unknown workload resolved")?
  }
}

type Fetch = {work: Work, desired: records.Desired, host: inventory.Host, selected: records.Selected, document: Map[Any]}

proc fetch_case(dir: Path) [fs, time, error] -> Result[Fetch, Error] {
  let work = workspace(dir)?
  let document = artifact(work.source)?
  let selected = selection(work.source, document)?
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let found = native_of(operate.resolve(root, inv, "tansu")?)?
  let desired = {...found, selected: selected}
  Ok(Fetch(work:, desired:, host: host_of(inv, desired)?, selected:, document:))
}

proc retain(case: Fetch, descriptor: Path) [env, fs, error] -> Result[Unit, Error] {
  let kept = f"{case.desired.root}/deploy/state/artifacts/{RELEASE}"
  var files: Map[Any] = {}
  files[f"{kept}/artifact.json"] = fake_target.encoded(descriptor.read_bytes()?)
  files[f"{kept}/release.tar.gz"] = fake_target.encoded(fp"{case.work.source}/release.tar.gz".read_bytes()?)
  fake_target.update("state_files", files)
}

test a_controller_without_the_selected_artifact_fetches_it_from_the_target { |ctx|
  let case = fetch_case(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: case.work.fake.display()}) {
    retain(case, fp"{case.work.source}/artifact.json")?
    let stored = operate.selected_artifact(case.work.state, records.Native(case.desired), case.host, fake_target.link())?
    assert stored.archive_sha256 == case.selected.sha256
    assert stored.descriptor_path.starts_with(f"{case.work.state}/artifacts/")
    assert names_in(fp"{case.work.state}/fetched")?.is_empty()
  }?
}

test a_target_without_the_artifact_is_refused { |ctx|
  let case = fetch_case(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: case.work.fake.display()}) {
    if let Err(operate.OperateError.Refused {message, ..}) = operate.selected_artifact(case.work.state, records.Native(case.desired), case.host, fake_target.link()) {
      assert "could not be fetched from threadripper" in message, message
    } else {
      test.fail("an artifact the target does not keep was fetched")?
    }
  }?
}

test a_fetched_artifact_other_than_the_selection_is_refused { |ctx|
  let case = fetch_case(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: case.work.fake.display()}) {
    let other = fp"{case.work.dir}/other"
    let _ = artifact(other, workload: "tansu", environment: "production")?
    let changes: Map[Any] = {values: {vars: {PORT: "1"}, secrets: []}}
    let _ = rewritten(other, changes)?
    retain(case, fp"{other}/artifact.json")?
    if let Err(operate.OperateError.Refused {message, ..}) = operate.selected_artifact(case.work.state, records.Native(case.desired), case.host, fake_target.link()) {
      assert "not the selected descriptor" in message, message
    } else {
      test.fail("a fetched artifact other than the selection was accepted")?
    }
  }?
}

test status_reads_the_target_in_one_call { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let work = workspace(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: work.fake.display(), IAC_FAKE_TALLY: fp"{work.dir}/tally".display()}) {
    fake_target.fail_on("deadline=", "command exited 1: probe refused")?
    let found = operate.status(root, inv, "tansu:production", work.state, fake_target.counted_link())?
    assert fake_target.calls_counted() == 1
    assert found.release == null
    assert "readiness probe failed" in (found.health_error ?? ""), found.health_error ?? "healthy"
    assert found.preparation.len() > 0
    let document = operate.status_json(found)
    assert lifecycle.field(document, "healthy") == false
    assert lifecycle.field(document, "release") == null
    assert operate.render_status(found).starts_with("tansu:production")
  }?
}

test production_needs_yes_before_contact { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let work = workspace(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    if let Err(operate.OperateError.Refused {usage, message}) = operate.deploy(root, inv, "tansu", work.dir, null, false, sealed(), lifecycle.no_emit) {
      assert usage
      assert "--yes" in message, message
    } else {
      test.fail("a production deploy without --yes was accepted")?
    }
    assert !contacted()?
  }?
}

test no_selection_and_no_artifact_is_usage { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let work = workspace(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let unselected = records.Native({...native_of(operate.resolve(root, inv, "tansu")?)?, selected: null})
    if let Err(operate.OperateError.Refused {usage, message}) = operate.deploy_workload(root, inv, unselected, work.dir, null, true, sealed(), lifecycle.no_emit) {
      assert usage
      assert "no selected artifact" in message, message
    } else {
      test.fail("a deploy with no selection and no artifact was accepted")?
    }
    assert !contacted()?
  }?
}

test backup_of_production_needs_yes_before_contact { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let work = workspace(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    if let Err(operate.OperateError.Refused {usage, ..}) = operate.backup_target(root, inv, "tansu", work.dir, false, sealed()) {
      assert usage
    } else {
      test.fail("a production backup without --yes was accepted")?
    }
    assert !contacted()?
  }?
}

test a_record_without_backup_is_refused_before_contact { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let work = workspace(test.temp_dir(ctx)?)?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let unbacked = records.Native({...native_of(operate.resolve(root, inv, "tansu")?)?, backup: null})
    if let Err(operate.OperateError.Refused {message, ..}) = operate.backup_workload(inv, unbacked, work.dir, true, sealed()) {
      assert "declares no backup" in message, message
    } else {
      test.fail("a backup of a record without one was accepted")?
    }
    if let Err(operate.OperateError.Refused {message, ..}) = operate.restore_workload(inv, unbacked, work.dir, "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", true, sealed()) {
      assert "declares no backup" in message, message
    } else {
      test.fail("a restore of a record without a backup was accepted")?
    }
    assert !contacted()?
  }?
}

test import_verifies_and_stores_by_digest { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let document = artifact(work.source)?
  let stored = operate.import_artifact(work.state, work.source)?
  assert stored.release == RELEASE
  assert Path(stored.descriptor_path).parent().parent().name() == archive_sha(document)
  let again = operate.stored_artifact(work.state, selection(work.source, document)?, "tansu", "production")?
  assert again.archive_sha256 == archive_sha(document)
}

test one_archive_keeps_a_descriptor_per_environment { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let lisa = fp"{work.dir}/lisa"
  let threadripper = fp"{work.dir}/threadripper"
  let first = artifact(lisa, workload: "stats", environment: "agent-lisa")?
  let second = artifact(threadripper, workload: "stats", environment: "agent-threadripper")?
  assert archive_sha(first) == archive_sha(second)
  let _ = operate.import_artifact(work.state, lisa)?
  let _ = operate.import_artifact(work.state, threadripper)?
  let on_lisa = operate.stored_artifact(work.state, selection(lisa, first)?, "stats", "agent-lisa")?
  assert on_lisa.environment == "agent-lisa"
  let on_threadripper = operate.stored_artifact(work.state, selection(threadripper, second)?, "stats", "agent-threadripper")?
  assert on_threadripper.environment == "agent-threadripper"
  assert operate.stored_artifact(work.state, selection(lisa, first)?, "stats", "agent-stuff-primary") is Err(_)
  if let Err(operate.OperateError.Refused {message, ..}) = operate.stored_artifact(work.state, selection(lisa, first)?, "stats", "agent-threadripper") {
    assert "not the selected descriptor" in message, message
  } else {
    test.fail("another environment's descriptor was accepted")?
  }
}

test reimport_replaces_a_corrupt_store_entry { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let document = artifact(work.source)?
  let stored = operate.import_artifact(work.state, work.source)?
  fp"{Path(stored.descriptor_path).parent()}/release.tar.gz".write("truncated")?
  let again = operate.import_artifact(work.state, work.source)?
  assert again.archive_sha256 == archive_sha(document)
  assert names_in(fp"{work.state}/artifacts")? == [archive_sha(document)]
}

test reimport_with_a_changed_descriptor_replaces_the_stored_one { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let document = artifact(work.source)?
  let old = selection(work.source, document)?
  let first = operate.import_artifact(work.state, work.source)?
  assert first.built_at == "2026-12-12T00:00:00Z"
  let changes: Map[Any] = {built_at: "2026-12-13T00:00:00Z", values: {vars: {PORT: "9090"}, secrets: []}}
  let changed = rewritten(work.source, changes)?
  let stored_directory = Path(first.descriptor_path).parent()
  let archive_file = fp"{stored_directory}/release.tar.gz"
  let before = archive_file.read_bytes()?
  let _ = reimported(ctx, work, ["replaced the stored descriptor"], ["built_at=2026-12-13T00:00:00Z", "port=9090"])?
  assert lifecycle.table_of(json.decode(Path(first.descriptor_path).read_text()?)?) == changed
  assert archive_file.read_bytes()? == before
  assert names_in(stored_directory)? == ["artifact.json", "release.tar.gz"]
  if let Err(operate.OperateError.Refused {message, ..}) = operate.stored_artifact(work.state, old, "tansu", "production") {
    assert "not the selected descriptor" in message, message
  } else {
    test.fail("the replaced descriptor still satisfied the old selection")?
  }
  let selected = selection(work.source, changed)?
  assert operate.stored_artifact(work.state, selected, "tansu", "production")?.built_at == "2026-12-13T00:00:00Z"
}

test reimport_of_an_identical_descriptor_keeps_the_store_and_stays_quiet { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let _ = artifact(work.source)?
  let first = operate.import_artifact(work.state, work.source)?
  let stamp = Path(first.descriptor_path).metadata()?.modified
  time.sleep(1200ms)?
  let quiet = reimported(ctx, work, [], ["built_at=2026-12-12T00:00:00Z"])?
  assert Path(first.descriptor_path).metadata()?.modified == stamp
  assert quiet == ""
}

test interrupted_import_leaves_no_staging { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let document = artifact(work.source)?
  let destination = fp"{work.state}/artifacts/{archive_sha(document)}/tansu.production"
  destination.parent().mkdir(parents: true)?
  destination.write("a file stands where the store entry belongs")?
  if let Err(operate.OperateError.Refused {..}) = operate.import_artifact(work.state, work.source) {
    assert names_in(destination.parent())? == ["tansu.production"]
  } else {
    test.fail("an import onto a file in the store succeeded")?
  }
}

test tampered_archive_is_refused { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let _ = artifact(work.source)?
  fp"{work.source}/release.tar.gz".write("tampered")?
  if let Err(operate.OperateError.Refused {message, ..}) = operate.import_artifact(work.state, work.source) {
    assert "failed verification" in message, message
  } else {
    test.fail("a tampered archive was imported")?
  }
  let artifacts = fp"{work.state}/artifacts"
  assert !(artifacts.exists() ?? false) or names_in(artifacts)?.is_empty()
}

test tampered_store_is_refused { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let document = artifact(work.source)?
  let stored = operate.import_artifact(work.state, work.source)?
  fp"{Path(stored.descriptor_path).parent()}/release.tar.gz".write("tampered")?
  assert operate.stored_artifact(work.state, selection(work.source, document)?, "tansu", "production") is Err(_)
}

test selection_release_must_match_the_stored_descriptor { |ctx|
  let work = workspace(test.temp_dir(ctx)?)?
  let document = artifact(work.source)?
  let _ = operate.import_artifact(work.state, work.source)?
  let chosen = selection(work.source, document)?
  if let Err(operate.OperateError.Refused {message, ..}) = operate.stored_artifact(work.state, {...chosen, release: OTHER}, "tansu", "production") {
    assert "does not match" in message, message
  } else {
    test.fail("a selection of another release matched the stored descriptor")?
  }
}

pure response(status: Int) -> NetResponse {
  {status: status, reason: "answered", bytes: 0, headers: [], url: STATS_URL, effective_url: STATS_URL, redirect_count: 0, truncated: false, body: b""}
}

const MARKER = lifecycle.Marker(id: "production:lisa:run-1", version: RELEASE, message: "iac deploy", at_ms: 1700000000000)

proc stats_sink(root: Path, inv: inventory.Inventory) [fs, error] -> Result[lifecycle.Markers, Error] {
  let desired = native_of(operate.resolve(root, inv, "tansu")?)?
  Ok(operate.markers(root, records.Native({...desired, marker_service: "tansu"}), operate.post_marker)?)
}

proc credential(home: Path) [fs, error] -> Result[Unit, Error] {
  let where = fp"{home}/.config/iac/stats/tansu-deploy.json"
  where.parent().mkdir(parents: true)?
  let document: Map[Any] = {deployToken: "t0k", hostIds: ["h1"]}
  where.write(json.encode(document)?)?
}

proc emitted(sink: lifecycle.Markers) [env, fs, net, process, time, error] -> Result[Unit, lifecycle.MarkerError] {
  sink.emit(sink.service ?? "", sink.origin, MARKER)
}

test no_marker_service_means_no_emitter {
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let workload = operate.resolve(root, inv, "agent-mail-hub")?
  assert operate.markers(root, workload, operate.post_marker)?.service == null
  let production = operate.resolve(root, inv, "tansu")?
  assert operate.markers(root, production, operate.post_marker)?.service == "tansu"
}

test missing_credential_keeps_the_marker_pending { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let home = test.temp_dir(ctx)?
  env ({HOME: home.display()}) {
    if let Err(lifecycle.MarkerError.Undelivered {message}) = emitted(stats_sink(root, inv)?) {
      assert "missing" in message, message
    } else {
      test.fail("a marker without a credential did not stay pending")?
    }
  }?
}

test posts_the_activation_with_its_time_and_token { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let home = test.temp_dir(ctx)?
  credential(home)?
  env ({HOME: home.display()}) {
    test.mock(ctx, "net.request", {url: STATS_URL, method: "POST"}, Ok(response(201)))?
    emitted(stats_sink(root, inv)?)?
    let requests = test.calls(ctx, "net.request")
    assert requests.len() == 1
    let sent = requests[0].args
    assert sent.url == STATS_URL
    var authorization = ""
    for header in sent.headers.require(List[Header])? {
      if header.name == "authorization" {
        authorization = header.value
      }
    }
    assert authorization == "Bearer t0k"
    let expected: Map[Any] = {markerId: "production:lisa:run-1", version: RELEASE, message: "iac deploy", hostIds: ["h1"], atMs: 1700000000000}
    assert lifecycle.table_of(json.decode(sent.body.require(Bytes)?.utf8()?)?) == expected
  }?
}

test the_marker_body_is_ascii_json_as_python_writes_it { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let home = test.temp_dir(ctx)?
  let where = fp"{home}/.config/iac/stats/tansu-deploy.json"
  where.parent().mkdir(parents: true)?
  let hosts: List[Any] = ["h\u{65e5}", "h2"]
  let document: Map[Any] = {deployToken: "t0k", hostIds: hosts}
  where.write(json.encode(document)?)?
  env ({HOME: home.display()}) {
    test.mock(ctx, "net.request", {url: STATS_URL, method: "POST"}, Ok(response(201)))?
    let sink = stats_sink(root, inv)?
    sink.emit(sink.service ?? "", sink.origin, {...MARKER, message: "caf\u{e9} \u{1f600} \u{7f}"})?
    let sent = test.calls(ctx, "net.request")[0].args
    assert sent.body.require(Bytes)?.utf8()? == r"""{"markerId": "production:lisa:run-1", "version": "dddddddddddd", "message": "caf\u00e9 \ud83d\ude00 \u007f", "hostIds": ["h\u65e5", "h2"], "atMs": 1700000000000}"""
  }?
}

test conflict_is_a_permanent_rejection { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let home = test.temp_dir(ctx)?
  credential(home)?
  env ({HOME: home.display()}) {
    test.mock(ctx, "net.request", {url: STATS_URL, method: "POST"}, Ok(response(409)))?
    if let Err(lifecycle.MarkerError.Rejected {message}) = emitted(stats_sink(root, inv)?) {
      assert "409" in message, message
      assert "t0k" not in message, message
    } else {
      test.fail("a conflict was not a permanent rejection")?
    }
  }?
}

test outages_and_throttling_stay_pending { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let home = test.temp_dir(ctx)?
  credential(home)?
  env ({HOME: home.display()}) {
    let sink = stats_sink(root, inv)?
    test.mock(ctx, "net.request", {url: STATS_URL, method: "POST"}, Ok(response(503)), times: 1)?
    assert emitted(sink) is Err(lifecycle.MarkerError.Undelivered {..})
    test.mock(ctx, "net.request", {url: STATS_URL, method: "POST"}, Ok(response(429)), times: 1)?
    assert emitted(sink) is Err(lifecycle.MarkerError.Undelivered {..})
    test.mock(ctx, "net.request", {url: STATS_URL, method: "POST"}, Err(error.failure("refused")), times: 1)?
    assert emitted(sink) is Err(lifecycle.MarkerError.Undelivered {..})
    assert test.calls(ctx, "net.request").len() == 3
  }?
}

test render_shows_release_selection_rollback_and_markers {
  let activation: Map[Any] = {id: "run-1", kind: "deploy", result: "deployed", release: RELEASE, marker: "pending"}
  let found = operate.TargetStatus(
    target: "tansu:production@threadripper",
    kind: "native",
    production: true,
    release: RELEASE,
    health_error: null,
    preparation: [],
    observed: {},
    selected: records.Selected(release: OTHER, sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", descriptor: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"),
    in_progress: null,
    activations: [activation],
    pending_markers: 1,
    marker_service: "tansu",
    rollback_to: null,
    recorded_releases: [RELEASE],
    backups: null,
  )
  let text = operate.render_status(found)
  assert "release   " + RELEASE + " (healthy)" in text, text
  assert "selected  " + OTHER + " (not running)" in text, text
  assert "rollback  no verified previous release" in text, text
  assert "1 pending for Stats service tansu" in text, text
}

pure restarted(timings: List[Map[Any]]) -> List[Int] {
  var out: List[Int] = []
  for entry in timings {
    if (lifecycle.field_text(entry, "script") ?? "").starts_with("set -eu\necho 0 >/proc/self/oom_score_adj\nsite-restart ") {
      out += [lifecycle.int_of(lifecycle.field(entry, "timeout"))]
    }
  }
  out
}

test the_declared_restart_reaches_the_native_plan { |ctx|
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  let content = bytes.from_text(CONTENT)
  let entry = fake_target.file_entry("tansu", "0755", lifecycle.sha256_hex(content), content.len())
  let work = workspace(test.temp_dir(ctx)?, [entry])?
  let first = fp"{work.dir}/first"
  let second = fp"{work.dir}/second"
  let _ = artifact(first, environment: "disposable")?
  let _ = artifact(second, release: OTHER, environment: "disposable")?
  let target = records.resolve_target("tansu", "disposable", "threadripper", true, inv)?
  let desired = records.Desired(
    target:,
    root: "/opt/synth",
    services: ["synth"],
    config: [fake_target.config()],
    probe: fake_target.PROBE,
    retain: 2,
    selected: null,
    marker_service: null,
    backup: null,
    restart: fake_target.SITE_RESTART,
    restart_on_release: false,
    account: null,
    secrets: [],
  )
  let descriptor = records.load_descriptor(fp"{first}/artifact.json")?
  let plan = operate.native_plan(desired, descriptor, "run-1", lifecycle.Observed(current: null, configs: []))
  assert plan.restart == fake_target.SITE_RESTART
  assert !plan.restart_on_release
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let deployed = operate.deploy_workload(root, inv, records.Native(desired), work.state, first, true, fake_target.link(), lifecycle.no_emit)?
    assert deployed.receipt.result == "deployed", deployed.receipt.errors.join("; ")
    assert restarted(lifecycle.tables(lifecycle.field(fake_target.load()?, "timeouts"))) == [900]
    let next = operate.deploy_workload(root, inv, records.Native(desired), work.state, second, true, fake_target.link(), lifecycle.no_emit)?
    assert next.receipt.result == "deployed", next.receipt.errors.join("; ")
    assert next.receipt.release == OTHER
    assert restarted(lifecycle.tables(lifecycle.field(fake_target.load()?, "timeouts"))) == [900]
    assert !any_call(fake_target.names(fake_target.load()?, "calls"), "rc-service synth restart")
  }?
}

pure any_call(calls: List[Str], needle: Str) -> Bool {
  for call in calls {
    if needle in call {
      return true
    }
  }
  false
}
