use accept
use adapters
use adapters.scope as dispatch
use adapters.stats
use inventory
use records
use transport

const LIVE = {
  "lisa /etc/local.d/stats-producer-egress.start": "0ecca859cd29c51da96daae5f3ee5f7ad746b9c391719a11239c3a4124f27a3e",
  "threadripper /etc/init.d/stats-edge": "75bc559c2f8044e2c336a302accaeeb2916a11ad1e34198d0ff5bc4a57f9f24b",
  "threadripper /etc/init.d/stats-edge-identity": "d931d9d39a341bc6bb38dd91bb787ba3af2fd409f2657fc4daba5f8c9bf949ab",
  "threadripper /etc/init.d/stats-local-tunnel": "d3c793f9c38cae27fb9361b85ce8f58fbc8ea33e0d34ac94a06f4ee1c02c15ec",
  "threadripper /etc/stats-edge/Caddyfile": "ac3b40b8352d8f746a5899bc1f20c2329024f759f7ffed430c62628b0e8a38b5",
  "threadripper /etc/conf.d/stats-recovery-vm": "c299f401efc701bc21025e426d030ac0e9be45ff274a18cc86dd1c4ad3674036",
}

type Rendered = {loaded: inventory.Inventory, files: List[adapters.RenderedFile]}

proc rendered() [fs, error] -> Result[Rendered] {
  let loaded = inventory.load(fs.cwd()?)?
  Ok({loaded: loaded, files: stats.render(fs.cwd()?, loaded)?})
}

pure answer(content: Str) -> Str {
  "{\"success\": true, \"result\": [{\"name\": \"stats.17166969.xyz\", \"type\": \"A\", \"content\": \"" + content + "\", \"proxied\": false, \"ttl\": 60}]}"
}

# The receiver's Cloudflare read answering with the receiver's own address.
proc receiver_record(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if "api.cloudflare.com" not in script or host.id != "threadripper" {
    return Err(transport.failed(host.id, "unexpected command"))
  }
  Ok(transport.CommandResult(stdout: answer("100.98.145.91"), stderr: ""))
}

# The same read answering with lisa's address, as after a regression.
proc lisa_record(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  Ok(transport.CommandResult(stdout: answer("100.68.104.43"), stderr: ""))
}

proc refused(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  Err(transport.failed(host.id, "command exited 1: curl failed"))
}

proc garbage(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  Ok(transport.CommandResult(stdout: "not json", stderr: ""))
}

proc rejected(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  Ok(transport.CommandResult(stdout: "{\"success\": false, \"result\": []}", stderr: ""))
}

proc owned_paths(root: Path, name: Str, loaded: inventory.Inventory) [fs, error] -> Result[List[Str]] {
  var owned: List[Str] = []
  for environment in records.workload_environments(root, name)? {
    match records.load_workload(root, name, environment, loaded)? {
      records.Native(desired) => {
        for item in desired.config {
          owned += [desired.target.host + " " + item.path]
        }
      }
      records.Container(_) => {}
    }
  }
  Ok(owned)
}

pure printed(item: adapters.RenderedFile, mode: Str, digest: Str) -> Str {
  f"{mode} {item.owner} {item.group}\n{digest}  {item.path}\n"
}

test rendered_hashes {
  let found = rendered()?
  assert ([item.host for item in found.files] |> sort()) == ["lisa", "threadripper", "threadripper", "threadripper", "threadripper", "threadripper"]
  assert found.files.len() == 6
  for item in found.files {
    let key = item.host + " " + item.path
    assert adapters.sha256(item) == LIVE.get(key)?, key
    assert item.content.len() > 0, key
    assert item.owner == "root" and item.group == "root"
  }
  for name in [item.host for item in found.files] {
    assert found.loaded.hosts.get(name)?.managed
  }
}

test workload_record_owns_its_paths {
  let found = rendered()?
  let owned = owned_paths(fs.cwd()?, "stats", found.loaded)?
  assert "threadripper /etc/init.d/stats-observer" in owned
  assert "lisa /etc/init.d/stats" in owned
  for item in found.files {
    assert item.host + " " + item.path not in owned, item.path
  }
}

test observer_candidate_matches_vm_recovery_directory {
  let found = rendered()?
  var recovery = ""
  for item in found.files {
    if item.path == "/etc/conf.d/stats-recovery-vm" {
      for line in item.content.utf8()?.lines() {
        if line.starts_with("recovery_dir=") {
          recovery = line.byte_slice(13, length: line.byte_len() - 13)
        }
      }
    }
  }
  assert recovery != ""
  var candidate = ""
  for environment in records.workload_environments(fs.cwd()?, "stats")? {
    if environment == "observer" {
      match records.load_workload(fs.cwd()?, "stats", environment, found.loaded)? {
        records.Native(desired) => {
          for item in desired.config {
            if item.path == "/etc/init.d/stats-observer" {
              for line in item.content.lines() {
                if line.starts_with("command_args=") {
                  let rest = line.split("--candidate-dir ")[1]
                  candidate = rest.fields()[0]
                }
              }
            }
          }
        }
        records.Container(_) => {}
      }
    }
  }
  assert candidate == recovery, f"{candidate} != {recovery}"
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
    let changed = hash.sha256(bytes.from_text(item.path)).hex()
    let errors = accept.judge(item, printed(item, adapters.octal(item.mode), changed))
    assert errors.len() == 1, errors.join(" | ")
    assert item.path in errors[0]
    assert "digest" in errors[0]
  }
}

test missing_file {
  let found = rendered()?
  let errors = accept.verify_files(found.files, found.loaded.hosts, refused)
  assert errors.len() == found.files.len()
  assert "missing or unreadable" in errors[errors.len() - 1]
}

test mode_mismatch {
  let found = rendered()?
  var errors: List[Str] = []
  var expected = 0
  for item in found.files {
    var mode = adapters.octal(item.mode)
    if item.path.starts_with("/etc/init.d/") {
      mode = "644"
      expected += 1
    }
    errors += accept.judge(item, printed(item, mode, adapters.sha256(item)))
  }
  assert errors.len() == expected, errors.join(" | ")
  for error in errors {
    assert "mode 644, expected 755" in error
  }
}

test verify_clean {
  let found = rendered()?
  assert stats.verify(found.loaded, receiver_record)? == []
}

test dns_regression_to_lisa_fails {
  let found = rendered()?
  assert "Stats has no matching DNS-only Cloudflare record" in stats.verify(found.loaded, lisa_record)?
}

test dns_read_failures_are_reported {
  let found = rendered()?
  assert stats.verify(found.loaded, refused)? == ["Stats DNS verification: threadripper: command exited 1: curl failed"]
  assert stats.verify(found.loaded, rejected)? == ["Stats has no matching DNS-only Cloudflare record"]
  let errors = stats.verify(found.loaded, garbage)?
  assert errors.len() == 1 and errors[0].starts_with("Stats DNS verification: ")
}

test dns_placement_and_zone_are_checked {
  let found = rendered()?
  var hosts = found.loaded.hosts
  hosts["threadripper"] = {...found.loaded.hosts["threadripper"], tailnet: "100.0.0.9"}
  let moved = {...found.loaded, hosts: hosts}
  assert stats.verify(moved, receiver_record)? == ["Stats DNS does not select the receiver placement's tailnet address"]
}

test the_scope_is_dispatched {
  let found = rendered()?
  assert dispatch.verifies("stats")
  assert !dispatch.verifies("edge")
}
