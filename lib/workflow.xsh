##! Hosted-gate preparation: install the pinned jaq, check out the sibling repositories, report versions.

use check

## The scopes whose sibling checkouts the delegation tests need, in the order they are exported.
export const SCOPES = ["stats", "stuff", "discover", "usr"]
## Where the pinned jaq releases are published.
export const JAQ_RELEASES = "https://github.com/laputa-systems/jaq/releases/download"
## The usage line of tools/workflow.xsh.
export const USAGE = "usage: tools/workflow.xsh jaq|siblings|versions"

const REVISION = rx"^[0-9a-f]{40}$"

## A preparation step that cannot complete.
export error WorkflowError = Failed(message: Str)

## The release asset of one machine and the name of the variable that holds its digest.
export type JaqAsset = {name: Str, checksum: Str}

## One sibling scope's pinned checkout.
export type Contract = {scope: Str, repository: Str, remote: Str, revision: Str}

## An environment variable a later job step receives.
export type Exported = {name: Str, value: Str}

## How a release archive is fetched: the command, to which `--output FILE URL` is appended, and the first retry delay.
export type Fetch = {argv: List[Str], delay_ms: Int}

## The fetch command the gate uses.
export pure curl() -> Fetch {
  {argv: ["curl", "--fail", "--silent", "--show-error", "--location", "--connect-timeout", "60", "--speed-time", "60", "--speed-limit", "1"], delay_ms: 500}
}

pure fail(message: Str) -> WorkflowError {
  WorkflowError.Failed(message:)
}

## A host error on a file as "[Errno N] STRERROR: 'FILE'".
export pure os_message(file: Str, problem: Str) -> Str {
  let marker = problem.find(" (os error ")
  if marker == null {
    return f"{file}: {problem}"
  }
  let at = marker ?? 0
  let tail = problem.byte_slice(at + 11, length: problem.byte_len() - at - 11)
  let number = tail.replace(")", with: "")
  let detail = check.os_detail(problem)
  f"[Errno {number}] {detail}: {check.quote(file)}"
}

pure os_error(file: Str, problem: Str) -> WorkflowError {
  fail(os_message(file, problem))
}

## The error text for a program that cannot be started: "[Errno 2] No such file or directory: 'PROGRAM'" when it is not found.
export pure launch_message(program: Str, problem: Str) -> Str {
  if problem.starts_with("executable not found") {
    return f"[Errno 2] No such file or directory: {check.quote(program)}"
  }
  problem
}

## A command list as a tuple of quoted words: ('jaq', '--version'), or ('jaq',) for one word.
export pure tuple_repr(words: List[Str]) -> Str {
  let quoted = [check.quote(word) for word in words]
  if quoted.len() == 1 {
    return "(" + quoted[0] + ",)"
  }
  "(" + quoted.join(", ") + ")"
}

## Normalize a path lexically: no empty or "." components and no trailing slash; "" becomes ".", and a leading "//" is kept while three or more slashes become one.
export pure py_path(text: Str) -> Str {
  if text == "" {
    return "."
  }
  var lead = 0
  while (text.byte_at(lead) ?? 0) == 47 {
    lead += 1
  }
  let prefix = if lead == 0 { "" } else if lead == 2 { "//" } else { "/" }
  let parts = [piece for piece in text.split("/") if piece != "" and piece != "."]
  let body = parts.join("/")
  if prefix == "" and body == "" {
    return "."
  }
  prefix + body
}

## Join a relative path to a base and normalize the result; an absolute path replaces the base.
export pure py_join(base: Str, rest: Str) -> Str {
  if rest.starts_with("/") {
    return py_path(rest)
  }
  py_path(base + "/" + rest)
}

## The lexical parent of a normalized path: "." for a bare name and "/" for a top-level entry.
export pure py_parent(text: Str) -> Str {
  let clean = py_path(text)
  var last = -1
  var index = 0
  while index < clean.byte_len() {
    if clean.byte_at(index) == 47 {
      last = index
    }
    index += 1
  }
  if last < 0 {
    return "."
  }
  if last == 0 {
    return "/"
  }
  clean.byte_slice(0, length: last)
}

## The last component of a path.
export pure py_name(text: Str) -> Str {
  let parts = [piece for piece in text.split("/") if piece != ""]
  if parts.len() == 0 {
    return ""
  }
  parts[parts.len() - 1]
}

## Name a machine's key; both spellings of each architecture map to one.
export pure machine_key(machine: Str) -> Result[Str, WorkflowError] {
  let key = machine.trim().lower()
  if key == "x86_64" or key == "amd64" {
    return Ok("x86_64")
  }
  if key == "aarch64" or key == "arm64" {
    return Ok("aarch64")
  }
  Err(fail(f"no pinned jaq asset for {machine}"))
}

## The jaq release asset for a machine.
export pure jaq_asset(machine: Str) -> Result[JaqAsset, WorkflowError] {
  let key = machine_key(machine)?
  if key == "x86_64" {
    return Ok({name: "jaq-x86_64-unknown-linux-musl.tar.xz", checksum: "JAQ_SHA256_X86_64"})
  }
  Ok({name: "jaq-aarch64-unknown-linux-musl.tar.xz", checksum: "JAQ_SHA256_AARCH64"})
}

## The SHA-256 of a file, in lower-case hex.
export proc sha256_file(source: Str) [fs, error] -> Result[Str, WorkflowError] {
  guard let digest = hash.sha256(fp"{source}") else { |problem|
    return Err(os_error(source, problem.message))
  }
  Ok(digest.hex())
}

proc append_text(target: Str, text: Str) [process, error] -> Result[Unit, WorkflowError] {
  let appender = process.command_argv("cat", ["cat"], stdin: bytes.from_text(text), stdout: fp"{target}", stdout_append: true)
  match process.run(appender) {
    Ok(status) => {
      if !status.ok {
        return Err(fail(f"cannot append to {check.quote(target)}"))
      }
      Ok()
    }
    Err(problem) => Err(os_error(target, problem.message))
  }
}

## Append NAME=VALUE lines to a job environment file.
export proc append_env(target: Str, values: List[Exported]) [process, error] -> Result[Unit, WorkflowError] {
  var lines = ""
  for entry in values {
    lines += f"{entry.name}={entry.value}\n"
  }
  append_text(target, lines)
}

## Append one directory line to a job path file.
export proc append_path(target: Str, value: Str) [process, error] -> Result[Unit, WorkflowError] {
  append_text(target, f"{value}\n")
}

## An environment value that must be set and non-empty.
export pure setting(environment: Map[Str], name: Str) -> Result[Str, WorkflowError] {
  let value = environment.get(name) ?? ""
  if value == "" {
    return Err(fail(f"{name} is not set"))
  }
  Ok(value)
}

proc extract_runtime(archived: Str, stem: Str, destination: Str) [fs, error] -> Result[Str] {
  let entries = archive.list(fp"{archived}", .Tar)?.collect()
  let members = [entry for entry in entries if entry.path.name() == stem and entry.kind == .File]
  if members.len() != 1 {
    return Err(error.failure(f"{archived} does not contain one regular {stem}"))
  }
  let scratch = fs.tempdir()?
  let place = scratch.host_path()?
  archive.extract(fp"{archived}", fp"{place}/out", .Tar, members: [members[0].path])?
  let target = f"{destination}/jaq"
  let content = fp"{place}/out/{members[0].path.display()}".read_bytes()?
  fp"{target}".write(content)?
  fp"{target}".chmod(0o755)?
  Ok(target)
}

proc download(url: Str, target: Str, fetch: Fetch, attempts: Int) [process, time, error] -> Result[Unit, WorkflowError] {
  var pause = fetch.delay_ms
  for attempt in range(attempts) {
    let argv = fetch.argv + ["--output", target, url]
    let outcome = try run.capture --text @argv
    var detail = ""
    match outcome {
      Ok(seen) => {
        if seen.status.ok {
          return Ok()
        }
        detail = seen.stderr.trim()
        if detail == "" {
          detail = f"{fetch.argv[0]} failed"
        }
      }
      Err(problem) => {
        detail = launch_message(fetch.argv[0], problem.message)
      }
    }
    if attempt + 1 == attempts {
      return Err(fail(detail))
    }
    guard let _ = time.sleep(time.millis(pause)) else { |problem|
      return Err(fail(problem.message))
    }
    pause = pause * 2
  }
  Err(fail("no download attempt was made"))
}

## Download the pinned jaq into DESTINATION/bin, verify its digest and version, and return the binary's path.
export proc install_jaq(environment: Map[Str], destination: Str, machine: Str, base: Str, fetch: Fetch) [fs, process, time, error] -> Result[Str, WorkflowError] {
  let version = setting(environment, "JAQ_VERSION")?
  let release = setting(environment, "JAQ_RELEASE")?
  let asset = jaq_asset(machine)?
  let expected = setting(environment, asset.checksum)?
  let url = f"{base}/{release}/{asset.name}"
  let root = py_path(destination)
  guard let _ = fp"{root}".mkdir(parents: true) else { |problem|
    return Err(os_error(root, problem.message))
  }
  let archived = py_join(root, asset.name)
  download(url, archived, fetch, 3)?
  let observed = sha256_file(archived)?
  if observed != expected {
    return Err(fail(f"{asset.name}: {observed}, expected {expected}"))
  }
  let binary_dir = py_join(root, "bin")
  guard let _ = fp"{binary_dir}".mkdir(parents: true) else { |problem|
    return Err(os_error(binary_dir, problem.message))
  }
  let stem = asset.name.byte_slice(0, length: asset.name.byte_len() - 7)
  let binary = match extract_runtime(archived, stem, binary_dir) {
    Ok(found) => found
    Err(problem) => {
      return Err(fail(problem.message))
    }
  }
  let probe = [binary, "--version"]
  let seen = match try run.capture --text @probe {
    Ok(found) => found
    Err(problem) => {
      return Err(fail(launch_message(binary, problem.message)))
    }
  }
  let output = seen.stdout.trim()
  if !seen.status.ok or !output.starts_with(f"jaq {version}") {
    var detail = output
    if detail == "" {
      detail = seen.stderr.trim()
    }
    if detail == "" {
      detail = "no version output"
    }
    return Err(fail(f"jaq reported {check.quote(detail)}, expected jaq {version}"))
  }
  Ok(binary)
}

## The git commands that fetch one pinned revision into a checkout.
export pure sibling_commands(checkout: Str, remote: Str, revision: Str) -> List[List[Str]] {
  [
    ["init", "--quiet", checkout],
    ["-C", checkout, "remote", "add", "origin", remote],
    ["-C", checkout, "fetch", "--quiet", "--depth", "1", "origin", revision],
    ["-C", checkout, "checkout", "--quiet", "--detach", "FETCH_HEAD"],
  ]
}

pure is_one(value: Any) -> Bool {
  match value {
    flag is Bool => flag
    number is Int => number == 1
    ratio is Float => ratio == 1.0
    else => false
  }
}

## Read the delegation fixture: one pinned checkout for each of the four scopes.
export proc load_contract(source: Str) [fs, error] -> Result[List[Contract], WorkflowError] {
  let shown = py_path(source)
  guard let raw = fp"{source}".read_bytes() else { |problem|
    return Err(os_error(shown, problem.message))
  }
  guard let text = raw.utf8() else {
    return Err(fail(f"{shown}: not UTF-8"))
  }
  let decoded = match toml.decode(text) {
    Ok(found) => found
    Err(problem) => {
      return Err(fail(f"{shown}: invalid TOML: {problem.message}"))
    }
  }
  let data = match check.table(decoded, shown, "document") {
    Ok(found) => found
    Err(_) => {
      return Err(fail(f"{shown}: invalid TOML"))
    }
  }
  if !is_one(check.optional(data, "schema")) {
    return Err(fail(f"{shown}: schema is not 1"))
  }
  let names = fail(f"{shown}: scopes must name {SCOPES.join(", ")}")
  let scopes = match check.table(check.optional(data, "scopes"), shown, "scopes") {
    Ok(found) => found
    Err(_) => {
      return Err(names)
    }
  }
  let present = scopes.keys()
  if present.len() != SCOPES.len() {
    return Err(names)
  }
  for scope in SCOPES {
    if scope not in present {
      return Err(names)
    }
  }
  var contracts: List[Contract] = []
  for scope in SCOPES {
    let entry = match check.table(check.optional(scopes, scope), shown, scope) {
      Ok(found) => found
      Err(_) => {
        return Err(fail(f"{shown}: scopes.{scope} must be a table"))
      }
    }
    var values: Map[Str] = {}
    for key in ["repository", "remote", "revision"] {
      let found = check.optional(entry, key)
      match found {
        word is Str => {
          if word == "" {
            return Err(fail(f"{shown}: scopes.{scope}.{key} is missing"))
          }
          values[key] = word
        }
        else => {
          return Err(fail(f"{shown}: scopes.{scope}.{key} is missing"))
        }
      }
    }
    let revision = values.get("revision") ?? ""
    let body = if revision.ends_with("\n") { revision.byte_slice(0, length: revision.byte_len() - 1) } else { revision }
    if !REVISION.matches(body) {
      return Err(fail(f"{shown}: scopes.{scope}.revision is not a full revision"))
    }
    contracts = contracts + [{scope: scope, repository: values.get("repository") ?? "", remote: values.get("remote") ?? "", revision: revision}]
  }
  Ok(contracts)
}

# Run a command and return its output; a failure reads "Command (WORDS) returned non-zero exit status N."
proc git_output(git: List[Str], words: List[Str]) [process, error] -> Result[Str, WorkflowError] {
  let argv = git + words
  let seen = match try run.capture --text @argv {
    Ok(found) => found
    Err(problem) => {
      return Err(fail(launch_message(argv[0], problem.message)))
    }
  }
  if !seen.status.ok {
    let code = seen.status.exit_code() ?? 1
    return Err(fail(f"Command {tuple_repr(argv)} returned non-zero exit status {code}."))
  }
  Ok(seen.stdout)
}

## Fetch each pinned sibling into DESTINATION and return the variables that name the checkouts.
export proc checkout_siblings(fixture: Str, destination: Str, git: List[Str], public_only: Bool) [fs, process, error] -> Result[List[Exported], WorkflowError] {
  let contracts = load_contract(fixture)?
  var exported: List[Exported] = []
  for contract in contracts {
    if public_only and contract.scope == "discover" {
      continue
    }
    let checkout = py_join(destination, contract.repository)
    let parent = py_parent(checkout)
    guard let _ = fp"{parent}".mkdir(parents: true) else { |problem|
      return Err(os_error(parent, problem.message))
    }
    for words in sibling_commands(checkout, contract.remote, contract.revision) {
      let _ = git_output(git, words)?
    }
    let head = git_output(git, ["-C", checkout, "rev-parse", "HEAD"])?.trim()
    if head != contract.revision {
      return Err(fail(f"{contract.scope}: {checkout} is at {head}, expected {contract.revision}"))
    }
    exported = exported + [{name: f"IAC_SIBLING_{contract.scope.upper()}", value: checkout}]
  }
  Ok(exported)
}

proc tool_output(words: List[Str]) [process, error] -> Result[Str, WorkflowError] {
  git_output([], words)
}

## The lines the versions step prints: the pinned XSH runtime, jaq, the checked-out revision and the machine.
export proc report_versions(machine: Str) [process, error] -> Result[List[Str], WorkflowError] {
  let runtime = tool_output(["sh", "bootstrap/pinned", "xsh", "--version"])?.trim()
  let jaq = tool_output(["jaq", "--version"])?.trim()
  let revision = tool_output(["git", "rev-parse", "HEAD"])?.trim()
  Ok([f"xsh: {runtime}", f"jaq: {jaq}", f"git: {revision}", f"machine: {machine}"])
}
