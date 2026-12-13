##! What every scope adapter shares: the rendered file record, the adapter error and the committed-file reader.

use check
use inventory
use transport

## A scope adapter's refusal, with the message the operator reads.
export error AdapterError = Failed(message: Str) | NoRenderer(message: Str)

## One file a scope renders: where it goes on a host, where it comes from, and its bytes.
export type RenderedFile = {
  host: Str,
  path: Str,
  source: Str,
  mode: Int,
  owner: Str,
  group: Str,
  content: Bytes,
}

## The adapter error with a message.
export pure failed(message: Str) -> AdapterError {
  AdapterError.Failed(message)
}

## The adapter error for a scope that has no renderer.
export pure unrendered(scope: Str) -> AdapterError {
  AdapterError.NoRenderer(f"{scope}: no renderer for this scope")
}

## The SHA-256 of a rendered file's bytes, in hex.
export pure sha256(item: RenderedFile) -> Str {
  hash.sha256(item.content).hex()
}

## A file mode in octal digits without a prefix, as Python's `format(mode, "o")`.
export pure octal(mode: Int) -> Str {
  if mode == 0 {
    return "0"
  }
  var digits = ""
  var rest = mode
  while rest > 0 {
    digits = f"{rest % 8}" + digits
    rest = rest / 8
  }
  digits
}

## Read a committed file of the checkout, or say why it cannot be read.
export proc read(root: Path, relative: Str) [fs, error] -> Result[Bytes, AdapterError] {
  let source = fp"{root}/{relative}"
  if !(source.is_file() ?? false) {
    return Err(failed(f"{relative}: missing"))
  }
  match source.read_bytes() {
    Ok(content) => Ok(content)
    Err(error) => Err(failed(f"{relative}: {error_detail(error.message)}"))
  }
}

# The strerror part of a host error message.
pure error_detail(message: Str) -> Str {
  var detail = message
  let colon = detail.find(": ")
  if colon != null {
    detail = detail.byte_slice(colon + 2, length: detail.byte_len() - colon - 2)
  }
  let suffix = detail.find(" (os error ")
  if suffix != null {
    detail = detail.byte_slice(0, length: suffix)
  }
  detail
}

## Runs a script on a host; scope verification takes one so a test can stand in for the network.
export type Runner = proc(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError]

## The runner that reaches the host through its transport.
export proc remote(hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  transport.command(hosts, host, script)
}

## Read and decode a committed TOML file, naming what is wrong as "FILE: LOCATION: DETAIL".
export proc read_toml(root: Path, relative: Str) [fs, error] -> Result[Map[Any], AdapterError] {
  match check.read_toml(fp"{root}/{relative}", relative) {
    Ok(data) => Ok(data)
    Err(check.RecordError.Invalid {location, detail, ..}) => {
      if location == "file" {
        return Err(failed(f"{relative}: {detail}"))
      }
      Err(failed(f"{relative}: {location}: {detail}"))
    }
    Err(error) => Err(failed(error.message))
  }
}

## Require a managed host of the inventory, as every renderer does before it reads a file.
export pure require_managed(loaded: inventory.Inventory, host: Str) -> Result[Unit, AdapterError] {
  guard let found = loaded.hosts.get(host) else {
    return Err(failed(f"{host}: host is not in the inventory"))
  }
  if !found.managed {
    return Err(failed(f"{host}: host is not managed"))
  }
  Ok()
}
