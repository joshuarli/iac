use check
use inventory
use observe
use options
use ownership
use status

const VALID = "tests/fixtures/valid"
const SNAPSHOT = "tests/fixtures/obs/valid.json"
const BUILD_SHA = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
const OTHER_SHA = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"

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

pure container(name: Str) -> observe.Container {
  observe.Container(
    name:,
    image: f"example/{name}:1",
    image_id: "sha256:" + OTHER_SHA,
    state: "running",
    started_at: "2026-11-30T00:00:00Z",
    user: "",
    ports: [],
    mounts: [],
    env_names: [],
  )
}

pure service(name: Str) -> observe.Service {
  observe.Service(name:, runlevel: "default", state: "started")
}

pure with_ports(entry: observe.Container, ports: List[Str]) -> observe.Container {
  {...entry, ports: ports}
}

proc snapshot(host: Str, services: List[Str], containers: List[observe.Container]) [fs, time, error] -> Result[observe.Snapshot] {
  let valid = observe.read(fp"{SNAPSHOT}")?
  let kind = if host == "beta" { "guest_ssh" } else { "ssh" }
  let made: observe.Snapshot = {
    ...valid,
    host: host,
    transport: kind,
    services: [service(name) for name in services],
    containers: containers,
  }
  Ok(made)
}

proc fixture_root(dir: Path) [fs, error] -> Result[Path] {
  let _ = fs.copy_tree(fp"{VALID}/inventory", fp"{dir}/inventory", parents: true)?
  Ok(dir)
}

proc store(root: Path, snapshots: List[observe.Snapshot]) [env, fs, process, time, error] -> Result[Path] {
  let directory = fp"{root}/.work/obs"
  for item in snapshots {
    let _ = observe.write(root, directory, item)?
  }
  Ok(directory)
}

proc inspected(root: Path, directory: Path) [env, fs, process, time, error] -> Result[status.Report] {
  let loaded = inventory.load(root)?
  Ok(status.inspect(loaded, directory, null)?)
}

pure joined(report: status.Report) -> Str {
  report.errors.join(" ")
}

test committed_ledger {
  let loaded = inventory.load(fs.cwd()?)?
  assert loaded.resources.len() >= 37
  assert [item for item in loaded.resources.values() if item.host == "lisa"].len() == 0
  assert [item for item in loaded.resources.values() if item.legacy_writer != null].len() == 3
  let report = status.ledger(loaded, null)
  assert report.resources.len() >= 37
  assert status.ok(report)
}

test coverage { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let build = {...container("build"), image: "example/build:1", image_id: "sha256:" + BUILD_SHA, mounts: [observe.Mount(source: "/home/josh/repo", destination: "/work", rw: true)]}
  let buildkit = {...container("buildx_buildkit_test0"), image: "moby/buildkit@sha256:" + BUILD_SHA, image_id: "sha256:" + BUILD_SHA}
  let declared = container("alpha-build")
  fp"{root}/inventory/transient.toml".write("schema = 1\n\n[[classes]]\nid = \"agent-builds\"\nhosts = [\"alpha\"]\nnames = [\"alpha-build\", \"buildx_buildkit_*\"]\ndocker_generated_names = true\nowner = \"agent sessions\"\nreason = \"short-lived build containers\"\n")?
  let generated = container("gentle_emeagwali")
  let serving = {...container("buildx_buildkit_serving"), ports: ["0.0.0.0:80->80/tcp"]}
  let directory = store(root, [
    snapshot("alpha", ["sshd", "alpha-agent"], [build, buildkit, declared, generated, serving, container("alpha-example")])?,
    snapshot("beta", ["sshd"], [])?,
  ])?
  let report = inspected(root, directory)?
  assert !status.ok(report)
  let errors = joined(report)
  assert "container 'build' has no ledger entry" in errors
  assert "container 'buildx_buildkit_serving' has no ledger entry" in errors
  assert ([item.container for item in report.exclusions] |> sort()) == ["alpha-build", "buildx_buildkit_test0", "gentle_emeagwali"]
  assert [item.reason for item in report.exclusions if item.container == "alpha-build"] == ["transient agent-builds (agent sessions): short-lived build containers"]
  assert "excluded buildx_buildkit_test0 on alpha" in status.render_text(report)
  let listed = json.encode(status.report_json(report))?
  assert "\"container\":\"buildx_buildkit_test0\"" in listed

  let extra = store(root, [snapshot("alpha", ["sshd", "alpha-agent", "alpha-extra"], [buildkit, declared])?])?
  let again = inspected(root, extra)?
  assert !status.ok(again)
  assert "alpha-extra" in joined(again)
}

test malformed_transient_classes_are_errors { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let directory = store(root, [snapshot("alpha", ["sshd", "alpha-agent"], [container("alpha-example")])?, snapshot("beta", ["sshd"], [])?])?
  let class_text = "[[classes]]\nid = \"x\"\nhosts = [\"alpha\"]\nnames = [\"ab-*\"]\ndocker_generated_names = false\nowner = \"o\"\nreason = \"r\"\n"
  let cases = [
    "schema = 2\nclasses = []\n",
    "schema = 1\n" + class_text.replace("[\"alpha\"]", with: "[\"nowhere\"]"),
    "schema = 1\n" + class_text.replace("ab-*", with: "*"),
    "schema = 1\n" + class_text.replace("ab-*", with: "*-*"),
    "schema = 1\n" + class_text.replace("[\"alpha\"]", with: "[[\"alpha\"]]"),
    "schema = true\nclasses = []\n",
    "schema = 1\nclasses = [\n",
    "schema = 1\n" + class_text + "extra = 1\n",
    "schema = 1\n" + class_text.replace("reason = \"r\"", with: "reason = \" \""),
  ]
  for body in cases {
    fp"{root}/inventory/transient.toml".write(body)?
    let report = inspected(root, directory)?
    assert !status.ok(report), body
    assert "inventory/transient.toml" in joined(report), body
  }
  fp"{root}/inventory/transient.toml".write(bytes.from_ints([115, 99, 104, 101, 109, 97, 32, 61, 32, 49, 10, 255, 10])?)?
  assert "inventory/transient.toml" in joined(inspected(root, directory)?)
}

test transient_document_errors_are_located { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  fp"{root}/inventory/transient.toml".write("schema = 2\nclasses = []\n")?
  match status.load_transient(root, loaded) {
    Ok(_) => assert false, "expected a refusal"
    Err(error) => assert error.message == "inventory/transient.toml: document: expected schema = 1 and a [[classes]] array"
  }
  fp"{root}/inventory/transient.toml".write("schema = 1\n[[classes]]\nid = \"x\"\n")?
  match status.load_transient(root, loaded) {
    Ok(_) => assert false, "expected a refusal"
    Err(error) => assert error.message == "inventory/transient.toml: classes[0]: expected exactly the keys docker_generated_names, hosts, id, names, owner, reason"
  }
}

test workload_containers_count_as_recorded { |ctx|
  let root = fs.cwd()?
  let loaded = inventory.load(root)?
  let directory = test.temp_dir(ctx)?
  let native = with_ports(container("nanoshop-native"), ["127.0.0.1:18464->8080/tcp"])
  let _ = observe.write(root, fp"{root}/.work/tmp/status-workload", {...snapshot("threadripper", ["sshd"], [native, container("other")])?, host: "threadripper"})?
  let id = "inventory/threadripper-nanoshop-native"
  var resources = loaded.resources
  resources[id] = {...resources.get(id)?, name: "other", evidence: "obs:threadripper:container:other"}
  let report = status.inspect({...loaded, resources: resources}, fp"{root}/.work/tmp/status-workload", null)?
  assert "nanoshop-native" not in joined(report)
  assert report.exclusions.is_empty()
}

test unrecorded_container { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let directory = store(root, [
    snapshot("alpha", ["sshd", "alpha-agent"], [container("alpha-orphan"), container("alpha-example")])?,
    snapshot("beta", ["sshd"], [])?,
  ])?
  let report = inspected(root, directory)?
  assert !status.ok(report)
  assert "container 'alpha-orphan' has no ledger entry" in joined(report)
  assert report.exclusions.is_empty()
}

test evidence_mismatch { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let ledger = fp"{root}/inventory/services/core.toml"
  ledger.write(ledger.read_text()?.replace("obs:alpha:service:alpha-agent", with: "obs:alpha:service:sshd"))?
  let directory = store(root, [snapshot("alpha", ["sshd", "alpha-agent"], [container("alpha-example")])?, snapshot("beta", ["sshd"], [])?])?
  let report = inspected(root, directory)?
  assert !status.ok(report)
  assert "does not match" in joined(report)
}

test missing_snapshots_are_errors { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let report = inspected(root, fp"{root}/.work/obs")?
  assert report.errors == [f"{root}/.work/obs/alpha.json: file: missing snapshot", f"{root}/.work/obs/beta.json: file: missing snapshot"]
}

test status_command { |ctx|
  let root = fs.cwd()?
  let loaded = inventory.load(root)?
  let owned = ownership.load(root, loaded)?
  let listed = status.command(loaded, root, args_of(["status", "--json"]), owned)
  assert listed.code == 0 and listed.err.is_empty()
  let data = json.decode(listed.out[0])?.require(Listing)?
  assert data.resources >= 37
  assert data.legacy_writers == 3
  let scope_states = [item.state for item in data.ownership.scopes if item.id == "usr"]
  assert scope_states == ["delegated"]
  assert [item.state for item in data.ownership.scopes if item.id == "inventory"] == ["inventoried"]
  let sample = ownership.Ownership(
    scopes: owned.scopes,
    operations: [ownership.Operation(
      id: "sample-preview", scope: "stats", production: false, exercised: true,
      evidence: ["deployment:stats/preview@20261201T002352139219Z", "recovery:stats/preview@20261201T003951612914Z"],
    )],
  )
  let operated = status.command(loaded, root, args_of(["status", "--json"]), sample)
  let recorded = json.decode(operated.out[0])?.require(Listing)?
  assert [item.exercised for item in recorded.ownership.operations if item.id == "sample-preview"] == [true]
  let text = status.command(loaded, root, args_of(["status"]), sample)
  assert text.code == 0
  assert "ownership:" in text.out[0] and "state=delegated" in text.out[0] and "operations:" in text.out[0] and "exercised=yes" in text.out[0]
}

type Scoped = {id: Str, state: Str}

type Operated = {id: Str, exercised: Bool}

type Held = {scopes: List[Scoped], operations: List[Operated]}

type Listing = {resources: Int, legacy_writers: Int, ownership: Held}

test status_flags {
  let refusal = "only --check, --obs and --json are valid with status"
  assert status.misuse(args_of(["status", "--host", "lisa"])) == refusal
  assert status.misuse(args_of(["status", "--out", "snapshots"])) == refusal
  assert status.misuse(args_of(["status", "--scope", "edge"])) == refusal
  assert status.misuse(args_of(["status", "--obs", ".work/obs"])) == "--obs requires --check"
  assert status.misuse(args_of(["status", "--check", "--obs", ".work/obs"])) == null
}

test status_check_prints_exclusions { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  fp"{root}/inventory/transient.toml".write("schema = 1\n[[classes]]\nid = \"buildx\"\nhosts = [\"alpha\"]\nnames = [\"buildx_buildkit_*\"]\ndocker_generated_names = false\nowner = \"docker buildx\"\nreason = \"builder state container\"\n")?
  let buildkit = {...container("buildx_buildkit_test0"), image: "moby/buildkit@sha256:" + BUILD_SHA, image_id: "sha256:" + BUILD_SHA}
  let directory = store(root, [snapshot("alpha", ["sshd", "alpha-agent"], [buildkit, container("alpha-example")])?, snapshot("beta", ["sshd"], [])?])?
  let loaded = inventory.load(root)?
  let owned = ownership.load(root, loaded)?
  let text = status.command(loaded, root, args_of(["status", "--check", "--obs", directory.display()]), owned)
  assert text.code == 0 and text.err.is_empty()
  assert "excluded buildx_buildkit_test0 on alpha: transient buildx (docker buildx): builder state container" in text.out[0]
  let data = status.command(loaded, root, args_of(["status", "--check", "--json", "--obs", directory.display()]), owned)
  assert data.code == 0
  let decoded = json.decode(data.out[0])?.require(Excluded)?
  assert decoded.exclusions == [Mark(host: "alpha", container: "buildx_buildkit_test0", reason: "transient buildx (docker buildx): builder state container")]
}

type Mark = {host: Str, container: Str, reason: Str}

type Excluded = {exclusions: List[Mark]}

test status_check_command { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?)?
  let loaded = inventory.load(root)?
  let owned = ownership.load(root, loaded)?
  let directory = store(root, [snapshot("alpha", ["sshd", "alpha-agent"], [container("alpha-example")])?, snapshot("beta", ["sshd"], [])?])?
  let passed = status.command(loaded, root, args_of(["status", "--check", "--json", "--obs", directory.display()]), owned)
  assert passed.code == 0
  assert json.decode(passed.out[0])?.require(Verdict)?.ok
  let _ = store(root, [snapshot("alpha", ["sshd", "alpha-agent", "alpha-extra"], [])?])?
  let failed = status.command(loaded, root, args_of(["status", "--check", "--obs", directory.display()]), owned)
  assert failed.code == 1
  assert "alpha-extra" in failed.err.join("\n")
  let outside = status.command(loaded, root, args_of(["status", "--check", "--obs", f"{root}/obs"]), owned)
  assert outside.code == 1
  assert outside.err == [f"{root}/obs: out: snapshots must stay under .work/"]
}

type Verdict = {ok: Bool}
