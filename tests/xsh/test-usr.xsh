use adapters
use adapters.usr
use adapters.scope as dispatch
use check
use inventory
use pyjson

const POLICY = "render/tailscale/policy.json"
const WORKER = "render/tailscale/worker.config.json"

# A copy of the committed policy and worker configuration where the usr tree keeps them.
proc usr_root(ctx: TestContext) [fs, error] -> Result[Path] {
  let root = test.temp_dir(ctx)?
  fp"{root}/tailscale".mkdir(parents: true)?
  fp"{root}/host/workers/setup".mkdir(parents: true)?
  fp"{root}/tailscale/policy.json".write(fp"{POLICY}".read_bytes()?)?
  fp"{root}/host/workers/setup/worker.config.json".write(fp"{WORKER}".read_bytes()?)?
  Ok(root)
}

test render {
  let loaded = inventory.load(fs.cwd()?)?
  let files = dispatch.render("usr", fs.cwd()?, loaded)?
  assert ([item.source for item in files] |> sort()) == [POLICY, WORKER]
  assert ([item.host for item in files] |> sort()) == ["work", "work"]
  for item in files {
    assert adapters.sha256(item) == hash.sha256(fp"{item.source}".read_bytes()?).hex()
  }
}

test host_map {
  let loaded = inventory.load(fs.cwd()?)?
  let policy = json.decode(fp"{POLICY}".read_text()?)?
  let hosts = check.optional(policy.require(Map[Any])?, "hosts")
  assert pyjson.compact(hosts)? == pyjson.compact(inventory.host_map(loaded))?
  let names = inventory.host_map(loaded).keys() |> sort()
  assert "work" in names and "lisa" in names and "threadripper" in names and "m1-max" in names
}

test verify { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  assert usr.verify_in(loaded, usr_root(ctx)?)? == []
}

test verify_mutation { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let root = usr_root(ctx)?
  let policy = fp"{root}/tailscale/policy.json"
  policy.write(policy.read_text()?.replace("\"work\"", with: "\"werk\""))?
  let errors = usr.verify_in(loaded, root)?
  assert errors.len() == 1, errors.join(" | ")
  assert "differs" in errors[0]
}

test verify_host_drift { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  var hosts = loaded.hosts
  hosts["lisa"] = {...loaded.hosts["lisa"], tailnet: "100.0.0.1"}
  let drifted = {...loaded, hosts: hosts}
  let errors = usr.verify_in(drifted, usr_root(ctx)?)?
  assert errors.len() == 1, errors.join(" | ")
  assert "hosts do not match" in errors[0]
}

test verify_missing_files { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let root = test.temp_dir(ctx)?
  let errors = usr.verify_in(loaded, root)?
  assert errors == [f"{root}/tailscale/policy.json: missing", f"{root}/host/workers/setup/worker.config.json: missing"]
}

test configuration_is_checked { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/inventory/shared".mkdir(parents: true)?
  let loaded = inventory.load(fs.cwd()?)?
  let config = fp"{root}/inventory/shared/tailscale.toml"
  let cases = [
    ["schema = 1\n", "inventory/shared/tailscale.toml: expected files, schema, usr_root"],
    ["schema = 2\nusr_root = \"x\"\nfiles = {}\n", "inventory/shared/tailscale.toml: unsupported schema 2"],
    ["schema = 1\nusr_root = \"\"\nfiles = {}\n", "inventory/shared/tailscale.toml: usr_root must be a non-empty string"],
    ["schema = 1\nusr_root = \"x\"\nfiles = {}\n", "inventory/shared/tailscale.toml: files must name policy, usr_policy, usr_worker_config, worker_config"],
    ["schema = 1\nusr_root = \"x\"\n[files]\npolicy = \"\"\nworker_config = \"b\"\nusr_policy = \"c\"\nusr_worker_config = \"d\"\n", "inventory/shared/tailscale.toml: files.policy must be a non-empty string"],
    ["schema = 1\nusr_root = \"x\"\n[files]\npolicy = \"/abs\"\nworker_config = \"b\"\nusr_policy = \"c\"\nusr_worker_config = \"d\"\n", "inventory/shared/tailscale.toml: files.policy must stay inside its root"],
    ["schema = 1\nusr_root = \"x\"\n[files]\npolicy = \"a\"\nworker_config = \"../b\"\nusr_policy = \"c\"\nusr_worker_config = \"d\"\n", "inventory/shared/tailscale.toml: files.worker_config must stay inside its root"],
  ]
  for pair in cases {
    config.write(pair[0])?
    match usr.render(root, loaded) {
      Ok(_) => assert false, pair[0]
      Err(error) => assert error.message == pair[1], error.message
    }
  }
  config.remove()?
  match usr.render(root, loaded) {
    Ok(_) => assert false, "a missing configuration rendered"
    Err(error) => assert error.message == "inventory/shared/tailscale.toml: missing", error.message
  }
}
