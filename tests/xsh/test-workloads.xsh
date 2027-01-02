use check
use inventory
use records

const REVISION = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const RELEASE = "aaaaaaaaaaaa"
const DIGEST = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const ONE_FILE_TREE = "cd757618fd3bac082e3991ccdd33edc0d01f6cd8a5b711c747206f827493a172"
const LINKED_TREE = "ee8d58747e495a3bf97ca213c634ecc9f1dfbbb619e4c91b285d2ed668f83f4e"
const IMAGE = "registry.example.com/app@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

pure file_entry(entry_path = "tansu", mode = "0755") -> Map[Any] {
  {path: entry_path, mode: mode, sha256: DIGEST, bytes: 8}
}

pure link_entry(entry_path: Str, target: Str) -> Map[Any] {
  {path: entry_path, link: target}
}

pure native_document(changes: Map[Any]) -> Map[Any] {
  var document: Map[Any] = {
    schema: 2,
    workload: "tansu",
    environment: "disposable",
    kind: "native",
    source_revision: REVISION,
    release: RELEASE,
    archive: {path: "tansu.tar.gz", sha256: DIGEST, bytes: 128},
    tree_sha256: ONE_FILE_TREE,
    files: [file_entry()],
    entry: {executable: "tansu"},
    values: {vars: {PORT: "8080"}, secrets: ["DEPLOY_TOKEN"]},
    built_at: "2026-12-12T00:00:00Z",
  }
  for {key, value} in changes {
    document[key] = value
  }
  document
}

pure container_document(changes: Map[Any]) -> Map[Any] {
  var document = native_document(changes)
  document["kind"] = "container"
  if "entry" not in changes.keys() {
    document["entry"] = {image: IMAGE, user: "65532:65532"}
  }
  document
}

pure without(document: Map[Any], key: Str) -> Map[Any] {
  var out: Map[Any] = {}
  for {key: name, value} in document {
    if name != key {
      out[name] = value
    }
  }
  out
}

proc descriptor_path(dir: Path, document: Map[Any]) [fs, error] -> Result[Path] {
  let target = fp"{dir}/descriptor.json"
  target.write(json.encode(document)?)?
  Ok(target)
}

proc load(dir: Path, document: Map[Any]) [fs, time, error] -> Result[records.Descriptor] {
  Ok(records.load_descriptor(descriptor_path(dir, document)?)?)
}

proc refusal(dir: Path, document: Map[Any]) [fs, time, error] -> Result[Str] {
  match records.load_descriptor(descriptor_path(dir, document)?) {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message)
  }
}

test descriptors_load { |ctx|
  let scratch = test.temp_dir(ctx)?
  let native = load(scratch, native_document({}))?
  assert native.kind == "native" and native.executable == "tansu" and native.image == null
  assert records.descriptor_label(native) == f"tansu:disposable#{RELEASE}"
  let container = load(scratch, container_document({}))?
  assert container.kind == "container" and container.executable == null and container.image == IMAGE
  let linked = load(scratch, native_document({files: [file_entry(), link_entry("current-bin", "tansu")], tree_sha256: LINKED_TREE}))?
  let link = [item for item in linked.files if item.path == "current-bin"]
  assert link.len() == 1 and link[0].link == "tansu" and link[0].mode == "0777" and link[0].bytes == 5
}

test tree_digest_matches_the_recorded_digest {
  let files = [records.DescriptorFile(path: "tansu", mode: "0755", sha256: DIGEST, bytes: 8, link: null)]
  assert records.tree_sha256(files) == ONE_FILE_TREE
}

test descriptor_refusals { |ctx|
  let scratch = test.temp_dir(ctx)?
  let empty: List[Any] = []
  let cases: List[List[Any]] = [
    [native_document({schema: 1}), "schema: schema 1 is the legacy descriptor format"],
    [native_document({schema: 3}), "schema: unsupported schema 3"],
    [native_document({worker_prefix: "worker"}), "document.worker_prefix: unknown key"],
    [without(native_document({}), "release"), "document.release: missing required field"],
    [native_document({workload: "Tansu"}), "workload: expected a lower-case workload id"],
    [native_document({kind: "workerd"}), "kind: expected 'native' or 'container'"],
    [native_document({source_revision: "xyz"}), "source_revision: expected a 40-hex revision"],
    [native_document({release: "cccccccccccc"}), "release: release must be the source revision prefix"],
    [native_document({archive: {path: "/tmp/x.tar.gz", sha256: DIGEST, bytes: 1}}), "archive.path: expected a relative path"],
    [native_document({archive: {path: "../x.tar.gz", sha256: DIGEST, bytes: 1}}), "archive.path: path contains an empty, current or parent component"],
    [native_document({archive: {path: "x.tar.gz", sha256: "zz", bytes: 1}}), "archive.sha256: expected a 64-hex digest"],
    [native_document({archive: {path: "x.tar.gz", sha256: DIGEST, bytes: 0}}), "archive.bytes: expected an integer of at least 1"],
    [native_document({files: [file_entry(), file_entry()]}), "files[1].path: duplicate file 'tansu'"],
    [native_document({tree_sha256: DIGEST}), "tree_sha256: tree digest does not match the listed files"],
    [native_document({files: empty, tree_sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}), "files: a native artifact carries at least one file"],
    [native_document({entry: {executable: "missing"}}), "entry.executable: 'missing' is not in files"],
    [native_document({tree_sha256: "x"}), "tree_sha256: expected a 64-hex digest"],
    [native_document({files: [file_entry(), link_entry("current-bin", "/tansu")]}), "files[1].link: expected a relative path"],
    [native_document({files: [file_entry(), link_entry("current-bin", "../tansu")]}), "files: link 'current-bin' points outside the listed tree"],
    [native_document({files: [file_entry(), link_entry("current-bin", "missing")]}), "files: link 'current-bin' points outside the listed tree"],
    [native_document({entry: {executable: "tansu", image: "x@sha256:" + DIGEST}}), "entry: a native artifact names an executable, not an image"],
    [container_document({entry: {image: "registry.example.com/app:latest", user: "u"}}), "entry.image: expected a digest-pinned image"],
    [container_document({entry: {executable: "tansu", image: "x@sha256:" + DIGEST, user: "u"}}), "entry: a container artifact names an image, not an executable"],
    [native_document({values: {vars: {DEPLOY_TOKEN: "abc"}, secrets: empty}}), "values.vars.DEPLOY_TOKEN: must not carry a secret value"],
    [native_document({values: {vars: {DEPLOY_TOKEN: "x"}, secrets: ["DEPLOY_TOKEN"]}}), "values.vars.DEPLOY_TOKEN: must not carry a secret value"],
    [native_document({values: {vars: {port: "x"}, secrets: empty}}), "values.vars.port: expected an upper-case variable name"],
    [native_document({built_at: "yesterday"}), "built_at: expected an ISO timestamp"],
    [native_document({built_at: "2026-02-30T00:00:00Z"}), "built_at: expected an ISO timestamp"],
  ]
  for item in cases {
    let document = item[0].require(Map[Any])?
    let expected = item[1].require(Str)?
    let found = refusal(scratch, document)?
    assert f"descriptor.json: {expected}" in found, f"{expected} -> {found}"
  }
}

test descriptor_tree_shape_refusals { |ctx|
  let scratch = test.temp_dir(ctx)?
  let sorted_tree = records.tree_sha256([
    records.DescriptorFile(path: "tansu", mode: "0644", sha256: DIGEST, bytes: 8, link: null),
  ])
  assert (refusal(scratch, native_document({files: [file_entry(mode: "0644")], tree_sha256: sorted_tree}))?).ends_with("entry.executable: 'tansu' is not executable")
  let link_tree = records.tree_sha256([
    records.DescriptorFile(path: "tansu", mode: "0755", sha256: DIGEST, bytes: 8, link: null),
    records.DescriptorFile(path: "tansu-link", mode: "0777", sha256: hash.sha256(bytes.from_text("tansu")).hex(), bytes: 5, link: "tansu"),
  ])
  let document = native_document({files: [file_entry(), link_entry("tansu-link", "tansu")], tree_sha256: link_tree, entry: {executable: "tansu-link"}})
  assert (refusal(scratch, document)?).ends_with("entry.executable: 'tansu-link' is a link, not a file")
  for stamp in ["2026-12-12", "2026-12-12T00:00", "2026-12-12 10:11:12.123456+01:00", "2026-12-12T00:00:00+0000"] {
    assert refusal(scratch, native_document({built_at: stamp}))? == "", stamp
  }
}

test bind_and_verify { |ctx|
  let scratch = test.temp_dir(ctx)?
  let inv = inventory.load(fs.cwd()?)?
  let descriptor = load(scratch, native_document({}))?
  let disposable = records.resolve_target("tansu", "disposable", "threadripper", true, inv)?
  assert records.label(disposable) == "tansu:disposable@threadripper"
  assert records.bind(descriptor, disposable) is Ok(_)
  let production = records.resolve_target("tansu", "production", "threadripper", false, inv)?
  match records.bind(descriptor, production) {
    Ok(_) => assert false, "environment substitution accepted"
    Err(error) => assert "'disposable' does not match the deployment target 'production'" in error.message
  }
  let swapped = load(scratch, native_document({workload: "stats"}))?
  match records.bind(swapped, disposable) {
    Ok(_) => assert false, "workload substitution accepted"
    Err(error) => assert error.message.ends_with("workload: 'stats' does not match the deployment target 'tansu'")
  }
  assert records.verify_archive(descriptor, DIGEST, 128) is Ok(_)
  match records.verify_archive(descriptor, "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", 128) {
    Ok(_) => assert false
    Err(error) => assert error.message.ends_with("archive.sha256: archive digest does not match the descriptor")
  }
  match records.verify_archive(descriptor, DIGEST, 129) {
    Ok(_) => assert false
    Err(error) => assert error.message.ends_with("archive.bytes: archive size does not match the descriptor")
  }
}

pure target_refusal(result: Result[records.Target, check.RecordError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => error.message
  }
}

test resolve_target_rules { |ctx|
  let scratch = test.temp_dir(ctx)?
  let inv = inventory.load(fs.cwd()?)?
  assert target_refusal(records.resolve_target("tansu", "production", "threadripper", true, inv)) == "target: disposable: a production target must not be disposable"
  assert target_refusal(records.resolve_target("nope", "disposable", "threadripper", true, inv)) == "target: workload: unknown workload 'nope'"
  assert target_refusal(records.resolve_target("tansu", "disposable", "sentry", true, inv)) == "target: host: host 'sentry' is not managed"
  assert target_refusal(records.resolve_target("tansu", "disposable", "stuff-primary", true, inv)) == "target: host: host 'stuff-primary' serves no 'tansu' resource"
  assert target_refusal(records.resolve_target("tansu", "Bad", "threadripper", true, inv)) == "target: environment: expected a lower-case environment id"
  let source = fp"{scratch}/target.toml"
  source.write("workload = \"tansu\"\nenvironment = \"disposable\"\nhost = \"threadripper\"\ndisposable = true\n")?
  assert records.label(records.read_toml_target(source, inv)?) == "tansu:disposable@threadripper"
  source.write("workload = \"tansu\"\nenvironment = \"disposable\"\nhost = \"threadripper\"\n")?
  assert target_refusal(records.read_toml_target(source, inv)) == f"{source}: target.disposable: missing required field"
}

test ambiguous_workload {
  let inv = inventory.load(fs.cwd()?)?
  let host = inv.hosts.get("threadripper")?
  let scopes: Map[inventory.Scope] = {
    w: inventory.Scope(id: "w", kind: "deployment", description: "w", hosts: ["threadripper"], production_apply: true),
    s: inventory.Scope(id: "s", kind: "deployment", description: "s", hosts: ["threadripper"], production_apply: true),
  }
  let resources: Map[inventory.Resource] = {
    a: inventory.Resource(id: "a", scope: "w", kind: "service", host: "threadripper", name: "a", owner: "other", writer: "x", legacy_writer: null, removal_item: null, state: "active", apply: false, evidence: "e"),
    b: inventory.Resource(id: "b", scope: "s", kind: "service", host: "threadripper", name: "b", owner: "w", writer: "x", legacy_writer: null, removal_item: null, state: "active", apply: false, evidence: "e"),
  }
  let hosts: Map[inventory.Host] = {threadripper: host}
  let custom = inventory.Inventory(root: inv.root, hosts:, scopes:, resources:)
  assert target_refusal(records.resolve_target("w", "disposable", "threadripper", true, custom)) == "target: workload: workload 'w' names both a scope and an owner"
}

const NATIVE_HEAD = "schema = 2\nworkload = \"tansu\"\n\n[[environments]]\nname = \"disposable\"\nhost = \"threadripper\"\ndisposable = true\nkind = \"native\"\nroot = \"/opt/tansu\"\nservices = [\"tansu\"]\nretain = 2\n"
const NATIVE_TAIL = "[[environments.config]]\npath = \"/etc/tansu.env\"\nmode = \"0644\"\ncontent = \"\"\"PORT=8080\n\"\"\"\n[environments.probe]\ncommand = \"probe-tansu\"\nexpect = \"ok\"\ntimeout = 5\n"
const CONTAINER_RECORD = "schema = 2\nworkload = \"nanoshop\"\n\n[[environments]]\nname = \"dev\"\nhost = \"threadripper\"\ndisposable = true\nkind = \"container\"\nmode = \"dev\"\ncontainer = \"nanoshop-native\"\nport = 18464\nhealth_host = \"shop.17166969.xyz\"\ninstall_root = \"/var/lib/iac/nanoshop-native\"\nstaging_root = \"/home/josh/.cache/nanoshop-native\"\nactivator = [\"sh\", \"{stage}/activate_linux.sh\", \"{release}\", \"{stage}\", \"{image}\", \"{image_id}\"]\nmounts = [\"/opt/nanoshop/release\", \"/etc/nanoshop/config.json\", \"/state\", \"/tmp\"]\n[environments.probe]\ncommand = \"curl -fsS -H 'Host: {health_host}' http://127.0.0.1:{port}/healthz\"\nexpect = '\"ok\":true'\ntimeout = 10\nrelease_field = \"release\"\n"

# A native record: extra keys go before the sub-tables, tables after them.
pure native_record(keys = "", tables = "") -> Str {
  NATIVE_HEAD + keys + NATIVE_TAIL + tables
}

proc write_record(dir: Path, name: Str, text: Str) [fs, error] -> Result[Path] {
  let root = fp"{dir}/{name}"
  fp"{root}/inventory/workloads".mkdir(parents: true)?
  fp"{root}/inventory/workloads/{name}.toml".write(text)?
  Ok(root)
}

proc native(dir: Path, text: Str) [fs, error] -> Result[records.Desired] {
  let inv = inventory.load(fs.cwd()?)?
  match records.load_workload(write_record(dir, "tansu", text)?, "tansu", "disposable", inv)? {
    records.Native(desired) => Ok(desired)
    records.Container(_) => Err(error.failure("expected a native workload"))
  }
}

proc workload_refusal(dir: Path, name: Str, environment: Str, text: Str) [fs, error] -> Result[Str] {
  let inv = inventory.load(fs.cwd()?)?
  let root = write_record(dir, name, text)?
  match records.load_workload(root, name, environment, inv) {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message.replace(f"{root}/inventory/workloads/{name}.toml: ", with: ""))
  }
}

proc native_refusal(dir: Path, text: Str) [fs, error] -> Result[Str] {
  workload_refusal(dir, "tansu", "disposable", text)
}

test native_workload { |ctx|
  let scratch = test.temp_dir(ctx)?
  let desired = native(scratch, native_record())?
  assert records.label(desired.target) == "tansu:disposable@threadripper"
  assert desired.root == "/opt/tansu" and desired.services == ["tansu"] and desired.retain == 2
  assert desired.probe.expect == "ok" and desired.restart == null and desired.restart_on_release and desired.account == null
  let restarted = native(scratch, native_record(tables: "[environments.restart]\ncommand = \"stuff-restart {service}\"\ntimeout = 3600\n"))?
  assert restarted.restart == records.Restart(command: "stuff-restart {service}", timeout: 3600)
  assert !native(scratch, native_record(keys: "restart_on_release = false\n"))?.restart_on_release
  let prepared = native(scratch, native_record(tables: "[environments.account]\nname = \"tansu\"\nhome = \"/var/lib/tansu\"\n[[environments.secret]]\npath = \"/etc/tansu/stats.env\"\nowner = \"root:tansu\"\nmode = \"0640\"\n"))?
  assert prepared.account == records.Account(name: "tansu", home: "/var/lib/tansu")
  assert prepared.secrets == [records.SecretFile(path: "/etc/tansu/stats.env", owner: "root:tansu", mode: "0640")]
}

test committed_workloads {
  let root = fs.cwd()?
  let inv = inventory.load(root)?
  match records.load_workload(root, "stuff", "vm-watchdog", inv)? {
    records.Native(desired) => {
      assert desired.restart_on_release
      assert [entry for entry in desired.config if "/opt/stuff-vm-watchdog/current/" in entry.content].len() > 0
    }
    records.Container(_) => assert false
  }
  for file in fs.children(fp"{root}/inventory/workloads")? {
    let name = file.name.replace(".toml", with: "")
    let record = records.read_workload(root, name)?
    assert records.environments_of(record)? == records.workload_environments(root, name)?
    for environment in records.workload_environments(root, name)? {
      assert records.load_environment(record, environment, inv)? == records.load_workload(root, name, environment, inv)?
    }
  }
}

test restart_refusals { |ctx|
  let scratch = test.temp_dir(ctx)?
  let cases = [
    ["command = \"stuff-restart\"\ntimeout = 900", "environments.restart.command: restart command must contain {service}"],
    ["command = \"stuff-restart {name} {service}\"\ntimeout = 900", "environments.restart.command: unknown placeholder {name}"],
    ["command = \"stuff-restart {service\"\ntimeout = 900", "environments.restart.command: unbalanced placeholder braces"],
    ["command = \"\"\ntimeout = 900", "environments.restart.command: expected a non-empty string"],
    ["command = 1\ntimeout = 900", "environments.restart.command: expected a non-empty string"],
    ["command = \"r {service}\"\ntimeout = 0", "environments.restart.timeout: expected an integer of at least 1"],
    ["command = \"r {service}\"\ntimeout = 3601", "environments.restart.timeout: expected an integer of at most 3600"],
    ["command = \"r {service}\"\ntimeout = true", "environments.restart.timeout: expected an integer of at least 1"],
    ["command = \"r {service}\"\ntimeout = \"900\"", "environments.restart.timeout: expected an integer of at least 1"],
    ["command = \"r {service}\"\ntimeout = 900\nextra = \"x\"", "environments.restart.extra: unknown key"],
    ["timeout = 900", "environments.restart.command: missing required field"],
    ["command = \"r {service}\"", "environments.restart.timeout: missing required field"],
  ]
  for item in cases {
    assert native_refusal(scratch, native_record(tables: f"[environments.restart]\n{item[0]}\n"))? == item[1], item[0]
  }
}

test native_refusals { |ctx|
  let scratch = test.temp_dir(ctx)?
  let swap = native_record().replace("content = \"\"\"PORT=8080\n\"\"\"", with: "content = \"\"\"command=/opt/tansu/current/tansu\n\"\"\"")
  for value in ["\"false\"", "0", "1"] {
    assert native_refusal(scratch, native_record(keys: f"restart_on_release = {value}\n"))? == "environments.restart_on_release: expected a boolean"
  }
  for content in ["command=/opt/tansu/current/tansu", "command=/opt/tansu/current", "exec /opt/tansu/current/bin/run --serve"] {
    let text = native_record(keys: "restart_on_release = false\n").replace("PORT=8080", with: content)
    assert native_refusal(scratch, text)?.starts_with("restart_on_release: config '/etc/tansu.env' runs from /opt/tansu/current, so a release change must restart")
    assert native_refusal(scratch, text.replace("restart_on_release = false", with: "restart_on_release = true"))? == ""
  }
  let other = native_record(keys: "restart_on_release = false\n").replace("PORT=8080", with: "command=/opt/other/current/run\nlog=/opt/tansu/current-log\nroot=/opt/tansu/releases/x")
  assert native_refusal(scratch, other)? == ""
  assert native_refusal(scratch, swap)? == ""
  assert native_refusal(scratch, native_record().replace("workload = \"tansu\"", with: "workload = \"stats\""))? == "workload: workload 'stats' does not match file 'tansu'"
  assert workload_refusal(scratch, "tansu", "production", native_record())? == "environments: expected exactly one 'production' environment"
  assert native_refusal(scratch, native_record().replace("host = \"threadripper\"", with: "host = \"stuff-primary\""))? == "host: host 'stuff-primary' serves no 'tansu' resource"
  assert workload_refusal(scratch, "tansu", "production", native_record().replace("name = \"disposable\"", with: "name = \"production\""))? == "disposable: a production target must not be disposable"
  assert native_refusal(scratch, native_record().replace("root = \"/opt/tansu\"", with: "root = \"/opt\""))? == "root: root must name a workload directory below a base"
  assert native_refusal(scratch, native_record().replace("path = \"/etc/tansu.env\"", with: "path = \"/opt/tansu/env\""))? == "config.path: config '/opt/tansu/env' must live outside the release root"
  let inv = inventory.load(fs.cwd()?)?
  match records.load_workload(fp"{scratch}/empty", "tansu", "disposable", inv) {
    Ok(_) => assert false
    Err(error) => assert error.message.ends_with("tansu.toml: file: missing")
  }
}

test preparation_refusals { |ctx|
  let scratch = test.temp_dir(ctx)?
  let secret = "path = \"/etc/tansu/stats.env\"\nowner = \"root:tansu\"\nmode = \"0640\"\n"
  let cases = [
    ["[environments.account]\nname = \"Tansu\"\nhome = \"/var/lib/tansu\"\n", "environments.account.name: expected a lower-case account name of at most 32 characters"],
    ["[environments.account]\nname = \"tansu\"\nhome = \"var/lib\"\n", "environments.account.home: expected an absolute path without empty components"],
    ["[environments.account]\nname = \"tansu\"\n", "environments.account.home: missing required field"],
    ["[[environments.secret]]\n" + secret.replace("0640", with: "0644"), "environments.secret[0].mode: expected a four-digit octal mode with no access for others"],
    ["[[environments.secret]]\n" + secret.replace("root:tansu", with: "root"), "environments.secret[0].owner: expected USER:GROUP"],
    ["[[environments.secret]]\n" + secret.replace("stats.env", with: "$(id).env"), "environments.secret[0].path: expected letters, digits, '.', '_', '-' and '/' only"],
    ["[[environments.secret]]\n" + secret + "[[environments.secret]]\n" + secret, "environments.secret: each secret path appears once"],
    ["[[environments.secret]]\n" + secret.replace("/etc/tansu/stats.env", with: "/etc/synth.env"), "environments.secret[0].path: a secret cannot also be a rendered config file"],
  ]
  for item in cases {
    let text = native_record(tables: item[0]).replace("path = \"/etc/tansu.env\"", with: "path = \"/etc/synth.env\"")
    assert native_refusal(scratch, text)? == item[1], item[1]
  }
}

proc container(dir: Path, text: Str) [fs, error] -> Result[records.ContainerDesired] {
  let inv = inventory.load(fs.cwd()?)?
  match records.load_workload(write_record(dir, "nanoshop", text)?, "nanoshop", "dev", inv)? {
    records.Container(desired) => Ok(desired)
    records.Native(_) => Err(error.failure("expected a container workload"))
  }
}

proc container_refusal(dir: Path, text: Str) [fs, error] -> Result[Str] {
  workload_refusal(dir, "nanoshop", "dev", text)
}

test container_workload { |ctx|
  let scratch = test.temp_dir(ctx)?
  let desired = container(scratch, CONTAINER_RECORD)?
  assert records.label(desired.target) == "nanoshop:dev@threadripper"
  assert desired.mode == "dev" and desired.container == "nanoshop-native" and desired.port == 18464
  assert desired.mounts[0] == "/opt/nanoshop/release" and desired.probe.release_field == "release"
  assert desired.probe.command == "curl -fsS -H 'Host: shop.17166969.xyz' http://127.0.0.1:18464/healthz"
  let backup = "[environments.backup]\npath = \"/state/backup.tar\"\nexport = \"make-backup\"\nrestore = \"load-backup\"\ntimeout = 60\n"
  let saved = container(scratch, CONTAINER_RECORD + backup)?
  assert saved.backup == records.Backup(path: "/state/backup.tar", export: "make-backup", restore: "load-backup", timeout: 60, settle: null, keep: null)
  let settled = container(scratch, CONTAINER_RECORD + backup + "settle = \"drop-previous\"\nkeep = 3\n")?
  guard let kept = settled.backup else {
    assert false, "backup missing"
    return
  }
  assert kept.settle == "drop-previous"
  assert kept.keep == 3
  let none = container_refusal(scratch, CONTAINER_RECORD + backup + "keep = 0\n")?
  assert "environments.backup.keep" in none or "backup.keep" in none, none
}

test container_refusals { |ctx|
  let scratch = test.temp_dir(ctx)?
  let first = "[environments.probe]"
  let backup = "[environments.backup]\npath = \"/state/backup.tar\"\nexport = \"make-backup\"\nrestore = \"load-backup\"\ntimeout = 60\n"
  let cases = [
    [CONTAINER_RECORD.replace(first, with: "root = \"/opt/tansu\"\n" + first), "environments.root: unknown key"],
    [CONTAINER_RECORD.replace("activator = [\"sh\", \"{stage}/activate_linux.sh\", \"{release}\", \"{stage}\", \"{image}\", \"{image_id}\"]\n", with: ""), "environments.activator: missing required field"],
    [CONTAINER_RECORD.replace("{stage}/activate_linux.sh", with: "{stage}/activate-{nope}.sh"), "environments.activator[1]: unknown placeholder {nope}"],
    [CONTAINER_RECORD.replace("mounts = [\"/opt/nanoshop/release\",", with: "mounts = [\"opt/nanoshop/release\","), "environments.mounts[0]: expected an absolute path without empty components"],
    [CONTAINER_RECORD.replace("\"/etc/nanoshop/config.json\"", with: "\"/opt/nanoshop/release\""), "environments.mounts[1]: duplicate mount '/opt/nanoshop/release'"],
    [CONTAINER_RECORD.replace("port = 18464", with: "port = 70000"), "port: port must be a TCP port"],
    [CONTAINER_RECORD.replace("release_field = \"release\"", with: "release_field = \"not a key\""), "environments.probe.release_field: release field must be a JSON key"],
    [CONTAINER_RECORD.replace(first, with: "restart_on_release = false\n" + first), "environments.restart_on_release: unknown key"],
    [CONTAINER_RECORD + "[environments.restart]\ncommand = \"stuff-restart {service}\"\ntimeout = 900\n", "environments.restart: unknown key"],
    [CONTAINER_RECORD.replace(first, with: "release_field = \"release\"\n" + first), "environments.release_field: unknown key"],
    [CONTAINER_RECORD + backup.replace("\"/state/backup.tar\"", with: "\"state/backup.tar\""), "environments.backup.path: expected an absolute path without quotes or empty, current or parent components"],
    [CONTAINER_RECORD + backup.replace("\"/state/backup.tar\"", with: "\"/state/../backup.tar\""), "environments.backup.path: expected an absolute path without quotes or empty, current or parent components"],
    [CONTAINER_RECORD + backup.replace("\"/state/backup.tar\"", with: "\"/state/it's.tar\""), "environments.backup.path: expected an absolute path without quotes or empty, current or parent components"],
    [CONTAINER_RECORD + backup.replace("timeout = 60", with: "timeout = 0"), "environments.backup.timeout: expected an integer of at least 1"],
    [CONTAINER_RECORD + backup + "settle = 1\n", "environments.backup.settle: expected a non-empty string"],
    [CONTAINER_RECORD + backup + "extra = \"x\"\n", "environments.backup.extra: unknown key"],
  ]
  for item in cases {
    assert container_refusal(scratch, item[0])? == item[1], item[1]
  }
}
