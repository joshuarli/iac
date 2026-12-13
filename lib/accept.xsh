##! Acceptance of a scope: its rendered files against the live bytes on their hosts.

use adapters
use check
use inventory
use transport

# The command that prints a file's mode and owner, then its digest.
pure probe(item: adapters.RenderedFile) -> Str {
  let quoted = transport.quote(item.path)
  f"stat -c '%a %U %G' {quoted} && sha256sum {quoted}"
}

## What a host printed for a rendered file against what was rendered; every difference, in the order found.
export pure judge(item: adapters.RenderedFile, stdout: Str) -> List[Str] {
  let lines = [line for line in stdout.lines() if line.trim() != ""]
  if lines.len() < 2 {
    return [f"{item.path}: verifier returned no metadata"]
  }
  let fields = lines[0].fields()
  let digest = lines[lines.len() - 1].fields()
  if fields.len() != 3 {
    return [f"{item.path}: verifier returned malformed metadata"]
  }
  var errors: List[Str] = []
  let expected_mode = adapters.octal(item.mode)
  if fields[0] != expected_mode {
    errors += [f"{item.path}: mode {fields[0]}, expected {expected_mode}"]
  }
  if fields[1] != item.owner or fields[2] != item.group {
    errors += [f"{item.path}: owner {fields[1]}:{fields[2]}, expected {item.owner}:{item.group}"]
  }
  let found = if digest.is_empty() { "<missing>" } else { digest[0] }
  if digest.is_empty() or digest[0] != adapters.sha256(item) {
    errors += [f"{item.path}: digest {found}, expected {adapters.sha256(item)}"]
  }
  errors
}

## Compare each rendered file's mode, owner and digest on its managed host with what was rendered.
export proc verify_files(rendered: List[adapters.RenderedFile], hosts: Map[inventory.Host], reach: adapters.Runner) [env, fs, process, time, error] -> List[Str] {
  var errors: List[Str] = []
  for item in rendered {
    guard let host = hosts.get(item.host) else {
      errors += [f"{item.path}: unknown host {check.quote(item.host)}"]
      continue
    }
    if !host.managed {
      continue
    }
    match reach(hosts, host, probe(item)) {
      Ok(result) => errors += judge(item, result.stdout)
      Err(error) => errors += [f"{item.path}: missing or unreadable ({error.message})"]
    }
  }
  errors
}
