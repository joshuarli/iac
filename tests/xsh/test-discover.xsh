use accept
use adapters
use adapters.discover
use adapters.scope as dispatch
use check
use inventory
use pyjson
use tables
use transport

const LIVE = {
  "/opt/discover-workerd/releases/production-474aa21f680b/worker/worker.config.json": "33384f11bd2d22076b9a86aa2ac5c37560019a1c8bb9dc7880245bf4220c0401",
  "/opt/discover-workerd/releases/preview-49e06adfb352/worker/worker.config.json": "0fff40e6a9535535f29101a09cfaf9f9fe21a0f93d7f57a8d04964ff69e22c6b",
  "/opt/discover-workerd/releases/wine-49e06adfb352/worker/worker.config.json": "16744b847eb32ab79eaa090d55eaa36eba417af2971659e57e11a33785aabd9d",
}
const SECRET_NAMES = ["GATEWAY_SECRET", "OPERATOR_BOOTSTRAP_SHA256", "APPLICATION_EVENTS_TOKEN"]

type Rendered = {loaded: inventory.Inventory, files: List[adapters.RenderedFile]}

proc rendered() [fs, error] -> Result[Rendered] {
  let loaded = inventory.load(fs.cwd()?)?
  Ok({loaded: loaded, files: discover.render(fs.cwd()?, loaded)?})
}

proc contract() [fs, error] -> Result[discover.Contract] {
  Ok(discover.load_contract(fs.cwd()?)?)
}

proc mode_of(found: discover.Contract, name: Str) -> Result[discover.Mode] {
  Ok(found.modes.get(name)?)
}

pure printed(item: adapters.RenderedFile, mode: Str, digest: Str) -> Str {
  f"{mode} {item.owner} {item.group}\n{digest}  {item.path}\n"
}

# The inspect document of a container that matches the mode, with the named parts changed.
pure container_text(mode: discover.Mode, account: Str, host_port: Str, first_source: Str) -> Str {
  let labels = if mode.label == null { {} } else { {"discover.release": mode.label ?? ""} }
  var mounts: List[Any] = []
  var index = 0
  for mount in discover.mounts(mode) {
    let source = if index == 0 { first_source } else { mount.source }
    mounts += [{Source: source, Destination: mount.destination, RW: mount.writable}]
    index += 1
  }
  json.encode({
    Config: {Image: mode.image, User: account, Cmd: discover.command(mode), Labels: labels},
    HostConfig: {RestartPolicy: {Name: mode.restart}, PortBindings: {"8080/tcp": [{HostIp: "127.0.0.1", HostPort: host_port}]}},
    State: {Status: "running"},
    Mounts: mounts,
  }) ?? "null"
}

proc compared(mode: discover.Mode, text: Str) [error] -> Result[List[Str]] {
  Ok(discover.compare_container(mode, tables.tabled(json.decode(text)?)))
}

proc local_host(loaded: inventory.Inventory) [error] -> Result[inventory.Inventory] {
  var hosts = loaded.hosts
  hosts["threadripper"] = {...loaded.hosts.get("threadripper")?, transport: "local", elevate: "none"}
  Ok({...loaded, hosts: hosts})
}

# A contract whose state roots are the given directories and whose interval is an hour.
pure local_contract(found: discover.Contract, base: Path) -> discover.Contract {
  var modes: Map[discover.Mode] = {}
  for name in discover.MODES {
    modes[name] = {...found.modes[name], state: f"{base}/{name}"}
  }
  {...found, interval_ms: 3600000, modes: modes}
}

proc make_schedule(file: Path, interval: Int) [fs, error] -> Result[SqliteDb] {
  file.parent().mkdir(parents: true)?
  let db = sqlite.open(file)?
  let _ = db.query("PRAGMA journal_mode = WAL")?
  let _ = db.query("PRAGMA wal_autocheckpoint = 0")?
  let _ = db.execute("CREATE TABLE snapshot_schedule (id TEXT PRIMARY KEY, interval_ms INTEGER NOT NULL, retention INTEGER NOT NULL)")?
  let _ = db.execute(f"INSERT INTO snapshot_schedule (id, interval_ms, retention) VALUES ('snapshot', {interval}, 7)")?
  Ok(db)
}

proc refuses_drill(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if "docker run" in script or "rm -rf" in script or "docker rm" in script {
    return Err(transport.failed(host.id, "a drill ran during read-only verify"))
  }
  Err(transport.failed(host.id, "command exited 1: unreachable"))
}

test rendered_hashes {
  let found = rendered()?
  assert ([item.host for item in found.files] |> sort()) == ["threadripper", "threadripper", "threadripper"]
  assert ([item.path for item in found.files] |> sort()) == (LIVE.keys() |> sort())
  for item in found.files {
    assert adapters.sha256(item) == LIVE.get(item.path)?, item.path
    assert item.mode == 0o644
    assert item.owner == "root" and item.group == "root"
    assert fp"{item.source}".read_bytes()? == item.content
  }
  assert found.loaded.hosts.get("threadripper")?.managed
}

test contract_identity {
  let found = contract()?
  assert [found.modes.get(name)?.release for name in discover.MODES] == ["474aa21f680b", "49e06adfb352", "49e06adfb352"]
  assert [check.python_str(check.optional(found.modes.get(name)?.descriptor, "name")) for name in discover.MODES] == ["discover", "discover-preview", "discover-wine"]
  var classes: List[Str] = []
  var buckets: List[Str] = []
  var spaces: List[Str] = []
  for name in discover.MODES {
    let descriptor = found.modes.get(name)?.descriptor
    match check.optional(descriptor, "durable_objects") {
      objects is Map[Any] => {
        match check.optional(tables.tabled(objects), "bindings") {
          bindings is List[Any] => classes += [check.python_str(check.optional(tables.tabled(bindings[0]), "class_name"))]
          else => {}
        }
      }
      else => {}
    }
    match check.optional(descriptor, "r2_buckets") {
      items is List[Any] => buckets += [check.python_str(check.optional(tables.tabled(items[0]), "bucket_name"))]
      else => {}
    }
    spaces += [check.python_str(check.optional(tables.tabled(check.optional(descriptor, "vars")), "SPACE_NAME"))]
  }
  assert classes == ["ResearchSpace", "ResearchSpace", "WineSpace"]
  assert buckets == ["discover-artifacts", "discover-preview-artifacts", "discover-wine-artifacts"]
  assert spaces == ["replacement-workerd-production-20261129-current", "replacement-workerd-preview-20261129", "replacement-workerd-wine-20261129"]
  assert [found.modes.get(name)?.port for name in discover.MODES] == [18462, 18461, 18463]
}

test contract_records_no_secret {
  let text = fp"render/discover/contract.json".read_text()?
  for name in SECRET_NAMES {
    assert name not in text, name
  }
}

test snapshot_schedule_recorded {
  let found = contract()?
  assert found.interval_ms == 86400000
  assert found.retention == 7
  assert found.cron == "0 9 * * *"
  for name in ["production", "preview"] {
    let document = tables.tabled(json.decode(fp"{found.modes.get(name)?.render_path}".read_text()?)?)
    assert pyjson.compact(check.optional(document, "triggers"))? == "[{\"schedule\":\"0 9 * * *\",\"type\":\"scheduled\"}]"
  }
  let wine = tables.tabled(json.decode(fp"{found.modes.get("wine")?.render_path}".read_text()?)?)
  assert !check.has(wine, "triggers")
}

test byte_identical {
  let found = rendered()?
  for item in found.files {
    assert accept.judge(item, printed(item, adapters.octal(item.mode), adapters.sha256(item))) == [], item.path
  }
}

test negative_fixture_per_file {
  let found = rendered()?
  for item in found.files {
    let errors = accept.judge(item, printed(item, adapters.octal(item.mode), hash.sha256(bytes.from_text(item.path)).hex()))
    assert errors.len() == 1, errors.join(" | ")
    assert item.path in errors[0]
    assert "digest" in errors[0]
  }
}

test mode_mismatch {
  let found = rendered()?
  var errors: List[Str] = []
  for item in found.files {
    errors += accept.judge(item, printed(item, "600", adapters.sha256(item)))
  }
  assert errors.len() == 3, errors.join(" | ")
  for error in errors {
    assert "mode 600, expected 644" in error
  }
}

test missing_file {
  let found = rendered()?
  let errors = accept.verify_files(found.files, found.loaded.hosts, refuses_drill)
  assert errors.len() == 3
  assert found.files[2].path in errors[2]
  assert "missing or unreadable" in errors[2]
}

test container_contract {
  let found = contract()?
  for name in discover.MODES {
    let mode = mode_of(found, name)?
    assert compared(mode, container_text(mode, mode.user, f"{mode.port}", mode.release_path))? == []
    let wrong_user = compared(mode, container_text(mode, "0:0", f"{mode.port}", mode.release_path))?
    assert wrong_user.len() == 1, wrong_user.join(" | ")
    assert "user" in wrong_user[0]
    let port = compared(mode, container_text(mode, mode.user, "8080", mode.release_path))?
    assert port.len() == 1, port.join(" | ")
    assert "8080/tcp" in port[0]
    let mount = compared(mode, container_text(mode, mode.user, f"{mode.port}", "/opt/discover-workerd/releases/other"))?
    assert mount.len() == 1, mount.join(" | ")
    assert "mount /app" in mount[0]
  }
}

test container_messages {
  let found = contract()?
  let mode = mode_of(found, "wine")?
  let port = compared(mode, container_text(mode, mode.user, "8080", mode.release_path))?
  assert port == [f"{mode.container}: port 8080/tcp [{{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"8080\"}}], expected [{{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"{mode.port}\"}}]"]
  let wrong_user = compared(mode, container_text(mode, "0:0", f"{mode.port}", mode.release_path))?
  assert wrong_user == [f"{mode.container}: user '0:0', expected '{mode.user}'"]
  let mount = compared(mode, container_text(mode, mode.user, f"{mode.port}", "/elsewhere"))?
  assert mount == [f"{mode.container}: mount /app ('/elsewhere', False), expected ('{mode.release_path}', False)"]
}

test descriptor_contract {
  let found = contract()?
  let mode = mode_of(found, "production")?
  let text = json.encode(mode.descriptor)?
  assert discover.compare_descriptor(mode, tables.tabled(json.decode(text)?)) == []
  let space = text.replace("replacement-workerd-production-20261129-current", with: "personal")
  let errors = discover.compare_descriptor(mode, tables.tabled(json.decode(space)?))
  assert errors == [f"{mode.container}: SPACE_NAME 'personal', expected 'replacement-workerd-production-20261129-current'"]
  let bucket = text.replace("\"discover-artifacts\"", with: "\"other\"")
  let moved = discover.compare_descriptor(mode, tables.tabled(json.decode(bucket)?))
  assert moved.len() == 1, moved.join(" | ")
  assert "r2_buckets" in moved[0]
  let extra = text.replace("\"name\":", with: "\"unexpected\":1,\"name\":")
  let added = discover.compare_descriptor(mode, tables.tabled(json.decode(extra)?))
  assert f"{mode.container}: unexpected descriptor field 'unexpected'" in added
}

test contract_rejects_unknown_schema { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/render/discover".mkdir(parents: true)?
  let text = fp"render/discover/contract.json".read_text()?
  assert "\"schema\": 1" in text
  fp"{root}/render/discover/contract.json".write(text.replace("\"schema\": 1", with: "\"schema\": 2"))?
  match discover.load_contract(root) {
    Ok(_) => assert false, "an unknown schema loaded"
    Err(error) => assert error.message == "render/discover/contract.json: schema: unsupported schema 2", error.message
  }
}

test contract_quotes_a_string_schema { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/render/discover".mkdir(parents: true)?
  let text = fp"render/discover/contract.json".read_text()?
  fp"{root}/render/discover/contract.json".write(text.replace("\"schema\": 1", with: "\"schema\": \"1\""))?
  match discover.load_contract(root) {
    Ok(_) => assert false, "a string schema loaded"
    Err(error) => assert error.message == "render/discover/contract.json: schema: unsupported schema '1'", error.message
  }
}

test contract_is_checked { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/render/discover".mkdir(parents: true)?
  let target = fp"{root}/render/discover/contract.json"
  let text = fp"render/discover/contract.json".read_text()?
  let cases = [
    ["{", "render/discover/contract.json: invalid JSON"],
    ["[]", "render/discover/contract.json: document: expected a table"],
    ["{\"schema\": 1, \"extra\": 1}", "render/discover/contract.json: document.extra: unknown key"],
    ["{\"schema\": 1}", "render/discover/contract.json: document.snapshot_schedule: missing required field"],
    [text.replace("\"port\": 18462", with: "\"port\": 70000"), "render/discover/contract.json: modes.production.port: expected a port between 1 and 65535"],
    [text.replace("\"port\": 18462", with: "\"port\": 0"), "render/discover/contract.json: modes.production.port: expected a positive integer"],
    [text.replace("\"release\": \"474aa21f680b\"", with: "\"release\": \"zz\""), "render/discover/contract.json: modes.production.release: expected a 12-hex release"],
  ]
  for pair in cases {
    target.write(pair[0])?
    match discover.load_contract(root) {
      Ok(_) => assert false, pair[1]
      Err(error) => assert error.message.starts_with(pair[1]), error.message
    }
  }
  target.remove()?
  match discover.load_contract(root) {
    Ok(_) => assert false, "a missing contract loaded"
    Err(error) => assert error.message == "render/discover/contract.json: missing"
  }
}

test wal_only_schedule_change_observed { |ctx|
  let base = test.temp_dir(ctx)?
  let found = contract()?
  let loaded = local_host(inventory.load(fs.cwd()?)?)?
  let writer = make_schedule(fp"{base}/production/space/db.sqlite", 86400000)?
  let _ = writer.execute("UPDATE snapshot_schedule SET interval_ms = 3600000 WHERE id = 'snapshot'")?
  assert fp"{base}/production/space/db.sqlite-wal".exists() ?? false
  for name in ["preview", "wine"] {
    let other = make_schedule(fp"{base}/{name}/space/db.sqlite", 3600000)?
    other.close()?
  }
  let errors = discover.schedule(loaded, loaded.hosts.get("threadripper")?, adapters.remote, local_contract(found, base))
  assert errors == [], errors.join(" | ")
  writer.close()?
}

test schedule_drift_and_missing_are_reported { |ctx|
  let base = test.temp_dir(ctx)?
  let found = contract()?
  let loaded = local_host(inventory.load(fs.cwd()?)?)?
  let first = make_schedule(fp"{base}/production/space/db.sqlite", 7200000)?
  first.close()?
  let second = make_schedule(fp"{base}/preview/space/db.sqlite", 3600000)?
  second.close()?
  let errors = discover.schedule(loaded, loaded.hosts.get("threadripper")?, adapters.remote, local_contract(found, base))
  assert errors == ["discover: snapshot schedule [7200000,7] in production, expected [3600000,7]", "discover: snapshot schedule missing for wine"], errors.join(" | ")
}

test unreadable_schedule_reports_failure { |ctx|
  let base = test.temp_dir(ctx)?
  let found = contract()?
  let loaded = local_host(inventory.load(fs.cwd()?)?)?
  for name in discover.MODES {
    let target = fp"{base}/{name}/space/db.sqlite"
    if name == "production" {
      target.parent().mkdir(parents: true)?
      target.write("not a sqlite database")?
    } else {
      let db = make_schedule(target, 3600000)?
      db.close()?
    }
  }
  let errors = discover.schedule(loaded, loaded.hosts.get("threadripper")?, adapters.remote, local_contract(found, base))
  assert !errors.is_empty()
  let joined = errors.join(" ")
  assert "snapshot schedule" in joined
  assert "db.sqlite" in joined
}

test read_only_verify_does_not_drill {
  let loaded = inventory.load(fs.cwd()?)?
  let errors = discover.verify(loaded, refuses_drill)?
  assert errors.len() == 10, errors.join(" | ")
  assert [error for error in errors if "a drill ran" in error] == []
  assert "docker inspect failed" in errors[0]
}

test unknown_scope_boundaries {
  assert dispatch.verifies("discover")
}

proc answers_drill(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if !("docker run -d --name" in script and "trap cleanup EXIT" in script) {
    return Err(transport.failed(host.id, "not a drill script"))
  }
  Ok(transport.CommandResult(stdout: "{\"ok\": true, \"release\": \"000000000000\"}\n", stderr: ""))
}

test drill_script_replaces_one_container_and_cleans_up {
  let mode = mode_of(contract()?, "wine")?
  let script = discover.drill_script(mode, "abcdef123456")?
  assert script.starts_with("set -eu\nname=discover-drill-abcdef123456\ndir=/home/josh/.work/discover-drill-abcdef123456\n")
  assert "trap cleanup EXIT" in script
  assert "\"SPACE_NAME\":\"replacement-workerd-drill-abcdef123456\"" in script
  assert "--label \"iac.discover.drill=abcdef123456\"" in script
  assert "--publish 127.0.0.1::8080" in script
  assert f"--mount type=bind,src={mode.release_path},dst=/app,readonly" in script
  assert f" {mode.image} /app/workerd serve" in script
  assert script.ends_with("printf '%s\\n' \"$body\"\n")
  assert discover.drill_script(mode, "x\"; rm -rf /") is Err(_)
}

test drill_outcome_checks_health_and_release {
  let mode = mode_of(contract()?, "wine")?
  assert discover.drill_outcome(mode, "nope").errors == [f"{mode.container}: replacement drill returned invalid JSON"]
  assert discover.drill_outcome(mode, "[]").errors == [f"{mode.container}: replacement drill is not an object"]
  assert discover.drill_outcome(mode, "{\"ok\": false}").errors == [f"{mode.container}: replacement drill ok False, expected True"]
  let healthy = discover.drill_outcome(mode, f"{{\"ok\": true, \"release\": \"{mode.release}\"}}")
  assert healthy.errors == []
  assert healthy.health != null
}

test drill_reports_transport_failure_and_release_drift {
  let loaded = inventory.load(fs.cwd()?)?
  let mode = mode_of(contract()?, "wine")?
  let refused = discover.drill(loaded, refuses_drill, "abcdef123456")
  assert refused.errors == [f"{mode.container}: replacement drill failed (threadripper: a drill ran during read-only verify)"], refused.errors.join(" | ")
  let drifted = discover.drill(loaded, answers_drill, "abcdef123456")
  assert drifted.errors == [f"{mode.container}: replacement drill release '000000000000', expected '{mode.release}'"], drifted.errors.join(" | ")
  assert discover.drill(loaded, answers_drill, "abcdef123456", mode_name: "nope").errors == ["nope: no such discover mode"]
}
