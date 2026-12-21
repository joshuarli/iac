##! The stuff scope: the native registry's init script and instance configuration on stuff-primary, and the live checks of its public surface.

use adapters
use check
use inventory
use transport
use tables

## The shared Cloudflare identities, relative to the checkout.
export const SHARED = "inventory/shared/cloudflare.toml"
## The release the scope pins.
export const RELEASE = "native-68e5ae93bcec"
## The source revision of the pinned release.
export const SOURCE_REVISION = "a75b7b6b6794599bec4aa248eb414e7d0f1e118e"
## The digest of the pinned release's artifact descriptor.
export const ARTIFACT_SHA256 = "68e5ae93bcec71be0d56b0ab1da199c3ad6973c269b7bd3fc628afd017d9a3f8"
## Where the pinned release's artifact descriptor lies on stuff-primary.
export const ARTIFACT_PATH = "/opt/stuff-native/releases/68e5ae93bcec/native/artifact.json"
## The replica buckets the failover worker reads.
export const BUCKETS = ["stuff-mycrates", "stuff-mynpm", "stuff-mypypi", "stuff-oci", "stuff-mirror", "stuff-oci-blobs"]
## The bucket holding blobs, which has no current pointer.
export const BLOB_BUCKET = "stuff-oci-blobs"
const HEALTH_TIMEOUT = 10
const BODY_TIMEOUT = 180
const BODY_LIMIT = 4294967296
const HOST_KEYS = ["unified", "cargo", "cargo_blobs", "npm", "pypi", "oci", "oci_blobs", "mirror"]
const OCI_ACCEPT = "application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json"
const CKSUM = rx"^[0-9a-f]{64}$"
const WHEEL = rx"href=[\x22][^\x22]+#sha256=[0-9a-f]{64}[\x22]"
const HEX = "0123456789ABCDEF"

type Slot = {host: Str, path: Str, source: Str, mode: Int}

pure slot(location: Str, source: Str, mode: Int) -> Slot {
  Slot(host: "stuff-primary", path: location, source:, mode:)
}

pure slots() -> List[Slot] {
  [
    slot("/etc/init.d/stuff-native", "units/stuff/stuff-primary/native.openrc", 0o755),
    slot("/etc/conf.d/stuff-native.publisher", "render/stuff/stuff-primary/stuff-native.publisher", 0o640),
    slot("/etc/conf.d/stuff-native.reader-a", "render/stuff/stuff-primary/stuff-native.reader-a", 0o640),
    slot("/etc/conf.d/stuff-native.reader-b", "render/stuff/stuff-primary/stuff-native.reader-b", 0o640),
  ]
}

## The identities the worker, the tunnel and the registry hosts are declared with.
export type Cloudflare = {
  zone: Str,
  zone_id: Str,
  account: Str,
  tunnel: Str,
  worker: Str,
  publication_host: Str,
  routes: List[Str],
  buckets: List[Str],
  hosts: Map[Str],
}

## One HTTP answer: its status, lower-cased header names and body.
export type Response = {status: Int, headers: Map[Str], body: Bytes}

## Fetch a URL, with an optional Accept header.
export type Fetch = proc(url: Str, accept: Str?) [net, error] -> Result[Response, adapters.AdapterError]

## Run a script on a managed host and return its output.
export type Shell = proc(hosts: Map[inventory.Host], host: Str, script: Str) [env, fs, process, time, error] -> Result[Str, adapters.AdapterError]

## How the verifier reaches the public surface and the hosts.
export type Live = {hosts: Map[inventory.Host], http: Fetch, ssh: Shell}

## Fetch one URL over HTTPS as the worker's clients do.
export proc fetch(url: Str, accept: Str?) [net, error] -> Result[Response, adapters.AdapterError] {
  var headers: List[Any] = []
  if accept != null {
    headers += [{name: "Accept", value: accept ?? ""}]
  }
  match net.request({method: "GET", url: url, headers: headers, timeout: 180s, max_body_bytes: BODY_LIMIT, redirects: 10}) {
    Ok(result) => {
      var named: Map[Str] = {}
      for header in result.headers {
        named[header.name.lower()] = header.value
      }
      Ok(Response(status: result.status, headers: named, body: result.body))
    }
    Err(error) => Err(adapters.failed(f"{url}: {error.message}"))
  }
}

## Run a script on a host through its transport.
export proc shell(hosts: Map[inventory.Host], host: Str, script: Str) [env, fs, process, time, error] -> Result[Str, adapters.AdapterError] {
  guard let target = hosts.get(host) else {
    return Err(adapters.failed(f"{host}: host is not in the inventory"))
  }
  match transport.command(hosts, target, script) {
    Ok(result) => Ok(result.stdout)
    Err(error) => Err(adapters.failed(error.message))
  }
}

## The live reach of the real verifier.
export pure reach(hosts: Map[inventory.Host]) -> Live {
  Live(hosts:, http: fetch, ssh: shell)
}

## Render the stuff scope's files from the checkout.
export proc render(root: Path, loaded: inventory.Inventory) [fs, error] -> Result[List[adapters.RenderedFile], adapters.AdapterError] {
  let _ = load_cloudflare(root)?
  var rendered: List[adapters.RenderedFile] = []
  for item in slots() {
    adapters.require_managed(loaded, item.host)?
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

pure shared_error(detail: Str) -> adapters.AdapterError {
  adapters.failed(f"{SHARED}: {detail}")
}

pure table_of(value: Any) -> Map[Any]? {
  match value {
    found_raw is Map[Any] => {
      let found = tables.tabled(found_raw)
      found
    }
    else => null
  }
}

pure empty_table() -> Map[Any] {
  let none: Map[Any] = {}
  none
}

pure required_string(table: Map[Any], key: Str, location: Str) -> Result[Str, adapters.AdapterError] {
  match check.optional(table, key) {
    value is Str => if value == "" { Err(shared_error(f"{location}.{key}: expected a non-empty string")) } else { Ok(value) }
    else => Err(shared_error(f"{location}.{key}: expected a non-empty string"))
  }
}

pure required_strings(table: Map[Any], key: Str, location: Str) -> Result[List[Str], adapters.AdapterError] {
  match check.optional(table, key) {
    items is List[Any] => {
      if items.is_empty() {
        return Err(shared_error(f"{location}.{key}: expected a non-empty array"))
      }
      var found: List[Str] = []
      var index = 0
      for item in items {
        match item {
          text is Str => {
            if text == "" {
              return Err(shared_error(f"{location}.{key}[{index}]: expected a non-empty string"))
            }
            found += [text]
          }
          else => return Err(shared_error(f"{location}.{key}[{index}]: expected a non-empty string"))
        }
        index += 1
      }
      for text in found {
        var count = 0
        for other in found {
          if other == text {
            count += 1
          }
        }
        if count > 1 {
          return Err(shared_error(f"{location}.{key}: duplicate entry"))
        }
      }
      Ok(found)
    }
    else => Err(shared_error(f"{location}.{key}: expected a non-empty array"))
  }
}

pure sorted_names(names: List[Str]) -> List[Str] {
  names |> sort()
}

# The first key a table has that the section does not allow, or the first allowed key it lacks.
pure shape(name: Str, table: Map[Any], keys: List[Str]) -> Result[Unit, adapters.AdapterError] {
  for key in sorted_names(table.keys()) {
    if key not in keys {
      return Err(shared_error(f"{name}.{key}: unknown key"))
    }
  }
  for key in sorted_names(keys) {
    if !check.has(table, key) {
      return Err(shared_error(f"{name}.{key}: missing required field"))
    }
  }
  Ok()
}

## Load and validate the shared Cloudflare identities.
export proc load_cloudflare(root: Path) [fs, error] -> Result[Cloudflare, adapters.AdapterError] {
  let data = adapters.read_toml(root, SHARED)?
  for key in sorted_names(data.keys()) {
    if key not in ["schema", "zone", "tunnel", "worker", "hosts"] {
      return Err(shared_error(f"{key}: unknown top-level key"))
    }
  }
  if check.optional(data, "schema") != 1 {
    return Err(shared_error("schema: expected 1"))
  }
  var sections: Map[Map[Any]] = {}
  for name in ["zone", "tunnel", "worker", "hosts"] {
    guard let found = table_of(check.optional(data, name)) else {
      return Err(shared_error(f"{name}: expected a table"))
    }
    sections[name] = found
  }
  let zone = sections.get("zone") ?? empty_table()
  let tunnel = sections.get("tunnel") ?? empty_table()
  let worker = sections.get("worker") ?? empty_table()
  let hosts = sections.get("hosts") ?? empty_table()
  shape("zone", zone, ["name", "id"])?
  shape("tunnel", tunnel, ["account", "id"])?
  shape("worker", worker, ["name", "publication_host", "routes", "buckets"])?
  shape("hosts", hosts, HOST_KEYS)?
  let publication_host = required_string(worker, "publication_host", "worker")?
  let routes = required_strings(worker, "routes", "worker")?
  let buckets = required_strings(worker, "buckets", "worker")?
  if publication_host in routes {
    return Err(shared_error("worker.publication_host: must not be a routed host"))
  }
  var mapped: Map[Str] = {}
  var seen: List[Str] = []
  for key in HOST_KEYS {
    let value = required_string(hosts, key, "hosts")?
    if value in seen {
      return Err(shared_error("hosts: duplicate hostname"))
    }
    seen += [value]
    mapped[key] = value
  }
  Ok(Cloudflare(
    zone: required_string(zone, "name", "zone")?,
    zone_id: required_string(zone, "id", "zone")?,
    account: required_string(tunnel, "account", "tunnel")?,
    tunnel: required_string(tunnel, "id", "tunnel")?,
    worker: required_string(worker, "name", "worker")?,
    publication_host: publication_host,
    routes: routes,
    buckets: buckets,
    hosts: mapped,
  ))
}

# Whether a decoded JSON value counts as set: false for null, false, 0 and an empty string, list or object.
pure truthy(value: Any) -> Bool {
  match value {
    flag is Bool => flag
    number is Int => number != 0
    text is Str => text != ""
    items is List[Any] => !items.is_empty()
    table_raw is Map[Any] => {
      let table = tables.tabled(table_raw)
      !table.is_empty()
    }
    else => value != null
  }
}

# A key's value as check.python_str writes it, or "" when the key is absent.
pure shown(table: Map[Any], key: Str) -> Str {
  if !check.has(table, key) {
    return ""
  }
  check.python_str(check.optional(table, key))
}

pure document_of(text: Str, location: Str) -> Result[Map[Any], adapters.AdapterError] {
  match json.decode(text) {
    Ok(value) => {
      match value {
        table_raw is Map[Any] => {
          let table = tables.tabled(table_raw)
          Ok(table)
        }
        else => Err(adapters.failed(f"{location}: expected a JSON object"))
      }
    }
    Err(error) => Err(adapters.failed(f"{location}: invalid JSON: {error.message}"))
  }
}

proc body(live: Live, url: Str) [net, error] -> Result[Bytes, adapters.AdapterError] {
  let response = live.http(url, null)?
  if response.status != 200 {
    return Err(adapters.failed(f"{url}: HTTP {response.status}"))
  }
  Ok(response.body)
}

proc text(live: Live, url: Str) [net, error] -> Result[Str, adapters.AdapterError] {
  guard let found = body(live, url)?.utf8() else {
    return Err(adapters.failed(f"{url}: not UTF-8"))
  }
  Ok(found)
}

proc document(live: Live, url: Str) [net, error] -> Result[Map[Any], adapters.AdapterError] {
  document_of(text(live, url)?, url)
}

## Percent-encode the UTF-8 bytes of text, keeping ASCII letters, digits, "-._~" and the characters of safe.
export pure quote(text: Str, safe: Str) -> Str {
  let kept = [byte for byte in bytes.from_text(safe)]
  var out = ""
  for byte in bytes.from_text(text) {
    let plain = (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or byte in [45, 46, 95, 126] or byte in kept
    if plain {
      out += (bytes.from_ints([byte]) ?? bytes.from_text("")).utf8() ?? ""
    } else {
      out += "%" + HEX.byte_slice(byte / 16, length: 1) + HEX.byte_slice(byte % 16, length: 1)
    }
  }
  out
}

# A path with its "." and ".." segments resolved.
pure resolved(text: Str) -> Str {
  let parts = text.split("/")
  var kept: List[Str] = []
  var trailing = false
  for part in parts {
    trailing = false
    if part == ".." {
      if kept.len() > 1 {
        var shorter: List[Str] = []
        var index = 0
        for earlier in kept {
          if index < kept.len() - 1 {
            shorter += [earlier]
          }
          index += 1
        }
        kept = shorter
      }
      trailing = true
    } else if part == "." {
      trailing = true
    } else {
      kept += [part]
    }
  }
  if trailing {
    kept += [""]
  }
  kept.join("/")
}

## Resolve a link of a simple index page against its URL: an absolute URL as given, a //host or /path reference on the base's scheme or origin, a relative one against the base's directory.
export pure urljoin(base: Str, reference: Str) -> Str {
  if reference == "" {
    return base
  }
  if rx"^[A-Za-z][A-Za-z0-9+.-]*:".matches(reference) {
    return reference
  }
  let marker = base.find("://") ?? 0
  let after = marker + 3
  let slash = base.byte_slice(after, length: base.byte_len() - after).find("/")
  let origin_end = if slash == null { base.byte_len() } else { after + (slash ?? 0) }
  let origin = base.byte_slice(0, length: origin_end)
  if reference.starts_with("//") {
    return base.byte_slice(0, length: marker + 1) + reference
  }
  var route = base.byte_slice(origin_end, length: base.byte_len() - origin_end)
  for stop in ["?", "#"] {
    let cut = route.find(stop)
    if cut != null {
      route = route.byte_slice(0, length: cut ?? 0)
    }
  }
  if reference.starts_with("/") {
    return origin + resolved(reference)
  }
  var directory = ""
  let pieces = route.split("/")
  var index = 0
  for piece in pieces {
    if index < pieces.len() - 1 {
      directory += piece + "/"
    }
    index += 1
  }
  if directory == "" {
    directory = "/"
  }
  origin + resolved(directory + reference)
}

pure crate_index(name: Str) -> Str {
  let lower = name.lower()
  let size = lower.byte_len()
  if size == 1 {
    return f"1/{lower}"
  }
  if size == 2 {
    return f"2/{lower}"
  }
  if size == 3 {
    return f"3/{lower.byte_slice(0, length: 1)}/{lower}"
  }
  f"{lower.byte_slice(0, length: 2)}/{lower.byte_slice(2, length: 2)}/{lower}"
}

# The first package that has a live version.
pure first_package(catalog: Map[Any], location: Str) -> Result[Map[Any], adapters.AdapterError] {
  match check.optional(catalog, "packages") {
    packages is List[Any] => {
      for item in packages {
        match item {
          package_raw is Map[Any] => {
            let package = tables.tabled(package_raw)
            match check.optional(package, "versions") {
              versions is List[Any] => {
                for version in versions {
                  match version {
                    entry_raw is Map[Any] => {
                      let entry = tables.tabled(entry_raw)
                      if !truthy(check.optional(entry, "yanked")) {
                        return Ok(package)
                      }
                    }
                    else => {}
                  }
                }
              }
              else => {}
            }
          }
          else => {}
        }
      }
      Err(adapters.failed(f"{location}: no package with a live version"))
    }
    else => Err(adapters.failed(f"{location}: packages is missing"))
  }
}

pure first_version(package: Map[Any], location: Str) -> Result[Str, adapters.AdapterError] {
  match check.optional(package, "versions") {
    versions is List[Any] => {
      for item in versions {
        match item {
          entry_raw is Map[Any] => {
            let entry = tables.tabled(entry_raw)
            if !truthy(check.optional(entry, "yanked")) {
              match check.optional(entry, "version") {
                version is Str => {
                  if version != "" {
                    return Ok(version)
                  }
                }
                else => {}
              }
            }
          }
          else => {}
        }
      }
    }
    else => {}
  }
  Err(adapters.failed(f"{location}: package has no live version"))
}

pure generation(catalog: Map[Any], location: Str) -> Result[Str, adapters.AdapterError] {
  match check.optional(catalog, "generation") {
    value is Str => if value == "" { Err(adapters.failed(f"{location}: generation is missing")) } else { Ok(value) }
    else => Err(adapters.failed(f"{location}: generation is missing"))
  }
}

# The hex digest of a body under a named algorithm.
pure digest(content: Bytes, algorithm: Str) -> Str {
  match algorithm {
    "sha1" => hash.sha1(content).hex()
    else => hash.sha256(content).hex()
  }
}

proc probe_cargo(live: Live, cloudflare: Cloudflare) [net, error] -> Result[List[Str], adapters.AdapterError] {
  let base = f"https://{cloudflare.hosts.get("cargo") ?? ""}"
  let catalog = document(live, f"{base}/current/catalog.json")?
  let package = first_package(catalog, "cargo catalog")?
  let name = shown(package, "name")
  let version = first_version(package, "cargo catalog")?
  let index = text(live, f"{base}/generations/{generation(catalog, "cargo catalog")?}/crates-io/{crate_index(name)}")?
  var entry: Map[Any]? = null
  for line in index.lines() {
    if line.trim() == "" {
      continue
    }
    let record = document_of(line, f"cargo index {name}")?
    if check.optional(record, "vers") == version {
      entry = record
      break
    }
  }
  guard let found = entry else {
    return Err(adapters.failed(f"cargo index {name}: version {version} is missing"))
  }
  let checksum = match check.optional(found, "cksum") {
    value is Str => value
    else => ""
  }
  if !CKSUM.matches(checksum) {
    return Err(adapters.failed(f"cargo index {name}: invalid cksum"))
  }
  let url = f"https://{cloudflare.hosts.get("cargo_blobs") ?? ""}/blobs/{checksum}.crate"
  if digest(body(live, url)?, "sha256") != checksum {
    return Ok([f"{url}: digest does not match the index cksum"])
  }
  Ok([])
}

proc probe_npm(live: Live, cloudflare: Cloudflare) [net, error] -> Result[List[Str], adapters.AdapterError] {
  let base = f"https://{cloudflare.hosts.get("npm") ?? ""}"
  let catalog = document(live, f"{base}/current/catalog.json")?
  let name = shown(first_package(catalog, "npm catalog")?, "name")
  let encoded = quote(name, "@")
  let packument = document(live, f"{base}/generations/{generation(catalog, "npm catalog")?}/{encoded}")?
  let tags = check.optional(packument, "dist-tags")
  let versions = check.optional(packument, "versions")
  guard let tag_table = table_of(tags) else {
    return Err(adapters.failed(f"npm packument {name}: tags or versions are missing"))
  }
  guard let version_table = table_of(versions) else {
    return Err(adapters.failed(f"npm packument {name}: tags or versions are missing"))
  }
  var tarball = ""
  var dist = empty_table()
  match check.optional(tag_table, "latest") {
    latest is Str => {
      match check.optional(version_table, latest) {
        version_raw is Map[Any] => {
          let version = tables.tabled(version_raw)
          match check.optional(version, "dist") {
            found_raw is Map[Any] => {
              let found = tables.tabled(found_raw)
              dist = found
              match check.optional(found, "tarball") {
                link is Str => tarball = link
                else => {}
              }
            }
            else => {}
          }
        }
        else => {}
      }
    }
    else => {}
  }
  if tarball == "" {
    return Err(adapters.failed(f"npm packument {name}: latest tarball is missing"))
  }
  let content = body(live, tarball)?
  match check.optional(dist, "integrity") {
    integrity is Str => {
      if integrity.starts_with("sha512-") {
        let actual = hash.sha512(content).base64()
        if f"sha512-{actual}" != integrity {
          return Ok([f"{tarball}: digest does not match dist.integrity"])
        }
        return Ok([])
      }
    }
    else => {}
  }
  match check.optional(dist, "shasum") {
    shasum is Str => if digest(content, "sha1") == shasum { return Ok([]) }
    else => {}
  }
  Ok([f"{tarball}: digest does not match dist.shasum"])
}

proc probe_pypi(live: Live, cloudflare: Cloudflare) [net, error] -> Result[List[Str], adapters.AdapterError] {
  let base = f"https://{cloudflare.hosts.get("pypi") ?? ""}"
  let catalog = document(live, f"{base}/current/catalog.json")?
  let name = shown(first_package(catalog, "pypi catalog")?, "name")
  let page = f"{base}/generations/{generation(catalog, "pypi catalog")?}/simple/{quote(name, "")}/"
  let html = text(live, page)?
  let hits = WHEEL.find(html)
  if hits.is_empty() {
    return Err(adapters.failed(f"{page}: no wheel with a sha256 digest"))
  }
  let matched = hits[0].text
  let link = matched.byte_slice(6, length: matched.byte_len() - 7)
  let hash_at = link.find("#") ?? 0
  let href = link.byte_slice(0, length: hash_at)
  let fragment = link.byte_slice(hash_at + 1, length: link.byte_len() - hash_at - 1)
  let expected = fragment.byte_slice((fragment.find("=") ?? 0) + 1, length: fragment.byte_len() - (fragment.find("=") ?? 0) - 1)
  let url = urljoin(page, href)
  if digest(body(live, url)?, "sha256") != expected {
    return Ok([f"{url}: digest does not match the simple page"])
  }
  Ok([])
}

proc oci_manifest(live: Live, url: Str) [net, error] -> Result[Map[Any], adapters.AdapterError] {
  let response = live.http(url, OCI_ACCEPT)?
  if response.status != 200 {
    return Err(adapters.failed(f"{url}: HTTP {response.status}"))
  }
  guard let content = response.body.utf8() else {
    return Err(adapters.failed(f"{url}: not UTF-8"))
  }
  document_of(content, url)
}

proc probe_oci(live: Live, cloudflare: Cloudflare) [net, error] -> Result[List[Str], adapters.AdapterError] {
  let base = f"https://{cloudflare.hosts.get("oci") ?? ""}"
  let catalog = document(live, f"{base}/current/catalog.json")?
  let package = first_package(catalog, "oci catalog")?
  let name = shown(package, "name")
  let tag = match check.optional(package, "latest") {
    value is Str => value
    else => ""
  }
  if tag == "" {
    return Err(adapters.failed(f"oci catalog: package {name} has no tag"))
  }
  let repository = quote(name, "/")
  let reference = f"{base}/v2/{repository}/manifests/{quote(tag, "")}"
  var manifest = oci_manifest(live, reference)?
  match check.optional(manifest, "manifests") {
    manifests is List[Any] => {
      var first: Map[Any]? = null
      for item in manifests {
        first = table_of(item)
        break
      }
      guard let entry = first else {
        return Err(adapters.failed(f"{reference}: empty index"))
      }
      match check.optional(entry, "digest") {
        value is Str => manifest = oci_manifest(live, f"{base}/v2/{repository}/manifests/{value}")?
        else => return Err(adapters.failed(f"{reference}: index entry has no digest"))
      }
    }
    else => {}
  }
  var digests: List[Str] = []
  match check.optional(manifest, "layers") {
    layers is List[Any] => {
      for layer in layers {
        match layer {
          entry_raw is Map[Any] => {
            let entry = tables.tabled(entry_raw)
            match check.optional(entry, "digest") {
              value is Str => digests += [value]
              else => {}
            }
          }
          else => {}
        }
      }
    }
    else => {}
  }
  match check.optional(manifest, "config") {
    config_raw is Map[Any] => {
      let config = tables.tabled(config_raw)
      match check.optional(config, "digest") {
        value is Str => digests += [value]
        else => {}
      }
    }
    else => {}
  }
  if digests.is_empty() {
    return Err(adapters.failed(f"{reference}: manifest has no config or layer digest"))
  }
  let chosen = digests[0]
  if !chosen.starts_with("sha256:") {
    return Err(adapters.failed(f"{reference}: unsupported blob digest {check.repr(chosen)}"))
  }
  let expected = chosen.byte_slice(7, length: chosen.byte_len() - 7)
  let url = f"https://{cloudflare.hosts.get("oci_blobs") ?? ""}/sha256/{expected}"
  if digest(body(live, url)?, "sha256") != expected {
    return Ok([f"{url}: digest does not match the manifest"])
  }
  Ok([])
}

proc probe_mirror(live: Live, cloudflare: Cloudflare) [net, error] -> Result[List[Str], adapters.AdapterError] {
  let base = f"https://{cloudflare.hosts.get("mirror") ?? ""}"
  let catalog = document(live, f"{base}/current/catalog.json")?
  let edition = generation(catalog, "mirror catalog")?
  let location = f"{base}/current/catalog.json"
  var artifacts: List[Any] = []
  match check.optional(catalog, "artifacts") {
    items is List[Any] => artifacts = items
    else => {}
  }
  if artifacts.is_empty() {
    return Err(adapters.failed(f"{location}: artifacts are missing"))
  }
  var chosen: Map[Any]? = null
  var largest = 0
  for item in artifacts {
    match item {
      entry_raw is Map[Any] => {
        let entry = tables.tabled(entry_raw)
        match check.optional(entry, "bytes") {
          size is Int => {
            if chosen == null or size > largest {
              chosen = entry
              largest = size
            }
          }
          else => {}
        }
      }
      else => {}
    }
  }
  guard let selected = chosen else {
    return Err(adapters.failed(f"{location}: no sized artifact"))
  }
  var name = ""
  var expected = ""
  var named = false
  match check.optional(selected, "file") {
    value is Str => {
      name = value
      match check.optional(selected, "sha256") {
        digest_text is Str => {
          expected = digest_text
          named = true
        }
        else => {}
      }
    }
    else => {}
  }
  if !named {
    return Err(adapters.failed(f"{location}: artifact has no file or sha256"))
  }
  let sums_url = f"{base}/generations/{edition}/SHA256SUMS"
  let sums = text(live, sums_url)?
  var listed: Map[Str] = {}
  for line in sums.lines() {
    let fields = line.fields()
    if fields.len() == 2 {
      listed[fields[1]] = fields[0]
    }
  }
  let current = match listed.get(name) {
    Ok(value) => value
    Err(_) => null
  }
  if current != expected {
    return Ok([f"{sums_url}: {name} does not match the catalog"])
  }
  let url = f"{base}/generations/{edition}/{quote(name, "")}"
  if digest(body(live, url)?, "sha256") != expected {
    return Ok([f"{url}: digest does not match SHA256SUMS"])
  }
  Ok([])
}

pure same_set(left: List[Str], right: List[Str]) -> Bool {
  for item in left {
    if item not in right {
      return false
    }
  }
  for item in right {
    if item not in left {
      return false
    }
  }
  true
}

## The declared routes and buckets against the hosts and replica buckets the scope knows.
export pure declared(cloudflare: Cloudflare) -> List[Str] {
  var errors: List[Str] = []
  let routed = [cloudflare.hosts.get(key) ?? "" for key in ["cargo", "cargo_blobs", "npm", "pypi", "unified", "oci", "oci_blobs", "mirror"]]
  if !same_set(cloudflare.routes, routed) {
    errors += [f"{SHARED}: worker.routes do not match the registry hosts"]
  }
  if !same_set(cloudflare.buckets, BUCKETS) {
    errors += [f"{SHARED}: worker.buckets do not match the replica buckets"]
  }
  errors
}

# The first mismatch of each expected key of a health document.
pure mismatches(prefix: Str, document: Map[Any], expected: List[List[Str]]) -> List[Str] {
  var errors: List[Str] = []
  for pair in expected {
    if check.optional(document, pair[0]) != pair[1] {
      errors += [f"{prefix}: {pair[0]} is {check.repr(check.optional(document, pair[0]))}, expected {check.repr(pair[1])}"]
    }
  }
  errors
}

proc reader_health(live: Live, cloudflare: Cloudflare) [net, error] -> Result[List[Str], adapters.AdapterError] {
  let url = f"https://{cloudflare.hosts.get("unified") ?? ""}/healthz"
  Ok(judge_reader(url, document(live, url)?))
}

## What is wrong with the reader's health document.
export pure judge_reader(url: Str, found: Map[Any]) -> List[Str] {
  mismatches(url, found, [["status", "ok"], ["service", "stuff"], ["role", "reader"], ["release", RELEASE]])
}

proc publisher_health(live: Live, cloudflare: Cloudflare) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  let url = f"https://{cloudflare.publication_host}/healthz"
  let output = live.ssh(live.hosts, "threadripper", f"curl -fsS --max-time {HEALTH_TIMEOUT} {url}")?
  Ok(judge_publisher(url, document_of(output, url)?))
}

## What is wrong with the publisher's health document.
export pure judge_publisher(url: Str, found: Map[Any]) -> List[Str] {
  var errors = mismatches(url, found, [["status", "ok"], ["service", "stuff"], ["role", "publisher"], ["release", RELEASE]])
  var detail: Any = null
  match check.optional(found, "checks") {
    checks_raw is Map[Any] => {
      let checks = tables.tabled(checks_raw)
      match check.optional(checks, "authority") {
        authority_raw is Map[Any] => {
          let authority = tables.tabled(authority_raw)
          detail = check.optional(authority, "detail")
        }
        else => {}
      }
    }
    else => {}
  }
  if detail != "native" {
    errors += [f"{url}: authority is {check.repr(detail)}, expected 'native'"]
  }
  errors
}

pure control() -> List[List[Any]] {
  [[8095, "publisher"], [8091, "reader"], [8093, "reader"]]
}

const IDENTITY_QUERY = r"""
printf %s "@PORT@ "; curl -fsS --max-time @TIMEOUT@ "http://127.0.0.1:@PORT@/identity"; printf "\n"
"""

const TUNNEL_SCRIPT = r"""
. /etc/stuff-native/tunnel.env
printf %s "$TUNNEL_TOKEN" | python3 -c 'import base64,json,sys; t=sys.stdin.read().strip(); d=json.loads(base64.urlsafe_b64decode(t + "=" * (-len(t) % 4))); print(d["a"]); print(d["t"])'
curl -fsS --max-time 5 http://127.0.0.1:18486/metrics | sed -n 's/^cloudflared_tunnel_ha_connections //p'
"""

const DNS_SCRIPT = r"""
. /etc/stuff-native/cloudflare-dns.env
for name in @NAMES@; do
  printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" | curl -fsS --config - --max-time 10 "https://api.cloudflare.com/client/v4/zones/@ZONE@/dns_records?name=$name" || printf '{"success":false,"result":[]}\n'
done
"""

const BUCKET_SCRIPT = r"""
set -a; . /etc/stuff-native/replica-sync.env; set +a
for bucket in @BUCKETS@; do
  credentials=$(printf 'user = "%s:%s"\n' "$STUFF_COPY_DEST_S3_ACCESS_KEY_ID" "$STUFF_COPY_DEST_S3_SECRET_ACCESS_KEY")
  list=$(printf '%s\n' "$credentials" | curl -sS --config - --max-time 10 -o /dev/null -w '%{http_code}' --aws-sigv4 'aws:amz:auto:s3' "${STUFF_COPY_DEST_S3_ENDPOINT%/}/$bucket?list-type=2&max-keys=1")
  current=$(printf '%s\n' "$credentials" | curl -sS --config - --max-time 10 -o /dev/null -w '%{http_code}' --aws-sigv4 'aws:amz:auto:s3' "${STUFF_COPY_DEST_S3_ENDPOINT%/}/$bucket/current")
  printf "%s %s %s\n" "$bucket" "$list" "$current"
done
"""

proc instances(live: Live) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  var parts: List[Str] = []
  for entry in control() {
    let port = check.python_str(entry[0])
    parts += [IDENTITY_QUERY.replace("@PORT@", with: port).replace("@TIMEOUT@", with: f"{HEALTH_TIMEOUT}")]
  }
  let output = live.ssh(live.hosts, "stuff-primary", f"{parts.join("; ")}; sha256sum {ARTIFACT_PATH}")?
  judge_instances(output)
}

## What is wrong with the identities the three instances and the artifact digest reported.
export pure judge_instances(output: Str) -> Result[List[Str], adapters.AdapterError] {
  var records: Map[Map[Any]] = {}
  var artifact: Str? = null
  for line in output.lines() {
    if line.trim() == "" {
      continue
    }
    let space = line.find(" ")
    let port_text = if space == null { line } else { line.byte_slice(0, length: space ?? 0) }
    let payload = if space == null { "" } else { line.byte_slice((space ?? 0) + 1, length: line.byte_len() - (space ?? 0) - 1) }
    if port_text in ["8095", "8091", "8093"] {
      records[port_text] = document_of(payload, f"stuff-primary:{port_text}/identity")?
    } else {
      let fields = line.fields()
      if fields.len() == 2 and fields[1] == ARTIFACT_PATH {
        artifact = fields[0]
      }
    }
  }
  var errors: List[Str] = []
  for entry in control() {
    let port = check.python_str(entry[0])
    let role = check.python_str(entry[1])
    guard let found = records.get(port) else {
      errors += [f"stuff-primary:{port}/identity: missing"]
      continue
    }
    errors += mismatches(f"stuff-primary:{port}/identity", found, [["role", role], ["release", RELEASE], ["sourceCommit", SOURCE_REVISION], ["artifactSha256", ARTIFACT_SHA256]])
    if role == "publisher" {
      var publication: Any = null
      match check.optional(found, "authority") {
        authority_raw is Map[Any] => {
          let authority = tables.tabled(authority_raw)
          publication = check.optional(authority, "publication")
        }
        else => {}
      }
      if publication != "native" {
        errors += [f"stuff-primary:{port}/identity: authority is {check.repr(publication)}, expected 'native'"]
      }
    }
  }
  if artifact != ARTIFACT_SHA256 {
    let shown_digest = if artifact == null { "None" } else { check.quote(artifact ?? "") }
    errors += [f"{ARTIFACT_PATH}: digest is {shown_digest}, expected {ARTIFACT_SHA256}"]
  }
  Ok(errors)
}

proc tunnel(live: Live, cloudflare: Cloudflare) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  judge_tunnel(cloudflare, live.ssh(live.hosts, "threadripper", TUNNEL_SCRIPT)?)
}

## What is wrong with the tunnel identity and connection count threadripper reported.
export pure judge_tunnel(cloudflare: Cloudflare, output: Str) -> Result[List[Str], adapters.AdapterError] {
  let lines = [line for line in output.lines() if line.trim() != ""]
  if lines.len() < 3 {
    return Err(adapters.failed("threadripper: tunnel identity or metrics are missing"))
  }
  var errors: List[Str] = []
  if lines[0] != cloudflare.account {
    errors += [f"threadripper: tunnel account is {check.quote(lines[0])}, expected {check.quote(cloudflare.account)}"]
  }
  if lines[1] != cloudflare.tunnel {
    errors += [f"threadripper: tunnel id is {check.quote(lines[1])}, expected {check.quote(cloudflare.tunnel)}"]
  }
  let connections = lines[2].parse_int() ?? 0
  if connections < 1 {
    errors += ["threadripper: cloudflared has no active tunnel connections"]
  }
  Ok(errors)
}

# The records of every Cloudflare document in the output: type, content and whether proxied.
type Dns = {kind: Str, content: Str, proxied: Bool}

# The top-level JSON values of text that holds several one after another.
pure documents(text: Str) -> List[Str] {
  let raw = bytes.from_text(text)
  let size = raw.len()
  var found: List[Str] = []
  var index = 0
  while index < size {
    let first = raw.byte_at(index)
    if first == 32 or first == 9 or first == 10 or first == 13 {
      index += 1
      continue
    }
    let start = index
    if first == 123 or first == 91 {
      var depth = 0
      var quoted = false
      var escaped = false
      while index < size {
        let byte = raw.byte_at(index)
        index += 1
        if quoted {
          if escaped {
            escaped = false
          } else if byte == 92 {
            escaped = true
          } else if byte == 34 {
            quoted = false
          }
        } else if byte == 34 {
          quoted = true
        } else if byte == 123 or byte == 91 {
          depth += 1
        } else if byte == 125 or byte == 93 {
          depth -= 1
          if depth == 0 {
            break
          }
        }
      }
    } else {
      while index < size {
        let byte = raw.byte_at(index)
        if byte == 32 or byte == 9 or byte == 10 or byte == 13 or byte == 123 or byte == 91 {
          break
        }
        index += 1
      }
    }
    found += [text.byte_slice(start, length: index - start)]
  }
  found
}

pure dns_records(text: Str, location: Str) -> Result[Map[Dns], adapters.AdapterError] {
  var records: Map[Dns] = {}
  for piece in documents(text) {
    guard let found = json.decode(piece) else { |error|
      return Err(adapters.failed(f"{location}: invalid JSON: {error.message}"))
    }
    guard let table = table_of(found) else {
      return Err(adapters.failed(f"{location}: Cloudflare rejected the DNS read"))
    }
    if !truthy(check.optional(table, "success")) {
      return Err(adapters.failed(f"{location}: Cloudflare rejected the DNS read"))
    }
    match check.optional(table, "result") {
      results is List[Any] => {
        for item in results {
          match item {
            record_raw is Map[Any] => {
              let record = tables.tabled(record_raw)
              match check.optional(record, "name") {
                name is Str => {
                  match check.optional(record, "type") {
                    kind is Str => {
                      match check.optional(record, "content") {
                        content is Str => records[name] = Dns(kind:, content:, proxied: check.optional(record, "proxied") == true)
                        else => {}
                      }
                    }
                    else => {}
                  }
                }
                else => {}
              }
            }
            else => {}
          }
        }
      }
      else => {}
    }
  }
  Ok(records)
}

pure proxied_text(proxied: Bool) -> Str {
  if proxied { "True" } else { "False" }
}

proc records_dns(live: Live, cloudflare: Cloudflare, loaded: inventory.Inventory) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  let names = cloudflare.routes + [cloudflare.publication_host]
  let quoted = [f"'{name}'" for name in names].join(" ")
  let script = DNS_SCRIPT.replace("@NAMES@", with: quoted).replace("@ZONE@", with: cloudflare.zone_id)
  var tailnet: Str? = null
  match loaded.hosts.get("threadripper") {
    Ok(threadripper) => tailnet = threadripper.tailnet
    Err(_) => {}
  }
  judge_dns(cloudflare, tailnet, live.ssh(live.hosts, "threadripper", script)?)
}

## What is wrong with the DNS records threadripper read: the tunnel CNAMEs and the direct publication address.
export pure judge_dns(cloudflare: Cloudflare, tailnet: Str?, output: Str) -> Result[List[Str], adapters.AdapterError] {
  let records = dns_records(output, "threadripper: Cloudflare DNS")?
  let expected_tunnel = f"{cloudflare.tunnel}.cfargotunnel.com"
  var errors: List[Str] = []
  for name in cloudflare.routes {
    guard let record = records.get(name) else {
      errors += [f"{name}: DNS record is missing"]
      continue
    }
    if record.kind != "CNAME" or record.content != expected_tunnel or !record.proxied {
      errors += [f"{name}: DNS is {record.kind} {record.content} proxied={proxied_text(record.proxied)}, expected the tunnel CNAME"]
    }
  }
  match records.get(cloudflare.publication_host) {
    Ok(record) => {
      if record.kind != "A" or tailnet != record.content or record.proxied {
        errors += [f"{cloudflare.publication_host}: DNS is {record.kind} {record.content} proxied={proxied_text(record.proxied)}, expected the direct tailnet address"]
      }
    }
    Err(_) => errors += [f"{cloudflare.publication_host}: DNS record is missing"]
  }
  Ok(errors)
}

proc buckets(live: Live, cloudflare: Cloudflare) [env, fs, process, time, error] -> Result[List[Str], adapters.AdapterError] {
  let script = BUCKET_SCRIPT.replace("@BUCKETS@", with: cloudflare.buckets.join(" "))
  Ok(judge_buckets(cloudflare, live.ssh(live.hosts, "threadripper", script)?))
}

## What is wrong with the replica buckets the sync host probed.
export pure judge_buckets(cloudflare: Cloudflare, output: Str) -> List[Str] {
  var errors: List[Str] = []
  var seen: List[Str] = []
  for line in output.lines() {
    let fields = line.fields()
    if fields.len() != 3 {
      continue
    }
    seen += [fields[0]]
    if fields[1] != "200" {
      errors += [f"{fields[0]}: replica bucket read returned {fields[1]}"]
    } else if fields[0] != BLOB_BUCKET and fields[2] != "200" {
      errors += [f"{fields[0]}: replica current pointer returned {fields[2]}"]
    }
  }
  for bucket in cloudflare.buckets {
    if bucket not in seen {
      errors += [f"{bucket}: replica bucket probe returned no result"]
    }
  }
  errors
}

## Check the public surface of the registry and its hosts against the pinned release, collecting every difference.
export proc verify(loaded: inventory.Inventory, live: Live) [env, fs, process, time, net, error] -> Result[List[Str], adapters.AdapterError] {
  let cloudflare = load_cloudflare(loaded.root)?
  var errors = declared(cloudflare)
  var steps: List[Result[List[Str], adapters.AdapterError]] = []
  steps += [reader_health(live, cloudflare)]
  steps += [publisher_health(live, cloudflare)]
  steps += [instances(live)]
  steps += [tunnel(live, cloudflare)]
  steps += [records_dns(live, cloudflare, loaded)]
  steps += [buckets(live, cloudflare)]
  steps += [probe_cargo(live, cloudflare)]
  steps += [probe_npm(live, cloudflare)]
  steps += [probe_pypi(live, cloudflare)]
  steps += [probe_oci(live, cloudflare)]
  steps += [probe_mirror(live, cloudflare)]
  for step in steps {
    match step {
      Ok(found) => errors += found
      Err(error) => errors += [error.message]
    }
  }
  Ok(errors)
}
