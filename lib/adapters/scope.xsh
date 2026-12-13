##! Which adapter renders and verifies a scope, chosen by the scope's name.

use adapters
use adapters.discover
use adapters.edge
use adapters.stats
use adapters.stuff
use adapters.usr
use check
use inventory

## Render a scope's files from the checkout with the adapter named for it.
export proc render(scope: Str, root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  if !inventory.HOST_ID.matches(scope) {
    return Err(adapters.failed(f"{check.quote(scope)}: invalid scope name"))
  }
  match scope {
    "discover" => discover.render(root, loaded)
    "edge" => edge.render(root, loaded)
    "stats" => stats.render(root, loaded)
    "stuff" => stuff.render(root, loaded)
    "usr" => usr.render(root, loaded)
    else => Err(adapters.failed(f"{scope}: no renderer for this scope"))
  }
}

## Whether the scope's adapter checks live state beyond its files.
export pure verifies(scope: Str) -> Bool {
  scope in ["discover", "stats", "stuff", "usr"]
}

## Check the live state the scope's adapter knows about, naming every difference.
export proc verify(scope: Str, loaded: inventory.Inventory, reach: adapters.Runner, live: stuff.Live) [env, fs, process, time, net, error] -> Result[List[Str], adapters.AdapterError] {
  match scope {
    "discover" => discover.verify(loaded, reach)
    "stats" => stats.verify(loaded, reach)
    "stuff" => stuff.verify(loaded, live)
    "usr" => usr.verify(loaded)
    else => Ok([])
  }
}
