use accept
use adapters
use adapters.scope as dispatch
use adapters.stuff
use identity
use inventory
use observe
use options
use plan
use stamp
use transport

const SNAPSHOT = "tests/fixtures/obs/valid.json"
const OBSERVED = "2026-11-30T00:00:00Z"
const D64 = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
const SECOND = 1000000000

pure printed(item: adapters.RenderedFile, digest: Str) -> Str {
  f"{adapters.octal(item.mode)} {item.owner} {item.group}\n{digest}  {item.path}\n"
}

# What the lisa host prints for the edge file named in the script, honest or with a changed digest.
proc answer(script: Str, honest: Bool) [env, fs, error] -> Result[transport.CommandResult, transport.TransportError] {
  let root = fs.cwd() ?? fp"."
  match inventory.load(root) {
    Ok(loaded) => {
      match dispatch.render("edge", root, loaded) {
        Ok(files) => {
          for item in files {
            if item.path in script {
              let digest = if honest { adapters.sha256(item) } else { hash.sha256(bytes.from_text(item.path)).hex() }
              return Ok(transport.CommandResult(stdout: printed(item, digest), stderr: ""))
            }
          }
        }
        Err(_) => {}
      }
    }
    Err(_) => {}
  }
  Err(transport.failed("lisa", "command exited 1: missing"))
}

proc honest(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  answer(script, true)
}

proc drifting(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  answer(script, false)
}

pure container(name: Str, valid: observe.Container) -> observe.Container {
  {...valid, name: name, image: f"example/{name}:1", image_id: "sha256:" + D64, state: "running", started_at: OBSERVED, ports: [], mounts: [], env_names: []}
}

# A snapshot of lisa that holds exactly what the edge ledger lists.
proc snapshots(root: Path, loaded: inventory.Inventory) [env, fs, process, time, error] -> Result[Path] {
  let valid = observe.read(fp"{SNAPSHOT}")?
  let files = dispatch.render("edge", fs.cwd()?, loaded)?
  let made: observe.Snapshot = {
    ...valid,
    host: "lisa",
    observed_at: OBSERVED,
    services: [observe.Service(name:, runlevel: "default", state: "started") for name in ["stuff-caddy", "stuff-dns", "stuff-identity", "stuff-tunnel"]],
    containers: [container(name, valid.containers[0]) for name in ["stuff-dns", "stuff-edge", "stuff-identity", "stuff-tunnel"]],
    files: [observe.FileRecord(path: item.path, sha256: adapters.sha256(item), mode: "0644", owner: item.owner, group: item.group, size: 1) for item in files],
  }
  let directory = fp"{root}/.work/obs"
  let _ = observe.write(root, directory, made)?
  Ok(directory)
}

proc inputs_for(loaded: inventory.Inventory, directory: Path) [fs, time, error] -> Result[identity.Inputs] {
  Ok(
    identity.Inputs(
      loaded:,
      observations: directory,
      revision: "abc123",
      home: fs.cwd()?,
      now: (stamp.parse("2026-11-30T00:00:30Z") ?? 0) * SECOND,
      max_age: identity.MAX_OBSERVATION_AGE_S,
      render: dispatch.render,
    ),
  )
}

proc checked(runner: adapters.Runner, ctx: TestContext) [env, fs, process, time, net, error] -> Result[accept.Report] {
  let loaded = inventory.load(fs.cwd()?)?
  let directory = snapshots(test.temp_dir(ctx)?, loaded)?
  match accept.verify(loaded, "edge", inputs_for(loaded, directory)?, runner, stuff.reach(loaded.hosts)) {
    Ok(found) => Ok(found)
    Err(failure) => {
      fail failure.message
    }
  }
}

test unknown_scope {
  let loaded = inventory.load(fs.cwd()?)?
  let outcome = match accept.verify(loaded, "ghost", inputs_for(loaded, fp".work/obs")?, honest, stuff.reach(loaded.hosts)) {
    Ok(_) => ""
    Err(failure) => failure.message
  }
  assert outcome == "ghost: unknown scope", outcome
}

test clean_scope { |ctx|
  let found = checked(honest, ctx)?
  assert accept.ok(found), found.errors.join(" | ")
  assert found.plan != null
  assert found.files.len() == 3
  let document = accept.to_json(found)
  assert document.get("ok")? == true
  assert document.get("scope")? == "edge"
  let text = accept.render_text(found)
  let lines = text.lines()
  assert lines[0].starts_with("edge: ") and lines[0].ends_with(" resources, 0 changes"), lines[0]
  assert lines[lines.len() - 1] == "edge: 3 files", lines[lines.len() - 1]
  assert lines[1].starts_with("  /etc/init.d/stuff-caddy "), lines[1]
}

test drifting_file { |ctx|
  let found = checked(drifting, ctx)?
  assert !accept.ok(found)
  assert found.errors.len() == 3, found.errors.join(" | ")
  for message in found.errors {
    assert "digest" in message and "expected" in message, message
  }
}

test unreachable_host { |ctx|
  let found = checked(accept_missing, ctx)?
  assert !accept.ok(found)
  assert found.errors.len() == 3
  assert "missing or unreadable (lisa: command exited 1: missing)" in found.errors[0], found.errors[0]
}

proc accept_missing(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  Err(transport.failed(host.id, "command exited 1: missing"))
}

test scope_without_renderer {
  let loaded = inventory.load(fs.cwd()?)?
  let found = accept.verify(loaded, "inventory", inputs_for(loaded, fp".work/obs-missing")?, honest, stuff.reach(loaded.hosts))?
  assert !accept.ok(found)
  assert found.files.is_empty()
  assert found.errors[found.errors.len() - 1] == "inventory: no renderer for this scope", found.errors.join(" | ")
  assert found.plan == null
}

test report_documents {
  let found = accept.Report(scope: "demo", plan: null, files: [], errors: ["demo: broken"])
  assert accept.to_json(found).get("plan")? == null
  assert accept.to_json(found).get("errors")? == ["demo: broken"]
  assert accept.render_text(found) == "demo: 0 files"
  assert !accept.ok(found)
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
      )
    }
  }
}

test usage_and_refusals {
  assert accept.misuse(args_of(["accept", "--scope", "edge", "--check"])) == "only --scope, --obs and --json are valid with accept"
  assert accept.misuse(args_of(["accept", "--scope", "edge", "--out", "x"])) != null
  assert accept.misuse(args_of(["accept", "--scope", "edge", "--state", "x"])) != null
  assert accept.misuse(args_of(["accept", "--scope", "edge", "--obs", "x", "--json"])) == null
  let loaded = inventory.load(fs.cwd()?)?
  let home = fs.cwd()?
  let missing = accept.command(loaded, home, home, "abc123", args_of(["accept"]))
  assert missing.code == 2
  assert missing.err == ["iac: error: accept needs --scope", "Run 'iac -h' for usage."]
  let unknown = accept.command(loaded, home, home, "abc123", args_of(["accept", "--scope", "ghost"]))
  assert unknown.code == 2
  assert unknown.err == ["iac: error: unknown scope 'ghost'"]
  let outside = accept.command(loaded, home, home, "abc123", args_of(["accept", "--scope", "usr", "--obs", "/nonexistent"]))
  assert outside.code == 1
  assert outside.err == ["/nonexistent: out: snapshots must stay under .work/"]
}
