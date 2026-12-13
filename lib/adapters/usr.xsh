##! The usr scope: the Tailscale policy and the worker configuration kept in the usr tree.

use adapters
use check
use inventory
use files
use pyjson
use tables

const CONFIG = "inventory/shared/tailscale.toml"
const KEYS = ["files", "schema", "usr_root"]
const FILE_KEYS = ["policy", "usr_policy", "usr_worker_config", "worker_config"]

## The scope's shared configuration: where the usr tree lives and which files the scope owns.
export type Config = {usr_root: Str, policy: Str, worker_config: Str, usr_policy: Str, usr_worker_config: Str}

pure sorted_names(names: List[Str]) -> List[Str] {
  names |> sort()
}

pure text_of(table: Map[Any], key: Str) -> Str {
  match check.optional(table, key) {
    value is Str => value
    else => ""
  }
}

## Load the shared tailscale configuration, as the renderer and the verifier both need it.
export proc config(root: Path) [fs, error] -> Result[Config, adapters.AdapterError] {
  let data = adapters.read_toml(root, CONFIG)?
  if sorted_names(data.keys()) != KEYS {
    return Err(adapters.failed(f"{CONFIG}: expected {KEYS.join(", ")}"))
  }
  let schema = check.optional(data, "schema")
  if schema != 1 {
    return Err(adapters.failed(f"{CONFIG}: unsupported schema {check.repr(schema)}"))
  }
  let usr_root = text_of(data, "usr_root")
  if usr_root == "" {
    return Err(adapters.failed(f"{CONFIG}: usr_root must be a non-empty string"))
  }
  let files = match check.optional(data, "files") {
    table_raw is Map[Any] => {
      let table = tables.tabled(table_raw)
      table
    }
    else => {}
  }
  if sorted_names(files.keys()) != FILE_KEYS {
    return Err(adapters.failed(f"{CONFIG}: files must name {FILE_KEYS.join(", ")}"))
  }
  for name in files.keys() {
    let value_text = text_of(files, name)
    if value_text == "" {
      return Err(adapters.failed(f"{CONFIG}: files.{name} must be a non-empty string"))
    }
    let parts = fp"{value_text}".components()
    if value_text.starts_with("/") or ".." in parts {
      return Err(adapters.failed(f"{CONFIG}: files.{name} must stay inside its root"))
    }
  }
  Ok(Config(
    usr_root: usr_root,
    policy: text_of(files, "policy"),
    worker_config: text_of(files, "worker_config"),
    usr_policy: text_of(files, "usr_policy"),
    usr_worker_config: text_of(files, "usr_worker_config"),
  ))
}

## Render the usr scope's files from the checkout.
export proc render(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  let found = config(root)?
  Ok([
    adapters.RenderedFile(
      host: "work",
      path: "/usr/tailscale/policy.json",
      source: found.policy,
      mode: 0o644,
      owner: "josh",
      group: "staff",
      content: adapters.read(root, found.policy)?,
    ),
    adapters.RenderedFile(
      host: "work",
      path: "/usr/host/workers/setup/worker.config.json",
      source: found.worker_config,
      mode: 0o644,
      owner: "josh",
      group: "staff",
      content: adapters.read(root, found.worker_config)?,
    ),
  ])
}

# The usr tree: IAC_USR_ROOT when it is set and not empty, else the configured root.
proc usr_root(found: Config) [env, fs, error] -> Result[Path, Error] {
  var configured = found.usr_root
  let given = env.get("IAC_USR_ROOT") ?? ""
  if given != "" {
    configured = given
  }
  files.resolve(fp"{transport_expand(configured)}")
}

proc transport_expand(text: Str) [env] -> Str {
  let home = env.get("HOME") ?? ""
  if text == "~" {
    return home
  }
  if text.starts_with("~/") {
    return home + text.byte_slice(1, length: text.byte_len() - 1)
  }
  text
}

# One file of the usr tree against the committed source.
proc compare(actual: Path, expected: Bytes, source: Str) [fs] -> List[Str] {
  if !(actual.is_file() ?? false) {
    return [f"{actual}: missing"]
  }
  match actual.read_bytes() {
    Ok(found) => if found == expected { [] } else { [f"{actual}: differs from {source}"] }
    Err(error) => [f"{actual}: {check.os_detail(error.message)}"]
  }
}

## Compare the usr tree below `base` with the committed files and the policy's host map with the inventory.
export proc verify_in(loaded: inventory.Inventory, base: Path) [fs, error] -> Result[List[Str], adapters.AdapterError] {
  var errors: List[Str] = []
  let found = config(loaded.root)?
  let expected_policy = adapters.read(loaded.root, found.policy)?
  errors += compare(fp"{base}/{found.usr_policy}", expected_policy, found.policy)
  let expected_worker = adapters.read(loaded.root, found.worker_config)?
  errors += compare(fp"{base}/{found.usr_worker_config}", expected_worker, found.worker_config)
  let policy_bytes = adapters.read(loaded.root, found.policy)?
  let policy_text = policy_bytes.utf8() ?? ""
  match json.decode(policy_text) {
    Err(error) => errors += [f"{found.policy}: invalid JSON: {error.message}"]
    Ok(policy) => {
      match policy {
        table_raw is Map[Any] => {
          let table = tables.tabled(table_raw)
          match check.optional(table, "hosts") {
            hosts_raw is Map[Any] => {
              let hosts = tables.tabled(hosts_raw)
              guard let actual = pyjson.compact(hosts) else { |failure|
                return Err(adapters.failed(f"{found.policy}: {failure.message}"))
              }
              guard let wanted = pyjson.compact(inventory.host_map(loaded)) else { |failure|
                return Err(adapters.failed(f"{found.policy}: {failure.message}"))
              }
              if actual != wanted {
                errors += [f"{found.policy}: hosts do not match inventory/hosts.toml"]
              }
            }
            else => errors += [f"{found.policy}: hosts must be an object"]
          }
        }
        else => errors += [f"{found.policy}: hosts must be an object"]
      }
    }
  }
  Ok(errors)
}

## Compare the usr tree, named by IAC_USR_ROOT or the shared configuration, with the committed files and the inventory.
export proc verify(loaded: inventory.Inventory) [env, fs, error] -> Result[List[Str], adapters.AdapterError] {
  let found = config(loaded.root)?
  guard let base = usr_root(found) else { |error|
    return Err(adapters.failed(error.message))
  }
  verify_in(loaded, base)
}
