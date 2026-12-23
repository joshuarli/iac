use check
use inventory

const VALID = "tests/fixtures/valid"

proc mutate(dir: Path, file: Str, old: Str, new: Str) [fs, error] -> Result[Path] {
  let directory = fp"{dir}/inventory"
  directory.mkdir(parents: true)?
  for name in ["hosts.toml", "scopes.toml"] {
    fp"{directory}/{name}".write(fp"{VALID}/inventory/{name}".read_text()?)?
  }
  let target = fp"{directory}/{file}"
  let text = target.read_text()?
  assert old in text, f"fixture lacks {old}"
  let at = text.find(old) ?? 0
  let replaced = text.byte_slice(0, length: at) + new + text.byte_slice(at + old.byte_len(), length: text.byte_len() - at - old.byte_len())
  target.write(replaced)?
  Ok(dir)
}

proc refusal(root: Path) [fs, error] -> Result[Str] {
  match inventory.load(root) {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message)
  }
}

test committed_inventory {
  let loaded = inventory.load(fs.cwd()?)?
  assert loaded.hosts.keys() == ["boxes", "lisa", "m1-max", "sentry", "stats-recovery-vm", "stuff-primary", "threadripper"]
  assert loaded.scopes.keys() == ["discover", "edge", "inventory", "stats", "stuff", "usr"]
  let vm = loaded.hosts.get("stats-recovery-vm")?
  assert vm.placement == "threadripper"
  assert vm.runner == "threadripper"
  assert vm.jump == null
  assert !loaded.scopes.get("usr")?.production_apply
}

test valid_fixture {
  let loaded = inventory.load(fp"{VALID}")?
  assert loaded.hosts.keys() == ["alpha", "beta"]
  assert loaded.scopes.keys() == ["core"]
  assert loaded.hosts.get("beta")?.placement == "alpha"
}

test guest_runner_on_placement_can_omit_jump { |ctx|
  let root = mutate(test.temp_dir(ctx)?, "hosts.toml", "jump = \"alpha\"\n", "")?
  let guest = inventory.load(root)?.hosts.get("beta")?
  assert guest.jump == null
  assert guest.runner == guest.placement
}

test docker_host_loads_a_container { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/inventory".mkdir()?
  fp"{root}/inventory/hosts.toml".write("schema = 1\n\n[hosts.work]\nlifecycle = \"static\"\nkind = \"external\"\nmanaged = true\ntransport = \"docker\"\ncontainer = \"alpha-work\"\ninit = \"openrc\"\nelevate = \"none\"\nprovisioner = { profile = \"server\", revision = \"2137ac89ba0a3c4478c0b3c20f03c809185e8fd5\" }\n")?
  fp"{root}/inventory/scopes.toml".write("schema = 1\n\n[scopes.core]\nkind = \"deployment\"\ndescription = \"Fixture scope\"\nhosts = [\"work\"]\nproduction_apply = true\n")?
  let host = inventory.load(root)?.hosts.get("work")?
  assert host.container == "alpha-work"
  assert inventory.transport_detail(host) == "docker alpha-work"
  let without = fp"{root}/inventory/hosts.toml".read_text()?.replace("container = \"alpha-work\"\n", with: "")
  fp"{root}/inventory/hosts.toml".write(without)?
  assert "hosts.work.container" in refusal(root)?
}

test cloud_machine_names_its_declaration_instead_of_a_host { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/inventory/cloud".mkdir(parents: true)?
  let hosts = "schema = 1\n\n[hosts.small]\nlifecycle = \"static\"\nkind = \"vm\"\nmanaged = true\ntransport = \"ssh\"\nssh = \"josh@small\"\ninit = \"openrc\"\nelevate = \"doas\"\ntailnet = \"100.64.0.9\"\ncloud = \"small\"\nprovisioner = { profile = \"control-plane\", revision = \"2137ac89ba0a3c4478c0b3c20f03c809185e8fd5\" }\n"
  let file = fp"{root}/inventory/hosts.toml"
  file.write(hosts)?
  fp"{root}/inventory/scopes.toml".write("schema = 1\n\n[scopes.core]\nkind = \"inventory\"\ndescription = \"Fixture scope\"\nhosts = [\"small\"]\nproduction_apply = false\n")?
  assert "hosts.small.cloud: there is no inventory/cloud/small.toml" in refusal(root)?
  fp"{root}/inventory/cloud/small.toml".write("project = \"p\"\n")?
  let host = inventory.load(root)?.hosts.get("small")?
  assert host.cloud == "small" and host.placement == null
  for item in [
    {old: "cloud = \"small\"\n", new: "", message: "need a placement host or a cloud declaration"},
    {old: "cloud = \"small\"\n", new: "cloud = \"../small\"\n", message: "without .toml"},
    {old: "cloud = \"small\"\n", new: "cloud = \"small\"\nplacement = \"small\"\n", message: "not both"},
    {old: "kind = \"vm\"", new: "kind = \"host\"", message: "only virtual machines"},
  ] {
    file.write(hosts.replace(item.old, with: item.new))?
    assert item.message in refusal(root)?, refusal(root)?
  }
}

test local_host_runs_a_guest { |ctx|
  let root = mutate(test.temp_dir(ctx)?, "hosts.toml", "transport = \"ssh\"\nssh = \"josh@alpha\"\n", "transport = \"local\"\n")?
  let loaded = inventory.load(root)?
  assert loaded.hosts.get("alpha")?.transport == "local" and loaded.hosts.get("alpha")?.ssh == null
  assert inventory.transport_detail(loaded.hosts.get("alpha")?) == "local"
  assert loaded.hosts.get("beta")?.runner == "alpha"
}

test local_host_refuses_an_ssh_target { |ctx|
  let root = mutate(test.temp_dir(ctx)?, "hosts.toml", "transport = \"ssh\"\n", "transport = \"local\"\n")?
  assert refusal(root)?.starts_with("inventory/hosts.toml: hosts.alpha.ssh: not valid for transport 'local'")
}

test runner_must_use_ssh_or_the_local_shell { |ctx|
  let root = mutate(test.temp_dir(ctx)?, "hosts.toml", "transport = \"ssh\"\nssh = \"josh@alpha\"\n", "transport = \"ssh_config\"\nssh_config = \"~/.ssh/config\"\nssh_host = \"alpha\"\n")?
  assert refusal(root)?.starts_with("inventory/hosts.toml: hosts.beta.runner: runner must use direct ssh or the local shell")
}

test container_key_is_refused_on_ssh { |ctx|
  let root = mutate(test.temp_dir(ctx)?, "hosts.toml", "ssh = \"josh@alpha\"\n", "ssh = \"josh@alpha\"\ncontainer = \"alpha-work\"\n")?
  assert "not valid for transport" in refusal(root)?
}

test invalid_cases { |ctx|
  let cases = [
    ["hosts.toml", "schema = 1", "schema = 2", "inventory/hosts.toml: schema: unsupported schema 2"],
    ["hosts.toml", "transport = \"ssh\"\n", "", "inventory/hosts.toml: hosts.alpha.transport: missing required field"],
    ["hosts.toml", "transport = \"ssh\"", "transport = \"carrier-pigeon\"", "inventory/hosts.toml: hosts.alpha.transport: unsupported transport 'carrier-pigeon'"],
    ["hosts.toml", "transport = \"ssh\"", "transport = \"unknown\"", "inventory/hosts.toml: hosts.alpha.transport: managed hosts need a known value"],
    ["hosts.toml", "tailnet = \"100.64.0.1\"", "tailnet = \"not-an-ip\"", "inventory/hosts.toml: hosts.alpha.tailnet: expected an IPv4 address"],
    ["hosts.toml", "placement = \"alpha\"", "placement = \"ghost\"", "inventory/hosts.toml: hosts.beta.placement: unknown host 'ghost'"],
    ["hosts.toml", "runner = \"alpha\"", "runner = \"ghost\"", "inventory/hosts.toml: hosts.beta.runner: unknown host 'ghost'"],
    ["hosts.toml", "runner = \"alpha\"\njump = \"alpha\"\n", "runner = \"beta\"\n", "inventory/hosts.toml: hosts.beta.jump: required when the runner differs from placement"],
    ["hosts.toml", "[hosts.alpha]\n", "[hosts.alpha]\ncolour = \"blue\"\n", "inventory/hosts.toml: hosts.alpha.colour: unknown key"],
    ["hosts.toml", "lifecycle = \"static\"\n", "", "inventory/hosts.toml: hosts.alpha.lifecycle: missing required field"],
    ["hosts.toml", "lifecycle = \"static\"", "lifecycle = \"pet\"", "inventory/hosts.toml: hosts.alpha.lifecycle: unsupported lifecycle 'pet'"],
    ["hosts.toml", "lifecycle = \"static\"", "lifecycle = \"ephemeral\"", "inventory/hosts.toml: hosts.alpha.reconcile: only a static host is kept current"],
    ["hosts.toml", "reconcile = [\"usr\"]", "reconcile = [\"usr\"]\nretiring = true", "inventory/hosts.toml: hosts.alpha.reconcile: a retiring host is not kept current"],
    ["hosts.toml", "reconcile = [\"usr\"]", "reconcile = [\"usr\", \"usr\"]", "inventory/hosts.toml: hosts.alpha.reconcile: duplicate reconciler 'usr'"],
    ["hosts.toml", "reconcile = [\"usr\"]", "reconcile = [\"repos\"]", "inventory/hosts.toml: hosts.alpha.reconcile: unsupported reconciler 'repos'"],
    ["hosts.toml", "[hosts.beta]\nlifecycle = \"static\"\n", "[hosts.beta]\nlifecycle = \"static\"\nreconcile = [\"checkouts\"]\n", "inventory/hosts.toml: hosts.beta.reconcile: usr reaches a host over the tailnet"],
    ["hosts.toml", "reconcile = [\"usr\"]", "memory_reserved = \"448M\"", "inventory/hosts.toml: hosts.alpha.cpu_lanes: required with memory_reserved"],
    ["hosts.toml", "reconcile = [\"usr\"]", "cpu_lanes = 1", "inventory/hosts.toml: hosts.alpha.memory_reserved: required with cpu_lanes"],
    ["hosts.toml", "reconcile = [\"usr\"]", "memory_reserved = \"half\"\ncpu_lanes = 1", "inventory/hosts.toml: hosts.alpha.memory_reserved: expected a size in K, M, G or T"],
    ["hosts.toml", "reconcile = [\"usr\"]", "disk_free_min = \"10%\"", "inventory/hosts.toml: hosts.alpha.disk_free_min: expected a size in K, M, G or T"],
    ["hosts.toml", "reconcile = [\"usr\"]", "memory_reserved = \"448M\"\ncpu_lanes = 0", "inventory/hosts.toml: hosts.alpha.cpu_lanes: expected at least one lane"],
    ["hosts.toml", "schema = 1", "schema =", "inventory/hosts.toml: line 1, column 9: invalid TOML: "],
    ["scopes.toml", "hosts = [\"alpha\", \"beta\"]", "hosts = [\"alpha\", \"ghost\"]", "inventory/scopes.toml: scopes.core.hosts: unknown host 'ghost'"],
    ["scopes.toml", "hosts = [\"alpha\", \"beta\"]", "hosts = [\"alpha\", \"alpha\"]", "inventory/scopes.toml: scopes.core.hosts: duplicate host 'alpha'"],
    ["scopes.toml", "kind = \"deployment\"", "kind = \"drift\"", "inventory/scopes.toml: scopes.core.kind: unsupported scope kind 'drift'"],
    ["scopes.toml", "kind = \"deployment\"", "kind = \"control\"", "inventory/scopes.toml: scopes.core.production_apply: control scopes cannot apply"],
  ]
  for index in range(cases.len()) {
    let item = cases[index]
    let dir = fp"{test.temp_dir(ctx)?}/case-{index}"
    let message = refusal(mutate(dir, item[0], item[1], item[2])?)?
    assert message.starts_with(item[3]), f"{item[3]} not in {message}"
  }
}

test unreadable_inventory_files { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/inventory/hosts.toml".mkdir(parents: true)?
  fp"{root}/inventory/scopes.toml".write(fp"{VALID}/inventory/scopes.toml".read_text()?)?
  assert refusal(root)? == "inventory/hosts.toml: file: Is a directory"
  fp"{root}/inventory/hosts.toml".remove_dir()?
  fp"{root}/inventory/hosts.toml".write(bytes.from_ints([255, 254])?)?
  assert refusal(root)? == "inventory/hosts.toml: file: not UTF-8"
}

test values_are_single_quoted_unless_they_hold_a_single_quote {
  assert check.quote("plain") == "'plain'"
  assert check.quote("it's") == "\"it's\""
  assert check.quote("a\nb") == "'a\\nb'"
}
