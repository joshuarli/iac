##! The rendered files of a scope written under .work/, and the `render` command.

use adapters
use adapters.scope as dispatch
use check
use files
use flags
use inventory
use observe
use options
use pyjson
use report

## A refusal while writing rendered files, with the message the operator reads.
export error WriteError = Refused(message: Str)

pure refuse(message: Str) -> WriteError {
  WriteError.Refused(message)
}

# A directory under the output, private to its owner, made when it is missing.
proc private(directory: Path) [fs, error] -> Result[Unit, Error] {
  if directory.is_dir() ?? false {
    return Ok()
  }
  directory.mkdir()?
  directory.chmod(0o700)?
  Ok()
}

# Whether a path is a symbolic link; a path that does not exist is not one.
proc is_link(target: Path) [fs] -> Bool {
  target.is_symlink() ?? false
}

# The parts of an absolute rendered path below the root, or null when it escapes.
pure parts_of(location: Str) -> List[Str]? {
  if !location.starts_with("/") {
    return null
  }
  var parts: List[Str] = []
  for part in location.split("/") {
    if part == ".." {
      return null
    }
    if part != "" and part != "." {
      parts += [part]
    }
  }
  if parts.is_empty() {
    return null
  }
  parts
}

# One rendered file written under its host's directory; the text of any refusal.
proc place(directory: Path, item: adapters.RenderedFile) [fs, error] -> Result[Path, Error] {
  if !inventory.HOST_ID.matches(item.host) {
    return Err(refuse(f"{item.path}: invalid host {check.quote(item.host)}"))
  }
  guard let parts = parts_of(item.path) else {
    return Err(refuse(f"{item.path}: rendered path escapes {directory}"))
  }
  let host_directory = fp"{directory}/{item.host}"
  if is_link(host_directory) {
    return Err(refuse(f"{item.path}: rendered path traverses a symlink"))
  }
  files.private_directory(host_directory)?
  var parent = host_directory
  var index = 0
  for part in parts {
    if index < parts.len() - 1 {
      parent = fp"{parent}/{part}"
      if is_link(parent) {
        return Err(refuse(f"{item.path}: rendered path traverses a symlink"))
      }
      private(parent)?
    }
    index += 1
  }
  let target = fp"{parent}/{parts[parts.len() - 1]}"
  if is_link(target) {
    return Err(refuse(f"{item.path}: rendered path is a symlink"))
  }
  target.write(item.content, mode: item.mode)?
  Ok(target)
}

## Write rendered files under `out`, which must stay below .work/, and return where each one went.
export proc write(root: Path, out: Path, rendered: List[adapters.RenderedFile]) [fs, error] -> Result[List[Path], Error] {
  let directory = observe.work_directory(root, out)?
  files.private_directory(directory)?
  var written: List[Path] = []
  for item in rendered {
    written += [place(directory, item)?]
  }
  Ok(written)
}

## The first violated usage rule of `render`, or null.
export pure misuse(parsed: options.Args) -> Str? {
  if !parsed.host.is_empty() or parsed.check or parsed.verify or flags.given(parsed.plan) or flags.given(parsed.state) or flags.given(parsed.obs) {
    return "only --scope, --out and --json are valid with render"
  }
  null
}

## `render`: write a scope's rendered files under .work/ and say where they went.
export proc command(loaded: inventory.Inventory, root: Path, parsed: options.Args) [env, fs, process, time, error] -> report.Output {
  if !flags.given(parsed.scope) {
    return report.refused(2, ["iac: error: render needs --scope", "Run 'iac -h' for usage."])
  }
  let scope = parsed.scope ?? ""
  let requested = if flags.given(parsed.out) { fp"{parsed.out ?? ""}" } else { fp".work/render/{scope}" }
  let out = if requested.display().starts_with("/") { requested } else { fp"{root}/{requested}" }
  guard let rendered = dispatch.render(scope, root, loaded) else { |error|
    return report.refused(1, [error.message])
  }
  guard let written = write(root, out, rendered) else { |error|
    return report.refused(1, [error.message])
  }
  if parsed.json {
    var entries: List[Any] = []
    var index = 0
    for item in rendered {
      entries += [{path: item.path, source: item.source, output: written[index].display(), sha256: adapters.sha256(item)}]
      index += 1
    }
    guard let body = pyjson.pretty({scope: scope, files: entries}) else { |error|
      return report.refused(1, [error.message])
    }
    return report.printed([body])
  }
  var lines: List[Str] = []
  var index = 0
  for item in rendered {
    lines += [f"{item.path} -> {written[index].display()}"]
    index += 1
  }
  report.printed(lines)
}
