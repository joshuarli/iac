# Delegation contract tests. They read sibling repository checkouts at the revisions pinned in
# tests/fixtures/delegation/integration.toml, so they are not part of the default test roots; run them with
# `make delegation`.
#
# IAC_SIBLINGS holds colon-separated roots (default: ~/repos) searched for REPOSITORY/.work/wt/WORKTREE, and
# IAC_SIBLING_<SCOPE> names one checkout directly. IAC_REQUIRE_SIBLINGS=1 turns an absent checkout into a failure;
# a checkout at another revision always fails. IAC_HOSTED_PUBLIC_ONLY=1 exempts the private discover checkout.
use inventory

const SIBLINGS_ENV = "IAC_SIBLINGS"
const REQUIRE_ENV = "IAC_REQUIRE_SIBLINGS"
const PUBLIC_ONLY_ENV = "IAC_HOSTED_PUBLIC_ONLY"
const OVERRIDE_PREFIX = "IAC_SIBLING_"
const SIBLING_SCOPES = ["stats", "stuff", "discover", "usr"]
const SYSTEM_PATH = "/usr/sbin:/sbin:/usr/bin:/bin"
const REVISION = rx"^[0-9a-f]{40}$"
const FIXTURES = "tests/fixtures/delegation"
const ZEROS = "0000000000000000000000000000000000000000"

# The four delegating applications, in the order the contract names their scopes.
enum App { Stats, Stuff, Discover, Usr }

enum Kind { Workload, Data, Make, Sh }

type SiblingFile = {location: Str, kind: Kind}

pure apps() -> List[App] {
  [Stats, Stuff, Discover, Usr]
}

pure scope_of(app: App) -> Str {
  match app {
    Stats => "stats"
    Stuff => "stuff"
    Discover => "discover"
    Usr => "usr"
  }
}

# The host the accepted recipe names for the application's scope; none for a scope-only recipe.
pure host_of(app: App) -> Str {
  match app {
    Stats => "lisa"
    Stuff => ""
    Discover => "lisa"
    Usr => ""
  }
}

pure files_of(app: App) -> List[SiblingFile] {
  match app {
    Stats => [
      SiblingFile(location: "deploy/deploy-host.sh", kind: Workload),
      SiblingFile(location: "deploy/observer/deploy.sh", kind: Workload),
      SiblingFile(location: "deploy/native/recovery-deploy.sh", kind: Workload),
      SiblingFile(location: "deploy/native/deploy.sh", kind: Workload),
      SiblingFile(location: "deploy/hosts.json", kind: Data),
    ]
    Stuff => [SiblingFile(location: "Makefile", kind: Make)]
    Discover => [
      SiblingFile(location: "Makefile", kind: Make),
      SiblingFile(location: "deploy/workerd/deploy.sh", kind: Workload),
    ]
    Usr => [
      SiblingFile(location: "tailscale/Makefile", kind: Make),
      SiblingFile(location: "host/setup-deploy", kind: Sh),
    ]
  }
}

# The repository root: this file is REPOSITORY/tests/delegation/FILE, however the runner names it.
proc repo_root(file: Path) [fs, error] -> Result[Path] {
  Ok(file.resolve()?.parent().parent().parent())
}

# ---- The integration contract ---------------------------------------------------------------------------------

error ContractError = Refused(message: Str)

type Contract = {scope: Str, repository: Str, worktree: Str, remote: Str, revision: Str}
type Entry = {repository: Str, worktree: Str, remote: Str, revision: Str}
type Document = {schema: Int, scopes: Map[Entry]}

pure refused(message: Str) -> ContractError {
  ContractError.Refused(message: message)
}

pure scope_contract(scope: Str, entry: Entry) -> Result[Contract, ContractError] {
  let given = [
    {field: "repository", value: entry.repository},
    {field: "worktree", value: entry.worktree},
    {field: "remote", value: entry.remote},
    {field: "revision", value: entry.revision},
  ]
  let missing = [item.field for item in given if item.value == ""]
  if !missing.is_empty() {
    return Err(refused(f"scopes.{scope} is missing {missing.join(", ")}"))
  }
  if !REVISION.matches(entry.revision) {
    return Err(refused(f"scopes.{scope}.revision must be a full 40-character revision"))
  }
  Ok(Contract(scope: scope, repository: entry.repository, worktree: entry.worktree, remote: entry.remote, revision: entry.revision))
}

proc load_contracts(root: Path) [fs, error] -> Result[Map[Contract], ContractError] {
  let source = fp"{root}/{FIXTURES}/integration.toml"
  let text = match source.read_text() {
    Ok(found) => found
    Err(error) => {
      return Err(refused(f"{source}: {error.message}"))
    }
  }
  let data = match toml.decode(text) {
    Ok(found) => found
    Err(error) => {
      return Err(refused(f"{source}: {error.message}"))
    }
  }
  let document = match data.require_exact(Document) {
    Ok(found) => found
    Err(error) => {
      return Err(refused(f"{source}: {error.message}"))
    }
  }
  if document.schema != 1 {
    return Err(refused(f"{source}: schema is not 1"))
  }
  if (document.scopes.keys() |> sort()) != (SIBLING_SCOPES |> sort()) {
    return Err(refused(f"{source}: scopes must name {SIBLING_SCOPES.join(", ")}"))
  }
  var contracts: Map[Contract] = {}
  for scope in SIBLING_SCOPES {
    let entry = match document.scopes.get(scope) {
      Ok(found) => found
      Err(error) => {
        return Err(refused(f"{source}: {error.message}"))
      }
    }
    match scope_contract(scope, entry) {
      Ok(found) => contracts[scope] = found
      Err(error) => {
        return Err(refused(f"{source}: {error.message}"))
      }
    }
  }
  Ok(contracts)
}

proc home_path(value: Str) [env] -> Path {
  if value == "~" or value.starts_with("~/") {
    return Path((env.get("HOME") ?? "") + value.byte_slice(1, length: value.byte_len() - 1))
  }
  Path(value)
}

# The checkout for a contract: the scope's override, else the first root holding it; null when absent.
proc resolve_sibling(contract: Contract, roots: List[Path], override: Str) [env, fs, error] -> Result[Path?, ContractError] {
  if override != "" {
    let named = home_path(override)
    if !(named.is_dir() ?? false) {
      return Err(refused(f"{OVERRIDE_PREFIX}{contract.scope.upper()} points at {named}, which is not a directory"))
    }
    return Ok(named)
  }
  for root in roots {
    let candidate = fp"{root}/{contract.repository}/.work/wt/{contract.worktree}"
    if candidate.is_dir() ?? false {
      return Ok(candidate)
    }
  }
  Ok(null)
}

proc checkout_revision(checkout: Path) [process, error] -> Result[Str, ContractError] {
  let out = try run.capture --text git -C $checkout rev-parse HEAD
  match out {
    Ok(found) => if found.status.ok {
      Ok(found.stdout.trim())
    } else {
      let detail = found.stderr.trim()
      Err(refused(f"cannot read the revision at {checkout}: {if detail == "" { "git failed" } else { detail }}"))
    }
    Err(error) => Err(refused(f"cannot read the revision at {checkout}: {error.message}"))
  }
}

proc verify_revision(contract: Contract, checkout: Path) [process, error] -> Result[Unit, ContractError] {
  let head = checkout_revision(checkout)?
  if head != contract.revision {
    return Err(refused(f"{contract.scope}: {checkout} is at {head}, expected {contract.revision} from {FIXTURES}/integration.toml"))
  }
  Ok()
}

# ---- Contract text helpers ------------------------------------------------------------------------------------

pure stats_mapping() -> Str {
  [
    "field() {",
    "  printf '%s\\n' \"$inventory\" | jaq -r --arg host \"$name\" --arg field \"$1\" \".hosts[] | select(.id == \\$host) | .[\\$field] // \\\"\\\"\"",
    "}",
    "transport=$(field transport)",
    "init=$(field init)",
    "elevate=$(field elevate)",
    "ssh=$(field ssh)",
    "ssh_config=$(field ssh_config)",
    "ssh_host=$(field ssh_host)",
    "placement=$(field placement)",
    "target=$(jaq -er --arg host \"$name\" \".hosts[\\$host].target\" \"$STATS_MANIFEST\")",
    "case \"$transport\" in",
    "  ssh|ssh_config|guest_ssh) ;;",
    "  *) printf 'deploy: %s has unsupported transport %s\\n' \"$name\" \"$transport\" >&2; exit 1 ;;",
    "esac",
    "case \"$init\" in",
    "  openrc|systemd) ;;",
    "  *) printf 'deploy: %s has unsupported init %s\\n' \"$name\" \"$init\" >&2; exit 1 ;;",
    "esac",
    "elevate_raw=$elevate",
    "case \"$elevate\" in",
    "  sudo|doas) ;;",
    "  root|none) elevate= ;;",
    "  *) printf 'deploy: %s has unsupported elevation %s\\n' \"$name\" \"$elevate\" >&2; exit 1 ;;",
    "esac",
    "printf 'name=%s\\n' \"$name\"",
    "printf 'transport=%s\\n' \"$transport\"",
    "printf 'init=%s\\n' \"$init\"",
    "printf 'elevate=%s\\n' \"$elevate\"",
    "printf 'elevate_raw=%s\\n' \"$elevate_raw\"",
    "printf 'ssh=%s\\n' \"$ssh\"",
    "printf 'ssh_config=%s\\n' \"$ssh_config\"",
    "printf 'ssh_host=%s\\n' \"$ssh_host\"",
    "printf 'placement=%s\\n' \"$placement\"",
    "printf 'target=%s\\n' \"$target\"",
    "",
  ].join("\n")
}

pure stats_command(block: Str) -> Str {
  "set -eu\nname=$1\niac_scope=stats\niac_host=$name\n" + block + "\n" + stats_mapping()
}

# The Makefile recipe an application carries: the block, one shell line per source line, with make's $ doubled.
pure make_recipe(block: Str, scope: Str, host: Str) -> Str {
  let body = [line.replace("$", with: "$$") for line in block.lines() if line != ""]
  var parts: List[Str] = []
  for index, line in body {
    parts += [if index == body.len() - 1 { line } else { f"{line};" }]
  }
  let joined = parts.join(" \\\n\t")
  f"\t@set -eu; iac_scope={scope}; iac_host={host}; \\\n\t{joined}"
}

pure normalize(text: Str) -> Str {
  text.replace("$$", with: "$").replace("\\\n", with: " ").fields().join(" ")
}

# ---- Running the contract -------------------------------------------------------------------------------------

type Ran = {code: Int, stdout: Str, stderr: Str}

# Run argv in cwd with exactly the given NAME=VALUE environment.
proc execute(cwd: Path, pairs: List[Str], argv: List[Str]) [env, fs, process, error] -> Result[Ran] {
  let out = cd (cwd) { run.capture --text /usr/bin/env -i @pairs @argv }?
  Ok(Ran(code: out.status.exit_code()?, stdout: out.stdout, stderr: out.stderr))
}

pure pairs_of(values: Map[Str]) -> List[Str] {
  var words: List[Str] = []
  for {key: name, value: text} in values {
    words += [f"{name}={text}"]
  }
  words |> sort()
}

# The scratch tree one contract test works in.
type Rig = {root: Path, tools: Path, base_path: Str, log: Path, inventory_file: Path, block: Path, block_text: Str, loaded: inventory.Inventory}

pure host_json(host: inventory.Host) -> Map[Any] {
  let document: Map[Any] = {
    id: host.id,
    kind: host.kind,
    managed: host.managed,
    transport: host.transport,
    init: host.init,
    elevate: host.elevate,
    tailnet: host.tailnet,
    placement: host.placement,
    provisioner_profile: host.provisioner_profile,
    provisioner_revision: host.provisioner_revision,
    ssh: host.ssh,
    ssh_config: host.ssh_config,
    ssh_host: host.ssh_host,
    port: host.port,
    key_reference: host.key_reference,
    known_hosts_reference: host.known_hosts_reference,
    host_key_alias: host.host_key_alias,
    runner: host.runner,
    jump: host.jump,
  }
  if host.container == null {
    document
  } else {
    {...document, container: host.container}
  }
}

# The inventory document `iac inventory --json` prints, less its resources, which the contract never reads.
pure inventory_json(loaded: inventory.Inventory, schema: Int) -> Map[Any] {
  {
    schema: schema,
    hosts: [host_json(host) for host in loaded.hosts.values()],
    scopes: [scope for scope in loaded.scopes.values()],
  }
}

proc make_rig(root: Path, dir: Path) [env, fs, process, error] -> Result[Rig] {
  let jaq = process.which("jaq")
  assert jaq is Ok(_), "jaq is required"
  let tools = fp"{dir}/tools"
  tools.mkdir()?
  fp"{tools}/jaq".symlink(to: jaq?)?
  let log = fp"{dir}/iac.log"
  log.write("")?
  let loaded = inventory.load(root)?
  let inventory_file = fp"{dir}/inventory.json"
  inventory_file.write(json.encode(inventory_json(loaded, inventory.SCHEMA))?)?
  let block = fp"{root}/{FIXTURES}/require-iac.sh"
  Ok(Rig(
    root: dir, tools: tools, base_path: f"{tools}:{SYSTEM_PATH}", log: log, inventory_file: inventory_file,
    block: block, block_text: block.read_text()?, loaded: loaded,
  ))
}

# The stub iac every test installs: it logs its invocation and prints the inventory file, or exits with IAC_TEST_STATUS.
proc shim(rig: Rig, root: Path) [fs, error] -> Result[Path] {
  let found = fp"{root}/bin/iac"
  found.parent().mkdir(parents: true)?
  found.write([
    "#!/bin/sh",
    "printf '%s %s\\n' \"$0\" \"$*\" >> \"$IAC_TEST_LOG\"",
    "if [ -n \"\${IAC_TEST_STATUS:-}\" ]; then exit \"$IAC_TEST_STATUS\"; fi",
    "[ -n \"\${IAC_TEST_INVENTORY:-}\" ] || exit 1",
    "/bin/cat \"$IAC_TEST_INVENTORY\"",
    "",
  ].join("\n"), mode: 0o755)?
  Ok(found)
}

pure rig_env(rig: Rig, search: Str?, extra: Map[Str]) -> Map[Str] {
  var values: Map[Str] = {
    HOME: f"{rig.root}",
    PATH: search ?? rig.base_path,
    TMPDIR: f"{rig.root}",
    LC_ALL: "C",
    IAC_TEST_LOG: f"{rig.log}",
    IAC_TEST_INVENTORY: f"{rig.inventory_file}",
  }
  for {key: name, value: text} in extra {
    values[name] = text
  }
  values
}

proc run_contract(rig: Rig, scope: Str, host: Str, shell: Str, search: Str?, extra: Map[Str]) [env, fs, process, error] -> Result[Ran] {
  var values = rig_env(rig, search, extra)
  values["iac_scope"] = scope
  values["iac_host"] = host
  execute(rig.root, pairs_of(values), [shell, "-eu", f"{rig.block}"])
}

proc logged(rig: Rig) [fs, error] -> Result[Str] {
  rig.log.read_text()
}

proc first_line(text: Str) -> Str {
  let lines = text.lines()
  if lines.is_empty() { "" } else { lines[0] }
}

# A Makefile fixture whose require-iac target is the accepted recipe and whose deploy target prints 'deployed'.
proc recipe_makefile(rig: Rig, scope: Str, host: Str) [fs, error] -> Result[Path] {
  let fixture = fp"{rig.root}/Makefile"
  fixture.write(
    "require-iac:\n" + make_recipe(rig.block_text, scope, host) + "\n\ndeploy: require-iac\n\t@printf 'deployed\\n'\n",
  )?
  Ok(fixture)
}

# ---- The contract block ---------------------------------------------------------------------------------------

test iac_root_resolution { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let stub = shim(rig, root)?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", null, {IAC_ROOT: f"{root}"})?
  assert result.code == 0, result.stderr
  assert first_line(logged(rig)?) == f"{stub} inventory --json"
}

test path_resolution { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let stub = shim(rig, fp"{rig.root}/path-root")?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", f"{stub.parent()}:{rig.base_path}", {})?
  assert result.code == 0, result.stderr
  assert first_line(logged(rig)?) == f"{stub} inventory --json"
}

test iac_root_wins_over_path { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let stub = shim(rig, root)?
  let other = fp"{rig.root}/path-root"
  let _ = shim(rig, other)?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", f"{other}/bin:{rig.base_path}", {IAC_ROOT: f"{root}"})?
  assert result.code == 0, result.stderr
  assert first_line(logged(rig)?) == f"{stub} inventory --json"
}

test missing_iac_fails_closed_without_sibling_fallback { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  for relative in ["iac", "sibling/iac"] {
    let decoy = fp"{rig.root}/{relative}/bin/iac"
    decoy.parent().mkdir(parents: true)?
    decoy.write(f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{rig.log}'\nexit 9\n", mode: 0o755)?
  }
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", null, {})?
  assert result.code != 0
  assert "set IAC_ROOT" in result.stderr
  assert logged(rig)? == ""
}

test invalid_iac_root_does_not_fall_back_to_path { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let stub = shim(rig, fp"{rig.root}/path-root")?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", f"{stub.parent()}:{rig.base_path}", {IAC_ROOT: f"{rig.root}/absent"})?
  assert result.code != 0
  assert "set IAC_ROOT" in result.stderr
  assert logged(rig)? == ""
}

test schema_mismatch_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  rig.inventory_file.write(json.encode(inventory_json(rig.loaded, 2))?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", null, {IAC_ROOT: f"{root}"})?
  assert result.code == 1
  assert "schema is not 1" in result.stderr
}

test malformed_inventory_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  rig.inventory_file.write("{not json")?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", null, {IAC_ROOT: f"{root}"})?
  assert result.code == 1
  assert "schema is not 1" in result.stderr
}

test inventory_failure_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let result = run_contract(rig, "stats", "lisa", "/bin/sh", null, {IAC_ROOT: f"{root}", IAC_TEST_STATUS: "3"})?
  assert result.code == 1
  assert "cannot read the inventory" in result.stderr
}

test unknown_host_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let result = run_contract(rig, "stats", "ghost", "/bin/sh", null, {IAC_ROOT: f"{root}"})?
  assert result.code == 1
  assert "does not describe host ghost in scope stats" in result.stderr
}

test host_outside_scope_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  for scope in ["stats", "stuff", "discover"] {
    let result = run_contract(rig, scope, "m1-max", "/bin/sh", null, {IAC_ROOT: f"{root}"})?
    assert result.code == 1, scope
    assert "does not describe host m1-max" in result.stderr, scope
  }
}

test unknown_scope_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let result = run_contract(rig, "ghost", "", "/bin/sh", null, {IAC_ROOT: f"{root}"})?
  assert result.code == 1
  assert "does not describe scope ghost" in result.stderr
}

test each_scope_and_host_is_accepted { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  for app in apps() {
    let scope = scope_of(app)
    let host = host_of(app)
    let result = run_contract(rig, scope, host, "/bin/sh", null, {IAC_ROOT: f"{root}"})?
    assert result.code == 0, f"{scope}:{host}: {result.stderr}"
    let members = rig.loaded.scopes.get(scope)?.hosts
    if !members.is_empty() {
      let again = run_contract(rig, scope, members[0], "/bin/sh", null, {IAC_ROOT: f"{root}"})?
      assert again.code == 0, f"{scope}:{members[0]}: {again.stderr}"
    }
  }
}

test contract_under_dash { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let dash = process.which("dash")
  if dash is Err(_) {
    test.skip("dash is not installed")?
  }
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let shell = f"{dash?}"
  let result = run_contract(rig, "stats", "lisa", shell, null, {IAC_ROOT: f"{root}"})?
  assert result.code == 0, result.stderr
  let refused_host = run_contract(rig, "stats", "ghost", shell, null, {IAC_ROOT: f"{root}"})?
  assert refused_host.code == 1
  assert "does not describe host ghost in scope stats" in refused_host.stderr
}

test makefile_recipe_fails_closed { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let fixture = recipe_makefile(rig, "stuff", "")?
  let result = execute(rig.root, pairs_of(rig_env(rig, null, {})), ["make", "-f", f"{fixture}", "deploy"])?
  assert result.code != 0
  assert "deployed" not in result.stdout
  assert "set IAC_ROOT" in result.stderr
  assert logged(rig)? == ""
}

test makefile_recipe_delegates { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let root = fp"{rig.root}/iac-root"
  let stub = shim(rig, root)?
  let fixture = recipe_makefile(rig, "discover", "lisa")?
  let result = execute(rig.root, pairs_of(rig_env(rig, null, {IAC_ROOT: f"{root}"})), ["make", "-f", f"{fixture}", "deploy"])?
  assert result.code == 0, result.stderr
  assert "deployed" in result.stdout
  assert f"{stub} inventory --json" in logged(rig)?
}

type HostFields = {
  host: Str, transport: Str, login: Str, ssh_config: Str, ssh_host: Str, init: Str, elevate: Str, elevate_raw: Str, placement: Str,
}

pure expected_hosts() -> List[HostFields] {
  [
    HostFields(
      host: "lisa", transport: "ssh", login: "josh@lisa", ssh_config: "", ssh_host: "", init: "openrc", elevate: "doas",
      elevate_raw: "doas", placement: "",
    ),
    HostFields(
      host: "threadripper", transport: "ssh", login: "josh@threadripper", ssh_config: "", ssh_host: "", init: "openrc",
      elevate: "doas", elevate_raw: "doas", placement: "",
    ),
    HostFields(
      host: "stuff-primary", transport: "ssh_config", login: "", ssh_config: "~/.config/stuff/primary/ssh_config",
      ssh_host: "stuff-primary", init: "openrc", elevate: "", elevate_raw: "root", placement: "threadripper",
    ),
    HostFields(
      host: "stats-recovery-vm", transport: "guest_ssh", login: "", ssh_config: "", ssh_host: "", init: "openrc", elevate: "",
      elevate_raw: "root", placement: "threadripper",
    ),
  ]
}

# The value a NAME=VALUE output line gives NAME; null when no line does. The last such line wins.
pure output_value(stdout: Str, name: Str) -> Str? {
  let prefix = f"{name}="
  var found: Str? = null
  for line in stdout.lines() {
    if line.starts_with(prefix) {
      found = line.byte_slice(prefix.byte_len())
    }
  }
  found
}

test stats_field_mapping { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let musl = "x86_64-unknown-linux-musl"
  let manifest = fp"{rig.root}/hosts.json"
  manifest.write(json.encode({
    hosts: {
      lisa: {target: musl},
      threadripper: {target: musl},
      "stuff-primary": {target: musl},
      "stats-recovery-vm": {target: musl},
    },
  })?)?
  let root = fp"{rig.root}/iac-root"
  let _ = shim(rig, root)?
  let command = fp"{rig.root}/stats-deploy.sh"
  command.write(stats_command(rig.block_text))?
  for want in expected_hosts() {
    let values = rig_env(rig, null, {IAC_ROOT: f"{root}", STATS_MANIFEST: f"{manifest}"})
    let result = execute(rig.root, pairs_of(values), ["/bin/sh", "-eu", f"{command}", want.host])?
    assert result.code == 0, f"{want.host}: {result.stderr}"
    let given = [
      {name: "transport", value: want.transport},
      {name: "ssh", value: want.login},
      {name: "ssh_config", value: want.ssh_config},
      {name: "ssh_host", value: want.ssh_host},
      {name: "init", value: want.init},
      {name: "elevate", value: want.elevate},
      {name: "elevate_raw", value: want.elevate_raw},
      {name: "placement", value: want.placement},
      {name: "target", value: musl},
    ]
    for item in given {
      assert output_value(result.stdout, item.name) == item.value, f"{want.host}.{item.name}"
    }
  }
}

test app_build_test_package_without_iac { |ctx|
  let rig = make_rig(repo_root(ctx.file)?, test.temp_dir(ctx)?)?
  let app = fp"{rig.root}/app"
  app.mkdir()?
  fp"{app}/Makefile".write([
    "check:",
    "\t@printf 'check:ok\\n'",
    "",
    "test: check",
    "\t@printf 'test:ok\\n'",
    "",
    "package: test",
    "\t@printf 'package:ok\\n'",
    "",
  ].join("\n"))?
  for step in [{target: "check", marker: "check:ok"}, {target: "test", marker: "test:ok"}, {target: "package", marker: "package:ok"}] {
    let values = rig_env(rig, null, {IAC_ROOT: f"{rig.root}/absent"})
    let result = execute(rig.root, pairs_of(values), ["make", "-C", f"{app}", step.target])?
    assert result.code == 0, result.stderr
    assert step.marker in result.stdout
  }
  assert logged(rig)? == ""
}

# ---- The integration contract's own checks --------------------------------------------------------------------

proc commit_empty(directory: Path) [process, error] -> Result[Unit] {
  run git -C $directory init -q
  run git -C $directory -c user.name=fixture -c "user.email=fixture@example.invalid" commit -q --allow-empty -m fixture
  Ok()
}

pure stats_contract(revision: Str) -> Contract {
  Contract(
    scope: "stats", repository: "stats", worktree: "iac-13-stats", remote: "https://github.com/joshuarli/stats.git",
    revision: revision,
  )
}

pure refusal_of(result: Result[Unit, ContractError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => error.message
  }
}

test contract_covers_every_scope { |ctx|
  let contracts = match load_contracts(repo_root(ctx.file)?) {
    Ok(found) => found
    Err(error) => {
      return Err(error)
    }
  }
  assert (contracts.keys() |> sort()) == (SIBLING_SCOPES |> sort())
  for scope in SIBLING_SCOPES {
    let contract = contracts.get(scope)?
    assert contract.scope == scope, scope
    assert contract.remote.starts_with("https://github.com/"), scope
    assert REVISION.matches(contract.revision), scope
  }
}

test wrong_revision_fails { |ctx|
  let directory = test.temp_dir(ctx)?
  commit_empty(directory)?
  let contract = stats_contract(ZEROS)
  assert contract.revision in refusal_of(verify_revision(contract, directory))
}

test matching_revision_passes { |ctx|
  let directory = test.temp_dir(ctx)?
  commit_empty(directory)?
  let head = match checkout_revision(directory) {
    Ok(found) => found
    Err(error) => {
      return Err(error)
    }
  }
  assert refusal_of(verify_revision(stats_contract(head), directory)) == ""
}

test scope_override_wins_over_roots { |ctx|
  let contracts = load_contracts(repo_root(ctx.file)?)?
  let contract = contracts.get("stats")?
  let root = test.temp_dir(ctx)?
  let layout = fp"{root}/{contract.repository}/.work/wt/{contract.worktree}"
  layout.mkdir(parents: true)?
  let override = fp"{root}/checkout"
  override.mkdir()?
  assert resolve_sibling(contract, [root], f"{override}")? == override
  assert resolve_sibling(contract, [root], "")? == layout
}

test absent_checkout_is_not_an_error { |ctx|
  let contracts = load_contracts(repo_root(ctx.file)?)?
  let contract = contracts.get("stuff")?
  let root = test.temp_dir(ctx)?
  assert resolve_sibling(contract, [root], "")? == null
}

test override_must_exist { |ctx|
  let contracts = load_contracts(repo_root(ctx.file)?)?
  let contract = contracts.get("usr")?
  let root = test.temp_dir(ctx)?
  match resolve_sibling(contract, [root], f"{root}/absent") {
    Ok(_) => assert false, "an absent override must be refused"
    Err(error) => assert "IAC_SIBLING_USR" in error.message
  }
}

# ---- The sibling checkouts ------------------------------------------------------------------------------------

type Siblings = {roots: List[Path], require: Bool, public_only: Bool, contracts: Map[Contract]}

proc siblings(root: Path) [env, fs, error] -> Result[Siblings] {
  let home = env.get("HOME") ?? ""
  let configured = match env.get(SIBLINGS_ENV) {
    Ok(found) => found
    Err(_) => f"{home}/repos"
  }
  let contracts = match load_contracts(root) {
    Ok(found) => found
    Err(error) => {
      return Err(error)
    }
  }
  Ok(Siblings(
    roots: [home_path(item) for item in configured.split(":") if item != ""],
    require: (env.get(REQUIRE_ENV) ?? "") == "1",
    public_only: (env.get(PUBLIC_ONLY_ENV) ?? "") == "1",
    contracts: contracts,
  ))
}

pure requires_checkout(found: Siblings, app: App) -> Bool {
  found.require and !(found.public_only and scope_of(app) == "discover")
}

pure checkout_hint(found: Siblings, app: App) -> Str {
  let scope = scope_of(app)
  let contract = found.contracts.get(scope) ?? stats_contract("")
  f"{scope} needs a checkout at {contract.revision}; set {OVERRIDE_PREFIX}{scope.upper()} to one, or {SIBLINGS_ENV} to a root holding {contract.repository}/.work/wt/{contract.worktree}"
}

# The pinned checkout for an application; null when absent. A checkout at another revision fails the test.
proc find_checkout(found: Siblings, app: App) [env, fs, process, error] -> Result[Path?] {
  let scope = scope_of(app)
  let contract = found.contracts.get(scope)?
  let override = env.get_or(f"{OVERRIDE_PREFIX}{scope.upper()}", "")?
  let located = match resolve_sibling(contract, found.roots, override) {
    Ok(given) => given
    Err(error) => {
      test.fail(error.message)?
      return Ok(null)
    }
  }
  if located == null {
    return Ok(null)
  }
  let worktree = located ?? p"/"
  match verify_revision(contract, worktree) {
    Ok(_) => Ok(worktree)
    Err(error) => {
      test.fail(error.message)?
      Ok(null)
    }
  }
}

proc checkout(found: Siblings, app: App) [env, fs, process, error] -> Result[Path] {
  let located = find_checkout(found, app)?
  if located == null {
    let message = checkout_hint(found, app)
    if requires_checkout(found, app) {
      test.fail(f"{REQUIRE_ENV} is set and {message}")?
    }
    test.skip(f"not compared: {message}")?
    return Ok(p"/")
  }
  Ok(located ?? p"/")
}

# The text of each of an application's files, keyed by location.
proc sibling_files(found: Siblings, app: App) [env, fs, process, error] -> Result[Map[Str]] {
  let worktree = checkout(found, app)?
  var files: Map[Str] = {}
  for item in files_of(app) {
    let file = fp"{worktree}/{item.location}"
    assert file.is_file() ?? false, f"{file}"
    files[item.location] = file.read_text()?
  }
  Ok(files)
}

pure has_kind(app: App, kind: Kind) -> Bool {
  [item for item in files_of(app) if item.kind == kind].len() > 0
}

test scripts_carry_the_accepted_block { |ctx|
  let root = repo_root(ctx.file)?
  let found = siblings(root)?
  let block = fp"{root}/{FIXTURES}/require-iac.sh".read_text()?.trim()
  let app = Usr
  let files = sibling_files(found, app)?
  for item in files_of(app) {
    if item.kind == Sh {
      assert block in files.get(item.location)?, f"usr:{item.location}"
    }
  }
  if has_kind(app, Sh) {
    let marker = f"iac_scope={scope_of(app)}"
    assert [text for text in files.values() if marker in text].len() > 0, "usr"
  }
}

type Wiring = {location: Str, target: Str}

test workload_scripts_package_and_deploy_through_iac { |ctx|
  let found = siblings(repo_root(ctx.file)?)?
  let files = sibling_files(found, Discover)?
  let script = files.get("deploy/workerd/deploy.sh")?
  assert "\"$iac\" package \"discover:$mode\"" in script
  assert "\"$iac\" deploy \"discover:$mode\"" in script
  assert "require-iac" not in files.get("Makefile")?
  let stats = sibling_files(found, Stats)?
  for item in [
    Wiring(location: "deploy/deploy-host.sh", target: "\"stats:agent-$name\""),
    Wiring(location: "deploy/observer/deploy.sh", target: "stats:observer"),
    Wiring(location: "deploy/native/recovery-deploy.sh", target: "stats:recovery"),
    Wiring(location: "deploy/native/deploy.sh", target: "stats:production"),
  ] {
    let text = stats.get(item.location)?
    assert f"\"$iac\" package {item.target}" in text, item.location
    assert f"\"$iac\" deploy {item.target}" in text, item.location
  }
}

test makefiles_carry_the_accepted_recipe { |ctx|
  let root = repo_root(ctx.file)?
  let found = siblings(root)?
  let block = fp"{root}/{FIXTURES}/require-iac.sh".read_text()?
  for app in [Stuff, Usr] {
    let files = sibling_files(found, app)?
    let recipe = normalize(make_recipe(block, scope_of(app), host_of(app)))
    let makefiles = [files.get(item.location)? for item in files_of(app) if item.kind == Make]
    assert !makefiles.is_empty(), scope_of(app)
    assert [text for text in makefiles if recipe in normalize(text)].len() > 0, scope_of(app)
  }
}

# The manifest of agent hosts the stats repository deploys, and the agent environments the inventory records.
type HostManifest = {hosts: Map[Any]}
type EnvironmentRecord = {name: Str, host: Str}
type WorkloadDocument = {environments: List[EnvironmentRecord]}

test stats_agent_hosts_match_the_workload_environments { |ctx|
  let root = repo_root(ctx.file)?
  let found = siblings(root)?
  let files = sibling_files(found, Stats)?
  let manifest = json.decode(files.get("deploy/hosts.json")?)?.require(HostManifest)?
  let hosts = manifest.hosts.keys() |> sort()
  let document = toml.read(fp"{root}/inventory/workloads/stats.toml")?.require(WorkloadDocument)?
  var environments: Map[Str] = {}
  for item in document.environments {
    if item.name.starts_with("agent-") {
      environments[item.name.byte_slice("agent-".byte_len())] = item.host
    }
  }
  assert hosts == (environments.keys() |> sort())
  for {key: name, value: host} in environments {
    assert name == host, name
  }
}

test stats_agent_rollback_goes_through_iac { |ctx|
  let found = siblings(repo_root(ctx.file)?)?
  let worktree = checkout(found, Stats)?
  let dir = test.temp_dir(ctx)?
  fp"{dir}/bin".mkdir()?
  let log = fp"{dir}/iac.log"
  fp"{dir}/bin/iac".write(f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"{log}\"\n", mode: 0o755)?
  let values: Map[Str] = {
    HOME: env.get_or("HOME", "")?,
    PATH: env.get_or("PATH", SYSTEM_PATH)?,
    IAC_ROOT: f"{dir}",
    TMPDIR: f"{dir}",
    LC_ALL: "C",
  }
  let result = execute(worktree, pairs_of(values), ["sh", "deploy/deploy-host.sh", "lisa", "--rollback"])?
  assert result.code == 0, result.stderr
  assert log.read_text()? == "rollback stats:agent-lisa --yes\n"
}

type AppCheck = {app: App, commands: List[List[Str]]}

pure app_checks() -> List[AppCheck] {
  [
    AppCheck(app: Stats, commands: [["make", "-n", "agent-test", "agent-build"]]),
    AppCheck(app: Stuff, commands: [["make", "-n", "build", "test", "worker-bundle"]]),
    AppCheck(app: Discover, commands: [["make", "-n", "check", "test", "cloud-build"]]),
    AppCheck(
      app: Usr,
      commands: [["make", "-C", "tailscale", "check"], ["make", "-C", "tailscale", "-n", "apply"], ["sh", "-n", "host/setup-deploy"]],
    ),
  ]
}

test app_paths_do_not_call_iac { |ctx|
  let found = siblings(repo_root(ctx.file)?)?
  var present: List[AppCheck] = []
  var worktrees: Map[Path] = {}
  var missing: List[App] = []
  for item in app_checks() {
    let located = find_checkout(found, item.app)?
    if located == null {
      missing += [item.app]
    } else {
      present += [item]
      worktrees[scope_of(item.app)] = located ?? p"/"
    }
  }
  if !missing.is_empty() {
    let message = f"{[scope_of(app) for app in missing].join(", ")} have no pinned delegation checkout; set IAC_SIBLING_<SCOPE> or IAC_SIBLINGS"
    if [app for app in missing if requires_checkout(found, app)].len() > 0 {
      test.fail(f"{REQUIRE_ENV} is set and {message}")?
    }
    eprint f"delegation: not compared: {message}"
  }
  if present.is_empty() {
    test.skip("no pinned delegation checkout is present")?
  }
  for item in present {
    let scope = scope_of(item.app)
    let poison = test.temp_dir(ctx, name: f"poison-{scope}")?
    let log = fp"{poison}/poison.log"
    log.write("")?
    fp"{poison}/iac".write(f"#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{log}'\nexit 99\n", mode: 0o755)?
    let values: Map[Str] = {
      HOME: env.get_or("HOME", "")?,
      PATH: f"{poison}:{env.get_or("PATH", SYSTEM_PATH)?}",
      TMPDIR: f"{poison}",
      LC_ALL: "C",
    }
    for command in item.commands {
      let result = execute(worktrees.get(scope)?, pairs_of(values), command)?
      assert result.code == 0, f"{scope}: {command.join(" ")}: {result.stderr}"
    }
    assert log.read_text()? == "", scope
  }
}
