use accept
use adapters
use adapters.edge
use adapters.scope as dispatch
use inventory
use records
use rendering
use transport

const LIVE = {
  "/etc/init.d/stats-edge": "f69028d61c4564be3863eb4fed90958640ca0344e78e5d7665b3b5ac34fad580",
  "/etc/init.d/stats-edge-identity": "d931d9d39a341bc6bb38dd91bb787ba3af2fd409f2657fc4daba5f8c9bf949ab",
  "/etc/stuff-native/edge/Caddyfile": "5e3c935b5f7aee6ea22cf817c551ec7a598fdb46db3541e53cd9f05e46b2cbb8",
}

type Rendered = {loaded: inventory.Inventory, files: List[adapters.RenderedFile]}

proc rendered() [fs, error] -> Result[Rendered] {
  let loaded = inventory.load(fs.cwd()?)?
  let files = edge.render(fs.cwd()?, loaded)?
  Ok({loaded: loaded, files: files})
}

# What a host prints for a rendered file that matches: mode, owner and group, then the digest.
pure printed(item: adapters.RenderedFile, mode: Str, digest: Str) -> Str {
  f"{mode} {item.owner} {item.group}\n{digest}  {item.path}\n"
}

proc missing(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  Err(transport.failed(host.id, "command exited 1: missing"))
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

test rendered_hashes {
  let found = rendered()?
  assert ([item.host for item in found.files] |> sort()) == ["threadripper", "threadripper", "threadripper"]
  assert ([item.path for item in found.files] |> sort()) == (LIVE.keys() |> sort())
  for item in found.files {
    assert adapters.sha256(item) == LIVE.get(item.path)?, item.path
    assert item.content.len() > 0, item.path
  }
  assert found.loaded.hosts.get("threadripper")?.managed
}

type Block = {head: Str, body: Str}

# The first line of each top-level Caddyfile block and its body.
pure blocks(text: Str) -> List[Block] {
  var found: List[Block] = []
  var head = ""
  var body = ""
  for line in text.lines() {
    if line == "}" {
      found += [{head: head, body: body}]
      head = ""
      body = ""
    } else if head != "" {
      body += line + "\n"
    } else if line.ends_with("{") {
      head = line
    }
  }
  found
}

test every_site_logs_requests_to_the_bounded_file {
  let shared = p"render/edge/Caddyfile".read_text()?
  let sites = [block for block in blocks(shared) if !block.head.starts_with("(") and block.head != "http://:18480 {"]
  assert sites.len() == 12
  for site in sites {
    assert "\timport access_log\n" in site.body, site.head
  }
  let main = p"render/stats/stats-edge.Caddyfile".read_text()?
  for text in [shared, main] {
    assert "output stdout" not in text
    let logs = text.split("\tlog {\n")
    assert logs.len() == 2
    for wanted in ["output file /data/logs/", "roll_size ", "roll_keep ", "request>headers delete", "resp_headers delete"] {
      assert wanted in logs[1], wanted
    }
  }
}

test workload_record_owns_its_paths {
  let found = rendered()?
  let owned = owned_paths(fs.cwd()?, "edge", found.loaded)?
  assert "threadripper /etc/stuff-native/edge/Corefile" in owned
  assert "threadripper /etc/init.d/stuff-tunnel" in owned
  for item in found.files {
    assert item.host + " " + item.path not in owned, item.path
  }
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
  let errors = accept.verify_files(found.files, found.loaded.hosts, missing)
  assert errors.len() == found.files.len()
  let last = found.files[found.files.len() - 1]
  assert last.path in errors[errors.len() - 1]
  assert "missing or unreadable (threadripper: command exited 1: missing)" in errors[errors.len() - 1]
}

test no_metadata_and_malformed_metadata {
  let found = rendered()?
  let item = found.files[0]
  assert accept.judge(item, "") == [f"{item.path}: verifier returned no metadata"]
  assert accept.judge(item, "755 root\nabc  x\n") == [f"{item.path}: verifier returned malformed metadata"]
}

test unknown_and_unmanaged_hosts {
  let found = rendered()?
  let stray = {...found.files[0], host: "ghost"}
  let errors = accept.verify_files([stray], found.loaded.hosts, missing)
  assert errors == [f"{stray.path}: unknown host 'ghost'"]
}

test mode_mismatch {
  let found = rendered()?
  var errors: List[Str] = []
  for item in found.files {
    let mode = if item.path.starts_with("/etc/init.d/") { "644" } else { adapters.octal(item.mode) }
    errors += accept.judge(item, printed(item, mode, adapters.sha256(item)))
  }
  assert errors.len() == 2, errors.join(" | ")
  for error in errors {
    assert "mode 644, expected 755" in error
  }
}

test owner_mismatch {
  let found = rendered()?
  let item = found.files[0]
  let errors = accept.judge(item, f"{adapters.octal(item.mode)} josh staff\n{adapters.sha256(item)}  {item.path}\n")
  assert errors == [f"{item.path}: owner josh:staff, expected root:root"]
}

test write_rejects_escape { |ctx|
  let root = test.temp_dir(ctx)?
  let item = adapters.RenderedFile(host: "threadripper", path: "/../../escape", source: "units/stats/stats-edge.openrc", mode: 0o644, owner: "root", group: "root", content: bytes.from_text("x"))
  match rendering.write(root, fp"{root}/.work/render", [item]) {
    Ok(_) => assert false, "an escaping path was written"
    Err(error) => assert "rendered path escapes" in error.message, error.message
  }
  assert !(fp"{root}/escape".exists() ?? false)
}

test write_rejects_symlinked_parent { |ctx|
  let root = test.temp_dir(ctx)?
  let outside = test.temp_dir(ctx)?
  let directory = fp"{root}/.work/render"
  fp"{directory}/threadripper".mkdir(parents: true)?
  fp"{directory}/threadripper/etc".symlink(to: outside)?
  let item = adapters.RenderedFile(host: "threadripper", path: "/etc/stuff", source: "units/stats/stats-edge.openrc", mode: 0o644, owner: "root", group: "root", content: bytes.from_text("x"))
  match rendering.write(root, directory, [item]) {
    Ok(_) => assert false, "a path through a symlink was written"
    Err(error) => assert "rendered path traverses a symlink" in error.message, error.message
  }
  assert !(fp"{outside}/stuff".exists() ?? false)
}

test write_rejects_symlinked_target { |ctx|
  let root = test.temp_dir(ctx)?
  let outside = test.temp_dir(ctx)?
  let directory = fp"{root}/.work/render"
  fp"{directory}/threadripper/etc".mkdir(parents: true)?
  fp"{directory}/threadripper/etc/stuff".symlink(to: fp"{outside}/stuff")?
  let item = adapters.RenderedFile(host: "threadripper", path: "/etc/stuff", source: "units/stats/stats-edge.openrc", mode: 0o644, owner: "root", group: "root", content: bytes.from_text("x"))
  match rendering.write(root, directory, [item]) {
    Ok(_) => assert false, "a symlink was written through"
    Err(error) => assert "rendered path is a symlink" in error.message, error.message
  }
  assert !(fp"{outside}/stuff".exists() ?? false)
}

test write_rejects_output_outside_work { |ctx|
  let root = test.temp_dir(ctx)?
  let item = adapters.RenderedFile(host: "threadripper", path: "/etc/stuff", source: "units/stats/stats-edge.openrc", mode: 0o644, owner: "root", group: "root", content: bytes.from_text("x"))
  match rendering.write(root, fp"{root}/elsewhere", [item]) {
    Ok(_) => assert false, "output outside .work was accepted"
    Err(error) => assert "snapshots must stay under .work/" in error.message, error.message
  }
}

test write_separates_hosts { |ctx|
  let root = test.temp_dir(ctx)?
  let found = rendered()?
  let first = found.files[0]
  let second = found.files[1]
  let shared = {...first, host: "stuff-primary", content: second.content}
  let written = rendering.write(root, fp"{root}/.work/render/edge", [first, shared])?
  assert written.len() == 2
  assert written[0] != written[1]
  assert written[0].read_bytes()? == first.content
  assert written[1].read_bytes()? == second.content
}

test write { |ctx|
  let root = test.temp_dir(ctx)?
  let found = rendered()?
  let written = rendering.write(root, fp"{root}/.work/render/edge", found.files)?
  assert written.len() == found.files.len()
  var index = 0
  for item in found.files {
    assert written[index].read_bytes()? == item.content
    assert written[index].metadata()?.mode % 512 == item.mode
    index += 1
  }
}

test unknown_scope_has_no_renderer {
  let loaded = inventory.load(fs.cwd()?)?
  match dispatch.render("ghost", fs.cwd()?, loaded) {
    Ok(_) => assert false, "an unknown scope rendered"
    Err(error) => assert error.message == "ghost: no renderer for this scope"
  }
  match dispatch.render("Bad_1", fs.cwd()?, loaded) {
    Ok(_) => assert false, "an invalid scope rendered"
    Err(error) => assert error.message == "'Bad_1': invalid scope name"
  }
}
