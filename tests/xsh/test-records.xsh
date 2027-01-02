use artifacts
use inventory
use ownership

const VALID = "tests/fixtures/valid"
const DIGEST = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

proc fixture(dir: Path) [fs, error] -> Result[Path] {
  let _ = fs.copy_tree(fp"{VALID}/inventory", fp"{dir}/inventory", parents: true)?
  Ok(dir)
}

proc replace_once(file: Path, old: Str, new: Str) [fs, error] -> Result[Unit] {
  let text = file.read_text()?
  assert old in text, f"{file} lacks {old}"
  let at = text.find(old) ?? 0
  file.write(text.byte_slice(0, length: at) + new + text.byte_slice(at + old.byte_len(), length: text.byte_len() - at - old.byte_len()))?
  Ok()
}

proc artifact_refusal(root: Path) [fs, error] -> Result[Str] {
  let loaded = inventory.load(root)?
  match artifacts.load(root, loaded.hosts) {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message)
  }
}

proc ownership_refusal(root: Path, text: Str) [fs, error] -> Result[Str] {
  fp"{root}/inventory/ownership.toml".write(text)?
  match ownership.load(root, inventory.load(root)?) {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message)
  }
}

pure ownership_text(changes: Map[Str]) -> Str {
  var values: Map[Str] = {
    production: "true",
    inventoried: "true",
    parity_verified: "true",
    delegation_integrated: "true",
    operation_exercised: "false",
    evidence: "[\n  \"inventory:services/core.toml\",\n  \"receipt:no-change:core@20261201T000000000000Z\",\n  \"sibling:stats/docs/delegation.md\",\n]",
  }
  for {key, value} in changes {
    values[key] = value
  }
  var body: List[Str] = []
  for key in ["production", "inventoried", "parity_verified", "delegation_integrated", "operation_exercised", "evidence"] {
    let value = values.get(key) ?? ""
    body += [f"{key} = {value}"]
  }
  "schema = 1\n\n[scopes.core]\n" + body.join("\n") + "\n\n[operations]\n"
}

test committed_artifacts {
  let root = fs.cwd()?
  let found = artifacts.load(root, inventory.load(root)?.hosts)?
  assert found.len() == 1
  let native = [item for item in found if item.id == "stuff/native-release"]
  assert native.len() == 1 and native[0].state == "active"
  assert [item for item in found if item.id.starts_with("stats/")].is_empty()
  assert [item for item in found if item.id.starts_with("discover/")].is_empty()
}

test artifact_fixture {
  let found = artifacts.load(fp"{VALID}", inventory.load(fp"{VALID}")?.hosts)?
  assert [item.id for item in found] == ["alpha/tool"]
}

test invalid_artifacts { |ctx|
  let cases = [
    [f"sha256 = \"{DIGEST}\"", "sha256 = \"abc\"", "artifacts[0].sha256: expected a 64-hex digest"],
    ["state = \"unverified\"", "state = \"active\"", "artifacts[0].state: an unknown revision stays unverified"],
    ["provenance = \"observed\"", "provenance = \"verified\"", "artifacts[0].source_revision: verified artifacts need a source revision"],
    ["host = \"alpha\"", "host = \"ghost\"", "artifacts[0].host: unknown host 'ghost'"],
    ["path = \"/usr/local/bin/tool\"", "path = \"bin/tool\"", "artifacts[0].path: expected an absolute path"],
    ["id = \"alpha/tool\"", "id = \"tool\"", "artifacts[0].id: artifact id must be owner/name"],
    ["schema = 1", "schema = 2", "schema: unsupported schema 2"],
  ]
  for index in range(cases.len()) {
    let item = cases[index]
    let root = fixture(fp"{test.temp_dir(ctx)?}/case-{index}")?
    let file = fp"{root}/inventory/artifacts/core.toml"
    replace_once(file, item[0], item[1])?
    assert artifact_refusal(root)? == f"{file}: {item[2]}"
  }
}

test duplicate_artifact_path { |ctx|
  let root = fixture(test.temp_dir(ctx)?)?
  let file = fp"{root}/inventory/artifacts/core.toml"
  let text = file.read_text()?
  let at = text.find("[[artifacts]]") ?? 0
  let block = text.byte_slice(at, length: text.byte_len() - at).replace("id = \"alpha/tool\"", with: "id = \"alpha/other\"")
  file.write(text + "\n" + block)?
  assert "duplicate artifact path on alpha" in artifact_refusal(root)?
}

test committed_ownership {
  let root = fs.cwd()?
  let owned = ownership.load(root, inventory.load(root)?)?
  var states: Map[Str] = {}
  for scope in owned.scopes {
    states[scope.id] = ownership.scope_state(scope)
    let expected = scope.id in ["stats", "stuff", "edge"]
    assert scope.operation_exercised == expected
  }
  let wanted: Map[Str] = {edge: "exercised", inventory: "inventoried", stats: "exercised", stuff: "exercised", usr: "delegated"}
  assert states == wanted
  assert owned.operations.is_empty()
}

test ownership_operations { |ctx|
  let root = fixture(test.temp_dir(ctx)?)?
  let operation = "[operations.sample-preview]\nscope = \"core\"\nproduction = false\nexercised = true\nevidence = [\n  \"deployment:core/preview@20261201T002352139219Z\",\n  \"recovery:core/preview@20261201T003951612914Z\",\n]\n"
  fp"{root}/inventory/ownership.toml".write(ownership_text({}).replace("\n\n[operations]\n", with: "\n\n" + operation))?
  let owned = ownership.load(root, inventory.load(root)?)?
  let preview = [item for item in owned.operations if item.id == "sample-preview"]
  assert preview.len() == 1 and preview[0].scope == "core" and !preview[0].production and preview[0].exercised
}

test ownership_rules { |ctx|
  let deployed = "[\n  \"inventory:services/core.toml\",\n  \"sibling:stats/docs/delegation.md\",\n  \"deployment:core/production@20261213T000000000000Z-00000000\",\n]"
  let cases = [
    [ownership_text({}).replace("\n\n[operations]", with: "\nbogus = true\n\n[operations]"), "scopes.core.bogus: unknown key"],
    [ownership_text({}).replace("production = true\n", with: ""), "scopes.core.production: missing required field"],
    [ownership_text({operation_exercised: "true"}), "scopes.core.operation_exercised: a no-change receipt cannot set operation_exercised"],
    [
      ownership_text({
        operation_exercised: "true",
        evidence: "[\"inventory:services/core.toml\", \"render:core\", \"sibling:stats/docs/delegation.md\"]",
      }),
      "scopes.core.evidence: an exercised operation requires deployment: evidence",
    ],
    [ownership_text({evidence: deployed.replace("deployment:", with: "docs:")}), "scopes.core.evidence: parity requires"],
    ["schema = 1\n\n[scopes.other]\nproduction = false\n", "scopes: missing core; unknown other"],
  ]
  let root = fixture(test.temp_dir(ctx)?)?
  for item in cases {
    let message = ownership_refusal(root, item[0])?
    assert message.starts_with("inventory/ownership.toml: " + item[1]), message
  }
  assert ownership_refusal(root, ownership_text({operation_exercised: "true", evidence: deployed}))? == ""
}

test verify_hashes_on_the_host { |ctx|
  let dir = test.temp_dir(ctx)?
  fp"{dir}/tree/sub".mkdir(parents: true)?
  fp"{dir}/tree/a".write("alpha\n")?
  fp"{dir}/tree/sub/b".write("beta\n")?
  fp"{dir}/file".write("alpha\n")?
  let loaded = inventory.load(fs.cwd()?)?
  let lisa = loaded.hosts.get("lisa")?
  let local: inventory.Host = {...lisa, transport: "local", ssh: null, elevate: "none"}
  let hosts: Map[inventory.Host] = {lisa: local}
  let alpha = hash.sha256(bytes.from_text("alpha\n")).hex()
  let beta = hash.sha256(bytes.from_text("beta\n")).hex()
  let tree = artifacts.tree_digest([f"{beta}  ./sub/b", f"{alpha}  ./a"])
  let base = artifacts.Artifact(
    id: "x/file", owner: "x", kind: "file", host: "lisa", name: "file", path: f"{dir}/file", sha256: alpha,
    source_revision: "unknown", provenance: "observed", state: "unverified", evidence: "e",
  )
  let good = artifacts.verify([base, {...base, id: "x/tree", kind: "tree", path: f"{dir}/tree", sha256: tree}], hosts)
  assert good.errors.is_empty(), good.errors.join("; ")
  let bad = artifacts.verify([{...base, sha256: beta}, {...base, id: "x/gone", path: f"{dir}/missing"}], hosts)
  assert bad.errors[0] == f"x/file: expected {beta}, observed {alpha}"
  assert bad.errors[1].starts_with("x/gone: lisa: command exited 1: ")
}
