##! The usr projection: the host map, the usr scope, its rendered files and its ownership state, as deterministic JSON.

use adapters
use adapters.scope as dispatch
use check
use files
use flags
use inventory
use options
use ownership
use pyjson
use report

## The version of the projection document.
export const SCHEMA = 1
## What the document is.
export const KIND = "usr-projection"
## The only scope that has a projection.
export const SCOPE = "usr"

## A projection that cannot be built.
export error ProjectionError = Refused(message: Str)

pure refused(message: Str) -> ProjectionError {
  ProjectionError.Refused(message)
}

# A file mode as four octal digits.
pure mode_digits(mode: Int) -> Str {
  var digits = adapters.octal(mode)
  while digits.byte_len() < 4 {
    digits = "0" + digits
  }
  digits
}

## The projection of a scope: refused for any scope but usr.
export proc build(loaded: inventory.Inventory, scope: Str, owned: ownership.Ownership) [fs, error] -> Result[Map[Any], ProjectionError] {
  if scope != SCOPE {
    return Err(refused(f"project supports only the {SCOPE} scope"))
  }
  guard let record = loaded.scopes.get(scope) else {
    return Err(refused(f"unknown scope '{scope}'"))
  }
  var state: Map[Any]? = null
  for item in owned.scopes {
    if item.id == scope {
      state = ownership.scope_json(item)
    }
  }
  guard let recorded = state else {
    return Err(refused(f"{scope}: ownership record is missing"))
  }
  guard let rendered = dispatch.render(scope, loaded.root, loaded) else { |failure|
    return Err(refused(failure.message), cause: failure)
  }
  let ordered = rendered |> sort-by { |item| item.host + "\n" + item.path }
  Ok(
    {
      schema: SCHEMA,
      kind: KIND,
      scope: record,
      hosts: inventory.host_map(loaded),
      files: [
        {
          host: item.host,
          path: item.path,
          source: item.source,
          mode: mode_digits(item.mode),
          owner: item.owner,
          group: item.group,
          sha256: adapters.sha256(item),
        } for item in ordered
      ],
      ownership: recorded,
    },
  )
}

## The projection as the JSON text `project` prints and writes.
export pure render_json(projection: Map[Any]) -> Result[Str, ProjectionError] {
  match pyjson.pretty(projection) {
    Ok(text) => Ok(text + "\n")
    Err(failure) => Err(refused(failure.message), cause: failure)
  }
}

## Write the projection to a file through a synced temporary file and an atomic rename.
export proc write(target: Path, projection: Map[Any]) [env, fs, process, error] -> Result[Path, ProjectionError] {
  let text = render_json(projection)?
  let directory = target.parent()
  let made = try {
    if !(directory.is_dir() ?? false) {
      directory.mkdir(parents: true)?
    }
    files.write_atomic(directory, target.name(), text)?
  }
  match made {
    Ok(found) => Ok(found)
    Err(failure) => Err(refused(failure.message), cause: failure)
  }
}

## The first violated usage rule of `project`, or null.
export pure misuse(parsed: options.Args) -> Str? {
  if !parsed.host.is_empty() or flags.given(parsed.obs) or parsed.check or parsed.verify or flags.given(parsed.plan) or flags.given(parsed.state) {
    return "only --scope, --out and --json are valid with project"
  }
  null
}

## `project`: print the usr projection, or write it to `--out` and say where it went.
export proc command(loaded: inventory.Inventory, root: Path, parsed: options.Args, owned: ownership.Ownership?) [env, fs, process, error] -> report.Output {
  if !flags.given(parsed.scope) {
    return report.refused(2, ["iac: error: project needs --scope usr", "Run 'iac -h' for usage."])
  }
  let scope = parsed.scope ?? ""
  if scope != SCOPE {
    return report.refused(2, [f"iac: error: project supports only the usr scope, not {check.quote(scope)}", "Run 'iac -h' for usage."])
  }
  guard let records = owned else {
    return report.refused(1, [f"iac: {scope}: ownership record is missing"])
  }
  guard let projection = build(loaded, scope, records) else { |failure|
    return report.refused(1, [f"iac: {failure.message}"])
  }
  guard let text = render_json(projection) else { |failure|
    return report.refused(1, [f"iac: {failure.message}"])
  }
  var destination = ""
  if flags.given(parsed.out) {
    let requested = parsed.out ?? ""
    let target = if requested.starts_with("/") { fp"{requested}" } else { fp"{root}/{requested}" }
    guard let _ = write(target, projection) else { |failure|
      return report.refused(1, [f"iac: {failure.message}"])
    }
    destination = target.display()
  }
  if parsed.json or destination == "" {
    return report.printed([text.byte_slice(0, length: text.byte_len() - 1)])
  }
  report.printed([f"{scope}: projection schema {SCHEMA} with {projection_files(projection)} files; wrote {destination}"])
}

pure projection_files(projection: Map[Any]) -> Int {
  match check.optional(projection, "files") {
    items is List[Any] => items.len()
    else => 0
  }
}
