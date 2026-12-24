use adapters
use adapters.scope as dispatch
use apply
use check
use identity
use inventory
use lock
use observe
use options
use plan
use planning
use report
use stamp
use tables

const VALID = "tests/fixtures/valid"
const SNAPSHOT = "tests/fixtures/obs/valid.json"
const OBSERVED = "2026-11-30T00:00:00Z"
const REVISION = "abc123"
const SECOND = 1000000000
const CONF = "/etc/alpha.conf"
const D64 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
const E64 = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
const F64 = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
const B64 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const F40 = "ffffffffffffffffffffffffffffffffffffffff"

type Shape = {
  services: List[Str],
  stopped: List[Str],
  image: Str,
  image_id: Str,
  files: List[observe.FileRecord],
  observed_at: Str,
  boot_id: Str,
}

pure shape() -> Shape {
  Shape(
    services: ["sshd", "alpha-agent"],
    stopped: [],
    image: "example/alpha-example:1",
    image_id: "sha256:" + D64,
    files: [],
    observed_at: OBSERVED,
    boot_id: "00000000-0000-0000-0000-000000000000",
  )
}

proc now() [time] -> Int {
  (stamp.parse("2026-11-30T00:00:30Z") ?? 0) * SECOND
}

pure file_record(location: Str, sha256: Str) -> observe.FileRecord {
  observe.FileRecord(path: location, sha256:, mode: "0644", owner: "root", group: "root", size: 1)
}

pure container(name: Str, image: Str, image_id: Str) -> observe.Container {
  observe.Container(
    name:,
    image:,
    image_id:,
    state: "running",
    started_at: OBSERVED,
    user: "",
    ports: [],
    mounts: [],
    env_names: [],
  )
}

pure service(name: Str, stopped: List[Str]) -> observe.Service {
  observe.Service(name:, runlevel: "default", state: if name in stopped { "stopped" } else { "started" })
}

proc snapshot(host: Str, services: List[Str], containers: List[observe.Container], files: List[observe.FileRecord], observed_at: Str, stopped: List[Str], boot_id: Str) [fs, time, error] -> Result[observe.Snapshot] {
  let valid = observe.read(fp"{SNAPSHOT}")?
  let made: observe.Snapshot = {
    ...valid,
    host: host,
    transport: if host == "beta" { "guest_ssh" } else { "ssh" },
    observed_at: observed_at,
    system: {...valid.system, boot_id: boot_id},
    services: [service(name, stopped) for name in services],
    containers: containers,
    files: files,
  }
  Ok(made)
}

proc fixture_root(dir: Path) [fs, error] -> Result[Path] {
  let _ = fs.copy_tree(fp"{VALID}/inventory", fp"{dir}/inventory", parents: true)?
  Ok(dir)
}

proc snapshots(root: Path, setting: Shape) [env, fs, process, time, error] -> Result[Path] {
  let directory = fp"{root}/.work/obs"
  let _ = observe.write(
    root,
    directory,
    snapshot("alpha", setting.services, [container("alpha-example", setting.image, setting.image_id)], setting.files, setting.observed_at, setting.stopped, setting.boot_id)?,
  )?
  let _ = observe.write(root, directory, snapshot("beta", ["sshd"], [], [], setting.observed_at, [], setting.boot_id)?)?
  Ok(directory)
}

proc none(scope: Str, root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  Err(adapters.unrendered(scope))
}

pure conf(content: Str) -> List[adapters.RenderedFile] {
  [adapters.RenderedFile(host: "alpha", path: CONF, source: "render/core/alpha.conf", mode: 0o644, owner: "root", group: "root", content: bytes.from_text(content))]
}

proc one_conf(scope: Str, root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  Ok(conf("listen=127.0.0.1\n"))
}

proc other_conf(scope: Str, root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  Ok(conf("listen=127.0.0.1\n\n"))
}

proc inputs_for(loaded: inventory.Inventory, directory: Path, revision: Str, moment: Int, render: identity.Renderer) [fs, error] -> Result[identity.Inputs] {
  Ok(
    identity.Inputs(
      loaded:,
      observations: directory,
      revision:,
      home: fs.cwd()?,
      now: moment,
      max_age: identity.MAX_OBSERVATION_AGE_S,
      render:,
    ),
  )
}

proc planned(loaded: inventory.Inventory, directory: Path) [fs, time, error] -> Result[plan.Plan] {
  let inputs = inputs_for(loaded, directory, REVISION, now(), none)?
  match plan.build(inputs, "core") {
    Ok(found) => Ok(found)
    Err(failure) => {
      fail failure.message
    }
  }
}

proc is_stale(made: plan.Plan, loaded: inventory.Inventory, directory: Path, revision: Str, moment: Int, render: identity.Renderer) [fs, time, error] -> Result[Bool] {
  Ok(plan.stale(made, inputs_for(loaded, directory, revision, moment, render)?))
}

# What applying a plan refused with, named by its kind and message, or "applied".
proc outcome_of(made: plan.Plan, loaded: inventory.Inventory, directory: Path, state: Path, revision: Str, moment: Int) [env, fs, process, time, error] -> Result[Str] {
  match apply.apply(made, inputs_for(loaded, directory, revision, moment, none)?, state) {
    Ok(_) => Ok("applied")
    Err(apply.ApplyError.Stale {message, ..}) => Ok("stale: " + message)
    Err(apply.ApplyError.NonEmpty {message, ..}) => Ok("non-empty: " + message)
    Err(apply.ApplyError.Refused {message, ..}) => Ok("refused: " + message)
    Err(failure) => Ok("failed: " + failure.message)
  }
}

proc build_message(loaded: inventory.Inventory, scope: Str, directory: Path, moment: Int) [fs, time, error] -> Result[Str] {
  match plan.build(inputs_for(loaded, directory, REVISION, moment, none)?, scope) {
    Ok(_) => Ok("")
    Err(failure) => Ok(failure.message)
  }
}

test empty_plan { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  assert plan.empty(made)
  assert made.resources.len() == 2
  let written = plan.write(root, fp"{root}/.work/plans", made)?
  assert plan.load(written)? == made
  assert !is_stale(made, loaded, directory, REVISION, now(), none)?
}

test identity_covers_each_contract { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  assert made.identity.revision == REVISION
  assert made.identity.renderer == "absent"
  assert made.identity.inventory_sha256.byte_len() == 64
  assert made.identity.artifacts_sha256.byte_len() == 64
  assert made.identity.tools_sha256.byte_len() == 64
  assert made.identity.observed_at == OBSERVED
  assert made.identity.max_age == identity.MAX_OBSERVATION_AGE_S
  assert plan.to_json(made).get("evaluation")? == "offline-snapshot"
}

test missing_resource { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, {...shape(), services: ["sshd"]})?
  let made = planned(loaded, directory)?
  assert made.changes.len() == 1
  assert made.changes[0].detail == "service 'alpha-agent' is not observed", made.changes[0].detail
}

test stopped_service_fails { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, {...shape(), stopped: ["alpha-agent"]})?
  let made = planned(loaded, directory)?
  assert !plan.empty(made)
  assert made.changes[0].detail == "service 'alpha-agent' is stopped", made.changes[0].detail
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome == "non-empty: core: plan has 1 change(s); production apply refuses a non-empty plan", outcome
}

test changed_container_image { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let _ = snapshots(root, {...shape(), image: "example/alpha-example:2"})?
  assert is_stale(made, loaded, directory, REVISION, now(), none)?
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome == "stale: core: plan identity no longer matches the current inputs", outcome
}

test changed_container_image_id { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let _ = snapshots(root, {...shape(), image_id: "sha256:" + E64})?
  assert is_stale(made, loaded, directory, REVISION, now(), none)?
}

test changed_configuration_hash { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let good = hash.sha256(bytes.from_text("listen=127.0.0.1\n")).hex()
  let directory = snapshots(root, {...shape(), files: [file_record(CONF, good)]})?
  let made = match plan.build(inputs_for(loaded, directory, REVISION, now(), one_conf)?, "core") {
    Ok(found) => found
    Err(failure) => {
      fail failure.message
    }
  }
  assert plan.empty(made)
  assert made.identity.renderer == "present"
  let _ = snapshots(root, {...shape(), files: [file_record(CONF, B64)]})?
  assert is_stale(made, loaded, directory, REVISION, now(), one_conf)?
}

test changed_rendered_configuration { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let good = hash.sha256(bytes.from_text("listen=127.0.0.1\n")).hex()
  let directory = snapshots(root, {...shape(), files: [file_record(CONF, good)]})?
  let made = match plan.build(inputs_for(loaded, directory, REVISION, now(), one_conf)?, "core") {
    Ok(found) => found
    Err(failure) => {
      fail failure.message
    }
  }
  assert plan.empty(made)
  assert is_stale(made, loaded, directory, REVISION, now(), other_conf)?
}

test changed_transport { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  var hosts = loaded.hosts
  hosts["alpha"] = {...loaded.hosts.get("alpha")?, ssh: "josh@elsewhere"}
  assert is_stale(made, {...loaded, hosts: hosts}, directory, REVISION, now(), none)?
}

test changed_selected_artifact { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let file = fp"{root}/inventory/artifacts/core.toml"
  file.write(file.read_text()?.replace(E64, with: F64))?
  assert is_stale(made, loaded, directory, REVISION, now(), none)?
}

test unrelated_revision_fails { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  assert is_stale(made, loaded, directory, "def456", now(), none)?
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", "def456", now())?
  assert outcome.starts_with("stale: "), outcome
}

test substituted_plan_revision_fails { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let written = plan.write(root, fp"{root}/.work/plans", made)?
  written.write(written.read_text()?.replace(REVISION, with: F40))?
  let substituted = plan.load(written)?
  let outcome = outcome_of(substituted, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome.starts_with("stale: "), outcome
}

test string_schemas_are_quoted_in_messages { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let written = plan.write(root, fp"{root}/.work/plans", made)?
  let text = written.read_text()?
  assert "\"schema\": 2" in text
  written.write(text.replace("\"schema\": 2", with: "\"schema\": \"2\""))?
  match plan.load(written) {
    Ok(_) => assert false, "a plan with a string schema loads"
    Err(failure) => assert failure.message.ends_with("unsupported schema '2'"), failure.message
  }
  assert (match identity.from_json({schema: "2"}, "plan.json") {
    Ok(_) => ""
    Err(failure) => failure.message
  }) == "plan.json: unsupported identity schema '2'"
}

test plan_revision_must_match_identity { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let written = plan.write(root, fp"{root}/.work/plans", made)?
  let nested = "\"revision\": \"" + REVISION + "\",\n      \"tools_sha256\""
  let altered = "\"revision\": \"" + F40 + "\",\n      \"tools_sha256\""
  let text = written.read_text()?
  assert nested in text
  written.write(text.replace(nested, with: altered))?
  match plan.load(written) {
    Ok(_) => assert false, "a plan whose revision differs from its identity loads"
    Err(failure) => assert failure.message.ends_with("plan scope or revision does not match its identity"), failure.message
  }
}

test expired_observation_fails { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let expired = now() + (identity.MAX_OBSERVATION_AGE_S + 1) * SECOND
  assert is_stale(made, loaded, directory, REVISION, expired, none)?
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", REVISION, expired)?
  assert outcome.starts_with("stale: "), outcome
  let message = build_message(loaded, "core", directory, expired)?
  assert message == "alpha: observation is stale by 331s", message
}

test future_observation_fails {
  let moment = (stamp.parse(OBSERVED) ?? 0) * SECOND
  assert identity.freshness_errors(OBSERVED, moment - 60 * SECOND, 300) == []
  assert identity.freshness_errors(OBSERVED, moment + 300 * SECOND, 300) == []
  assert identity.freshness_errors(OBSERVED, moment - 61 * SECOND, 300) == ["observation is in the future"]
  assert identity.freshness_errors(OBSERVED, moment + 301 * SECOND, 300) == ["observation is stale by 301s"]
  assert identity.freshness_errors("later", moment, 300) == ["observation has no valid observed_at"]
}

test stale_plan { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let _ = snapshots(root, {...shape(), boot_id: "11111111-1111-1111-1111-111111111111"})?
  assert is_stale(made, loaded, directory, REVISION, now(), none)?
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome.starts_with("stale: "), outcome
}

test stale_missing_snapshot { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  fp"{directory}/alpha.json".remove()?
  assert is_stale(made, loaded, directory, REVISION, now(), none)?
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome.starts_with("stale: "), outcome
}

test stale_ledger { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  var resources = loaded.resources
  resources["core/alpha-example"] = {...loaded.resources.get("core/alpha-example")?, state: "draining"}
  assert is_stale(made, {...loaded, resources: resources}, directory, REVISION, now(), none)?
}

test nonempty_refused { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, {...shape(), services: ["sshd"]})?
  let made = planned(loaded, directory)?
  let outcome = outcome_of(made, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome.starts_with("non-empty: "), outcome
}

test scope_isolation { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let crossed = {...made, resources: made.resources + ["other/escape"]}
  let outcome = outcome_of(crossed, loaded, directory, fp"{root}/state", REVISION, now())?
  assert outcome == "refused: core: plan resources do not match the ledger", outcome
}

test nonapplying_scope_refused { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  var scopes = loaded.scopes
  scopes["core"] = {...loaded.scopes.get("core")?, production_apply: false}
  let outcome = outcome_of(made, {...loaded, scopes: scopes}, directory, fp"{root}/state", REVISION, now())?
  assert outcome == "refused: core: scope does not allow production apply", outcome
}

test held_lock_refused { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let state = fp"{root}/state"
  let held = lock.acquire(state, "core")?
  let outcome = outcome_of(made, loaded, directory, state, REVISION, now())?
  lock.release(held)?
  assert outcome == "failed: core: another apply or plan holds this scope's lock", outcome
  assert outcome_of(made, loaded, directory, state, REVISION, now())? == "applied"
}

test receipt { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let directory = snapshots(root, shape())?
  let made = planned(loaded, directory)?
  let receipt = apply.apply(made, inputs_for(loaded, directory, REVISION, now(), none)?, fp"{root}/state")?
  assert receipt.outcome == "no-change"
  assert receipt.identity_digest == identity.digest(made.identity)?
  assert receipt.plan_digest == plan.digest(made)?
  assert receipt.applied_at == "2026-11-30T00:00:30.000000Z", receipt.applied_at
  let names = [entry.name for entry in fs.children(fp"{root}/state/receipts")?]
  assert names == ["20261130T000030000000Z-core.json"], names.join(",")
  let document = json.decode(fp"{root}/state/receipts/{names[0]}".read_text()?)?
  assert field(document, "outcome") == "no-change"
  assert field(document, "identity_digest") == identity.digest(made.identity)?
}

test unknown_scope { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let message = build_message(loaded, "ghost", fp"{root}/.work/obs", now())?
  assert message == "ghost: unknown scope", message
}

pure field(document: Any, key: Str) -> Any {
  check.optional(tables.tabled(document), key)
}

pure count_of(value: Any) -> Int {
  match value {
    items is List[Any] => items.len()
    else => -1
  }
}

proc args_of(arguments: List[Str]) -> options.Args {
  match options.parse(arguments) {
    options.Run(parsed) => parsed
    else => {
      assert false, "expected a command"
      options.Args(
        command: "", target: null, release: null, root: null, json: false, host: [], out: null, obs: null, check: false, verify: false,
        scope: null, plan: null, artifact: null, yes: false, takeover: null, revision: null, tree: null, executable: null, image: null,
        user: null, var: [], secret: [], guest_command: null, state: null,
        profile: null, memory_reserved: null, cpu_lanes: null, disk_free_min: null, dry_run: false,
      )
    }
  }
}

test plan_and_apply_commands { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let _ = snapshots(root, {...shape(), observed_at: stamp.now()?})?
  let home = fs.cwd()?
  let made = planning.plan_command(loaded, root, home, REVISION, args_of(["plan", "--scope", "core", "--json", "--root", root.display()]))
  assert made.code == 0, made.err.join(" ")
  let document = json.decode(made.out[0])?
  assert count_of(field(document, "changes")) == 0
  let location = check.python_str(field(document, "path"))
  let applied = planning.apply_command(loaded, root, home, REVISION, args_of(["apply", "--plan", location, "--state", f"{root}/state", "--json", "--root", root.display()]))
  assert applied.code == 0, applied.err.join(" ")
  assert field(json.decode(applied.out[0])?, "outcome") == "no-change"
}

test usage_rules {
  assert planning.plan_misuse(args_of(["plan", "--scope", "core", "--check"])) == "only --scope, --obs, --out and --json are valid with plan"
  assert planning.plan_misuse(args_of(["plan", "--scope", "core", "--plan", "x"])) != null
  assert planning.plan_misuse(args_of(["plan", "--scope", "core", "--obs", "x", "--out", "y", "--json"])) == null
  assert planning.apply_misuse(args_of(["apply", "--plan", "x", "--scope", "core"])) == "only --plan, --obs, --state and --json are valid with apply"
  assert planning.apply_misuse(args_of(["apply", "--plan", "x", "--out", "y"])) != null
  assert planning.apply_misuse(args_of(["apply", "--plan", "x", "--state", "s", "--obs", "o", "--json"])) == null
  let missing = planning.plan_command(inventory.load(fs.cwd()?)?, fs.cwd()?, fs.cwd()?, REVISION, args_of(["plan"]))
  assert missing.code == 2
  assert missing.err == ["iac: error: plan needs --scope", "Run 'iac -h' for usage."]
  let unplanned = planning.apply_command(inventory.load(fs.cwd()?)?, fs.cwd()?, fs.cwd()?, REVISION, args_of(["apply"]))
  assert unplanned.err == ["iac: error: apply needs --plan", "Run 'iac -h' for usage."]
}

test identity_documents_are_checked {
  let refused = identity.from_json({schema: 2}, "plan.json")
  assert (match refused {
    Ok(_) => ""
    Err(failure) => failure.message
  }) == "plan.json: unsupported identity schema 2"
  let empty = identity.from_json([], "plan.json")
  assert (match empty {
    Ok(_) => ""
    Err(failure) => failure.message
  }) == "plan.json: identity is not an object"
  let parts = identity.from_json({schema: 1}, "plan.json")
  assert (match parts {
    Ok(_) => ""
    Err(failure) => failure.message
  }) == "plan.json: implementation is not an object"
}

test edge_plan_uses_adapter_render { |ctx|
  let root = test.temp_dir(ctx)?
  let source = fs.cwd()?
  let loaded = inventory.load(source)?
  let files = dispatch.render("edge", source, loaded)?
  let records = [file_record(item.path, adapters.sha256(item)) for item in files]
  let directory = fp"{root}/.work/edge"
  let _ = observe.write(
    root,
    directory,
    snapshot(
      "threadripper",
      ["stats-edge", "stuff-dns", "stats-edge-identity", "stuff-tunnel"],
      [container(name, f"example/{name}:1", "sha256:" + D64) for name in ["stuff-dns", "stats-edge", "stats-edge-identity", "stuff-tunnel"]],
      records,
      OBSERVED,
      [],
      "00000000-0000-0000-0000-000000000000",
    )?,
  )?
  let inputs = inputs_for(loaded, directory, REVISION, now(), dispatch.render)?
  let made = match plan.build(inputs, "edge") {
    Ok(found) => found
    Err(failure) => {
      fail failure.message
    }
  }
  assert plan.empty(made), made.changes[0].detail
  assert made.identity.renderer == "present"
  assert !plan.stale(made, inputs)
  assert plan.stale(made, {...inputs, render: other_edge})
}

proc other_edge(scope: Str, root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  let files = dispatch.render(scope, root, loaded)?
  var changed: List[adapters.RenderedFile] = []
  var index = 0
  for item in files {
    changed += [if index == 0 { {...item, content: bytes.from_text("changed\n")} } else { item }]
    index += 1
  }
  Ok(changed)
}
