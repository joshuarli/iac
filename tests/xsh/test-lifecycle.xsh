use fake_target
use inventory
use lifecycle
use records
use transport
use backup

const RELEASE = "dddddddddddd"
const RELEASE2 = "eeeeeeeeeeee"
const RELEASE3 = "cccccccccccc"
const LABEL = "tansu:disposable@threadripper"

type Work = {dir: Path, state: Path, fake: Path}

type Context = {core_dir: Path, file: Path, name: Str, temp_root: Path, xsh_bin: Path}

proc start(dir: Path, entries: List[Map[Any]]) [fs, error] -> Result[Work, Error] {
  let fake = fp"{dir}/target.json"
  fake.write(json.encode(fake_target.blank(entries))?)?
  Ok(Work(dir:, state: fp"{dir}/state", fake:))
}

proc fixture(work: Work, release: Str, entries: List[Map[Any]] = [fake_target.file_entry()]) [env, fs, time, error] -> Result[fake_target.Fixture, Error] {
  fake_target.fixture(fp"{work.dir}/fixtures/{release}.{lifecycle.token(4)?}", release, entries)
}

proc deploy(work: Work, plan: lifecycle.Plan, bundle: Path) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, Error] {
  fake_target.deploy(plan, bundle, work.state, lifecycle.no_markers())
}

proc deployed(work: Work, release: Str, run_id: Str, restart: records.Restart? = null, restart_on_release = true, retain = 2) [env, fs, net, process, time, error] -> Result[fake_target.Fixture, Error] {
  let found = fixture(work, release)?
  let receipt = deploy(work, fake_target.make_plan(release, run_id, found.descriptor, restart:, restart_on_release:, retain:)?, found.bundle)?
  assert receipt.result == "deployed", receipt.errors.join("; ")
  Ok(found)
}

proc rollback(work: Work, plan: lifecycle.Plan, release: Str? = null, run_id = "run-rb", markers: lifecycle.Markers = lifecycle.no_markers()) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, Error] {
  let observed = fake_target.observed(plan.config)?
  Ok(lifecycle.rollback(fake_target.link(), fake_target.host(), fake_target.desired_of(plan), work.state, run_id, observed, release, markers)?)
}

proc state() [env, fs, error] -> Result[Map[Any], Error] {
  fake_target.load()
}

proc calls() [env, fs, error] -> Result[List[Str], Error] {
  Ok(fake_target.names(state()?, "calls"))
}

proc current() [env, fs, error] -> Result[Str?, Error] {
  Ok(fake_target.text(state()?, "current"))
}

proc lock() [env, fs, error] -> Result[Str?, Error] {
  Ok(fake_target.text(state()?, "lock"))
}

proc restarts() [env, fs, error] -> Result[List[Str], Error] {
  Ok(fake_target.names(state()?, "restarts"))
}

pure count(items: List[Str], wanted: Str) -> Int {
  var found = 0
  for item in items {
    if item == wanted {
      found += 1
    }
  }
  found
}

pure any_contains(items: List[Str], needle: Str) -> Bool {
  for item in items {
    if needle in item {
      return true
    }
  }
  false
}

proc timed(wanted: Str, suffix: Bool) [env, fs, error] -> Result[List[Map[Any]], Error] {
  var out: List[Map[Any]] = []
  for entry in lifecycle.tables(lifecycle.field(state()?, "timeouts")) {
    let script = lifecycle.field_text(entry, "script") ?? ""
    if (suffix and script.ends_with(wanted)) or (!suffix and script.starts_with(wanted)) {
      out += [entry]
    }
  }
  Ok(out)
}

proc rc_restarts() [env, fs, error] -> Result[List[Map[Any]], Error] {
  timed("rc-service synth restart\n", true)
}

proc site_restarts() [env, fs, error] -> Result[List[Map[Any]], Error] {
  timed("set -eu\necho 0 >/proc/self/oom_score_adj\nsite-restart ", false)
}

pure timeouts_of(entries: List[Map[Any]]) -> List[Int] {
  [lifecycle.int_of(lifecycle.field(entry, "timeout")) for entry in entries]
}

proc receipt_of(work: Work, run_id: Str) [fs, error] -> Result[Map[Any], Error] {
  let decoded = json.decode(fp"{work.state}/tansu_disposable_threadripper.{run_id}.receipt".read_text()?)?
  Ok(lifecycle.table_of(decoded) ?? {})
}

proc crash(ctx: Context, work: Work, found: fake_target.Fixture, run_id: Str, needle: Str, restart = "") [env, fs, error] -> Result[Unit, Error] {
  crash_with(ctx, work, found, run_id, needle, restart:)
}

proc crash_with(ctx: Context, work: Work, found: fake_target.Fixture, run_id: Str, needle: Str, restart = "", content = "", mode = "deploy") [env, fs, error] -> Result[Unit, Error] {
  fake_target.update("crash_on", needle)?
  let source = "use fake_target\n\nproc main(...argv: List[Str]) [env, fs, net, process, time, error] {\n  fake_target.crash_deploy(argv)?\n}\n"
  let support = fp"{fs.cwd()?}/tests/support"
  let search = f"{support}:{env.get("PATH") ?? ""}"
  env ({PATH: search}) {
    test.expect(ctx, source, fake_target.CRASHED, args: [work.state.display(), Path(found.descriptor.descriptor_path).parent().display(), run_id, restart, content, mode], env: {IAC_FAKE_TARGET: work.fake.display(), PATH: search})?
  }?
  var after = state()?
  after["dead"] = false
  after["crash_on"] = null
  fake_target.save(after)
}

test target_substitution_fails_before_contact { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let inv = inventory.load(fs.cwd()?)?
    let other = records.resolve_target("stats", "disposable", "threadripper", true, inv)?
    let plan = {...fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, target: other}
    let receipt = deploy(work, plan, found.bundle)?
    assert receipt.result == "failed"
    assert "does not match" in receipt.errors[0]
    assert calls()?.is_empty()
  }?
}

test tampered_archive_fails_before_contact { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    found.bundle.write("tampered")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert "verification" in receipt.errors[0]
    assert calls()?.is_empty()
  }?
}

test unsafe_run_identity_fails_before_contact { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run'; rm -rf /", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert "safe run identity" in receipt.errors[0]
    assert calls()?.is_empty()
  }?
}

test container_kind_needs_a_backend { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let descriptor = {...found.descriptor, kind: "container"}
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert "container backend" in receipt.errors[0]
    assert calls()?.is_empty()
  }?
}

test unsafe_root_is_refused { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let plan = {...fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, root: "/"}
    let receipt = deploy(work, plan, found.bundle)?
    assert receipt.result == "failed"
    assert "root" in receipt.errors[0]
    assert calls()?.is_empty()
  }?
}

test config_inside_the_release_root_is_refused { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let plan = {...fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, config: [records.ConfigFile(path: "/opt/synth/releases/x", content: "y", mode: "0644")]}
    let receipt = deploy(work, plan, found.bundle)?
    assert receipt.result == "failed"
    assert "release root" in receipt.errors[0]
    assert calls()?.is_empty()
  }?
}

test changed_observation_fails_before_any_mutation { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let plan = {...fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, observed: lifecycle.Observed(current: RELEASE2, configs: [lifecycle.ConfigDigest(path: "/etc/synth.env", digest: "missing")])}
    let receipt = lifecycle.deploy(fake_target.link(), fake_target.host(), plan, found.bundle, work.state, lifecycle.no_markers())?
    assert receipt.result == "failed"
    assert "observed state changed" in receipt.errors[0]
    assert current()? == null
    assert fake_target.table(state()?, "configs").is_empty()
    assert !any_contains(calls()?, "upload")
    assert lock()? == null
  }?
}

test run_identities_are_unique_within_one_instant {
  var runs: List[Str] = []
  var index = 0
  while index < 500 {
    let made = lifecycle.new_run()?
    assert rx"^[0-9]{8}T[0-9]{12}Z-[0-9a-f]{8}$".matches(made), made
    assert lifecycle.RUN.matches(made)
    assert made not in runs
    runs += [made]
    index += 1
  }
}

test concurrent_controllers_in_the_same_second_are_excluded { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let first = lifecycle.new_run()?
    let second = lifecycle.new_run()?
    fake_target.update("lock", first)?
    let other = fp"{work.dir}/other-controller"
    let receipt = fake_target.deploy(fake_target.make_plan(RELEASE, second, found.descriptor)?, found.bundle, other, lifecycle.no_markers())?
    assert receipt.result == "failed"
    assert "held by another run" in receipt.errors[0]
    assert lock()? == first
    assert current()? == null
  }?
}

test lock_contention_fails { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("lock", "other-run")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert "held by another run" in receipt.errors[0]
  }?
}

test first_deploy_and_no_op { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let plan = fake_target.make_plan(RELEASE, "run-1", found.descriptor)?
    let receipt = fake_target.deploy(plan, found.bundle, work.state, fake_target.markers())?
    assert receipt.result == "deployed", receipt.errors.join("; ")
    assert receipt.previous == null
    assert receipt.restarted == ["synth"]
    assert receipt.marker == "recorded"
    assert current()? == RELEASE
    assert lock()? == null
    let again = fake_target.deploy({...plan, run: "run-2"}, found.bundle, work.state, fake_target.markers())?
    assert again.result == "no-op"
    assert again.restarted.is_empty()
    assert again.marker == null
    let emitted = lifecycle.items(lifecycle.field(state()?, "emitted"))
    assert emitted.len() == 1
    let first = lifecycle.strings(emitted[0])
    assert [first[0], first[1]] == ["disposable:threadripper:run-1", RELEASE]
  }?
}

test the_release_switch_is_atomic { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let _ = deployed(work, RELEASE2, "run-2")?
    let switches = [call for call in calls()? if "ln -s releases/" in call]
    assert switches.len() == 2
    for script in switches {
      assert "mv -T /opt/synth/current." in script
      assert "rm -f /opt/synth/current\n" not in script
    }
  }?
}

test an_interrupted_deploy_settles_through_the_declared_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART)?
    let second = fixture(work, RELEASE2)?
    crash(ctx, work, second, "run-2", "rc-update add", restart: "site")?
    fake_target.update("lock", "run-2")?
    let third = fixture(work, RELEASE3)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE3, "run-3", third.descriptor, restart: fake_target.SITE_RESTART)?, third.bundle)?
    assert receipt.result == "deployed", receipt.errors.join("; ")
    assert lifecycle.field_text(receipt_of(work, "run-2")?, "result") == "rolled-back"
    assert rc_restarts()?.is_empty()
  }?
}

proc upgrade(work: Work, release: Str, run_id: Str, content: Str? = null, restart: records.Restart? = null, restart_on_release = true, probe: records.Probe? = null) [env, fs, net, process, time, error] -> Result[lifecycle.Plan, Error] {
  let found = fixture(work, release)?
  var plan = fake_target.make_plan(release, run_id, found.descriptor, restart:, restart_on_release:, probe:)?
  if content != null {
    plan = {...plan, config: [fake_target.config(content: content ?? "")]}
  }
  let receipt = deploy(work, plan, found.bundle)?
  fake_target.update("last_result", lifecycle.receipt_json(receipt))?
  Ok(plan)
}

proc last() [env, fs, error] -> Result[Map[Any], Error] {
  Ok(fake_target.table(state()?, "last_result"))
}

pure since(items: List[Str], start: Int) -> List[Str] {
  var out: List[Str] = []
  var at = start
  while at < items.len() {
    out += [items[at]]
    at += 1
  }
  out
}

test no_op_new_run_does_not_rewrite_the_release { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let again = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor)?, found.bundle)?
    assert again.result == "no-op"
    assert fake_target.names(state()?, "release_extractions") == [RELEASE]
  }?
}

test a_no_op_deploy_decides_before_it_stages { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let before = calls()?
    let again = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor)?, found.bundle)?
    assert again.result == "no-op", again.errors.join("; ")
    let made = since(calls()?, before.len())
    for step in ["staging", "archive", "tar -xzf", "releases/order", "cp "] {
      assert !any_contains(made, step), step
    }
    assert any_contains(made, "while read -r kind a b c")
    assert fake_target.names(state()?, "release_extractions") == [RELEASE]
    let steps = lifecycle.strings(lifecycle.field(lifecycle.journal(lifecycle.new_store(fake_target.link(), work.state, LABEL))?, "steps"))
    assert steps == ["locked", "read", "no-op"], steps.join(",")
  }?
}

type Reads = {observed: lifecycle.Observed, health: Str?, preparation: List[Str], journal: Map[Any], activations: List[Map[Any]], releases: List[Str], calls: Int}

# What status read of a native target one call at a time, before the reads shared a call.
proc stepwise_reads(work: Work, desired: records.Desired) [env, fs, net, process, time, error] -> Result[Reads, Error] {
  fp"{work.dir}/tally".write("")?
  let link = fake_target.counted_link()
  let host = fake_target.host()
  let store = lifecycle.attach(lifecycle.new_store(link, fp"{work.dir}/stepwise", records.label(desired.target)), host, desired.root, push: false)?
  let observed = lifecycle.observe(link, host, desired.root, desired.config)?
  let health = lifecycle.probe_error(link, host, desired.probe, observed.current)?
  let preparation = lifecycle.prepare(link, host, desired.account, desired.secrets, false)?
  Ok(Reads(observed:, health:, preparation:, journal: lifecycle.journal(store)?, activations: lifecycle.activations(store)?, releases: lifecycle.recorded_releases(store)?, calls: fake_target.calls_counted()))
}

# What status reads of the same target in one call.
proc batched_reads(work: Work, desired: records.Desired) [env, fs, net, process, time, error] -> Result[Reads, Error] {
  fp"{work.dir}/tally".write("")?
  let link = fake_target.counted_link()
  let host = fake_target.host()
  let read = lifecycle.read_native(link, host, desired)?
  let calls = fake_target.calls_counted()
  let store = lifecycle.bind(lifecycle.new_store(link, fp"{work.dir}/batched", records.label(desired.target)), host, desired.root, read.files, push: false)?
  Ok(Reads(observed: read.observed, health: read.health, preparation: read.preparation, journal: lifecycle.journal(store)?, activations: lifecycle.activations(store)?, releases: lifecycle.recorded_releases(store)?, calls:))
}

proc same_reads(work: Work, desired: records.Desired, steps: Int) [env, fs, net, process, time, error] -> Result[Reads, Error] {
  let before = stepwise_reads(work, desired)?
  let after = batched_reads(work, desired)?
  assert after.calls == 1, f"{after.calls} calls"
  assert before.calls == steps, f"{before.calls} stepwise calls"
  assert after.observed == before.observed
  assert after.health == before.health, f"{after.health ?? "none"} != {before.health ?? "none"}"
  assert after.preparation == before.preparation
  assert after.journal == before.journal
  assert after.activations == before.activations
  assert after.releases == before.releases
  assert !before.releases.is_empty()
  Ok(after)
}

test a_status_read_is_one_call_that_equals_the_stepwise_reads { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display(), IAC_FAKE_TALLY: fp"{work.dir}/tally".display()}) {
    let plan = upgrade(work, RELEASE, "run-1", probe: fake_target.RELEASE_PROBE)?
    let desired = fake_target.desired_of(plan)
    let healthy = same_reads(work, desired, 3)?
    assert healthy.health == null
    assert healthy.observed.current == RELEASE
    fake_target.update("reported", "ffffffffffff")?
    let wrong = same_reads(work, desired, 3)?
    assert f"is 'ffffffffffff', not release {RELEASE}" in (wrong.health ?? "")
    fake_target.update("probe_down", true)?
    let down = same_reads(work, desired, 3)?
    assert "readiness probe failed: proof: command exited 1: probe refused" == (down.health ?? "")
  }?
}

test a_status_read_names_the_preparation_in_the_same_call { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display(), IAC_FAKE_TALLY: fp"{work.dir}/tally".display()}) {
    let plan = upgrade(work, RELEASE, "run-1")?
    let desired = {...fake_target.desired_of(plan), account: records.Account(name: "synth", home: "/var/lib/synth"), secrets: [records.SecretFile(path: "/etc/synth/token.env", owner: "root:synth", mode: "0640")]}
    let found = same_reads(work, desired, 4)?
    assert found.preparation.len() > 0
  }?
}

pure refused_with(error: lifecycle.LifecycleError) -> Str {
  match error {
    lifecycle.LifecycleError.Failed {message, ..} => message
    lifecycle.LifecycleError.Fault {message} => f"fault: {message}"
  }
}

test a_status_read_fails_in_the_part_that_failed { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display(), IAC_FAKE_TALLY: fp"{work.dir}/tally".display()}) {
    let plan = upgrade(work, RELEASE, "run-1", probe: fake_target.RELEASE_PROBE)?
    let desired = fake_target.desired_of(plan)
    let link = fake_target.counted_link()
    let host = fake_target.host()
    fake_target.refuse_state("for f in journal.json", "", "command exited 3: state is unreadable")?
    let state_error = match lifecycle.read_native(link, host, desired) {
      Ok(_) => "read"
      Err(error) => refused_with(error)
    }
    assert state_error == "proof: proof: command exited 3: state is unreadable", state_error
    let state_alone = match lifecycle.attach(lifecycle.new_store(link, fp"{work.dir}/alone", records.label(desired.target)), host, desired.root, push: false) {
      Ok(_) => "attached"
      Err(error) => refused_with(error)
    }
    assert state_alone == state_error, state_alone
    var cleared = state()?
    cleared["state_refusals"] = []
    fake_target.save(cleared)?
    fake_target.fail_on("readlink", "command exited 4: the link is unreadable")?
    let observe_error = match lifecycle.read_native(link, host, desired) {
      Ok(_) => "read"
      Err(error) => refused_with(error)
    }
    assert observe_error == "proof: proof: command exited 4: the link is unreadable", observe_error
  }?
}

const REAL_ROOT_SCRIPT = "set -eu\nmkdir -p \"$1/releases/aaaaaaaaaaaa\" \"$1/deploy/state/releases\"\nln -s releases/aaaaaaaaaaaa \"$1/current\"\nprintf 'PORT=1\\n' > \"$1/app.env\"\nprintf '%s\\n' '{\"schema\":2,\"run\":\"run-1\",\"steps\":[\"locked\"],\"result\":\"deployed\"}' > \"$1/deploy/state/journal.json\"\nprintf '%s\\n' '{\"schema\":2,\"release\":\"aaaaaaaaaaaa\",\"kind\":\"native\"}' > \"$1/deploy/state/releases/aaaaaaaaaaaa.json\"\n"

proc real_reads(work: Work, desired: records.Desired) [env, fs, net, process, time, error] -> Result[Unit, Error] {
  let link = lifecycle.production({})
  let host = fake_target.host()
  let read = lifecycle.read_native(link, host, desired)?
  let store = lifecycle.attach(lifecycle.new_store(link, fp"{work.dir}/real-stepwise", records.label(desired.target)), host, desired.root, push: false)?
  let observed = lifecycle.observe(link, host, desired.root, desired.config)?
  let health = lifecycle.probe_error(link, host, desired.probe, observed.current)?
  assert read.observed == observed
  assert read.health == health, f"{read.health ?? "none"} != {health ?? "none"}"
  assert (read.files.keys() |> sort() |> collect()) == ["journal.json", "releases/aaaaaaaaaaaa.json"]
  assert lifecycle.journal(store)? == (read.files.get("journal.json") ?? {})
  Ok()
}

test the_batched_status_read_runs_on_a_real_shell { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  let root = fp"{work.dir}/app"
  let setup = ["-c", REAL_ROOT_SCRIPT, "sh", root.display()]
  let made = run.status sh @setup
  assert made.exited_with(0)
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let plan = fake_target.make_plan(RELEASE, "run-1", found.descriptor)?
    let base = fake_target.desired_of(plan)
    let config = [records.ConfigFile(path: fp"{root}/app.env".display(), content: "PORT=1\n", mode: "0644"), records.ConfigFile(path: fp"{root}/absent.env".display(), content: "", mode: "0644")]
    let healthy = records.Probe(command: "printf '{\"ok\":true,\"release\":\"{release}\"}\\n'", expect: "\"ok\":true", timeout: 5, release_field: "release")
    let desired = {...base, root: root.display(), config: config, probe: healthy}
    real_reads(work, desired)?
    let named = lifecycle.read_native(lifecycle.production({}), fake_target.host(), desired)?
    assert named.health == null
    assert named.observed.current == "aaaaaaaaaaaa"
    assert [item.digest for item in named.observed.configs if item.path.ends_with("absent.env")] == ["missing"]
    for failing in ["echo boom >&2; exit 3", "sleep 2", "printf nothing"] {
      let timeout = if failing == "sleep 2" { 1 } else { 5 }
      real_reads(work, {...desired, probe: records.Probe(command: failing, expect: "ok", timeout: timeout, release_field: null)})?
    }
  }?
}

test stale_release_bytes_are_reinstalled { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    fake_target.save(fake_target.with_release(state()?, RELEASE, [fake_target.file_entry(digest: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")]))?
    let again = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor)?, found.bundle)?
    assert again.result == "deployed", again.errors.join("; ")
    assert fake_target.names(state()?, "release_extractions") == [RELEASE, RELEASE]
  }?
}

test redeploying_a_release_id_with_different_bytes_is_refused { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let store = lifecycle.new_store(fake_target.link(), work.state, LABEL)
    let recorded = lifecycle.release_record(store, RELEASE)?
    let changed = [fake_target.file_entry(digest: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")]
    let found = fixture(work, RELEASE, entries: changed)?
    fake_target.update("descriptor_files", changed)?
    let before = calls()?.len()
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert any_contains(receipt.errors, "new revision"), receipt.errors.join("; ")
    assert fake_target.names(state()?, "release_extractions") == [RELEASE]
    assert json.encode(lifecycle.field(fake_target.table(state()?, "releases"), RELEASE))? == json.encode([fake_target.file_entry()])?
    assert current()? == RELEASE
    assert lifecycle.release_record(store, RELEASE)? == recorded
    let later = since(calls()?, before)
    assert !any_contains(later, "rm -rf /opt/synth/releases/")
    assert [call for call in later if call.starts_with("upload")].is_empty()
    assert lock()? == null
  }?
}

test upgrade_rolls_back_on_failed_health { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    fake_target.update("healthy", RELEASE)?
    let _ = upgrade(work, RELEASE2, "run-2", content: "PORT=9090\n")?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "rolled-back"
    assert lifecycle.field_text(receipt, "previous") == RELEASE
    assert current()? == RELEASE
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=8080\n"]
  }?
}

test failed_restart_after_config_write_rolls_back { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    fake_target.fail_on("rc-service synth restart", "command exited 1: synth failed to start", current: RELEASE2)?
    let _ = upgrade(work, RELEASE2, "run-2", content: "PORT=9090\n")?
    assert lifecycle.field_text(last()?, "result") == "rolled-back"
    assert current()? == RELEASE
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=8080\n"]
  }?
}

test without_a_restart_table_services_restart_through_rc_service { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let rc = rc_restarts()?
    assert rc.len() == 1
    assert lifecycle.field_text(rc[0], "script") == "set -eu\necho 0 >/proc/self/oom_score_adj\nrc-service synth restart\n"
    assert timeouts_of(rc) == [120]
    assert site_restarts()?.is_empty()
  }?
}

test a_declared_restart_replaces_rc_service_restart_with_its_timeout { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART)?
    assert rc_restarts()?.is_empty()
    let site = site_restarts()?
    assert site.len() == 1
    assert lifecycle.field_text(site[0], "script") == "set -eu\necho 0 >/proc/self/oom_score_adj\nsite-restart synth\n"
    assert timeouts_of(site) == [900]
    let done = restarts()?
    assert [done[0], done[1]] == ["enable:synth", "site:synth"]
  }?
}

test the_service_name_is_shell_quoted_in_the_declared_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let done = lifecycle.services(fake_target.link(), fake_target.host(), ["odd name"], "restart", restart: fake_target.SITE_RESTART)?
    assert done == ["odd name"]
    assert calls()? == ["set -eu\necho 0 >/proc/self/oom_score_adj\nsite-restart 'odd name'\n"]
  }?
}

test a_declared_restart_leaves_enable_stop_and_start_unchanged { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    for action in ["enable", "stop", "start"] {
      let _ = lifecycle.services(fake_target.link(), fake_target.host(), ["synth"], action, restart: fake_target.SITE_RESTART)?
    }
    assert calls()? == ["set -eu\nrc-update add synth default\n", "set -eu\nrc-service synth stop\n", "set -eu\necho 0 >/proc/self/oom_score_adj\nrc-service synth start\n"]
    for entry in lifecycle.tables(lifecycle.field(state()?, "timeouts")) {
      assert lifecycle.int_of(lifecycle.field(entry, "timeout")) == 120
    }
  }?
}

test a_failed_deploy_reverts_through_the_declared_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART)?
    fake_target.update("healthy", RELEASE)?
    let _ = upgrade(work, RELEASE2, "run-2", restart: fake_target.SITE_RESTART)?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "rolled-back"
    assert lifecycle.strings(lifecycle.field(receipt, "restarted")) == ["synth"]
    assert rc_restarts()?.is_empty()
    assert timeouts_of(site_restarts()?) == [900, 900, 900]
  }?
}

test a_failing_declared_restart_rolls_back { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART)?
    fake_target.fail_on("set -eu\necho 0 >/proc/self/oom_score_adj\nsite-restart ", "command exited 1: synth failed to start", current: RELEASE2)?
    let _ = upgrade(work, RELEASE2, "run-2", restart: fake_target.SITE_RESTART)?
    assert lifecycle.field_text(last()?, "result") == "rolled-back"
    assert current()? == RELEASE
    assert rc_restarts()?.is_empty()
  }?
}

test a_recovered_service_restarts_through_the_declared_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART)?
    fake_target.update("probe_down", true)?
    let rerun = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor, restart: fake_target.SITE_RESTART)?, found.bundle)?
    assert rerun.result == "recovered", rerun.errors.join("; ")
    assert rerun.restarted == ["synth"]
    assert rc_restarts()?.is_empty()
    assert site_restarts()?.len() == 2
  }?
}

test an_explicit_rollback_restarts_through_the_declared_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART)?
    let plan2 = upgrade(work, RELEASE2, "run-2", restart: fake_target.SITE_RESTART)?
    assert lifecycle.field_text(last()?, "result") == "deployed"
    let receipt = rollback(work, plan2)?
    assert receipt.result == "rolled-back", receipt.errors.join("; ")
    assert current()? == RELEASE
    assert rc_restarts()?.is_empty()
    assert site_restarts()?.len() == 3
  }?
}

test a_release_only_change_restarts_by_default { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let _ = upgrade(work, RELEASE2, "run-2")?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "deployed"
    assert lifecycle.strings(lifecycle.field(receipt, "restarted")) == ["synth"]
    assert count(restarts()?, "synth") == 2
  }?
}

test a_release_only_change_does_not_restart_when_restart_on_release_is_false { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart_on_release: false)?
    let before_restarts = count(restarts()?, "synth")
    let before = calls()?.len()
    let _ = upgrade(work, RELEASE2, "run-2", restart_on_release: false)?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "deployed"
    assert lifecycle.strings(lifecycle.field(receipt, "restarted")).is_empty()
    assert current()? == RELEASE2
    assert count(restarts()?, "synth") == before_restarts
    let later = since(calls()?, before)
    assert [script for script in later if "rc-service" in script and "restart" in script].is_empty()
    assert "probe-service" in later
    assert count(restarts()?, "enable:synth") == 2
  }?
}

test a_config_change_restarts_when_restart_on_release_is_false { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart: fake_target.SITE_RESTART, restart_on_release: false)?
    let _ = upgrade(work, RELEASE2, "run-2", content: "PORT=9090\n", restart: fake_target.SITE_RESTART, restart_on_release: false)?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "deployed"
    assert lifecycle.strings(lifecycle.field(receipt, "restarted")) == ["synth"]
    assert site_restarts()?.len() == 2
  }?
}

test a_failed_release_only_change_reverts_without_restarting { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart_on_release: false)?
    let before_restarts = count(restarts()?, "synth")
    fake_target.update("healthy", RELEASE)?
    let _ = upgrade(work, RELEASE2, "run-2", restart_on_release: false)?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "rolled-back"
    assert lifecycle.strings(lifecycle.field(receipt, "restarted")).is_empty()
    assert current()? == RELEASE
    assert count(restarts()?, "synth") == before_restarts
  }?
}

test a_failed_config_change_reverts_with_a_restart_when_restart_on_release_is_false { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart_on_release: false)?
    fake_target.update("healthy", RELEASE)?
    let _ = upgrade(work, RELEASE2, "run-2", content: "PORT=9090\n", restart_on_release: false)?
    assert lifecycle.field_text(last()?, "result") == "rolled-back"
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=8080\n"]
    assert count(restarts()?, "synth") == 3
  }?
}

test an_explicit_rollback_of_a_release_only_change_does_not_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1", restart_on_release: false)?
    let plan2 = upgrade(work, RELEASE2, "run-2", restart_on_release: false)?
    let before_restarts = count(restarts()?, "synth")
    let receipt = rollback(work, plan2)?
    assert receipt.result == "rolled-back", receipt.errors.join("; ")
    assert receipt.restarted.is_empty()
    assert current()? == RELEASE
    assert count(restarts()?, "synth") == before_restarts
  }?
}

test a_failed_first_install_over_identical_config_touches_no_service { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    fake_target.adopt(content: "PORT=8080\n")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor, restart_on_release: false)?, found.bundle)?
    assert receipt.result == "failed"
    assert receipt.restarted.is_empty()
    assert current()? == null
    assert restarts()? == ["enable:synth"]
  }?
}

test a_drifted_service_is_still_restarted_when_restart_on_release_is_false { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1", restart_on_release: false)?
    fake_target.update("probe_down", true)?
    let rerun = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor, restart_on_release: false)?, found.bundle)?
    assert rerun.result == "recovered", rerun.errors.join("; ")
    assert rerun.restarted == ["synth"]
  }?
}

test partial_config_write_is_restored { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let found = fixture(work, RELEASE2)?
    let config = [fake_target.config(content: "PORT=9090\n"), records.ConfigFile(path: "/etc/synth.extra", content: "EXTRA=1\n", mode: "0644")]
    fake_target.update("fail_put", ["/etc/synth.extra"])?
    let receipt = deploy(work, {...fake_target.make_plan(RELEASE2, "run-2", found.descriptor)?, config: config}, found.bundle)?
    assert receipt.result == "rolled-back", receipt.errors.join("; ")
    assert current()? == RELEASE
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=8080\n"]
    assert "/etc/synth.extra" not in fake_target.table(state()?, "configs")
  }?
}

test first_install_stops_a_running_service_before_removing_its_config { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    var stopped = false
    var stop_before_remove = false
    for call in calls()? {
      if "rc-service synth stop" in call {
        stopped = true
      }
      if "rm -f /etc/synth.env" in call and stopped {
        stop_before_remove = true
      }
    }
    assert stop_before_remove, calls()?.join(" | ")
  }?
}

test first_install_failure_removes_the_link_and_config { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert receipt.previous == null
    assert current()? == null
    assert "/etc/synth.env" not in fake_target.table(state()?, "configs")
    assert "stop:synth" in restarts()?
  }?
}

test first_install_over_existing_config_restarts_the_legacy_service { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    fake_target.adopt()?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert receipt.previous == null
    assert receipt.restarted == ["synth"]
    assert current()? == null
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=7070\n"]
    let done = restarts()?
    assert "stop:synth" not in done
    assert done[done.len() - 1] == "synth"
    assert lifecycle.activations(lifecycle.new_store(fake_target.link(), work.state, receipt.target))?.is_empty()
  }?
}

test first_install_over_identical_config_restarts_the_legacy_service { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    fake_target.adopt(content: "PORT=8080\n")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert current()? == null
    let done = restarts()?
    assert "stop:synth" not in done
    assert done[done.len() - 1] == "synth"
  }?
}

test first_install_revert_restarts_through_the_declared_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    fake_target.adopt()?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor, restart: fake_target.SITE_RESTART)?, found.bundle)?
    assert receipt.result == "failed"
    let done = restarts()?
    assert done[done.len() - 1] == "site:synth"
    assert "stop:synth" not in done
    assert rc_restarts()?.is_empty()
  }?
}

test first_install_revert_that_cannot_restart_is_rollback_failed { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    fake_target.adopt()?
    fake_target.fail_on("rc-service synth restart", "command exited 1: synth failed to start", skip: 1, times: -1)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "rollback-failed", receipt.result
    assert [error for error in receipt.errors if error.starts_with("rollback: ")].len() > 0, receipt.errors.join("; ")
  }?
}

test first_install_without_prior_config_still_stops_services { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("probe_output", null)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor, restart: fake_target.SITE_RESTART)?, found.bundle)?
    assert receipt.result == "failed"
    let done = restarts()?
    assert done[done.len() - 1] == "stop:synth"
    assert site_restarts()?.len() == 1
    assert receipt.restarted == ["synth"]
  }?
}

test interrupted_first_install_over_existing_config_restarts_and_logs_nothing { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.adopt()?
    crash(ctx, work, found, "run-1", "rc-update add")?
    fake_target.update("lock", "run-1")?
    let second = fixture(work, RELEASE2)?
    let before = restarts()?.len()
    let receipt = deploy(work, fake_target.make_plan(RELEASE2, "run-2", second.descriptor)?, second.bundle)?
    let settled = receipt_of(work, "run-1")?
    assert lifecycle.field_text(settled, "result") == "failed"
    assert lifecycle.strings(lifecycle.field(settled, "restarted")) == ["synth"]
    assert "stop:synth" not in since(restarts()?, before)
    assert receipt.result == "deployed", receipt.errors.join("; ")
    let ids = [lifecycle.field_text(item, "id") ?? "" for item in lifecycle.activations(lifecycle.new_store(fake_target.link(), work.state, receipt.target))?]
    assert ids == ["run-2"]
  }?
}

test release_aware_probe_rejects_a_stale_process { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let first = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor, probe: fake_target.RELEASE_PROBE)?, found.bundle)?
    assert first.result == "deployed", first.errors.join("; ")
    fake_target.update("reported", RELEASE)?
    let _ = upgrade(work, RELEASE2, "run-2", probe: fake_target.RELEASE_PROBE)?
    let receipt = last()?
    assert lifecycle.field_text(receipt, "result") == "rolled-back"
    assert any_contains(lifecycle.strings(lifecycle.field(receipt, "errors")), f"not release {RELEASE2}")
    assert current()? == RELEASE
  }?
}

proc interrupted_upgrade(ctx: Context, work: Work) [env, fs, net, process, time, error] -> Result[records.Desired, Error] {
  let _ = deployed(work, RELEASE, "run-1")?
  let second = fixture(work, RELEASE2)?
  crash(ctx, work, second, "run-2", "rc-update add")?
  assert lock()? == "run-2"
  Ok(fake_target.desired_of(fake_target.make_plan(RELEASE2, "run-3", second.descriptor)?))
}

proc settle(desired: records.Desired, state_dir: Path, takeover: Str? = null) [env, fs, process, time, error] -> Result[Str?, lifecycle.LifecycleError] {
  lifecycle.settle_native(fake_target.link(), fake_target.host(), desired, state_dir, takeover: takeover)
}

pure refusal(result: Result[Str?, lifecycle.LifecycleError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => message_of(error)
  }
}

pure message_of(error: lifecycle.LifecycleError) -> Str {
  match error {
    lifecycle.LifecycleError.Failed {message, ..} => message
    lifecycle.LifecycleError.Fault {message} => message
  }
}

proc fresh(ctx: Context) [env, fs, error] -> Result[Path, Error] {
  Ok(fp"{test.temp_dir(ctx)?}/fresh-{lifecycle.token(4)?}/state")
}

proc activation_ids(state_dir: Path) [fs, error] -> Result[List[Str], Error] {
  Ok([lifecycle.field_text(item, "id") ?? "" for item in lifecycle.activations(lifecycle.new_store(fake_target.link(), state_dir, LABEL))?])
}

test settle_refuses_a_run_another_process_still_holds { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let desired = interrupted_upgrade(ctx, work)?
    let claim = lifecycle.claim_path(work.state, "run-2")
    assert fs.stat(claim)?.mode % 512 == 384, "the claim file is not private to the user"
    let held = fp"{work.dir}/holder.held"
    let stop = fp"{work.dir}/holder.stop"
    let script = fp"{work.dir}/holder.xsh"
    script.write("proc main(...argv: List[Str]) [fs, time, error] {\n  let claimed = fs.lock(Path(argv[0]))?\n  Path(argv[1]).write(\"\")?\n  var waited = 0\n  while !(Path(argv[2]).exists() ?? false) and waited < 1500 {\n    time.sleep(time.millis(20))\n    waited += 1\n  }\n  fs.unlock(claimed)?\n}\n")?
    let runtime = fp"{fs.cwd()?}/tests/support/xsh"
    let holder = spawn run sh $runtime $script -- $claim $held $stop ?
    var waited = 0
    while !(held.exists() ?? false) and waited < 500 {
      time.sleep(time.millis(20))
      waited += 1
    }
    assert held.exists() ?? false, "the holder never took the claim"
    let refused = refusal(settle(desired, work.state))
    stop.write("")?
    let _ = wait holder?
    assert "still active in another iac process" in refused, refused
    assert current()? == RELEASE2
    assert lock()? == "run-2"
    assert "result" not in lifecycle.journal(lifecycle.new_store(fake_target.link(), work.state, LABEL))?
    let _ = settle(desired, work.state)?
    assert lifecycle.field_text(receipt_of(work, "run-2")?, "result") == "rolled-back"
    assert current()? == RELEASE
    assert lock()? == null
    assert !(claim.exists() ?? false)
  }?
}

test settle_proves_a_dead_claim_from_another_state_directory { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let desired = interrupted_upgrade(ctx, work)?
    let other = fp"{work.dir}/other/run-2.lock"
    other.parent().mkdir()?
    other.write("")?
    fake_target.update("owner", f"{system.hostname()?}\n{other}")?
    let _ = settle(desired, work.state)?
    assert current()? == RELEASE
    assert lock()? == null
  }?
}

test settle_of_another_controllers_run_needs_a_named_takeover { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let desired = interrupted_upgrade(ctx, work)?
    fake_target.update("owner", "elsewhere\n/home/op/.local/state/iac/lifecycle/runs/run-2.lock")?
    let first = refusal(settle(desired, work.state))
    assert rx"belongs to controller elsewhere.*--takeover run-2".matches(first), first
    let second = refusal(settle(desired, work.state, takeover: "run-9"))
    assert "belongs to controller elsewhere" in second, second
    assert current()? == RELEASE2
    assert lock()? == "run-2"
    let _ = settle(desired, work.state, takeover: "run-2")?
    assert current()? == RELEASE
    assert lock()? == null
  }?
}

test a_fresh_controller_rolls_back_from_the_targets_records { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = deployed(work, RELEASE2, "run-2")?
    let other = fresh(ctx)?
    let plan = fake_target.make_plan(RELEASE2, "run-3", second.descriptor)?
    let receipt = lifecycle.rollback(fake_target.link(), fake_target.host(), fake_target.desired_of(plan), other, "run-3", fake_target.observed(plan.config)?, null, lifecycle.no_markers())?
    assert receipt.result == "rolled-back", receipt.errors.join("; ")
    assert current()? == RELEASE
    let record = lifecycle.release_record(lifecycle.new_store(fake_target.link(), other, receipt.target), RELEASE)? ?? {}
    assert lifecycle.field_text(record, "release") == RELEASE
    assert activation_ids(work.state)? == ["run-1", "run-2"]
    let _ = settle(fake_target.desired_of(plan), work.state)?
    assert activation_ids(work.state)? == ["run-1", "run-2", "run-3"]
  }?
}

test a_fresh_controller_takes_over_a_run_from_a_lost_controller { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let desired = interrupted_upgrade(ctx, work)?
    fake_target.update("owner", "lost-laptop\n/home/op/.local/state/iac/lifecycle/runs/run-2.lock")?
    let other = fresh(ctx)?
    let refused = refusal(settle(desired, other))
    assert "belongs to controller lost-laptop" in refused, refused
    assert settle(desired, other, takeover: "run-2")? == "rolled-back"
    assert current()? == RELEASE
    assert lock()? == null
    let on_target = lifecycle.table_of(json.decode(fake_target.state_text("/opt/synth/deploy/state/journal.json")? ?? "")?) ?? {}
    assert lifecycle.field_text(on_target, "run") == "run-2"
    assert lifecycle.field_text(on_target, "result") == "rolled-back"
  }?
}

test missing_state_is_empty_but_lookup_failures_are_fatal { |ctx|
  let state = test.temp_dir(ctx)?
  let store = lifecycle.new_store(fake_target.link(), state, LABEL)
  let journal = fp"{state}/journal"
  assert lifecycle.read_json(journal)?.len() == 0
  assert lifecycle.recorded_releases(store)? == []
  journal.symlink(to: journal)?
  assert lifecycle.read_json(journal) is Err(_)
  fp"{state}/releases".write("not a directory")?
  assert lifecycle.recorded_releases(store) is Err(_)
}

test claim_distinguishes_contention_from_invalid_paths { |ctx|
  let state = test.temp_dir(ctx)?
  let held = lifecycle.claim(state, "one", LABEL)?
  let busy = lifecycle.claim(state, "one", LABEL)
  assert busy is Err(_)
  if let Err(error) = busy {
    assert "still active" in error.message
  }
  lifecycle.unclaim(held, state, "one", true)?
  let invalid = lifecycle.claim_path(state, "one")
  invalid.symlink(to: fp"{state}/absent")?
  let refused = lifecycle.claim(state, "one", LABEL)
  assert refused is Err(_)
  if let Err(error) = refused {
    assert "regular lock file" in error.message
  }
  assert !fp"{state}/absent".exists()?
}

test a_corrupt_target_journal_is_refused_not_replaced { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let desired = interrupted_upgrade(ctx, work)?
    fake_target.put_state_text("/opt/synth/deploy/state/journal.json", "{\"run\": \"run-2\"")?
    let refused = refusal(settle(desired, fresh(ctx)?))
    assert "journal.json on the target is not JSON" in refused, refused
    assert fake_target.state_text("/opt/synth/deploy/state/journal.json")? == "{\"run\": \"run-2\""
  }?
}

test a_fresh_controller_delivers_markers_another_controller_left_pending { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("emit_mode", "down")?
    let first = fake_target.deploy(fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle, work.state, fake_target.markers())?
    assert first.marker == "pending"
    fake_target.update("emit_mode", "ok")?
    let second_fixture = fixture(work, RELEASE2)?
    let second = fake_target.deploy(fake_target.make_plan(RELEASE2, "run-2", second_fixture.descriptor)?, second_fixture.bundle, fresh(ctx)?, fake_target.markers())?
    assert second.marker == "recorded"
    let emitted = [lifecycle.strings(item)[0] for item in lifecycle.items(lifecycle.field(state()?, "emitted"))]
    assert emitted == [lifecycle.marker_id(second.target, "run-1"), lifecycle.marker_id(second.target, "run-2")]
    let on_target = lifecycle.table_of(json.decode(fake_target.state_text("/opt/synth/deploy/state/activations.json")? ?? "")?) ?? {}
    assert [lifecycle.field_text(item, "marker") ?? "" for item in lifecycle.tables(lifecycle.field(on_target, "activations"))] == ["recorded", "recorded"]
  }?
}

test the_target_keeps_each_deployed_artifact_for_a_fresh_controller { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let fetched = lifecycle.fetch_artifact(fake_target.link(), fake_target.host(), "/opt/synth", RELEASE, fp"{work.dir}/fetched")?
    let kept = records.load_descriptor(fp"{fetched}/artifact.json")?
    assert fp"{fetched}/artifact.json".read_bytes()? == Path(found.descriptor.descriptor_path).read_bytes()?
    assert fp"{fetched}/{kept.archive_path}".read_bytes()? == found.bundle.read_bytes()?
    let missing = lifecycle.fetch_artifact(fake_target.link(), fake_target.host(), "/opt/synth", RELEASE2, fp"{work.dir}/missing")
    let refused = match missing {
      Ok(_) => ""
      Err(error) => lifecycle.detail(error)
    }
    assert "no artifact retained" in refused, refused
  }?
}

test a_target_receives_an_artifact_it_does_not_keep_once { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    assert lifecycle.keep_artifact(fake_target.link(), fake_target.host(), "/opt/synth", found.descriptor, found.bundle)?
    assert !lifecycle.keep_artifact(fake_target.link(), fake_target.host(), "/opt/synth", found.descriptor, found.bundle)?
    let fetched = lifecycle.fetch_artifact(fake_target.link(), fake_target.host(), "/opt/synth", RELEASE, fp"{work.dir}/fetched")?
    assert fp"{fetched}/artifact.json".read_bytes()? == Path(found.descriptor.descriptor_path).read_bytes()?
    assert fp"{fetched}/{found.descriptor.archive_path}".read_bytes()? == found.bundle.read_bytes()?
  }?
}

proc prepared_plan(descriptor: records.Descriptor, run_id = "run-1") [fs, error] -> Result[lifecycle.Plan, Error] {
  Ok({...fake_target.make_plan(RELEASE, run_id, descriptor)?, account: records.Account(name: "synth", home: "/var/lib/synth"), secrets: [records.SecretFile(path: "/etc/synth/token.env", owner: "root:synth", mode: "0640")]})
}

test deploy_creates_the_declared_account_and_needs_the_declared_secret { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let missing = deploy(work, prepared_plan(found.descriptor)?, found.bundle)?
    assert missing.result == "failed"
    assert "secret /etc/synth/token.env is missing" in missing.errors[0], missing.errors[0]
    assert current()? == null
    assert [call for call in calls()? if call.starts_with("upload")].is_empty()
    assert fake_target.table(state()?, "configs").is_empty()
    assert fake_target.names(state()?, "accounts") == ["synth"]
    fake_target.put_entry("secret_files", "/etc/synth/token.env", "root:synth 644")?
    let loose = deploy(work, prepared_plan(found.descriptor, run_id: "run-2")?, found.bundle)?
    assert "is root:synth 644, not root:synth 0640" in loose.errors[0], loose.errors[0]
    fake_target.put_entry("secret_files", "/etc/synth/token.env", "root:synth 640")?
    let done = deploy(work, prepared_plan(found.descriptor, run_id: "run-3")?, found.bundle)?
    assert done.result == "deployed", done.errors.join("; ")
    assert lifecycle.prepare(fake_target.link(), fake_target.host(), records.Account(name: "synth", home: "/var/lib/synth"), [], false)?.is_empty()
    assert lifecycle.prepare(fake_target.link(), fake_target.host(), records.Account(name: "other", home: "/var/lib/other"), [], false)? == ["group other is missing", "account other is missing"]
    assert "other" not in fake_target.names(state()?, "accounts")
  }?
}

test a_step_the_target_cannot_record_fails_before_it_mutates { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.refuse_state("journal.json.new", "\"mutating\"", "command exited 1: disk full")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert current()? == null
    assert fake_target.table(state()?, "configs").is_empty()
  }?
}

test interrupted_deploy_is_reverted_by_the_next_run { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = fixture(work, RELEASE2)?
    crash_with(ctx, work, second, "run-2", "rc-update add", content: "PORT=9090\n")?
    assert current()? == RELEASE2
    fake_target.update("lock", "run-2")?
    let third = fixture(work, RELEASE3)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE3, "run-3", third.descriptor)?, third.bundle)?
    assert receipt.result == "deployed", receipt.errors.join("; ")
    assert lifecycle.field_text(receipt_of(work, "run-2")?, "result") == "rolled-back"
    assert current()? == RELEASE3
    assert lock()? == null
  }?
}

test interrupted_rollback_resumes_reverting { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = fixture(work, RELEASE2)?
    fake_target.update("healthy", RELEASE)?
    crash(ctx, work, second, "run-2", f"ln -s releases/{RELEASE} ")?
    assert current()? == RELEASE2
    fake_target.update("lock", "run-2")?
    let first = fixture(work, RELEASE)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-3", first.descriptor)?, first.bundle)?
    assert current()? == RELEASE
    assert receipt.result in ["no-op", "recovered"], receipt.result
    assert lifecycle.field_text(receipt_of(work, "run-2")?, "result") == "rolled-back"
  }?
}

test an_interrupted_explicit_rollback_settles_as_failed { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = deployed(work, RELEASE2, "run-2")?
    crash_with(ctx, work, second, "run-3", "rc-update add", mode: "rollback")?
    assert current()? == RELEASE
    fake_target.update("lock", "run-3")?
    let third = fixture(work, RELEASE3)?
    assert deploy(work, fake_target.make_plan(RELEASE3, "run-4", third.descriptor)?, third.bundle)?.result == "deployed"
    assert lifecycle.field_text(receipt_of(work, "run-3")?, "result") == "failed"
  }?
}

test a_stale_journal_does_not_revert_a_newer_deploy_by_another_controller { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = fixture(work, RELEASE2)?
    crash_with(ctx, work, second, "run-2", "rc-update add", content: "PORT=9090\n")?
    fake_target.update("lock", null)?
    let newest = fixture(work, RELEASE3)?
    let other = fp"{work.dir}/other-controller"
    let newer = fake_target.config(content: "PORT=7070\n")
    let built = fake_target.deploy({...fake_target.make_plan(RELEASE3, "run-3", newest.descriptor)?, config: [newer]}, newest.bundle, other, lifecycle.no_markers())?
    assert built.result == "deployed", built.errors.join("; ")
    assert current()? == RELEASE3
    let fourth = fixture(work, "aaaaaaaaaaaa")?
    let plan4 = {...fake_target.make_plan("aaaaaaaaaaaa", "run-4", fourth.descriptor)?, config: [newer]}
    let start_calls = calls()?.len()
    let receipt = deploy(work, plan4, fourth.bundle)?
    assert receipt.result == "deployed", receipt.errors.join("; ")
    let settled = lifecycle.table_of(json.decode(fp"{other}/tansu_disposable_threadripper.run-2.receipt".read_text()?)?) ?? {}
    assert lifecycle.field_text(settled, "result") == "rolled-back"
    assert !(fp"{work.state}/tansu_disposable_threadripper.run-2.receipt".exists() ?? false)
    assert lifecycle.field_text(lifecycle.journal(lifecycle.new_store(fake_target.link(), work.state, receipt.target))?, "run") == "run-4"
    assert receipt.previous == RELEASE3
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=7070\n"]
    assert !any_contains(since(calls()?, start_calls), f"ln -s releases/{RELEASE} ")
    assert lock()? == null
  }?
}

test a_stale_journal_whose_release_is_still_current_is_reverted { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = fixture(work, RELEASE2)?
    crash(ctx, work, second, "run-2", "rc-update add")?
    fake_target.update("lock", null)?
    let _ = settle(fake_target.desired_of(fake_target.make_plan(RELEASE2, "run-3", second.descriptor)?), work.state)?
    assert lifecycle.field_text(receipt_of(work, "run-2")?, "result") == "rolled-back"
    assert current()? == RELEASE
  }?
}

test interrupted_after_health_is_kept { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = fixture(work, RELEASE2)?
    crash(ctx, work, second, "run-2", "cat /opt/synth/releases/order")?
    fake_target.update("lock", "run-2")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE2, "run-3", second.descriptor)?, second.bundle)?
    assert receipt.result == "no-op", receipt.result
    assert current()? == RELEASE2
  }?
}

test legacy_journal_is_not_reverted { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    work.state.mkdir(parents: true)?
    fp"{work.state}/tansu_disposable_threadripper.json".write(json.encode({run: "old", steps: ["activated"]})?)?
    let _ = deployed(work, RELEASE, "run-1")?
    assert !any_contains(calls()?, "'old'")
  }?
}

proc link_fixture(work: Work, target: Str) [env, fs, time, error] -> Result[fake_target.Fixture, Error] {
  fake_target.update("tree_links", {"current-bin": target})?
  fixture(work, RELEASE, entries: [fake_target.file_entry(), fake_target.link_entry("current-bin", "tansu")])
}

test linked_files_deploy_and_verify { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = link_fixture(work, "tansu")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "deployed", receipt.errors.join("; ")
    let links = lifecycle.table_of(lifecycle.field(fake_target.table(state()?, "release_links"), RELEASE)) ?? {}
    assert json.encode(links)? == json.encode({"current-bin": "tansu"})?
  }?
}

test substituted_link_fails_verification { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = link_fixture(work, "other")?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "failed"
    assert any_contains(receipt.errors, "link current-bin"), receipt.errors.join("; ")
    assert current()? == null
  }?
}

test drifted_service_is_recovered { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    fake_target.update("probe_down", true)?
    let rerun = deploy(work, fake_target.make_plan(RELEASE, "run-2", found.descriptor)?, found.bundle)?
    assert rerun.result == "recovered", rerun.result
    assert rerun.restarted == ["synth"]
  }?
}

test explicit_rollback_restores_the_recorded_config { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = fixture(work, RELEASE2)?
    let plan2 = {...fake_target.make_plan(RELEASE2, "run-2", second.descriptor)?, config: [fake_target.config(content: "PORT=9090\n")]}
    assert deploy(work, plan2, second.bundle)?.result == "deployed"
    let receipt = rollback(work, plan2)?
    assert receipt.result == "rolled-back", receipt.errors.join("; ")
    assert receipt.release == RELEASE
    assert current()? == RELEASE
    assert fake_target.file_text("/etc/synth.env")? == ["0644", "PORT=8080\n"]
  }?
}

test rollback_refuses_a_tampered_release { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = deployed(work, RELEASE2, "run-2")?
    fake_target.save(fake_target.with_release(state()?, RELEASE, [fake_target.file_entry(digest: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc")]))?
    let receipt = rollback(work, fake_target.make_plan(RELEASE2, "run-x", second.descriptor)?, release: RELEASE)?
    assert receipt.result == "failed"
    assert any_contains(receipt.errors, "failed verification"), receipt.errors.join("; ")
    assert current()? == RELEASE2
  }?
}

test rollback_to_an_unrecorded_release_fails_before_contact { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let before = calls()?.len()
    let receipt = rollback(work, fake_target.make_plan(RELEASE, "run-9", found.descriptor)?, release: "ffffffffffff")?
    assert receipt.result == "failed"
    assert "no verified record" in receipt.errors[0], receipt.errors[0]
    assert calls()?.len() == before
  }?
}

test failed_rollback_returns_to_the_running_release { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let _ = deployed(work, RELEASE, "run-1")?
    let second = deployed(work, RELEASE2, "run-2")?
    fake_target.update("healthy", RELEASE2)?
    let receipt = rollback(work, fake_target.make_plan(RELEASE2, "run-x", second.descriptor)?, release: RELEASE)?
    assert receipt.result == "failed"
    assert current()? == RELEASE2
    assert any_contains(receipt.errors, "readiness probe"), receipt.errors.join("; ")
    assert lifecycle.field_text(lifecycle.journal(lifecycle.new_store(fake_target.link(), work.state, receipt.target))?, "result") == "failed"
  }?
}

proc emitted() [env, fs, error] -> Result[List[List[Str]], Error] {
  Ok([lifecycle.strings(item) for item in lifecycle.items(lifecycle.field(state()?, "emitted"))])
}

pure run_of(marker_id: Str) -> Str {
  let parts = marker_id.split(":")
  parts[parts.len() - 1]
}

test a_b_a_records_three_distinct_activations { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let first = fixture(work, RELEASE)?
    let _ = fake_target.deploy(fake_target.make_plan(RELEASE, "run-1", first.descriptor)?, first.bundle, work.state, fake_target.markers())?
    let second = fixture(work, RELEASE2)?
    let plan2 = fake_target.make_plan(RELEASE2, "run-2", second.descriptor)?
    let _ = fake_target.deploy(plan2, second.bundle, work.state, fake_target.markers())?
    let receipt = rollback(work, plan2, run_id: "run-3", markers: fake_target.markers())?
    assert receipt.result == "rolled-back", receipt.errors.join("; ")
    let sent = emitted()?
    assert [[run_of(item[0]), item[1]] for item in sent] == [["run-1", RELEASE], ["run-2", RELEASE2], ["run-3", RELEASE]]
    var ids: List[Str] = []
    for item in sent {
      if item[0] not in ids {
        ids += [item[0]]
      }
    }
    assert ids.len() == 3
    assert "rollback" in sent[2][2], sent[2][2]
  }?
}

pure counts_of(counts: lifecycle.MarkerCounts) -> List[Int] {
  [counts.recorded, counts.pending, counts.rejected]
}

test pending_markers_survive_later_deploys { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    fake_target.update("emit_mode", "down")?
    let first_fixture = fixture(work, RELEASE)?
    let first = fake_target.deploy(fake_target.make_plan(RELEASE, "run-1", first_fixture.descriptor)?, first_fixture.bundle, work.state, fake_target.markers())?
    assert first.result == "deployed"
    assert first.marker == "pending"
    let second_fixture = fixture(work, RELEASE2)?
    let second = fake_target.deploy(fake_target.make_plan(RELEASE2, "run-2", second_fixture.descriptor)?, second_fixture.bundle, work.state, fake_target.markers())?
    assert second.result == "deployed"
    assert second.marker == "pending"
    fake_target.update("emit_mode", "ok")?
    let store = lifecycle.new_store(fake_target.link(), work.state, LABEL)
    assert counts_of(lifecycle.sync_markers(store, fake_target.markers())?) == [2, 0, 0]
    assert [run_of(item[0]) for item in emitted()?] == ["run-1", "run-2"]
    assert counts_of(lifecycle.sync_markers(store, fake_target.markers())?) == [0, 0, 0]
  }?
}

test a_workload_without_a_marker_service_queues_no_marker { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let receipt = deploy(work, fake_target.make_plan(RELEASE, "run-1", found.descriptor)?, found.bundle)?
    assert receipt.result == "deployed"
    assert receipt.marker == null
    let store = lifecycle.new_store(fake_target.link(), work.state, LABEL)
    assert [lifecycle.field_text(item, "marker") ?? "" for item in lifecycle.activations(store)?] == ["none"]
  }?
}

test a_rejected_marker_does_not_hold_later_markers { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    fake_target.update("emit_mode", "down")?
    for pair in [["run-1", RELEASE], ["run-2", RELEASE2]] {
      let found = fixture(work, pair[1])?
      let _ = fake_target.deploy(fake_target.make_plan(pair[1], pair[0], found.descriptor)?, found.bundle, work.state, fake_target.markers())?
    }
    fake_target.update("emit_mode", "reject::run-1")?
    let store = lifecycle.new_store(fake_target.link(), work.state, LABEL)
    assert counts_of(lifecycle.sync_markers(store, fake_target.markers())?) == [1, 0, 1]
    assert [[run_of(item[0]), item[1]] for item in emitted()?] == [["run-2", RELEASE2]]
    let times = lifecycle.items(lifecycle.field(state()?, "emitted_at"))
    assert lifecycle.int_of(times[0]) > 1600000000000
    var markers: Map[Str] = {}
    for item in lifecycle.activations(store)? {
      markers[lifecycle.field_text(item, "id") ?? ""] = lifecycle.field_text(item, "marker") ?? ""
    }
    assert json.encode(markers)? == json.encode({"run-1": "rejected", "run-2": "recorded"})?
    assert counts_of(lifecycle.sync_markers(store, fake_target.markers())?) == [0, 0, 0]
  }?
}

proc release_names() [env, fs, error] -> Result[List[Str], Error] {
  Ok(fake_target.table(state()?, "releases").keys() |> sort() |> collect())
}

test retention_keeps_the_newest_releases { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    var index = 1
    for release in ["bbbbbbbbbbbb", "cccccccccccc", "dddddddddddd", "eeeeeeeeeeee", "ffffffffffff"] {
      let _ = deployed(work, release, f"run-{index}", retain: 3)?
      index += 1
    }
    assert release_names()? == ["dddddddddddd", "eeeeeeeeeeee", "ffffffffffff"]
  }?
}

test retention_leaves_unrecorded_release_directories { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    fake_target.save(fake_target.with_release(state()?, "legacy-install", [fake_target.file_entry()]))?
    var index = 1
    for release in ["bbbbbbbbbbbb", "cccccccccccc", "dddddddddddd", "eeeeeeeeeeee"] {
      let _ = deployed(work, release, f"run-{index}", retain: 2)?
      index += 1
    }
    assert release_names()? == ["dddddddddddd", "eeeeeeeeeeee", "legacy-install"]
    assert fake_target.names(state()?, "order") == ["bbbbbbbbbbbb", "cccccccccccc", "dddddddddddd", "eeeeeeeeeeee"]
  }?
}

test retention_keeps_current_and_previous { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    var index = 1
    for release in [RELEASE, "bbbbbbbbbbbb", "cccccccccccc"] {
      let _ = deployed(work, release, f"run-{index}")?
      index += 1
    }
    assert release_names()? == ["bbbbbbbbbbbb", "cccccccccccc"]
  }?
}

test network_loss_then_retry { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    fake_target.update("blackout", true)?
    let plan = fake_target.make_plan(RELEASE, "run-1", found.descriptor)?
    let receipt = lifecycle.deploy(fake_target.link(), fake_target.host(), plan, found.bundle, work.state, lifecycle.no_markers())?
    assert receipt.result == "failed"
    fake_target.update("blackout", false)?
    let again = deploy(work, {...plan, run: "run-2"}, found.bundle)?
    assert again.result == "deployed", again.errors.join("; ")
  }?
}

const BACKUP = records.Backup(path: "/var/lib/synth/auth.db", export: "export-auth", restore: "import-auth", timeout: 5, settle: "settle-auth", keep: null)

proc desired(descriptor: records.Descriptor, spec: records.Backup? = BACKUP) [fs, error] -> Result[records.Workload, Error] {
  let plan = fake_target.make_plan(RELEASE, "run-x", descriptor)?
  Ok(records.Native({...fake_target.desired_of(plan), backup: spec}))
}

proc observation_of(workload: records.Workload) [env, fs, error] -> Result[backup.Observation, Error] {
  let config = match workload {
    records.Native(native) => native.config
    records.Container(_) => []
  }
  Ok(backup.NativeState(fake_target.observed(config)?))
}

type Backed = {workload: records.Workload, record: backup.BackupRecord}

proc backed_up(work: Work) [env, fs, net, process, time, error] -> Result[Backed, Error] {
  let found = deployed(work, RELEASE, "run-1")?
  let workload = desired(found.descriptor)?
  let record = backup.backup(fake_target.link(), fake_target.host(), workload, work.state, "run-b", observation_of(workload)?)?
  Ok(Backed(workload:, record:))
}

pure backup_failure(result: Result[backup.BackupRecord, lifecycle.LifecycleError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => message_of(error)
  }
}

pure restore_failure(result: Result[Str, lifecycle.LifecycleError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => message_of(error)
  }
}

proc private_paths() [env, fs, error] -> Result[List[Str], Error] {
  Ok(fake_target.names(state()?, "private"))
}

proc blob(where: Str) [env, fs, error] -> Result[Str, Error] {
  Ok(fake_target.decoded(lifecycle.field(fake_target.table(state()?, "blobs"), where)).utf8() ?? "")
}

proc staged_blobs() [env, fs, error] -> Result[List[Str], Error] {
  Ok([where for where in fake_target.table(state()?, "blobs").keys() if ".iac-" in where])
}

pure last_of(items: List[Str], size: Int) -> List[Str] {
  let start = if items.len() > size { items.len() - size } else { 0 }
  since(items, start)
}

test backup_stops_services_and_keeps_a_verified_copy { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let record = backed_up(work)?.record
    assert record.digest == hash.sha256(bytes.from_text("export-bytes")).hex()
    assert record.release == RELEASE
    assert record.path.read_text()? == "export-bytes"
    assert last_of(restarts()?, 2) == ["stop:synth", "start:synth"]
    let privates = private_paths()?
    assert !privates.is_empty()
    for where in privates {
      assert where == "/var/lib/synth/auth.db", where
    }
    let kept = backup.backups(fake_target.link(), work.state, record.target)?
    assert json.encode(kept)? == json.encode([{run: "run-b", digest: record.digest, release: RELEASE}])?
    assert lock()? == null
  }?
}

test backups_past_the_limit_are_dropped_oldest_first { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let workload = desired(found.descriptor, spec: {...BACKUP, keep: 2})?
    var stored: List[backup.BackupRecord] = []
    for content in ["first", "second", "first", "third"] {
      fake_target.update("export_bytes", content)?
      stored += [backup.backup(fake_target.link(), fake_target.host(), workload, work.state, f"run-{stored.len()}", observation_of(workload)?)?]
    }
    let kept = backup.backups(fake_target.link(), work.state, stored[0].target)?
    assert json.encode(kept)? == json.encode([
      {run: "run-2", digest: stored[2].digest, release: RELEASE},
      {run: "run-3", digest: stored[3].digest, release: RELEASE},
    ])?
    assert !stored[1].path.exists()?
    assert stored[2].path.read_text()? == "first"
    assert stored[3].path.read_text()? == "third"
    let broken = desired(found.descriptor, spec: {...BACKUP, keep: 2, export: "export-fails"})?
    let _ = backup_failure(backup.backup(fake_target.link(), fake_target.host(), broken, work.state, "run-4", observation_of(broken)?))
    assert json.encode(backup.backups(fake_target.link(), work.state, stored[0].target)?)? == json.encode(kept)?
    assert stored[2].path.exists()?
    assert stored[3].path.exists()?
  }?
}

test a_cleanup_that_was_cut_off_is_finished_by_the_next_backup { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    var stored: List[backup.BackupRecord] = []
    for content in ["first", "second", "third"] {
      let limit = if content == "third" { 1 } else { null }
      let workload = desired(found.descriptor, spec: {...BACKUP, keep: limit})?
      if content == "third" {
        stored[0].path.remove()?
      }
      fake_target.update("export_bytes", content)?
      stored += [backup.backup(fake_target.link(), fake_target.host(), workload, work.state, f"run-{content}", observation_of(workload)?)?]
    }
    assert !stored[1].path.exists()?
    let kept = backup.backups(fake_target.link(), work.state, stored[0].target)?
    assert json.encode(kept)? == json.encode([{run: "run-third", digest: stored[2].digest, release: RELEASE}])?
  }?
}

test backup_waits_for_a_slow_restart { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    fake_target.update("slow_probes", 3)?
    let workload = desired(found.descriptor)?
    let quick = {...fake_target.link(), probe_retry_ms: 0}
    let record = backup.backup(quick, fake_target.host(), workload, work.state, "run-b", observation_of(workload)?)?
    assert record.release == RELEASE
    assert lifecycle.int_of(lifecycle.field(state()?, "slow_probes")) == 0
  }?
}

proc slow_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  guard let current_state = fake_target.load() else { |error|
    return Err(transport.failed(host.id, error.message))
  }
  var next = current_state
  next["asked"] = lifecycle.items(lifecycle.field(current_state, "asked")) + [timeout]
  let step = if timeout < 7 { timeout } else { 7 }
  next["now_ms"] = lifecycle.int_of(lifecycle.field(current_state, "now_ms")) + step * 1000
  if let Err(error) = fake_target.save(next) {
    return Err(transport.failed(host.id, error.message))
  }
  Err(transport.failed(host.id, "timed out"))
}

test probe_retries_stay_within_the_probe_timeout { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let slow = lifecycle.Link(hosts: {}, run: slow_run, upload: fake_target.upload, download: fake_target.download, clock: fake_target.clock, pause: fake_target.pause, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
    let probe = records.Probe(command: "probe", expect: "ok", timeout: 10, release_field: null)
    let failed = match lifecycle.await_probe(slow, fake_target.host(), probe, RELEASE, "synth") {
      Ok(_) => false
      Err(_) => true
    }
    assert failed
    let after = state()?
    assert [lifecycle.int_of(item) for item in lifecycle.items(lifecycle.field(after, "asked"))] == [10, 1]
    assert lifecycle.int_of(lifecycle.field(after, "now_ms")) <= 10000
  }?
}

proc files_under(directory: Path) [fs, error] -> Result[List[Path], Error] {
  if !(directory.exists() ?? false) {
    return Ok([])
  }
  var found: List[Path] = []
  for entry in fs.walk(directory, gitignore: false, hidden: true)? {
    if entry.kind == "file" {
      found += [entry.path]
    }
  }
  Ok(found)
}

test corrupt_download_keeps_nothing { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    fake_target.update("download_override", fake_target.encoded(bytes.from_text("truncated")))?
    let workload = desired(found.descriptor)?
    let refused = backup_failure(backup.backup(fake_target.link(), fake_target.host(), workload, work.state, "run-b", observation_of(workload)?))
    assert "does not match" in refused, refused
    assert files_under(fp"{work.state}/backups")?.is_empty()
    assert lock()? == null
  }?
}

test backup_refuses_a_changed_observation_before_stopping { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let stale = backup.NativeState(lifecycle.Observed(current: RELEASE2, configs: []))
    let refused = backup_failure(backup.backup(fake_target.link(), fake_target.host(), desired(found.descriptor)?, work.state, "run-b", stale))
    assert "observed state changed" in refused, refused
    assert "stop:synth" not in restarts()?
  }?
}

test restore_uploads_verifies_and_restores { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let backed = backed_up(work)?
    fake_target.save(fake_target.with_blob(state()?, "/var/lib/synth/auth.db", "lost"))?
    let release = backup.restore(fake_target.link(), fake_target.host(), backed.workload, work.state, "run-r", observation_of(backed.workload)?, backed.record.digest)?
    assert release == RELEASE
    assert (fake_target.decoded(lifecycle.field(state()?, "restored")).utf8() ?? "") == "export-bytes"
    assert last_of(restarts()?, 4) == ["stop:synth", "moved", "start:synth", "settled"]
    assert "/var/lib/synth/auth.db" in private_paths()?
    assert staged_blobs()?.is_empty()
  }?
}

proc ticking() [env, fs, process, time, error] -> Result[Int, Error] {
  var current_state = fake_target.load()?
  let now = lifecycle.int_of(lifecycle.field(current_state, "now_ms"))
  current_state["now_ms"] = now + 100
  fake_target.save(current_state)?
  Ok(now)
}

test restore_keeps_the_replaced_state_when_the_probe_fails { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let backed = backed_up(work)?
    fake_target.update("healthy", RELEASE2)?
    let ticking_link = lifecycle.Link(hosts: {}, run: fake_target.run_script, upload: fake_target.upload, download: fake_target.download, clock: ticking, pause: fake_target.pause, probe_retry_ms: 0)
    let refused = restore_failure(backup.restore(ticking_link, fake_target.host(), backed.workload, work.state, "run-r", observation_of(backed.workload)?, backed.record.digest))
    assert "readiness probe" in refused, refused
    assert (fake_target.decoded(lifecycle.field(state()?, "restored")).utf8() ?? "") == "export-bytes"
    assert "settled" not in restarts()?
    assert lock()? == null
  }?
}

test restore_refuses_a_tampered_local_copy_before_contact { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let backed = backed_up(work)?
    backed.record.path.write("tampered")?
    let before = calls()?.len()
    let refused = restore_failure(backup.restore(fake_target.link(), fake_target.host(), backed.workload, work.state, "run-r", observation_of(backed.workload)?, backed.record.digest))
    assert "failed verification" in refused, refused
    assert calls()?.len() == before
  }?
}

test restore_refuses_a_corrupt_upload_before_stopping { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let backed = backed_up(work)?
    fake_target.update("upload_override", fake_target.encoded(bytes.from_text("corrupt")))?
    let stops = count(restarts()?, "stop:synth")
    let refused = restore_failure(backup.restore(fake_target.link(), fake_target.host(), backed.workload, work.state, "run-r", observation_of(backed.workload)?, backed.record.digest))
    assert "does not match its digest" in refused, refused
    assert count(restarts()?, "stop:synth") == stops
    assert blob("/var/lib/synth/auth.db")? == "export-bytes"
    assert staged_blobs()?.is_empty()
    assert lifecycle.field(state()?, "restored") == null
    assert lock()? == null
  }?
}

test a_failed_export_restarts_services_and_reports_the_export { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = deployed(work, RELEASE, "run-1")?
    let workload = desired(found.descriptor, spec: {...BACKUP, export: "export-fails"})?
    let refused = backup_failure(backup.backup(fake_target.link(), fake_target.host(), workload, work.state, "run-b", observation_of(workload)?))
    assert "export failed" in refused, refused
    assert last_of(restarts()?, 2) == ["stop:synth", "start:synth"]
    assert lock()? == null
  }?
}

test no_declared_backup_is_refused { |ctx|
  let work = start(test.temp_dir(ctx)?, [fake_target.file_entry()])?
  env ({IAC_FAKE_TARGET: work.fake.display()}) {
    let found = fixture(work, RELEASE)?
    let empty = backup.NativeState(lifecycle.Observed(current: null, configs: []))
    let refused = backup_failure(backup.backup(fake_target.link(), fake_target.host(), desired(found.descriptor, spec: null)?, work.state, "run-b", empty))
    assert "declares no backup" in refused, refused
    assert calls()?.is_empty()
  }?
}
