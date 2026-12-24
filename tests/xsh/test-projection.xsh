use check
use inventory
use options
use ownership
use projection
use tables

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

proc committed() [fs, error] -> Result[Map[Any]] {
  let loaded = inventory.load(fs.cwd()?)?
  let owned = ownership.load(fs.cwd()?, loaded)?
  match projection.build(loaded, "usr", owned) {
    Ok(found) => Ok(found)
    Err(failure) => {
      fail failure.message
    }
  }
}

pure at(document: Any, key: Str) -> Any {
  check.optional(tables.tabled(document), key)
}

test usr_projection {
  let found = committed()?
  assert at(found, "schema") == 1
  assert at(found, "kind") == "usr-projection"
  assert at(at(found, "scope"), "id") == "usr"
  assert at(at(found, "ownership"), "id") == "usr"
  assert at(at(found, "ownership"), "state") == "delegated"
  assert tables.tabled(at(found, "hosts")).len() >= 4
  var paths: List[Str] = []
  match at(found, "files") {
    items is List[Any] => {
      for item in items {
        paths += [check.python_str(at(item, "path"))]
        let table = tables.tabled(item)
        assert (table.keys() |> sort()) == ["group", "host", "mode", "owner", "path", "sha256", "source"]
        assert rx"^[0-9a-f]{64}$".matches(check.python_str(at(item, "sha256")))
        assert rx"^[0-7]{4}$".matches(check.python_str(at(item, "mode")))
      }
    }
    else => assert false, "files is not a list"
  }
  assert (paths |> sort()) == ["/usr/tailscale/policy.json", "/usr/tools/sync/hosts.json"]
}

test projection_is_deterministic {
  let first = projection.render_json(committed()?)?
  let second = projection.render_json(committed()?)?
  assert first == second
  assert "timestamp" not in first
  assert "revision" not in first
  assert first.ends_with("}\n")
}

test projection_refuses_other_scopes {
  let loaded = inventory.load(fs.cwd()?)?
  let owned = ownership.load(fs.cwd()?, loaded)?
  for scope in ["edge", "discover"] {
    match projection.build(loaded, scope, owned) {
      Ok(_) => assert false, f"{scope} has a projection"
      Err(failure) => assert failure.message == "project supports only the usr scope", failure.message
    }
  }
}

test projection_write { |ctx|
  let target = fp"{test.temp_dir(ctx)?}/nested/usr.json"
  let found = committed()?
  let written = projection.write(target, found)?
  let text = written.read_text()?
  assert text == projection.render_json(found)?
  assert written.metadata()?.mode % 512 == 0o600
}

test project_command { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let owned = ownership.load(fs.cwd()?, loaded)?
  let printed = projection.command(loaded, fs.cwd()?, args_of(["project", "--scope", "usr", "--json"]), owned)
  assert printed.code == 0
  let document = json.decode(printed.out[0])?
  assert at(document, "kind") == "usr-projection"
  assert at(at(document, "ownership"), "id") == "usr"
  let target = fp"{test.temp_dir(ctx)?}/usr.json"
  let written = projection.command(loaded, fs.cwd()?, args_of(["project", "--scope", "usr", "--out", target.display(), "--json"]), owned)
  assert written.code == 0
  assert at(json.decode(target.read_text()?)?, "schema") == 1
  let summary = projection.command(loaded, fs.cwd()?, args_of(["project", "--scope", "usr", "--out", target.display()]), owned)
  assert summary.out == [f"usr: projection schema 1 with 2 files; wrote {target.display()}"], summary.out.join("|")
}

test project_command_refuses_other_scope {
  let loaded = inventory.load(fs.cwd()?)?
  let owned = ownership.load(fs.cwd()?, loaded)?
  let refused = projection.command(loaded, fs.cwd()?, args_of(["project", "--scope", "edge", "--json"]), owned)
  assert refused.code == 2
  assert refused.err == ["iac: error: project supports only the usr scope, not 'edge'", "Run 'iac -h' for usage."]
  let missing = projection.command(loaded, fs.cwd()?, args_of(["project"]), owned)
  assert missing.err == ["iac: error: project needs --scope usr", "Run 'iac -h' for usage."]
}

test usage_rules {
  assert projection.misuse(args_of(["project", "--scope", "usr", "--check"])) == "only --scope, --out and --json are valid with project"
  assert projection.misuse(args_of(["project", "--scope", "usr", "--obs", "x"])) != null
  assert projection.misuse(args_of(["project", "--scope", "usr", "--out", "x", "--json"])) == null
}
