use fake_target
use inventory
use lifecycle
use records

const RELEASE = "dddddddddddd"
const RELEASE2 = "eeeeeeeeeeee"
const RELEASE3 = "cccccccccccc"
const LABEL = "tansu:disposable@lisa"

type Work = {dir: Path, state: Path, fake: Path}

type Context = {core_dir: Path, file: Path, name: Str, temp_root: Path, xsh_bin: Path}

proc start(dir: Path, entries: List[Map[Any]]) [fs, error] -> Result[Work, Error] {
  let fake = fp"{dir}/target.json"
  fake.write(json.encode(fake_target.blank(entries))?)?
  Ok(Work(dir:, state: fp"{dir}/state", fake:))
}

proc fixture(work: Work, release: Str, entries: List[Map[Any]] = [fake_target.file_entry()]) [fs, time, error] -> Result[fake_target.Fixture, Error] {
  fake_target.fixture(fp"{work.dir}/fixtures/{release}.{lifecycle.token(4)?}", release, entries)
}

proc deploy(work: Work, plan: lifecycle.Plan, bundle: Path) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, Error] {
  fake_target.deploy(plan, bundle, work.state, lifecycle.no_markers())
}

proc deployed(work: Work, release: Str, run_id: Str, restart: records.Restart? = null, restart_on_release = true) [env, fs, net, process, time, error] -> Result[fake_target.Fixture, Error] {
  let found = fixture(work, release)?
  let receipt = deploy(work, fake_target.make_plan(release, run_id, found.descriptor, restart:, restart_on_release:)?, found.bundle)?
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
  timed("set -eu\nsite-restart ", false)
}

pure timeouts_of(entries: List[Map[Any]]) -> List[Int] {
  [lifecycle.int_of(lifecycle.field(entry, "timeout")) for entry in entries]
}

proc receipt_of(work: Work, run_id: Str) [fs, error] -> Result[Map[Any], Error] {
  let decoded = json.decode(fp"{work.state}/tansu_disposable_lisa.{run_id}.receipt".read_text()?)?
  Ok(lifecycle.table_of(decoded) ?? {})
}

proc crash(ctx: Context, work: Work, found: fake_target.Fixture, run_id: Str, needle: Str, restart = "") [env, fs, error] -> Result[Unit, Error] {
  fake_target.update("crash_on", needle)?
  let source = "use fake_target\n\nproc main(...argv: List[Str]) [env, fs, net, process, time, error] {\n  fake_target.crash_deploy(argv)?\n}\n"
  let support = fp"{fs.cwd()?}/tests/support"
  let search = f"{support}:{env.get("PATH") ?? ""}"
  env ({PATH: search}) {
    test.expect(ctx, source, fake_target.CRASHED, args: [work.state.display(), Path(found.descriptor.descriptor_path).parent().display(), run_id, restart], env: {IAC_FAKE_TARGET: work.fake.display(), PATH: search})?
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
    let other = records.resolve_target("stats", "disposable", "lisa", true, inv)?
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
    assert lifecycle.strings(emitted[0]) == ["disposable:lisa:run-1", RELEASE]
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
