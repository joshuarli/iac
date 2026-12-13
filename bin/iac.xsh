##! iac: deployed infrastructure inventory and operations.

use options
use accept
use artifacts
use inventory
use operate
use observe
use ownership
use package
use records
use planning
use projection
use rendering
use report
use stats
use status
use transport

const VERSION = "0.1.0"

proc revision(root: Path) [process] -> Str {
  let out = try run.capture --text git -C $root rev-parse --short=12 HEAD
  match out {
    Ok(found) => if found.status.ok { found.stdout.trim() } else { "unknown" }
    else => "unknown"
  }
}

proc usage(message: Str) [io] -> Int {
  eprint (options.USAGE.join("\n"))
  eprint f"iac: error: {message}"
  eprint "Run 'iac -h' for usage."
  2
}

pure inventory_json(loaded: inventory.Inventory) -> Map[Any] {
  {
    schema: inventory.SCHEMA,
    hosts: [inventory.host_json(host) for host in loaded.hosts.values()],
    scopes: [scope for scope in loaded.scopes.values()],
    resources: [inventory.resource_json(resource) for resource in loaded.resources.values()],
  }
}

pure inventory_text(loaded: inventory.Inventory) -> Str {
  var lines = [f"hosts ({loaded.hosts.len()}):"]
  for host in loaded.hosts.values() {
    let managed = if host.managed { "managed" } else { "unmanaged" }
    lines += ["  " + check_pad(host.id, 20) + " " + check_pad(host.kind, 12) + " " + check_pad(managed, 10) + " " + inventory.transport_detail(host)]
  }
  lines += ["", f"scopes ({loaded.scopes.len()}):"]
  for scope in loaded.scopes.values() {
    let apply = if scope.production_apply { "apply" } else { "no-apply" }
    let hosts = if scope.hosts.is_empty() { "-" } else { scope.hosts.join(", ") }
    lines += ["  " + check_pad(scope.id, 20) + " " + check_pad(scope.kind, 12) + " " + check_pad(apply, 9) + " " + hosts]
  }
  lines += ["", f"resources ({loaded.resources.len()}):"]
  for resource in loaded.resources.values() {
    var legacy = ""
    if resource.legacy_writer != null {
      let item = resource.removal_item ?? ""
      legacy = f" legacy {resource.legacy_writer} ({item})"
    }
    lines += [
      "  " + check_pad(resource.id, 36) + " " + check_pad(resource.scope, 10) + " " + check_pad(resource.kind, 9) + " "
        + check_pad(resource.host, 18) + " " + check_pad(resource.state, 10) + " " + resource.writer + legacy,
    ]
  }
  lines.join("\n")
}

pure check_pad(text: Str, width: Int) -> Str {
  var out = text
  var count = text.count_chars()
  while count < width {
    out += " "
    count += 1
  }
  out
}

proc run_command(parsed: options.Args, root: Path, home: Path) [env, fs, io, process, time, error] -> Int {
  let early = options.early(parsed)
  if early != null {
    return usage(early)
  }
  guard let loaded = inventory.load(root) else { |error|
    eprint (error.message)
    return 1
  }
  var selected: List[artifacts.Artifact] = []
  var owned: ownership.Ownership? = null
  if parsed.command in ["validate", "artifacts"] {
    guard let found = artifacts.load(root, loaded.hosts) else { |error|
      eprint (error.message)
      return 1
    }
    selected = found
  }
  if parsed.command in ["validate", "status", "project"] {
    guard let found = ownership.load(root, loaded) else { |error|
      eprint (error.message)
      return 1
    }
    owned = found
  }
  if parsed.command == "hosts" {
    if !parsed.host.is_empty() or parsed.out != null or parsed.obs != null or parsed.check or parsed.verify or parsed.scope != null or parsed.plan != null or parsed.state != null {
      return usage("only --json is valid with hosts")
    }
    let hosts = inventory.host_map(loaded)
    if parsed.json {
      print (json.encode({hosts: hosts}, pretty: true)?)
    } else {
      for {key: name, value: address} in hosts {
        print (check_pad(name, 20) + " " + address)
      }
    }
    return 0
  }
  if parsed.command == "artifacts" {
    if !parsed.host.is_empty() or parsed.out != null or parsed.obs != null or parsed.check or parsed.scope != null or parsed.plan != null or parsed.state != null {
      return usage("only --json and --verify are valid with artifacts")
    }
    let report = if parsed.verify { artifacts.verify(selected, loaded.hosts) } else { artifacts.Report(artifacts: selected, errors: []) }
    if parsed.json {
      print (json.encode(artifacts.report_json(report), pretty: true)?)
    } else {
      print (artifacts.render_text(report))
      for error in report.errors {
        eprint f"iac: {error}"
      }
    }
    return if report.errors.is_empty() { 0 } else { 1 }
  }
  if parsed.command == "stats-guest" {
    if parsed.guest_command == null or parsed.json or !parsed.host.is_empty() or parsed.out != null or parsed.obs != null or parsed.check or parsed.verify or parsed.scope != null or parsed.plan != null or parsed.state != null {
      return usage("stats-guest requires --guest-command and accepts --root")
    }
    return stats_guest(loaded, parsed.guest_command ?? "")
  }
  if parsed.command == "package" {
    if !parsed.host.is_empty() or parsed.obs != null or parsed.verify or parsed.scope != null or parsed.plan != null or parsed.check or parsed.state != null or parsed.artifact != null or parsed.yes {
      return usage("only WORKLOAD, --tree, --out, --revision, --executable, --image, --user, --var, --secret and --json are valid with package")
    }
    return package_command(loaded, root, parsed)
  }
  if parsed.command == "observe" {
    let refusal = observe.misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(observe.command(loaded, root, parsed))
  }
  if parsed.command == "render" {
    let refusal = rendering.misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(rendering.command(loaded, root, parsed))
  }
  if parsed.command == "plan" {
    let refusal = planning.plan_misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(planning.plan_command(loaded, root, home, revision(home), parsed))
  }
  if parsed.command == "apply" {
    let refusal = planning.apply_misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(planning.apply_command(loaded, root, home, revision(home), parsed))
  }
  if parsed.command == "project" {
    let refusal = projection.misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(projection.command(loaded, root, parsed, owned))
  }
  if parsed.command == "accept" {
    let refusal = accept.misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(accept.command(loaded, root, home, revision(home), parsed))
  }
  if parsed.command == "status" {
    if parsed.target != null {
      eprint f"iac: {parsed.command} is not available in this implementation"
      return 1
    }
    let refusal = status.misuse(parsed)
    if refusal != null {
      return usage(refusal ?? "")
    }
    return report.emit(status.command(loaded, root, parsed, owned))
  }
  let late = options.late(parsed)
  if late != null {
    return usage(late)
  }
  if parsed.command == "inventory" {
    if parsed.json {
      print (json.encode(inventory_json(loaded), pretty: true)?)
    } else {
      print (inventory_text(loaded))
    }
    return 0
  }
  if parsed.command == "validate" {
    let scopes = if owned != null { owned.scopes.len() } else { 0 }
    let operations = if owned != null { owned.operations.len() } else { 0 }
    if parsed.json {
      print f"{{\"ok\": true, \"hosts\": {loaded.hosts.len()}, \"scopes\": {loaded.scopes.len()}, \"resources\": {loaded.resources.len()}, \"artifacts\": {selected.len()}, \"ownership_scopes\": {scopes}, \"ownership_operations\": {operations}}}"
    } else {
      print f"ok: {loaded.hosts.len()} hosts, {loaded.scopes.len()} scopes, {loaded.resources.len()} resources, {selected.len()} artifacts, {scopes} ownership records"
    }
    return 0
  }
  eprint f"iac: {parsed.command} is not available in this implementation"
  1
}

# Print an operator refusal: a usage refusal exits 2, any other 1.
proc refuse(error: operate.OperateError) [io] -> Int {
  match error {
    operate.OperateError.Refused {usage, message} => {
      if usage {
        eprint f"iac: error: {message}"
        return 2
      }
      eprint f"iac: {message}"
      1
    }
  }
}

# A local path argument with ~ expanded, relative to the working directory as Python's Path.expanduser leaves it.
proc local_path(value: Str) [env] -> Path {
  Path(transport.expand(value, env.get("HOME") ?? ""))
}

# Package a release tree for a workload environment.
proc package_command(loaded: inventory.Inventory, root: Path, parsed: options.Args) [env, fs, io, time, error] -> Int {
  guard let workload = operate.resolve(root, loaded, parsed.target ?? "") else { |error|
    return refuse(error)
  }
  let request = package.Request(
    workload:,
    tree: local_path(parsed.tree ?? ""),
    out: local_path(parsed.out ?? ""),
    revision: parsed.revision ?? "",
    executable: parsed.executable,
    image: parsed.image,
    user: parsed.user,
    variables: parsed.var,
    secrets: parsed.secret,
    built_at: null,
  )
  guard let descriptor = package.package(request) else { |error|
    eprint f"iac: {error.message}"
    return 1
  }
  if parsed.json {
    let document: Map[Any] = {
      schema: records.SCHEMA,
      workload: descriptor.workload,
      environment: descriptor.environment,
      kind: descriptor.kind,
      source_revision: descriptor.source_revision,
      release: descriptor.release,
      archive_sha256: descriptor.archive_sha256,
      descriptor: descriptor.descriptor_path,
    }
    print (json.encode(document, pretty: true) ?? "")
  } else {
    let short = descriptor.archive_sha256.byte_slice(0, length: 12)
    print f"{records.descriptor_label(descriptor)}: {descriptor.descriptor_path} ({short}, {descriptor.files.len()} files)"
  }
  0
}

# Run a shell command on the Stats receiver guest with this process's stdin and stdout, exiting with its status.
proc stats_guest(loaded: inventory.Inventory, script: Str) [env, process, io, error] -> Int {
  guard let host = stats.receiver(loaded) else { |refusal|
    eprint f"iac: {refusal}"
    return 1
  }
  guard let argv = transport.guest_command(loaded.hosts, host, script) else { |error|
    eprint f"iac: {error.message}"
    return 1
  }
  match process.run(process.command_argv(argv[0], argv)) {
    Ok(status) => if status.signaled() { 128 + (status.signal_number() ?? 0) } else { status.exit_code() ?? 1 }
    Err(error) => {
      eprint f"iac: {error.message}"
      1
    }
  }
}

# The resolved path, or for a path that does not exist the absolute normalized one, as Python's Path.resolve gives.
proc absolute(given: Path) [fs, error] -> Result[Path] {
  match given.resolve() {
    Ok(found) => Ok(found)
    else => if given.display().starts_with("/") { Ok(given.normalize()) } else { Ok(fp"{fs.cwd()?}/{given}".normalize()) }
  }
}

proc main(...argv: List[Str]) [env, fs, io, process, time, error] {
  let home = process.script_path()?.resolve()?.parent().parent()
  match options.parse(argv) {
    options.Help => {
      print (options.HELP.join("\n"))
      exit 0
    }
    options.Version => {
      print f"iac {VERSION} (git {revision(home)})"
      exit 0
    }
    options.Usage(message) => exit usage(message)
    options.Run(parsed) => {
      let root = if parsed.root != null { absolute(fp"{parsed.root}")? } else { home }
      exit run_command(parsed, root, home)
    }
  }
}
