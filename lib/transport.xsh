##! How iac reaches a host: ssh, an ssh config, a guest behind a runner, the local shell or a container.

use inventory

## Seconds ssh waits for a connection.
export const CONNECT_TIMEOUT = 10
## Default seconds a command may run.
export const COMMAND_TIMEOUT = 120

const SAFE_WORD = rx"^[A-Za-z0-9_@%+=:,./-]+$"

## A host that could not be reached or whose command failed.
export error TransportError = Failed(host: Str, detail: Str, message: Str)

## The captured output of a command that exited 0.
export type CommandResult = {stdout: Str, stderr: Str}

## Build the error for one host.
export pure failed(host: Str, detail: Str) -> TransportError {
  TransportError.Failed(host:, detail:, message: f"{host}: {detail}")
}

## Quote one shell word for sh: '' when empty, unchanged when every character is safe, otherwise single-quoted with each ' written as '"'"'.
export pure quote(word: Str) -> Str {
  if word == "" {
    return "''"
  }
  if SAFE_WORD.matches(word) {
    return word
  }
  "'" + word.replace("'", with: "'\"'\"'") + "'"
}

## Join shell words, each quoted, with single spaces.
export pure join(words: List[Str]) -> Str {
  [quote(word) for word in words].join(" ")
}

# A home-relative path the remote shell expands, as the guest key and known-hosts references are written.
pure remote_path(reference: Str) -> Str {
  if reference.starts_with("~/") {
    return "\"$HOME\"/" + quote(reference.byte_slice(2, length: reference.byte_len() - 2))
  }
  if reference.starts_with("$HOME/") {
    return "\"$HOME\"/" + quote(reference.byte_slice(6, length: reference.byte_len() - 6))
  }
  quote(reference)
}

## Expand a leading ~ in a local path.
export pure expand(local: Str, home: Str) -> Str {
  if local == "~" {
    return home
  }
  if local.starts_with("~/") {
    return home + local.byte_slice(1, length: local.byte_len() - 1)
  }
  local
}

pure base() -> List[Str] {
  ["ssh", "-o", "BatchMode=yes", "-o", f"ConnectTimeout={CONNECT_TIMEOUT}", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2"]
}

## Wrap a script in the host's elevation.
export pure elevated(host: inventory.Host, script: Str) -> Result[Str, TransportError] {
  match host.elevate {
    "doas" => Ok(join(["doas", "-n", "sh", "-c", script]))
    "sudo" => Ok(join(["sudo", "-n", "sh", "-c", script]))
    "root" | "none" | "unknown" => Ok(join(["sh", "-c", script]))
    else => Err(failed(host.id, f"unsupported elevation {check_quote(host.elevate)}"))
  }
}

pure check_quote(text: Str) -> Str {
  if "'" in text and "\"" not in text {
    return "\"" + text + "\""
  }
  "'" + text.replace("'", with: "\\'") + "'"
}

pure ssh_prefix(host: inventory.Host, home: Str) -> Result[List[Str], TransportError] {
  match host.transport {
    "ssh" => {
      guard let target = host.ssh else {
        return Err(failed(host.id, "missing ssh target"))
      }
      Ok(base() + ["--", target])
    }
    "ssh_config" => {
      if host.ssh_config == null or host.ssh_host == null {
        return Err(failed(host.id, "missing ssh config facts"))
      }
      Ok(base() + ["-F", expand(host.ssh_config ?? "", home), "--", host.ssh_host ?? ""])
    }
    else => Err(failed(host.id, f"transport {check_quote(host.transport)} cannot run commands"))
  }
}

## The ssh argv that runs a script on a guest through its runner.
export pure guest_command(hosts: Map[inventory.Host], host: inventory.Host, script: Str) -> Result[List[Str], TransportError] {
  if host.transport != "guest_ssh" {
    return Err(failed(host.id, "host does not use guest SSH"))
  }
  if host.runner == null {
    return Err(failed(host.id, "missing runner"))
  }
  if host.port == null {
    return Err(failed(host.id, "missing port"))
  }
  if host.key_reference == null {
    return Err(failed(host.id, "missing key_reference"))
  }
  if host.known_hosts_reference == null {
    return Err(failed(host.id, "missing known_hosts_reference"))
  }
  let runner_id = host.runner ?? ""
  let runner_ssh = match hosts.get(runner_id) {
    Ok(runner) => if runner.transport == "ssh" { runner.ssh } else { null }
    Err(_) => null
  }
  guard let reach = runner_ssh else {
    return Err(failed(host.id, f"guest runner {check_quote(runner_id)} is not a direct ssh host"))
  }
  var jump_args: List[Str] = []
  if host.jump == null {
    if host.runner != host.placement {
      return Err(failed(host.id, "missing jump for a runner outside placement"))
    }
    jump_args = ["-o", "ProxyCommand=none"]
  } else {
    let jump = host.jump ?? ""
    if jump not in hosts.keys() {
      return Err(failed(host.id, f"unknown jump host {check_quote(jump)}"))
    }
    jump_args = ["-J", quote(jump)]
  }
  let port = host.port ?? 0
  let inner = (["ssh", "-o", "BatchMode=yes", "-o", f"ConnectTimeout={CONNECT_TIMEOUT}"] + jump_args + [
    "-i", remote_path(host.key_reference ?? ""),
    "-o", "IdentitiesOnly=yes",
    "-o", "StrictHostKeyChecking=yes",
    "-o", "HostKeyAlias=" + quote(host.host_key_alias ?? host.id),
    "-o", "UserKnownHostsFile=" + remote_path(host.known_hosts_reference ?? ""),
    "-p", quote(f"{port}"),
    quote("root@127.0.0.1"),
    quote(elevated(host, script)?),
  ]).join(" ")
  Ok(base() + ["--", reach, inner])
}

## A planned command: its argv and what it reads on stdin.
export type Plan = {argv: List[Str], stdin: Bytes?}

## The command that runs a script on a host, with optional stdin text.
export pure run_plan(hosts: Map[inventory.Host], host: inventory.Host, script: Str, stdin: Str?, home: Str) -> Result[Plan, TransportError] {
  let input = if stdin == null { null } else { bytes.from_text(stdin ?? "") }
  match host.transport {
    "guest_ssh" => Ok(Plan(argv: guest_command(hosts, host, script)?, stdin: input))
    "local" => Ok(Plan(argv: ["sh", "-c", script], stdin: input))
    "docker" => {
      guard let container = host.container else {
        return Err(failed(host.id, "missing container name"))
      }
      if stdin != null {
        return Ok(Plan(argv: ["docker", "exec", "-i", container, "sh", "-c", script], stdin: input))
      }
      Ok(Plan(argv: ["docker", "exec", "-i", container, "sh", "-s"], stdin: bytes.from_text(script)))
    }
    else => Ok(Plan(argv: ssh_prefix(host, home)? + [elevated(host, script)?], stdin: input))
  }
}

## The command that streams stdin into an absolute path on a host.
export pure upload_command(hosts: Map[inventory.Host], host: inventory.Host, destination: Str, home: Str) -> Result[List[Str], TransportError] {
  if !destination.starts_with("/") {
    return Err(failed(host.id, "upload destination must be absolute"))
  }
  let script = "umask 077; cat > " + quote(destination)
  match host.transport {
    "guest_ssh" => guest_command(hosts, host, script)
    "ssh" | "ssh_config" => Ok(ssh_prefix(host, home)? + [elevated(host, script)?])
    else => Err(failed(host.id, f"transport {check_quote(host.transport)} cannot upload"))
  }
}

## The command that writes an absolute path of a host to stdout.
export pure download_command(hosts: Map[inventory.Host], host: inventory.Host, source: Str, home: Str) -> Result[List[Str], TransportError] {
  if !source.starts_with("/") {
    return Err(failed(host.id, "download source must be absolute"))
  }
  if host.transport == "docker" {
    guard let container = host.container else {
      return Err(failed(host.id, "missing container name"))
    }
    return Ok(["docker", "exec", container, "cat", "--", source])
  }
  let script = "cat -- " + quote(source)
  match host.transport {
    "guest_ssh" => guest_command(hosts, host, script)
    "ssh" | "ssh_config" => Ok(ssh_prefix(host, home)? + [elevated(host, script)?])
    else => Err(failed(host.id, f"transport {check_quote(host.transport)} cannot download"))
  }
}

proc home() [env] -> Str {
  env.get("HOME") ?? ""
}

## The detail of a command that exited with code, naming the last stderr line.
export pure exit_detail(code: Int, stderr: Str) -> Str {
  f"command exited {code}{suffix(stderr)}"
}

## The detail of a command that outlived timeout seconds.
export pure timeout_detail(timeout: Int) -> Str {
  f"timed out after {timeout}s"
}

# The last stderr line, as the failure suffix.
pure suffix(stderr: Str) -> Str {
  let lines = stderr.trim().lines()
  if lines.len() == 0 {
    return ""
  }
  let last = lines[lines.len() - 1]
  ": " + last[..200]
}

# Run argv with stdin from bytes or a path and stdout to a file; stderr comes back as text.
proc execute(host_id: Str, argv: List[Str], timeout: Int, stdin: Bytes?, stdin_path: Path?, stdout: Path, scratch: Path) [fs, process, time, error] -> Result[Str, TransportError] {
  if process.which(argv[0]) is Err(_) {
    return Err(failed(host_id, f"missing command {check_quote(argv[0])}"))
  }
  let errors = fp"{scratch}/stderr"
  let source = stdin_path ?? p"/dev/null"
  let plan = match stdin {
    null => process.command_argv(argv[0], argv, stdin: source, stdout:, stderr: errors, timeout: time.seconds(timeout))
    else => process.command_argv(argv[0], argv, stdin: stdin ?? bytes.from_text(""), stdout:, stderr: errors, timeout: time.seconds(timeout))
  }
  let status = match process.run(plan) {
    Ok(found) => found
    Err(failure) => {
      if failure is ProcessError.Timeout {
        return Err(failed(host_id, timeout_detail(timeout)))
      }
      return Err(failed(host_id, failure.message))
    }
  }
  let stderr = (errors.read_bytes() ?? bytes.from_text("")).utf8() ?? ""
  let code = if status.signaled() { 0 - (status.signal_number() ?? 0) } else { status.exit_code() ?? 0 }
  if code != 0 {
    return Err(failed(host_id, exit_detail(code, stderr)))
  }
  Ok(stderr)
}

## Run a script on a host and capture its output; a nonzero exit is an error naming the last stderr line.
export proc command(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout = COMMAND_TIMEOUT, stdin: Str? = null) [env, fs, process, time, error] -> Result[CommandResult, TransportError] {
  let plan = run_plan(hosts, host, script, stdin, home())?
  guard let scratch = fs.tempdir() else { |error|
    return Err(failed(host.id, error.message))
  }
  defer { let _ = scratch.close() }
  guard let dir = scratch.host_path() else { |error|
    return Err(failed(host.id, error.message))
  }
  let out = fp"{dir}/stdout"
  let stderr = execute(host.id, plan.argv, timeout, plan.stdin, null, out, dir)?
  guard let raw = out.read_bytes() else { |error|
    return Err(failed(host.id, error.message))
  }
  guard let stdout = raw.utf8() else {
    return Err(failed(host.id, "output is not UTF-8"))
  }
  Ok(CommandResult(stdout:, stderr:))
}

## Copy a local file to an absolute path on a host, created with mode 0600 where the transport streams it.
export proc upload(hosts: Map[inventory.Host], host: inventory.Host, source: Path, destination: Str, timeout = COMMAND_TIMEOUT) [env, fs, process, time, error] -> Result[Unit, TransportError] {
  if !destination.starts_with("/") {
    return Err(failed(host.id, "upload destination must be absolute"))
  }
  if host.transport == "local" {
    match fs.copy_file(source, Path(destination)) {
      Ok(_) => {
        return Ok()
      }
      Err(error) => {
        return Err(failed(host.id, f"upload failed: {error.message}"))
      }
    }
  }
  let argv = if host.transport == "docker" {
    guard let container = host.container else {
      return Err(failed(host.id, "missing container name"))
    }
    ["docker", "cp", source.display(), f"{container}:{destination}"]
  } else {
    upload_command(hosts, host, destination, home())?
  }
  if !(source.is_file() ?? false) {
    return Err(failed(host.id, f"cannot read {source}"))
  }
  guard let scratch = fs.tempdir() else { |error|
    return Err(failed(host.id, error.message))
  }
  defer { let _ = scratch.close() }
  guard let dir = scratch.host_path() else { |error|
    return Err(failed(host.id, error.message))
  }
  let stdin_path = if host.transport == "docker" { p"/dev/null" } else { source }
  let _ = execute(host.id, argv, timeout, null, stdin_path, fp"{dir}/stdout", dir)?
  Ok()
}

## Copy an absolute path of a host byte for byte to a local file; a failed copy leaves no file.
export proc download(hosts: Map[inventory.Host], host: inventory.Host, source: Str, destination: Path, timeout = COMMAND_TIMEOUT) [env, fs, process, time, error] -> Result[Unit, TransportError] {
  if !source.starts_with("/") {
    return Err(failed(host.id, "download source must be absolute"))
  }
  if host.transport == "local" {
    match fs.copy_file(Path(source), destination) {
      Ok(_) => {
        let _ = fs.fsync(destination)
        return Ok()
      }
      Err(error) => {
        let _ = destination.remove()
        return Err(failed(host.id, f"download failed: {error.message}"))
      }
    }
  }
  let argv = download_command(hosts, host, source, home())?
  guard let scratch = fs.tempdir() else { |error|
    return Err(failed(host.id, error.message))
  }
  defer { let _ = scratch.close() }
  guard let dir = scratch.host_path() else { |error|
    return Err(failed(host.id, error.message))
  }
  match execute(host.id, argv, timeout, null, null, destination, dir) {
    Ok(_) => {
      let _ = fs.fsync(destination)
      Ok()
    }
    Err(error) => {
      let _ = destination.remove()
      Err(error)
    }
  }
}
