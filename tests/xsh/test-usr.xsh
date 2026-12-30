use adapters
use adapters.usr
use adapters.scope as dispatch
use check
use inventory
use pyjson

const POLICY = "render/tailscale/policy.json"
const HOSTS = "tools/sync/hosts.json"

# The host registry as iac renders it for usr.
proc rendered_hosts() [fs, error] -> Result[Bytes] {
  let files = dispatch.render("usr", fs.cwd()?, inventory.load(fs.cwd()?)?)?
  let found = [item.content for item in files if item.path == f"/usr/{HOSTS}"]
  assert found.len() == 1
  Ok(found[0])
}

# A copy of the committed policy and rendered host registry where the usr tree keeps them.
proc usr_root(ctx: TestContext) [fs, error] -> Result[Path] {
  let root = test.temp_dir(ctx)?
  fp"{root}/tailscale".mkdir(parents: true)?
  fp"{root}/tools/sync".mkdir(parents: true)?
  fp"{root}/{HOSTS}".write(rendered_hosts()?)?
  fp"{root}/tailscale/policy.json".write(fp"{POLICY}".read_bytes()?)?
  Ok(root)
}

test render {
  let loaded = inventory.load(fs.cwd()?)?
  let files = dispatch.render("usr", fs.cwd()?, loaded)?
  assert ([item.source for item in files] |> sort()) == ["inventory/hosts.toml", POLICY]
  assert ([item.host for item in files] |> sort()) == ["sentry", "sentry"]
  for item in files {
    continue when item.source == "inventory/hosts.toml"
    assert adapters.sha256(item) == hash.sha256(fp"{item.source}".read_bytes()?).hex()
  }
}

test host_map {
  let loaded = inventory.load(fs.cwd()?)?
  let policy = json.decode(fp"{POLICY}".read_text()?)?
  let hosts = check.optional(policy.require(Map[Any])?, "hosts")
  assert pyjson.compact(hosts)? == pyjson.compact(inventory.host_map(loaded))?
  let names = inventory.host_map(loaded).keys() |> sort()
  assert "sentry" in names and "lisa" in names and "threadripper" in names and "m1-max" in names
}

test verify { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  assert usr.verify_in(loaded, usr_root(ctx)?)? == []
}

test verify_mutation { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let root = usr_root(ctx)?
  let policy = fp"{root}/tailscale/policy.json"
  policy.write(policy.read_text()?.replace("\"sentry\"", with: "\"sentri\""))?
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
  assert errors.len() == 2, errors.join(" | ")
  assert "hosts.json: differs from inventory/hosts.toml" in errors[0]
  assert "hosts do not match" in errors[1]
}

test verify_missing_files { |ctx|
  let loaded = inventory.load(fs.cwd()?)?
  let root = test.temp_dir(ctx)?
  let errors = usr.verify_in(loaded, root)?
  assert errors == [f"{root}/tailscale/policy.json: missing", f"{root}/{HOSTS}: missing"]
}

test hosts_say_what_usr_keeps_current {
  let document = json.decode(rendered_hosts()?.utf8()?)?.require(Map[Any])?
  assert check.optional(document, "schema") == 1
  let hosts = check.optional(document, "hosts").require(List[inventory.Standing])?
  let current = [host.name for host in hosts if "checkouts" in host.reconcile]
  assert current == ["sentry", "threadripper"], current.join(" ")
  let lisa = [host for host in hosts if host.name == "lisa"][0]
  assert lisa.retiring and lisa.reconcile.is_empty()
  let m1 = [host for host in hosts if host.name == "m1-max"][0]
  assert m1.retiring and m1.reconcile.is_empty()
  let boxes = [host for host in hosts if host.name == "boxes"][0]
  assert boxes.tailnet == "100.109.32.84" and boxes.reconcile.is_empty()
}

test hosts_carry_their_admission_limits {
  let document = json.decode(rendered_hosts()?.utf8()?)?.require(Map[Any])?
  let hosts = check.optional(document, "hosts").require(List[inventory.Standing])?
  let limited = [f"{host.name} {host.memory_reserved ?? ""} {host.cpu_lanes ?? 0}" for host in hosts if host.memory_reserved != null or host.cpu_lanes != null]
  assert limited == ["boxes 448M 1"], limited.join(", ")
  let floors = [f"{host.name} {host.disk_free_min ?? ""}" for host in hosts if host.disk_free_min != null]
  assert floors == ["threadripper 100G"], floors.join(", ")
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
    ["schema = 1\nusr_root = \"x\"\nfiles = {}\n", "inventory/shared/tailscale.toml: files must name policy, usr_hosts, usr_policy"],
    ["schema = 1\nusr_root = \"x\"\n[files]\npolicy = \"\"\nusr_policy = \"c\"\nusr_hosts = \"e\"\n", "inventory/shared/tailscale.toml: files.policy must be a non-empty string"],
    ["schema = 1\nusr_root = \"x\"\n[files]\npolicy = \"/abs\"\nusr_policy = \"c\"\nusr_hosts = \"e\"\n", "inventory/shared/tailscale.toml: files.policy must stay inside its root"],
    ["schema = 1\nusr_root = \"x\"\n[files]\npolicy = \"a\"\nusr_policy = \"../c\"\nusr_hosts = \"e\"\n", "inventory/shared/tailscale.toml: files.usr_policy must stay inside its root"],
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
