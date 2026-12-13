##! Static close audit of writers, managed paths, sibling docs and the report.

use lib.adapters
use lib.adapters.scope as dispatch
use lib.close
use lib.inventory

proc render(scope: Str, root: Path, inv: inventory.Inventory) [env, fs, process, time, error] -> Result[List[close.Claim], adapters.AdapterError] {
  match dispatch.render(scope, root, inv) {
    Ok(files) => Ok([close.Claim(host: item.host, path: item.path, source: item.source, sha256: adapters.sha256(item)) for item in files])
    Err(failure) => Err(failure)
  }
}

proc main(...argv: List[Str]) [env, fs, io, process, time, error] {
  let home = process.script_path()?.resolve()?.parent().parent()
  exit close.command(argv, home, render)
}
