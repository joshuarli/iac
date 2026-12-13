##! The stats scope: the receiver edge on threadripper and the producer egress hook on lisa.

use adapters
use check
use inventory
use transport
use tables

const GUEST = "stats-recovery-vm"
const DNS_DESIRED = "render/stats/dns.toml"
const SHARED = "inventory/shared/cloudflare.toml"
const DNS_KEYS = ["name", "type", "content", "proxied", "ttl"]

type Slot = {host: Str, path: Str, source: Str, mode: Int}

pure unit(host: Str, location: Str, source: Str, mode: Int) -> Slot {
  Slot(host:, path: location, source:, mode:)
}

pure units() -> List[Slot] {
  [
    unit("lisa", "/etc/local.d/stats-producer-egress.start", "render/edge/stats-producer-egress.start", 0o755),
    unit("threadripper", "/etc/init.d/stats-edge", "units/stats/stats-edge.openrc", 0o755),
    unit("threadripper", "/etc/init.d/stats-edge-identity", "units/stats/stats-edge-identity.openrc", 0o755),
    unit("threadripper", "/etc/init.d/stats-local-tunnel", "units/stats/stats-local-tunnel.openrc", 0o755),
    unit("threadripper", "/etc/stats-edge/Caddyfile", "render/stats/stats-edge.Caddyfile", 0o644),
    unit("threadripper", "/etc/conf.d/stats-recovery-vm", "render/stats/stats-recovery-vm.conf", 0o600),
  ]
}

## Render the stats scope's files from the checkout.
export proc render(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  for name in ["lisa", "threadripper"] {
    adapters.require_managed(loaded, name)?
  }
  var rendered: List[adapters.RenderedFile] = []
  for item in units() {
    rendered += [
      adapters.RenderedFile(
        host: item.host,
        path: item.path,
        source: item.source,
        mode: item.mode,
        owner: "root",
        group: "root",
        content: adapters.read(root, item.source)?,
      ),
    ]
  }
  Ok(rendered)
}

# The text of a value as Python's str of a KeyError names a missing key.
pure missing(key: Str) -> Str {
  check.quote(key)
}

# The nested table of a decoded document, or an empty one.
pure table_of(value: Any) -> Map[Any] {
  match value {
    found_raw is Map[Any] => {
      let found = tables.tabled(found_raw)
      found
    }
    else => {
      let none: Map[Any] = {}
      none
    }
  }
}

# One check of the receiver's Cloudflare record, with what went wrong as text.
proc dns_error(loaded: inventory.Inventory, reach: adapters.Runner) [env, fs, process, time, error] -> Result[List[Str], Str] {
  guard let desired = adapters.read_toml(loaded.root, DNS_DESIRED) else { |error|
    return Err(error.message)
  }
  guard let cloudflare = adapters.read_toml(loaded.root, SHARED) else { |error|
    return Err(error.message)
  }
  let zone = table_of(check.optional(cloudflare, "zone"))
  if !check.has(zone, "id") {
    return Err(missing("id"))
  }
  let zone_id = check.python_str(check.optional(zone, "id"))
  if !check.has(desired, "zone") {
    return Err(missing("zone"))
  }
  if !check.has(zone, "name") {
    return Err(missing("name"))
  }
  if check.optional(desired, "zone") != check.optional(zone, "name") {
    return Ok(["Stats DNS record belongs to a different Cloudflare zone"])
  }
  for key in DNS_KEYS {
    if !check.has(desired, key) {
      return Err(missing(key))
    }
  }
  guard let host = loaded.hosts.get(GUEST) else {
    return Err(missing(GUEST))
  }
  let content = check.optional(desired, "content")
  var matches = false
  if host.placement != null {
    guard let placement = loaded.hosts.get(host.placement ?? "") else {
      return Err(missing(host.placement ?? ""))
    }
    matches = match content {
      text is Str => placement.tailnet == text
      else => false
    }
  }
  if !matches {
    return Ok(["Stats DNS does not select the receiver placement's tailnet address"])
  }
  guard let placement = loaded.hosts.get(host.placement ?? "") else {
    return Err(missing(host.placement ?? ""))
  }
  let name = check.python_str(check.optional(desired, "name"))
  let url = f"https://api.cloudflare.com/client/v4/zones/{zone_id}/dns_records?name={name}"
  let script = ". /etc/stats-edge/ingress.env\n" + "printf 'header = \"Authorization: Bearer %s\"\\n' \"$CF_API_TOKEN\" | " + f"curl -fsS --config - --max-time 10 {transport.quote(url)}"
  guard let response = reach(loaded.hosts, placement, script) else { |error|
    return Err(error.message)
  }
  guard let document = json.decode(response.stdout) else { |error|
    return Err(error.message)
  }
  let table = table_of(document)
  if check.optional(table, "success") == true {
    match check.optional(table, "result") {
      results is List[Any] => {
        if results.len() == 1 {
          for entry in results {
            let actual = table_of(entry)
            var all = true
            for key in DNS_KEYS {
              if check.optional(actual, key) != check.optional(desired, key) {
                all = false
              }
            }
            if all {
              return Ok([])
            }
          }
        }
      }
      else => {}
    }
  }
  Ok(["Stats has no matching DNS-only Cloudflare record"])
}

## Compare the receiver's Cloudflare record with the committed desired record.
export proc verify(loaded: inventory.Inventory, reach: adapters.Runner) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  match dns_error(loaded, reach) {
    Ok(errors) => Ok(errors)
    Err(text) => Ok([f"Stats DNS verification: {text}"])
  }
}
