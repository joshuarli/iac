use inventory
use observe
use status

const VALID = "tests/fixtures/obs/valid.json"
const EXPECTED = [
  "inventory/threadripper-agent-mail-hub",
  "inventory/threadripper-boss",
  "inventory/threadripper-discover",
  "inventory/threadripper-discover-chores",
  "inventory/threadripper-discover-wine",
  "inventory/threadripper-discover-wine-chores",
  "inventory/threadripper-nanoshop-native",
  "inventory/threadripper-openorange-rollout-watchdog",
  "inventory/threadripper-smolrunners",
  "inventory/threadripper-smolrunners-macos",
  "inventory/threadripper-tansu",
  "inventory/threadripper-tansu-dev",
  "inventory/threadripper-tansu-http-redirect",
]

pure container(valid: observe.Container, name: Str) -> observe.Container {
  {...valid, name: name, image: f"example/{name}:1", state: "running", started_at: "2026-11-30T00:00:00Z", ports: [], mounts: [], env_names: []}
}

# A snapshot of a host holding exactly the services and containers the ledger lists for it.
proc snapshot(host: Str, loaded: inventory.Inventory) [fs, time, error] -> Result[observe.Snapshot] {
  let valid = observe.read(fp"{VALID}")?
  var services: List[observe.Service] = []
  var containers: List[observe.Container] = []
  for item in loaded.resources.values() {
    if item.host == host {
      if item.kind == "service" {
        services += [observe.Service(name: item.name, runlevel: "default", state: "started")]
      } else {
        containers += [container(valid.containers[0], item.name)]
      }
    }
  }
  let made: observe.Snapshot = {...valid, host: host, system: {...valid.system, hostname: host}, services: services, containers: containers}
  Ok(made)
}

proc observations(root: Path, loaded: inventory.Inventory) [env, fs, process, time, error] -> Result[Path] {
  let directory = fp"{root}/.work/obs"
  for {key: name, value: host} in loaded.hosts {
    if host.managed {
      let _ = observe.write(root, directory, snapshot(name, loaded)?)?
    }
  }
  Ok(directory)
}

test inventory_scope_records {
  let loaded = inventory.load(fs.cwd()?)?
  let names = [name for {key: name, value: item} in loaded.resources if item.scope == "inventory"]
  assert (names |> sort()) == EXPECTED
  for name in names {
    let item = loaded.resources.get(name)?
    assert item.owner != "", name
    assert item.writer != "", name
    assert !item.apply, name
    assert item.evidence.starts_with(f"obs:{item.host}:"), name
  }
}

test removed_entry_fails { |ctx|
  let root = test.temp_dir(ctx)?
  let _ = fs.copy_tree(fp"inventory", fp"{root}/inventory", parents: true)?
  let loaded = inventory.load(root)?
  let directory = observations(root, loaded)?
  assert status.ok(status.inspect(loaded, directory, null)?)
  fp"{root}/inventory/services/agent-mail-hub.toml".remove()?
  let reloaded = inventory.load(root)?
  let report = status.inspect(reloaded, directory, null)?
  assert !status.ok(report)
  assert "threadripper: service 'agent-mail-hub' has no ledger entry" in report.errors
}
