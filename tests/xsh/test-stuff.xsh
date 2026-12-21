use accept
use adapters
use adapters.stuff
use check
use inventory
use records
use transport

const LIVE = {
  "/etc/init.d/stuff-native": "205e8768a5e5d275f98d9ff116614152bf68172e046932e0225e3a55054b67df",
  "/etc/conf.d/stuff-native.publisher": "9b3c7dde4fb776c52c37df92d6abbe12702bee5e73ca246ea485dd47b48244ea",
  "/etc/conf.d/stuff-native.reader-a": "e89b31c4546bc1b47d29688c2d23f2a3eed180a52a760a8f8b9284e0d381f6a8",
  "/etc/conf.d/stuff-native.reader-b": "b61b8ff67cb4f9aebbc5ae733729666443cca572a12ece7bd6687f50caff4455",
}
const UNIFIED = "stuff.17166969.xyz"
const PUBLICATION = "stuff-publish.17166969.xyz"
const TUNNEL = "5656ecc8-b9bd-4d70-8adb-14ff8cc91631"
const ACCOUNT = "51ef07ec650985c10550b761d43944f5"
const CARGO = "crates.17166969.xyz"
const CARGO_BLOBS = "crates-blobs.17166969.xyz"
const NPM = "npm.17166969.xyz"
const PYPI = "pypi.17166969.xyz"
const OCI = "oci.17166969.xyz"
const OCI_BLOBS = "oci-blobs.17166969.xyz"
const MIRROR = "mirror.17166969.xyz"
const ROUTES = [CARGO, CARGO_BLOBS, NPM, PYPI, UNIFIED, OCI, OCI_BLOBS, MIRROR]
const WHEEL = "annotated_doc-0.0.6-py3-none-any.whl"

pure sha256(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

pure encoded(value: Any) -> Str {
  json.encode(value) ?? "null"
}

pure reply(text: Str) -> stuff.Response {
  stuff.Response(status: 200, headers: {"content-type": "application/json"}, body: bytes.from_text(text))
}

pure healthz(role: Str, status: Str, authority: Str) -> Str {
  if role == "publisher" {
    return encoded({status: status, service: "stuff", role: role, release: stuff.RELEASE, checks: {store: {status: "ok", ms: 1}, authority: {status: "ok", detail: authority, ms: 0}}})
  }
  encoded({status: status, service: "stuff", role: role, release: stuff.RELEASE, checks: {store: {status: "ok", ms: 1}}})
}

pure identity(role: Str, authority: Str?) -> Str {
  if authority == null {
    return encoded({role: role, release: stuff.RELEASE, sourceCommit: stuff.SOURCE_REVISION, artifactSha256: stuff.ARTIFACT_SHA256, authority: null})
  }
  encoded({role: role, release: stuff.RELEASE, sourceCommit: stuff.SOURCE_REVISION, artifactSha256: stuff.ARTIFACT_SHA256, authority: {publication: authority ?? "", generation: 2}})
}

pure instances_output(publisher: Str, digest: Str) -> Str {
  "8095 " + publisher + "\n8091 " + identity("reader", null) + "\n8093 " + identity("reader", null) + f"\n{digest}  {stuff.ARTIFACT_PATH}\n"
}

pure good_instances() -> Str {
  instances_output(identity("publisher", "native"), stuff.ARTIFACT_SHA256)
}

# One extra byte on a body when it is the named fault.
pure spoiled(fault: Str, name: Str) -> Str {
  if fault == name { "x" } else { "" }
}

# The page a registry serves for a URL; a named fault changes one body or answer.
pure page(url: Str, fault: Str) -> stuff.Response? {
  let crate = "crate-body"
  let npm_tarball = "npm-tarball-body"
  let wheel = "wheel-body"
  let oci_layer = "oci-layer-body"
  let mirror = "mirror-large-body"
  if url == f"https://{UNIFIED}/healthz" {
    return reply(healthz("reader", "ok", ""))
  }
  if url == f"https://{CARGO}/current/catalog.json" {
    return reply(encoded({generation: "cargo-gen", packages: [{name: "abscissa_core", versions: [{version: "0.9.0", yanked: false}]}]}))
  }
  if url == f"https://{CARGO}/generations/cargo-gen/crates-io/ab/sc/abscissa_core" {
    return reply(encoded({name: "abscissa_core", vers: "0.9.0", cksum: sha256(crate)}))
  }
  if url == f"https://{CARGO_BLOBS}/blobs/{sha256(crate)}.crate" {
    return reply(crate + spoiled(fault, "cargo"))
  }
  if url == f"https://{NPM}/current/catalog.json" {
    return reply(encoded({generation: "npm-gen", packages: [{name: "@ampproject/remapping", versions: [{version: "2.3.0", yanked: false}]}]}))
  }
  if url == f"https://{NPM}/generations/npm-gen/@ampproject%2Fremapping" {
    let integrity = "sha512-" + hash.sha512(bytes.from_text(npm_tarball)).base64()
    return reply(encoded({"dist-tags": {latest: "2.3.0"}, versions: {"2.3.0": {dist: {tarball: f"https://{NPM}/current/-/tarballs/t.tgz", integrity: integrity, shasum: hash.sha1(bytes.from_text(npm_tarball)).hex()}}}}))
  }
  if url == f"https://{NPM}/current/-/tarballs/t.tgz" {
    return reply(npm_tarball + spoiled(fault, "npm"))
  }
  if url == f"https://{PYPI}/current/catalog.json" {
    if fault == "pypi-catalog" {
      return stuff.Response(status: 404, headers: {"content-type": "text/plain"}, body: bytes.from_text("not found"))
    }
    return reply(encoded({generation: "pypi-gen", packages: [{name: "annotated-doc", versions: [{version: "0.0.6", yanked: false}]}]}))
  }
  if url == f"https://{PYPI}/generations/pypi-gen/simple/annotated-doc/" {
    return reply(f"<a href=\"../../wheels/{WHEEL}#sha256={sha256(wheel)}\">wheel</a>")
  }
  if url == f"https://{PYPI}/generations/pypi-gen/wheels/{WHEEL}" {
    return reply(wheel + spoiled(fault, "pypi"))
  }
  if url == f"https://{OCI}/current/catalog.json" {
    return reply(encoded({generation: "oci-gen", packages: [{name: "example/app", latest: "stable", versions: [{version: "stable"}]}]}))
  }
  if url == f"https://{OCI}/v2/example/app/manifests/stable" {
    return reply(encoded({manifests: [{digest: "sha256:" + sha256("oci-config")}]}))
  }
  if url == f"https://{OCI}/v2/example/app/manifests/sha256:{sha256("oci-config")}" {
    return reply(encoded({config: {digest: "sha256:" + sha256("oci-config")}, layers: [{digest: "sha256:" + sha256(oci_layer)}]}))
  }
  if url == f"https://{OCI_BLOBS}/sha256/{sha256(oci_layer)}" {
    return reply(oci_layer + spoiled(fault, "oci"))
  }
  if url == f"https://{MIRROR}/current/catalog.json" {
    return reply(encoded({generation: "mirror-gen", artifacts: [{file: "small.tar.xz", bytes: 1, sha256: sha256("s")}, {file: "large.tar.xz", bytes: mirror.byte_len(), sha256: sha256(mirror)}]}))
  }
  if url == f"https://{MIRROR}/generations/mirror-gen/SHA256SUMS" {
    return reply(f"{sha256(mirror)}  large.tar.xz\n{sha256("s")}  small.tar.xz\n")
  }
  if url == f"https://{MIRROR}/generations/mirror-gen/large.tar.xz" {
    return reply(mirror + spoiled(fault, "mirror"))
  }
  null
}

pure served(url: Str, fault: Str) -> Result[stuff.Response, adapters.AdapterError] {
  guard let found = page(url, fault) else {
    return Err(adapters.failed(f"unexpected request {url}"))
  }
  Ok(found)
}

proc http_good(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "")
}

proc http_cargo_corrupt(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "cargo")
}

proc http_npm_corrupt(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "npm")
}

proc http_pypi_corrupt(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "pypi")
}

proc http_oci_corrupt(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "oci")
}

proc http_mirror_corrupt(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "mirror")
}

proc http_pypi_catalog_gone(url: Str, accept: Str?) [net, error] -> Result[stuff.Response, adapters.AdapterError] {
  served(url, "pypi-catalog")
}

pure dns_documents(overrides: Str) -> Str {
  var out = ""
  for name in ROUTES + [PUBLICATION] {
    var kind = "CNAME"
    var content = TUNNEL + ".cfargotunnel.com"
    var proxied = true
    if name == PUBLICATION {
      kind = "A"
      content = "100.98.145.91"
      proxied = false
    }
    if overrides == "route" and name == ROUTES[0] {
      content = "elsewhere.example"
    }
    if overrides == "proxied" and name == PUBLICATION {
      proxied = true
    }
    out += encoded({success: true, result: [{name: name, type: kind, content: content, proxied: proxied}]})
  }
  out
}

pure bucket_lines(buckets: List[Str]) -> Str {
  var out = ""
  for bucket in buckets {
    out += f"{bucket} 200 {if bucket == stuff.BLOB_BUCKET { "404" } else { "200" }}\n"
  }
  out
}

proc ssh_good(hosts: Map[inventory.Host], host: Str, script: Str) [env, fs, process, time, error] -> Result[Str, adapters.AdapterError] {
  if "dns_records" in script {
    return Ok(dns_documents(""))
  }
  if "aws-sigv4" in script and host == "threadripper" {
    return Ok(bucket_lines(stuff.BUCKETS))
  }
  if "TUNNEL_TOKEN" in script {
    return Ok(f"{ACCOUNT}\n{TUNNEL}\n4\n")
  }
  if "8095" in script {
    return Ok(good_instances())
  }
  if "stuff-publish" in script {
    return Ok(healthz("publisher", "ok", "native"))
  }
  Err(adapters.failed(f"unexpected script on {host}: {script}"))
}

proc live_with(loaded: inventory.Inventory, fetch: stuff.Fetch) -> stuff.Live {
  stuff.Live(hosts: loaded.hosts, http: fetch, ssh: ssh_good)
}

proc cloudflare() [fs, error] -> Result[stuff.Cloudflare] {
  Ok(stuff.load_cloudflare(fs.cwd()?)?)
}

type Rendered = {loaded: inventory.Inventory, files: List[adapters.RenderedFile]}

proc rendered() [fs, error] -> Result[Rendered] {
  let loaded = inventory.load(fs.cwd()?)?
  Ok({loaded: loaded, files: stuff.render(fs.cwd()?, loaded)?})
}

pure printed(item: adapters.RenderedFile, mode: Str, digest: Str) -> Str {
  f"{mode} {item.owner} {item.group}\n{digest}  {item.path}\n"
}

proc owned_paths(root: Path, name: Str, loaded: inventory.Inventory) [fs, error] -> Result[List[Str]] {
  var owned: List[Str] = []
  for environment in records.workload_environments(root, name)? {
    match records.load_workload(root, name, environment, loaded)? {
      records.Native(desired) => {
        for item in desired.config {
          owned += [desired.target.host + " " + item.path]
        }
      }
      records.Container(_) => {}
    }
  }
  Ok(owned)
}

proc verified(loaded: inventory.Inventory, fetch: stuff.Fetch) [env, fs, process, time, net, error] -> Result[List[Str]] {
  Ok(stuff.verify(loaded, live_with(loaded, fetch))?)
}

proc refused_message(result: Result[stuff.Cloudflare, adapters.AdapterError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => error.message
  }
}

test identities {
  let found = cloudflare()?
  assert found.zone == "17166969.xyz"
  assert found.tunnel == TUNNEL
  assert found.account == ACCOUNT
  assert found.worker == "stuff-failover"
  assert found.publication_host == PUBLICATION
  assert found.routes.len() == 8
  assert found.routes == ROUTES
  assert found.buckets == stuff.BUCKETS
  assert found.hosts.get("cargo")? == CARGO and found.hosts.get("cargo_blobs")? == CARGO_BLOBS and found.hosts.get("npm")? == NPM
  assert found.hosts.get("pypi")? == PYPI and found.hosts.get("oci")? == OCI and found.hosts.get("oci_blobs")? == OCI_BLOBS
  assert found.hosts.get("mirror")? == MIRROR and found.hosts.get("unified")? == UNIFIED
  assert stuff.declared(found) == []
}

test declared_rejects_route_drift {
  let found = cloudflare()?
  let drifted = {...found, routes: [route for route in found.routes if route != MIRROR]}
  assert stuff.declared(drifted).len() == 1
  let rebucketed = {...found, buckets: ["stuff-other"]}
  assert stuff.declared(rebucketed) == ["inventory/shared/cloudflare.toml: worker.buckets do not match the replica buckets"]
}

const SECTIONS = "[zone]\nname = \"a\"\nid = \"b\"\n[tunnel]\naccount = \"c\"\nid = \"d\"\n[worker]\nname = \"w\"\npublication_host = \"p\"\nroutes = [ROUTES]\nbuckets = [\"b\"]\n[hosts]\nunified = \"u\"\ncargo = \"c\"\ncargo_blobs = \"cb\"\nnpm = \"n\"\npypi = \"py\"\noci = \"o\"\noci_blobs = \"ob\"\nmirror = \"m\"\n"

proc shared_root(ctx: TestContext, body: Str) [fs, error] -> Result[Path] {
  let root = test.temp_dir(ctx)?
  fp"{root}/inventory/shared".mkdir(parents: true)?
  fp"{root}/inventory/shared/cloudflare.toml".write(body)?
  Ok(root)
}

test rejects_publication_route_and_unknown_key { |ctx|
  let routed = shared_root(ctx, "schema = 1\n" + SECTIONS.replace("ROUTES", with: "\"p\""))?
  let message = refused_message(stuff.load_cloudflare(routed))
  assert "must not be a routed host" in message, message
  let extra = shared_root(ctx, "schema = 1\nextra = 1\n" + SECTIONS.replace("ROUTES", with: "\"u\""))?
  let unknown = refused_message(stuff.load_cloudflare(extra))
  assert "unknown top-level key" in unknown, unknown
}

test rejects_other_shapes { |ctx|
  let cases = [
    ["schema = 1\n[zone]\nname = \"a\"\n", "inventory/shared/cloudflare.toml: tunnel: expected a table"],
    ["schema = 1\n" + SECTIONS.replace("ROUTES", with: "\"u\"").replace("id = \"b\"\n", with: ""), "inventory/shared/cloudflare.toml: zone.id: missing required field"],
    ["schema = 1\n" + SECTIONS.replace("ROUTES", with: "\"u\"").replace("[tunnel]", with: "[tunnel]\nextra = 1"), "inventory/shared/cloudflare.toml: tunnel.extra: unknown key"],
    ["schema = 1\n" + SECTIONS.replace("ROUTES", with: "\"u\", \"u\""), "inventory/shared/cloudflare.toml: worker.routes: duplicate entry"],
    ["schema = 1\n" + SECTIONS.replace("ROUTES", with: ""), "inventory/shared/cloudflare.toml: worker.routes: expected a non-empty array"],
    ["schema = 1\n" + SECTIONS.replace("ROUTES", with: "\"u\"").replace("cargo = \"c\"", with: "cargo = \"u\""), "inventory/shared/cloudflare.toml: hosts: duplicate hostname"],
    ["schema = 1\n" + SECTIONS.replace("ROUTES", with: "\"\""), "inventory/shared/cloudflare.toml: worker.routes[0]: expected a non-empty string"],
  ]
  for pair in cases {
    let root = shared_root(ctx, pair[0])?
    assert refused_message(stuff.load_cloudflare(root)) == pair[1], pair[0]
  }
}

test rejects_wrong_schema { |ctx|
  let root = shared_root(ctx, "schema = 2\n")?
  let message = refused_message(stuff.load_cloudflare(root))
  assert "schema" in message, message
  assert message == "inventory/shared/cloudflare.toml: schema: expected 1"
}

test unknown_shared_file { |ctx|
  let root = test.temp_dir(ctx)?
  assert refused_message(stuff.load_cloudflare(root)) == "inventory/shared/cloudflare.toml: missing"
}

test rendered_hashes {
  let found = rendered()?
  assert ([item.host for item in found.files] |> sort()) == ["stuff-primary", "stuff-primary", "stuff-primary", "stuff-primary"]
  assert ([item.path for item in found.files] |> sort()) == (LIVE.keys() |> sort())
  for item in found.files {
    assert adapters.sha256(item) == LIVE.get(item.path)?, item.path
    assert item.owner == "root" and item.group == "root"
    assert item.content.len() > 0, item.path
  }
}

test workload_record_owns_its_paths {
  let found = rendered()?
  let owned = owned_paths(fs.cwd()?, "stuff", found.loaded)?
  assert "threadripper /etc/init.d/stuff-primary-vm" in owned
  assert "threadripper /etc/init.d/stuff-reader-tunnel" in owned
  assert "threadripper /etc/init.d/stuff-store-tunnel" in owned
  assert "threadripper /etc/init.d/stuff-replica-sync" in owned
  assert "stuff-primary /etc/init.d/stuff-store" in owned
  for item in found.files {
    assert item.host + " " + item.path not in owned, item.path
  }
}

test byte_identical {
  let found = rendered()?
  for item in found.files {
    assert accept.judge(item, printed(item, adapters.octal(item.mode), adapters.sha256(item))) == [], item.path
  }
}

test negative_fixture_per_file {
  let found = rendered()?
  for item in found.files {
    let errors = accept.judge(item, printed(item, adapters.octal(item.mode), sha256(item.path)))
    assert errors.len() == 1, errors.join(" | ")
    assert item.path in errors[0]
    assert "digest" in errors[0]
  }
}

test mode_mismatch {
  let found = rendered()?
  var errors: List[Str] = []
  for item in found.files {
    let mode = if item.mode == 0o755 { "644" } else { adapters.octal(item.mode) }
    errors += accept.judge(item, printed(item, mode, adapters.sha256(item)))
  }
  assert errors.len() == 1, errors.join(" | ")
  assert "mode 644, expected 755" in errors[0]
}

test verify_ok {
  let found = rendered()?
  assert verified(found.loaded, http_good)? == []
}

test reader_health_degraded {
  let url = f"https://{UNIFIED}/healthz"
  let document = json.decode(healthz("reader", "degraded", ""))?.require(Map[Any])?
  let errors = stuff.judge_reader(url, document)
  assert errors == [f"{url}: status is 'degraded', expected 'ok'"]
}

test publisher_authority_legacy {
  let url = f"https://{PUBLICATION}/healthz"
  let document = json.decode(healthz("publisher", "ok", "legacy"))?.require(Map[Any])?
  assert stuff.judge_publisher(url, document) == [f"{url}: authority is 'legacy', expected 'native'"]
  let healthy = json.decode(healthz("publisher", "ok", "native"))?.require(Map[Any])?
  assert stuff.judge_publisher(url, healthy) == []
}

test artifact_and_source_drift {
  let text = good_instances().replace(stuff.SOURCE_REVISION, with: "0000000000000000000000000000000000000000").replace(stuff.ARTIFACT_SHA256, with: "1111111111111111111111111111111111111111111111111111111111111111")
  let errors = stuff.judge_instances(text)?
  assert errors.len() == 7, errors.join(" | ")
  assert [error for error in errors if "sourceCommit" in error].len() > 0
  assert [error for error in errors if "artifactSha256" in error].len() > 0
  assert [error for error in errors if stuff.ARTIFACT_PATH in error].len() > 0
}

test instance_authority_legacy {
  let text = instances_output(identity("publisher", "legacy"), stuff.ARTIFACT_SHA256)
  let errors = stuff.judge_instances(text)?
  assert errors == ["stuff-primary:8095/identity: authority is 'legacy', expected 'native'"]
}

test instance_missing_and_artifact_unreadable {
  let errors = stuff.judge_instances("8091 " + identity("reader", null) + "\n")?
  assert "stuff-primary:8095/identity: missing" in errors
  assert "stuff-primary:8093/identity: missing" in errors
  assert f"{stuff.ARTIFACT_PATH}: digest is None, expected {stuff.ARTIFACT_SHA256}" in errors
}

test tunnel_identity_drift {
  let found = cloudflare()?
  let errors = stuff.judge_tunnel(found, f"{ACCOUNT}\n000000000000000000000000000000000000\n4\n")?
  assert errors.len() == 1, errors.join(" | ")
  assert "tunnel id" in errors[0]
  assert stuff.judge_tunnel(found, f"{ACCOUNT}\n{TUNNEL}\n4\n")? == []
}

test tunnel_without_connections {
  let found = cloudflare()?
  let errors = stuff.judge_tunnel(found, f"{ACCOUNT}\n{TUNNEL}\n0\n")?
  assert errors == ["threadripper: cloudflared has no active tunnel connections"]
  match stuff.judge_tunnel(found, "only\n") {
    Ok(_) => assert false, "short output was accepted"
    Err(error) => assert error.message == "threadripper: tunnel identity or metrics are missing"
  }
}

test dns_route_drift {
  let found = cloudflare()?
  let errors = stuff.judge_dns(found, "100.98.145.91", dns_documents("route"))?
  assert errors.len() == 1, errors.join(" | ")
  assert ROUTES[0] in errors[0]
  assert "tunnel CNAME" in errors[0]
  assert stuff.judge_dns(found, "100.98.145.91", dns_documents(""))? == []
}

test publication_host_proxied {
  let found = cloudflare()?
  let errors = stuff.judge_dns(found, "100.98.145.91", dns_documents("proxied"))?
  assert errors.len() == 1, errors.join(" | ")
  assert PUBLICATION in errors[0]
  assert "direct tailnet address" in errors[0]
}

test dns_documents_are_split_and_checked {
  let found = cloudflare()?
  let errors = stuff.judge_dns(found, "100.98.145.91", "")?
  assert errors.len() == 9
  assert errors[0] == f"{ROUTES[0]}: DNS record is missing"
  match stuff.judge_dns(found, "100.98.145.91", "{\"success\": false, \"result\": []}") {
    Ok(_) => assert false, "a rejected read was accepted"
    Err(error) => assert error.message == "threadripper: Cloudflare DNS: Cloudflare rejected the DNS read"
  }
}

test replica_bucket_missing {
  let found = cloudflare()?
  let errors = stuff.judge_buckets(found, bucket_lines([bucket for bucket in stuff.BUCKETS if bucket != "stuff-oci-blobs"]))
  assert errors.len() == 1, errors.join(" | ")
  assert "stuff-oci-blobs" in errors[0]
  assert "no result" in errors[0]
}

test replica_current_missing {
  let found = cloudflare()?
  var out = ""
  for bucket in stuff.BUCKETS {
    let current = if bucket == "stuff-mycrates" { "500" } else if bucket == stuff.BLOB_BUCKET { "404" } else { "200" }
    out += f"{bucket} 200 {current}\n"
  }
  let errors = stuff.judge_buckets(found, out)
  assert errors.len() == 1, errors.join(" | ")
  assert "stuff-mycrates" in errors[0]
  assert "current pointer returned 500" in errors[0]
}

test registry_digest_mismatch {
  let found = rendered()?
  for pair in [["cargo", "digest does not match the index cksum"], ["npm", "digest does not match dist.integrity"], ["pypi", "digest does not match the simple page"], ["oci", "digest does not match the manifest"], ["mirror", "digest does not match SHA256SUMS"]] {
    let fetch: stuff.Fetch = match pair[0] {
      "cargo" => http_cargo_corrupt
      "npm" => http_npm_corrupt
      "pypi" => http_pypi_corrupt
      "oci" => http_oci_corrupt
      else => http_mirror_corrupt
    }
    let errors = verified(found.loaded, fetch)?
    assert errors.len() == 1, pair[0] + ": " + errors.join(" | ")
    assert pair[1] in errors[0], errors[0]
  }
}

test current_pointer_missing {
  let found = rendered()?
  let errors = verified(found.loaded, http_pypi_catalog_gone)?
  assert errors.len() == 1, errors.join(" | ")
  assert "HTTP 404" in errors[0]
}

test percent_encoding_and_joining {
  assert stuff.quote("@ampproject/remapping", "@") == "@ampproject%2Fremapping"
  assert stuff.quote("example/app", "/") == "example/app"
  assert stuff.quote("a b&c", "") == "a%20b%26c"
  assert stuff.quote("é", "") == "%C3%A9"
  assert stuff.urljoin("https://h/generations/g/simple/n/", "../../wheels/w.whl") == "https://h/generations/g/wheels/w.whl"
  assert stuff.urljoin("https://h/a/b", "c") == "https://h/a/c"
  assert stuff.urljoin("https://h/a/b", "/c") == "https://h/c"
  assert stuff.urljoin("https://h/a/b", "https://x/y") == "https://x/y"
  assert stuff.urljoin("https://h/a/b/", "./c/../d") == "https://h/a/b/d"
}

test fetch_builds_a_request_and_reports_a_refused_connection {
  match stuff.fetch("http://127.0.0.1:1/", "application/json") {
    Ok(_) => assert false, "a closed port answered"
    Err(failure) => assert failure.message.starts_with("http://127.0.0.1:1/: "), failure.message
  }
  match stuff.fetch("http://127.0.0.1:1/", null) {
    Ok(_) => assert false, "a closed port answered"
    Err(failure) => assert failure.message.starts_with("http://127.0.0.1:1/: "), failure.message
  }
}
