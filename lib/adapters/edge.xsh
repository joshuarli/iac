##! The shared Caddy and identity services on Threadripper.

use adapters
use inventory

const HOST = "threadripper"
const UNITS = ["stats-edge", "stats-edge-identity"]
const CONFIGS = ["Caddyfile"]

## Render the edge scope's files from the checkout.
export proc render(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  adapters.require_managed(loaded, HOST)?
  var rendered: List[adapters.RenderedFile] = []
  for unit in UNITS {
    let relative = f"units/stats/{unit}.openrc"
    rendered += [
      adapters.RenderedFile(
        host: HOST,
        path: f"/etc/init.d/{unit}",
        source: relative,
        mode: 0o755,
        owner: "root",
        group: "root",
        content: adapters.read(root, relative)?,
      ),
    ]
  }
  for config in CONFIGS {
    let relative = f"render/edge/{config}"
    rendered += [
      adapters.RenderedFile(
        host: HOST,
        path: f"/etc/stuff-native/edge/{config}",
        source: relative,
        mode: 0o644,
        owner: "root",
        group: "root",
        content: adapters.read(root, relative)?,
      ),
    ]
  }
  Ok(rendered)
}
