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

# What a host reports for the files a batch script checks.
enum Reply { Matching, Changed, FirstAbsent }

# The batch output for the edge files named in the script: one block per file, as the script prints it. It answers only a script that checks every edge file in one session.
proc answer(script: Str, reply: Reply, expected: Int) [env, fs, error] -> Result[transport.CommandResult, transport.TransportError] {
  let root = fs.cwd() ?? fp"."
  match inventory.load(root) {
    Ok(loaded) => {
      match dispatch.render("edge", root, loaded) {
        Ok(files) => {
          let asked = [item for item in files if f"check {transport.quote(item.path)}\n" in script]
          if asked.len() == expected and expected > 0 {
            var out = ""
            for item in asked {
              let gone = reply == FirstAbsent and item.path == asked[0].path
              let digest = if reply == Changed { hash.sha256(bytes.from_text(item.path)).hex() } else { adapters.sha256(item) }
              if gone {
                out += f"@bad {item.path}\nstat: can't stat '{item.path}': No such file or directory\n"
              } else {
                out += f"@ok {item.path}\n{adapters.octal(item.mode)} {item.owner} {item.group}\n{digest}  {item.path}\n"
              }
            }
            return Ok(transport.CommandResult(stdout: out, stderr: ""))
          }
        }
        Err(_) => {}
      }
    }
    Err(_) => {}
  }
  Err(transport.failed("threadripper", "command exited 1: not one session for the expected files"))
}

proc honest(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  answer(script, Matching, 3)
}

proc drifting(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  answer(script, Changed, 3)
}

proc first_missing(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  answer(script, FirstAbsent, 3)
}

proc honest_for_two(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  answer(script, Matching, 2)
}

pure container(name: Str, valid: observe.Container) -> observe.Container {
  {...valid, name: name, image: f"example/{name}:1", image_id: "sha256:" + D64, state: "running", started_at: OBSERVED, ports: [], mounts: [], env_names: []}
}

# What a snapshot holds of the edge files: what was rendered, a changed digest, or nothing.
enum Held { Rendered, Drifted, FirstOnly, Nothing }

pure listed(item: adapters.RenderedFile, files: List[adapters.RenderedFile], held: Held) -> Bool {
  match held {
    Nothing => false
    FirstOnly => item.path == files[0].path
    else => true
  }
}

pure recorded(item: adapters.RenderedFile, held: Held) -> observe.FileRecord {
  let digest = if held == Drifted { hash.sha256(bytes.from_text(item.path)).hex() } else { adapters.sha256(item) }
  observe.FileRecord(path: item.path, sha256: digest, mode: "0" + adapters.octal(item.mode), owner: item.owner, group: item.group, size: 1)
}

# A snapshot of threadripper that holds exactly what the edge ledger lists.
proc snapshots(root: Path, loaded: inventory.Inventory, held: Held, taken: Str = OBSERVED) [env, fs, process, time, error] -> Result[Path] {
  let valid = observe.read(fp"{SNAPSHOT}")?
  let files = dispatch.render("edge", fs.cwd()?, loaded)?
  let made: observe.Snapshot = {
    ...valid,
    host: "threadripper",
    observed_at: taken,
    services: [observe.Service(name:, runlevel: "default", state: "started") for name in ["stats-edge", "stuff-dns", "stats-edge-identity", "stuff-tunnel"]],
    containers: [container(name, valid.containers[0]) for name in ["stuff-dns", "stats-edge", "stats-edge-identity", "stuff-tunnel"]],
    files: [recorded(item, held) for item in files if listed(item, files, held)],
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

proc checked(runner: adapters.Runner, held: Held, ctx: TestContext) [env, fs, process, time, net, error] -> Result[accept.Report] {
  let loaded = inventory.load(fs.cwd()?)?
  let directory = snapshots(test.temp_dir(ctx)?, loaded, held)?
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
  let found = checked(accept_missing, Rendered, ctx)?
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
  assert lines[1].starts_with("  /etc/init.d/stats-edge "), lines[1]
}

test snapshot_holds_every_file_so_no_session_opens { |ctx|
  let found = checked(drifting, Rendered, ctx)?
  assert accept.ok(found), found.errors.join(" | ")
}

test drifting_file_in_the_snapshot { |ctx|
  let found = checked(honest, Drifted, ctx)?
  assert !accept.ok(found)
  assert found.errors.len() == 3, found.errors.join(" | ")
  for message in found.errors {
    assert "digest" in message and "expected" in message, message
  }
}

test files_the_snapshot_lacks_are_read_in_one_session { |ctx|
  let clean = checked(honest, Nothing, ctx)?
  assert accept.ok(clean), clean.errors.join(" | ")
  let found = checked(drifting, Nothing, ctx)?
  assert !accept.ok(found)
  assert found.errors.len() == 3, found.errors.join(" | ")
  for message in found.errors {
    assert "digest" in message and "expected" in message, message
  }
}

test only_the_files_the_snapshot_lacks_are_read_live { |ctx|
  let found = checked(honest_for_two, FirstOnly, ctx)?
  assert accept.ok(found), found.errors.join(" | ")
}

test missing_file_among_live_reads { |ctx|
  let found = checked(first_missing, Nothing, ctx)?
  assert found.errors.len() == 1, found.errors.join(" | ")
  assert found.errors[0].starts_with("/etc/init.d/stats-edge: missing or unreadable (threadripper: command exited 1: stat: can't stat"), found.errors[0]
}

test stale_snapshot_is_read_live { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let directory = snapshots(test.temp_dir(ctx)?, loaded, Drifted, "2026-11-29T00:00:00Z")?
  let found = accept.verify(loaded, "edge", inputs_for(loaded, directory)?, honest, stuff.reach(loaded.hosts))?
  for message in found.errors {
    assert "digest" not in message, message
  }
}

test the_batch_script_runs_on_a_real_shell { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let local: inventory.Host = {...loaded.hosts.get("threadripper")?, transport: "local", ssh: null, elevate: "none"}
  var hosts = loaded.hosts
  hosts["threadripper"] = local
  let dir = test.temp_dir(ctx)?
  let kept = f"{dir}/it's kept"
  let ids = transport.command(hosts, local, f"printf 'x' > {transport.quote(kept)} && chmod 640 {transport.quote(kept)} && echo $(id -un) $(id -gn)")?
  let names = ids.stdout.fields()
  let item = adapters.RenderedFile(host: "threadripper", path: kept, source: "units/stats/stats-edge.openrc", mode: 0o640, owner: names[0], group: names[1], content: bytes.from_text("x"))
  let changed = {...item, content: bytes.from_text("y")}
  let absent = {...item, path: f"{dir}/absent"}
  let errors = accept.verify_files([item, changed, absent], hosts, adapters.remote)
  assert errors.len() == 2, errors.join(" | ")
  assert errors[0].starts_with(f"{kept}: digest "), errors[0]
  assert errors[1].starts_with(f"{dir}/absent: missing or unreadable (threadripper: command exited 1: "), errors[1]
  assert "No such file" in errors[1] or "can't stat" in errors[1], errors[1]
}

test unreachable_host { |ctx|
  let found = checked(accept_missing, Nothing, ctx)?
  assert !accept.ok(found)
  assert found.errors.len() == 3
  assert "missing or unreadable (threadripper: command exited 1: missing)" in found.errors[0], found.errors[0]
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
        profile: null, memory_reserved: null, cpu_lanes: null, disk_free_min: null, dry_run: false,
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
