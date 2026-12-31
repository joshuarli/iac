##! A pretended Compute API, and what IAM says of service accounts. It keeps everything in the directory IAC_FAKE_GOOGLE names, and fails as `fault` there says.

use cloud
use stamp

## The variable naming the pretended API's directory.
export const VARIABLE = "IAC_FAKE_GOOGLE"

## Everything it knows. `seen` maps a request's ID to the name of the operation it started.
export type Known = {resources: Map[Map[Any]], operations: List[Map[Any]], seen: Map[Str], next: Int}

const ADDRESSES: Map[Str] = {accessConfigs: "natIP", ipv6AccessConfigs: "externalIpv6"}
const LINK = "https://www.googleapis.com/compute/v1/"

proc directory() [env] -> Path {
  Path(env.get(VARIABLE) ?? "")
}

## Read what it knows.
export proc known() [env, fs, error] -> Result[Known, Error] {
  let source = directory() / "known.json"
  if !source.exists()? { return Ok(Known(resources: {}, operations: [], seen: {}, next: 1)) }
  json.decode(source.read_text()?)?.require(Known)
}

## Replace what it knows, as someone else changing the project would.
export proc know(next: Known) [env, fs, error] -> Result[Unit, Error] {
  (directory() / "known.json").write(json.encode(next)?)?
  Ok()
}

## How many requests that change something it has been sent.
export proc writes() [env, fs, error] -> Result[Int, Error] {
  let source = directory() / "writes"
  if !source.exists()? { return Ok(0) }
  Ok(source.read_text()?.lines().len())
}

pure answer(status: Int, body: Map[Any]) -> cloud.Response {
  cloud.Response(status:, body:, at: 0)
}

proc number(name: Str, otherwise: Int) [env, fs, error] -> Result[Int, Error] {
  let source = directory() / name
  if source.exists()? { Ok(source.read_text()?.parse_int()?) } else { Ok(otherwise) }
}

## What its clock shows, in milliseconds. A test moves it by writing the file `clock`; at zero it does not say.
export proc clock() [env, fs, error] -> Result[Int, Error] {
  number("clock", 1000)
}

## Let everything cost what it costs.
export proc admit(directory: Path, project: Str, items: List[cloud.Billable], hours: Int?) [env, fs, process, time, error] -> Result[Unit, Error] {
  Ok()
}

## How long this machine has been up. A test that has written a number of milliseconds to the file `nap` lets it sleep for that
## long before every look.
export proc uptime() [env, fs, time, error] -> Result[Int, Error] {
  let shown = number("uptime", 0)? + number("nap", 0)?
  (directory() / "uptime").write(f"{shown}")?
  Ok(shown)
}

pure refusal(status: Int, message: Str) -> cloud.Response {
  answer(status, {error: {message: message}})
}

pure text(value: Any) -> Str {
  match value {
    found is Str => found
    else => ""
  }
}

pure object(value: Any) -> Map[Any] {
  cloud.object(value)
}

pure items_of(value: Any) -> List[Any] {
  match value {
    items is List[Any] => items
    else => []
  }
}

# Google leaves out what is false.
pure reported(fields: Map[Any]) -> Map[Any] {
  var out: Map[Any] = {}
  for {key: name, value: inner} in fields { if (json.encode(inner) ?? "") != "false" { out[name] = inner } }
  out
}

pure print_of(value: Any) -> Str {
  hash.sha256(bytes.from_text(json.encode(value) ?? "")).hex()[0..12]
}

# A resource as Google shows it, with the fingerprints of what it has now.
pure shown(target: Str, fields: Map[Any]) -> Map[Any] {
  if "/subnetworks/" in target { return fields.set("fingerprint", print_of(fields.remove("fingerprint"))) }
  if "/disks/" not in target and "/instances/" not in target and "/images/" not in target { return fields }
  var out = fields.set("labelFingerprint", print_of(fields.get("labels") ?? null))
  if "/instances/" in target {
    for part in ["tags", "metadata"] {
      let have = object(fields.get(part) ?? null)
      out = out.set(part, have.set("fingerprint", print_of(have.get("items") ?? null)))
    }
  }
  out
}

## Whether Google's description has a request, with nothing unknown in its address.
export pure described(requests: Map[Any], method: Str, path: Str, names: List[Str]) -> Bool {
  let parts = path.split("/")
  for {key: known, value: inner} in requests {
    let words = known.split(" ")
    let wanted = words[1].split("/")
    if words[0] != method or wanted.len() != parts.len() { continue }
    if false in [wanted[i] == parts[i] or (wanted[i].starts_with("{") and parts[i] != "") for i in range(parts.len())] { continue }
    let allowed = [text(name) for name in items_of(inner)]
    return false not in [name in allowed for name in names]
  }
  false
}

# Why an interface gets no external address: https://docs.cloud.google.com/compute/docs/ip-addresses/configure-static-external-ip-address says that
# one that is there has to be removed first. The words are made up.
pure unopened(instance: Map[Any], name: Str) -> Str {
  let found = [object(item) for item in items_of(instance.get("networkInterfaces") ?? null) if object(item).get("name") == Ok(name)]
  if found.is_empty() { return f"The instance has no network interface '{name}'" }
  if items_of(found[0].get("accessConfigs") ?? null).is_empty() { "" } else { "At most one access config currently supported" }
}

# The names that Google gives to entries of external addresses without one.
const ENTRIES: Map[Str] = {accessConfigs: "External NAT", ipv6AccessConfigs: "External IPv6"}

# An instance whose network interfaces and external addresses have the names that Google gives them.
pure wired(fields: Map[Any]) -> Map[Any] {
  var wires: List[Map[Any]] = []
  for index, item in items_of(fields.get("networkInterfaces") ?? null) {
    var wire = object(item).set("name", f"nic{index}")
    for {key: list, value: name} in ENTRIES { if list in wire { wire = wire.set(list, [patched({name: name}, object(entry)) for entry in items_of(wire.get(list) ?? null)]) } }
    wires += [wire]
  }
  if wires.is_empty() { fields } else { fields.set("networkInterfaces", wires) }
}

## An instance without the entry of that name at an interface, in whichever list it is.
export pure closed(instance: Map[Any], wire: Str, name: Str) -> Map[Any] {
  var wires: List[Map[Any]] = []
  for item in items_of(instance.get("networkInterfaces") ?? null) {
    var now = object(item)
    if text(now.get("name") ?? null) == wire {
      for list in ENTRIES.keys() {
        let left = [entry for entry in items_of(now.get(list) ?? null) if text(object(entry).get("name") ?? null) != name]
        now = if left.is_empty() { now.remove(list) } else { now.set(list, left) }
      }
    }
    wires += [now]
  }
  instance.set("networkInterfaces", wires)
}

# What a method makes of a resource.
pure changed(target: Str, verb: Str, before: Map[Any], body: Map[Any], query: Map[Str]) -> Map[Any] {
  match verb {
    "setLabels" => before.set("labels", body.get("labels") ?? null)
    "setTags" => before.set("tags", {items: body.get("items") ?? null})
    "setMetadata" => before.set("metadata", {items: body.get("items") ?? null})
    "setDeletionProtection" => before.set("deletionProtection", query.get("deletionProtection") == Ok("true"))
    "setDiskAutoDelete" => before.set("disks", [
      if object(item).get("deviceName") == query.get("deviceName") { reported(object(item).set("autoDelete", query.get("autoDelete") == Ok("true"))) } else { object(item) }
      for item in items_of(before.get("disks") ?? null)
    ])
    "deleteAccessConfig" => closed(before, query.get("networkInterface") ?? "", query.get("accessConfig") ?? "")
    "addAccessConfig" => {
      let given: Map[Any] = {name: "External NAT", networkTier: "PREMIUM", type: "ONE_TO_ONE_NAT"}
      let entry = patched(given, body).set("natIP", query.get("address") ?? "")
      before.set("networkInterfaces", [
        if object(item).get("name") == query.get("networkInterface") { object(item).set("accessConfigs", [entry]) } else { object(item) }
        for item in items_of(before.get("networkInterfaces") ?? null)
      ])
    }
    else => patched(before, body)
  }
}

# Google merges a patch at any depth, and replaces lists.
pure patched(before: Map[Any], body: Map[Any]) -> Map[Any] {
  var out = before
  for {key: name, value: inner} in body { out[name] = if inner is Map[Any] { patched(object(before.get(name) ?? null), object(inner)) } else { inner } }
  out
}

## An instance after one of the methods that stop it, start it or change its disks, or why Google refuses.
export type Moved = {instance: Map[Any], problem: Str}

pure is_boot(disk: Any) -> Bool {
  (object(disk).get("boot") ?? false) == true
}

# The external addresses, which nobody has reserved, are given back by an instance that stops, and others are given to one that starts.
pure addressed(instance: Map[Any], address: Str) -> Map[Any] {
  if "networkInterfaces" not in instance { return instance }
  var interfaces: List[Map[Any]] = []
  for item in items_of(instance.get("networkInterfaces") ?? null) {
    var wire = object(item)
    for {key: list, value: field} in ADDRESSES {
      let given = [if address == "" { object(access).remove(field) } else { object(access).set(field, if field == "natIP" { address } else { f"2001:db8::{address.split(".")[-1]}" }) } for access in items_of(wire.get(list) ?? null)]
      if !given.is_empty() { wire = wire.set(list, given) }
    }
    interfaces += [wire]
  }
  instance.set("networkInterfaces", interfaces)
}

## What a method makes of an instance. `busy` are the disks that other instances have, and `address` the next external one, and `now` the time. What is refused follows
## https://docs.cloud.google.com/compute/docs/disks/detach-reattach-boot-disk; the words are made up.
export pure moved(instance: Map[Any], verb: Str, device: Str, body: Map[Any], busy: List[Str], address: Str, now: Str) -> Moved {
  let disks = items_of(instance.get("disks") ?? null)
  let boots = [disk for disk in disks if is_boot(disk)]
  let runs = instance.get("status") == Ok("RUNNING")
  let stopped = cloud.text(instance.get("status") ?? null) in ["STOPPED", "TERMINATED"]
  match verb {
    "stop" => Moved(instance: addressed(instance.set("status", "TERMINATED"), ""), problem: "")
    "start" => if boots.is_empty() { Moved(instance:, problem: "The instance has no boot disk") } else if runs { Moved(instance:, problem: "") } else { Moved(instance: addressed(instance.set("status", "RUNNING").set("lastStartTimestamp", now), address), problem: "") }
    "detachDisk" => {
      let found = [disk for disk in disks if object(disk).get("deviceName") == Ok(device)]
      if found.is_empty() { return Moved(instance:, problem: f"No attached disk found with device name '{device}'") }
      if !stopped and is_boot(found[0]) { return Moved(instance:, problem: "The boot disk can be detached only from a stopped instance") }
      Moved(instance: instance.set("disks", [disk for disk in disks if disk != found[0]]), problem: "")
    }
    # https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/updateShieldedInstanceConfig
    "updateShieldedInstanceConfig" => if !stopped { Moved(instance:, problem: "The instance must be stopped") } else { Moved(instance: instance.set("shieldedInstanceConfig", reported(patched(object(instance.get("shieldedInstanceConfig") ?? null), body))), problem: "") }
    else => {
      let source = text(body.get("source") ?? null)
      if source in busy + [text(object(disk).get("source") ?? null) for disk in disks] { return Moved(instance:, problem: "The disk is already being used") }
      if is_boot(body) and (!stopped or !boots.is_empty()) { return Moved(instance:, problem: "A boot disk can be attached only to a stopped instance without one") }
      let device_name = object(body).get("deviceName") ?? null
      if device_name != null and device_name in [object(disk).get("deviceName") ?? null for disk in disks] { return Moved(instance:, problem: "The device name is already being used") }
      let own: List[Any] = [reported(body)]
      # Nothing says where in the list a new disk comes, so it comes where it is least expected.
      Moved(instance: instance.set("disks", attached(if is_boot(body) { disks + own } else { own + disks })), problem: "")
    }
  }
}

# The fingerprint that a change must name, and the one it names. Both are empty when Google checks none.
pure fingerprints(target: Str, verb: Str, before: Map[Any], body: Map[Any]) -> List[Str] {
  let now = shown(target, before)
  match verb {
    "setLabels" => [text(now.get("labelFingerprint") ?? null), text(body.get("labelFingerprint") ?? null)]
    "setTags" => [text(object(now.get("tags") ?? null).get("fingerprint") ?? null), text(body.get("fingerprint") ?? null)]
    "setMetadata" => [text(object(now.get("metadata") ?? null).get("fingerprint") ?? null), text(body.get("fingerprint") ?? null)]
    else => if "/subnetworks/" in target and verb == "" { [text(now.get("fingerprint") ?? null), text(body.get("fingerprint") ?? null)] } else { [] }
  }
}

# Every disk gets a name in the guest that no other one of its instance has.
pure attached(disks: List[Any]) -> List[Any] {
  var names = [object(disk).get("deviceName") ?? null for disk in disks]
  var out: List[Any] = []
  for index, disk in disks {
    let free = [f"persistent-disk-{number}" for number in range(disks.len()) if f"persistent-disk-{number}" not in names][..1]
    if names[index] == null { names[index] = free[0] }
    out += [object(disk).set("index", index).set("deviceName", names[index])]
  }
  out
}

# An instance can be asked for together with a new disk made of an image: https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/insert
type Furnished = {body: Map[Any], disks: Map[Map[Any]], problem: Str}

pure furnished(zone: Str, body: Map[Any], resources: Map[Map[Any]]) -> Furnished {
  var disks: List[Any] = []
  var new: Map[Map[Any]] = {}
  for item in items_of(body.get("disks") ?? null) {
    let entry = object(item)
    let wish = object(entry.get("initializeParams") ?? null)
    if wish.is_empty() {
      disks += [item]
      continue
    }
    let image = text(wish.get("sourceImage") ?? null)
    if image not in resources { return Furnished(body:, disks: {}, problem: f"The resource '{image}' was not found") }
    let name = text(body.get("name") ?? null)
    let target = f"{zone}/disks/{name}"
    if target in resources { return Furnished(body:, disks: {}, problem: f"The resource '{target}' already exists") }
    new = new.set(target, {name: name, sizeGb: wish.get("diskSizeGb") ?? null, type: wish.get("diskType") ?? null, labels: wish.get("labels") ?? null, sourceImage: image, status: "READY"})
    disks += [entry.remove("initializeParams").set("source", f"{LINK}{target}")]
  }
  Furnished(body: if new.is_empty() { body } else { body.set("disks", disks) }, disks: new, problem: "")
}

# The names of the addresses that someone has reserved, which a test writes to the file `reserved`.
proc reserved() [env, fs, error] -> Result[Map[Str], Error] {
  let source = directory() / "reserved"
  if source.exists()? { json.decode(source.read_text()?)?.require(Map[Str]) } else { Ok({}) }
}

# What Cloud Storage has, by the addresses that images are made from, or null if no test has written the file `archives`.
proc archives() [env, fs, error] -> Result[Map[Map[Any]]?, Error] {
  let source = directory() / "archives"
  if source.exists()? { json.decode(source.read_text()?)?.require(Map[Map[Any]]) } else { Ok(null) }
}

# What Cloud Storage answers about an archive.
proc stored(method: Str, url: Str) [env, fs, error] -> Result[cloud.Response, Error] {
  if method != "GET" { fail f"nothing may change an archive here: {method} {url}" }
  let words = url.split("/storage/v1/b/")[1].split("/o/")
  match (archives()? ?? {}).get(f"https://storage.googleapis.com/{words[0]}/{words[1]}") {
    Ok(found) => Ok(answer(200, found))
    Err(_) => Ok(refusal(404, "No such object"))
  }
}

# Whether the archive that an image is to be made from exists. It does unless a test says otherwise.
proc archived(body: Map[Any]) [env, fs, error] -> Result[Bool, Error] {
  let there = archives()?
  Ok(there == null or text(object(body.get("rawDisk") ?? null).get("source") ?? null) in there)
}

proc change(method: Str, path: Str, query: Map[Str], asked: Map[Any]) [env, fs, time, error] -> Result[cloud.Response, Error] {
  let found = known()?
  let {body, disks: added, problem: missing} = if method == "POST" and path.ends_with("/instances") { furnished(path.split("/")[..4].join("/"), asked, found.resources) } else { Furnished(body: asked, disks: {}, problem: "") }
  if missing != "" { return Ok(refusal(404, missing)) }
  let made_at = stamp.format(clock()? * 1000000)?
  var all = found.resources
  for {key: target, value: disk} in added { all = all.set(target, disk.set("creationTimestamp", made_at)) }
  let before = {...found, resources: all}
  # Labels of an image are the one change without an ID.
  let request = query.get("requestId") ?? ""
  if request != "" and request in before.seen {
    let name = before.seen.get(request)?
    for operation in before.operations { if operation.get("name")? == name { return Ok(answer(200, operation)) } }
  }
  let words = path.split("/")
  let making = method == "POST" and words[-1] in ["networks", "subnetworks", "firewalls", "disks", "instances", "images"]
  let verb = if (method == "POST" and !making) or words[-1] == "updateShieldedInstanceConfig" { words[-1] } else { "" }
  let target = if making { f"{path}/{text(body.get("name") ?? null)}" } else if verb != "" { words[..words.len() - 1].join("/") } else { path }
  let name = target.split("/")[-1]
  if method == "PATCH" and "/images/" in path and false in [field in ["architecture", "description", "family"] for field in body.keys()] { return Ok(refusal(400, "Only family, description and architecture can be modified")) }
  if making and target in before.resources { return Ok(refusal(409, f"The resource '{name}' already exists")) }
  if !making and target not in before.resources { return Ok(refusal(404, f"The resource '{name}' was not found")) }
  let now = before.resources.get(target) ?? {}
  let prints = fingerprints(target, verb, now, body)
  if method != "DELETE" and !making and !prints.is_empty() and prints[0] != prints[1] { return Ok(refusal(412, "Labels or resource fingerprint either invalid or resource was changed")) }
  var doomed = [target]
  if method == "DELETE" {
    for {key: other, value: fields} in before.resources {
      # Google accepts this, and then the operation fails.
      if text(fields.get("network") ?? null) == f"{LINK}{target}" {
        let failing: Map[Any] = {name: f"operation-{before.next}", status: "RUNNING", clientOperationId: request, targetId: text(now.get("id") ?? null), place: words[2..if words[2] == "global" { 3 } else { 4 }].join("/")}
        let failed: Map[Any] = {...failing, status: "DONE", error: {errors: [{code: "RESOURCE_IN_USE_BY_ANOTHER_RESOURCE", message: f"The network resource is already being used by '{other}'"}]}}
        know({...before, operations: before.operations + [failed], seen: before.seen.set(request, f"operation-{before.next}"), next: before.next + 1})?
        return Ok(answer(200, failing))
      }
      if f"{LINK}{target}" in [text(object(item).get("source") ?? null) for item in items_of(fields.get("disks") ?? null)] { return Ok(refusal(400, f"The disk is already being used by '{other}'")) }
    }
    if (now.get("deletionProtection") ?? false) == true { return Ok(refusal(400, "Resource cannot be deleted if it's protected against deletion")) }
    for item in items_of(now.get("disks") ?? null) {
      if (object(item).get("autoDelete") ?? false) == true { doomed += [text(object(item).get("source") ?? null).split("compute/v1/")[1]] }
    }
  }
  if making and "/images" in path and !archived(body)? { return Ok(refusal(400, "Invalid value for field 'resource.rawDisk.source': the referenced object cannot be found")) }
  # Only a boot disk is needed, and a disk has to be where its instance is.
  let wanted: List[Any] = if making and "/instances" in path { items_of(body.get("disks") ?? null) } else if verb == "attachDisk" { [body] } else { [] }
  for item in wanted {
    let disk = text(object(item).get("source") ?? null).replace(LINK, with: "")
    if disk not in before.resources { return Ok(refusal(404, f"The resource '{disk}' was not found")) }
    if disk.split("/")[..4] != words[..4] { return Ok(refusal(400, f"The disk '{disk}' is in another zone than the instance")) }
  }
  let boots: List[Any] = [item for item in wanted if is_boot(item)]
  if making and "/instances" in path and boots.len() != 1 { return Ok(refusal(400, "An instance must have exactly one boot disk")) }
  if making {
    for {key: other, value: fields} in before.resources { for item in items_of(fields.get("disks") ?? null) {
      let source = object(item).get("source") ?? null
      if source != null and source in [object(own).get("source") ?? null for own in items_of(body.get("disks") ?? null)] { return Ok(refusal(400, f"The disk is already being used by '{other}'")) }
    } }
  }
  var after = now
  if verb == "addAccessConfig" {
    let problem = unopened(now, query.get("networkInterface") ?? "")
    if problem != "" { return Ok(refusal(400, problem)) }
  }
  if verb == "deleteAccessConfig" and closed(now, query.get("networkInterface") ?? "", query.get("accessConfig") ?? "") == now { return Ok(refusal(400, "The instance has no such access config")) }
  if verb in cloud.SWAP + ["updateShieldedInstanceConfig"] {
    let busy = [
      text(object(disk).get("source") ?? null) for {key: other, value: fields} in before.resources if other != target
      for disk in items_of(fields.get("disks") ?? null)
    ]
    let result = moved(now, verb, query.get("deviceName") ?? "", body, busy, f"192.0.2.{before.next}", f"time {before.next}")
    if result.problem != "" { return Ok(refusal(400, result.problem)) }
    after = result.instance
  }
  let defaults: Map[Any] = if "/firewalls" in path { {priority: 1000, direction: "INGRESS"} } else if "/networks" in path { {networkFirewallPolicyEnforcementOrder: "AFTER_CLASSIC_FIREWALL"} } else { {} }
  let id = if making { f"{9000 + before.next}" } else { text(now.get("id") ?? null) }
  let operation: Map[Any] = {name: f"operation-{before.next}", status: "RUNNING", clientOperationId: request, targetId: id, place: words[2..if words[2] == "global" { 3 } else { 4 }].join("/")}
  let finished: Map[Any] = {...operation, status: "DONE"}
  let full = if "/images" in path { body.set("rawDisk", {containerType: "TAR", source: ""}).set("archiveSizeBytes", "1000").set("diskSizeGb", "1") } else if "disks" in body { addressed(wired(body).set("disks", attached(items_of(body.get("disks") ?? null))).set("status", "RUNNING").set("lastStartTimestamp", f"time {before.next}"), f"192.0.2.{before.next}") } else { body }
  var resources = before.resources
  # Google takes a while to stop an instance, also one that it deletes, and says STOPPING meanwhile.
  if "/instances/" in target and (method == "DELETE" or verb == "stop") {
    let stopping: Map[Any] = {operation: operation.get("name") ?? null, target: target, left: SLOW, doomed: if method == "DELETE" { doomed } else { [] }, then: after}
    know(Known(resources: resources.set(target, now.set("status", "STOPPING")), operations: before.operations + [operation], seen: before.seen.set(request, f"operation-{before.next}"), next: before.next + 1))?
    (directory() / "stopping").write(json.encode(slow()? + [stopping])?)?
    return Ok(answer(200, operation))
  }
  if method == "DELETE" { for gone in doomed { resources = resources.remove(gone) } } else if making {
    resources = resources.set(target, reported({...defaults, ...full, id: id, selfLink: f"{LINK}{target}", creationTimestamp: made_at}))
  } else { resources = resources.set(target, if verb in cloud.SWAP + ["updateShieldedInstanceConfig"] { after } else { reported(changed(target, verb, now, body, query.set("address", f"192.0.2.{before.next}"))) }) }
  know(Known(resources:, operations: before.operations + [finished], seen: before.seen.set(request, f"operation-{before.next}"), next: before.next + 1))?
  Ok(answer(200, operation))
}

## Answer one request.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if directory().exists()? { advance()? }
  let reply = respond(method, url, body)?
  # Where an operation belongs is kept with it, but only its address tells that.
  let items = [object(item).remove("place") for item in items_of(reply.body.get("items") ?? null)]
  Ok({...reply, body: if items.is_empty() { reply.body.remove("place") } else { reply.body.set("items", items) }, at: clock()?})
}

# How many requests to it pass before an instance has stopped.
const SLOW = 2

# The instances that are stopping, and what each becomes. They are kept apart from the operations, which Google can forget sooner.
proc slow() [env, fs, error] -> Result[List[Map[Any]], Error] {
  let source = directory() / "stopping"
  if source.exists()? { json.decode(source.read_text()?)?.require(List[Map[Any]]) } else { Ok([]) }
}

# Time passes with each request: an instance that is stopping comes closer to being stopped or gone.
proc advance() [env, fs, time, error] -> Result[Unit, Error] {
  expired()?
  let pending = slow()?
  if pending.is_empty() { return Ok() }
  let before = known()?
  var resources = before.resources
  var operations = before.operations
  var still: List[Map[Any]] = []
  for item in pending {
    let left = (item.get("left") ?? 0).require(Int) ?? 0
    if left > 1 {
      still += [item.set("left", left - 1)]
      continue
    }
    let target = text(item.get("target") ?? null)
    let doomed = [text(gone) for gone in items_of(item.get("doomed") ?? null)]
    if doomed.is_empty() { resources = resources.set(target, object(item.get("then") ?? null)) } else { for gone in doomed { resources = resources.remove(gone) } }
    operations = [if operation.get("name") == item.get("operation") { operation.set("status", "DONE") } else { operation } for operation in operations]
  }
  (directory() / "stopping").write(json.encode(still)?)?
  know({...before, resources: resources, operations: operations})
}

# Google deletes an instance at its termination time, with the disks that go with it, unless it has stopped before.
proc expired() [env, fs, time, error] -> Result[Unit, Error] {
  let before = known()?
  var resources = before.resources
  for {key: target, value: fields} in before.resources {
    let ends = stamp.parse(text(object(fields.get("scheduling") ?? null).get("terminationTime") ?? null))
    if ends == null or ends * 1000 > clock()? or fields.get("status") != Ok("RUNNING") { continue }
    resources = resources.remove(target)
    for item in items_of(fields.get("disks") ?? null) { if object(item).get("autoDelete") == Ok(true) { resources = resources.remove(text(object(item).get("source") ?? null).split("compute/v1/")[1]) } }
  }
  if resources != before.resources { know({...before, resources: resources})? }
  Ok()
}

# What IAM answers. The file `accounts` holds its service accounts, by their addresses. The file `access` holds the reason for which it
# refuses every request, in the form that https://docs.cloud.google.com/apis/design/errors#error_info describes.
proc account(method: Str, url: Str) [env, fs, error] -> Result[cloud.Response, Error] {
  if method != "GET" { fail f"nothing may change a service account: {method} {url}" }
  let access = directory() / "access"
  if access.exists()? {
    let why: Map[Any] = {"@type": "type.googleapis.com/google.rpc.ErrorInfo", reason: access.read_text()?, domain: "googleapis.com"}
    return Ok(answer(403, {error: {code: 403, message: "The caller may not do this.", status: "PERMISSION_DENIED", details: [why]}}))
  }
  let source = directory() / "accounts"
  let accounts = if source.exists()? { json.decode(source.read_text()?)?.require(Map[Map[Any]])? } else { {} }
  match accounts.get(url.split("/serviceAccounts/")[1]) {
    Ok(found) => Ok(answer(200, found))
    Err(_) => Ok(refusal(404, "Unknown service account"))
  }
}

proc respond(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if url.starts_with("https://iam.googleapis.com/v1/projects/") { return account(method, url) }
  if url.starts_with("https://storage.googleapis.com/storage/v1/b/") { return stored(method, url) }
  let parts = url.split("compute/v1/")[1].split("?")
  var query: Map[Str] = {}
  if parts.len() > 1 { for item in parts[1].split("&") { query[item.split("=")[0]] = item.split("=")[1].replace("%20", with: " ") } }
  let requests = object(json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?.get("requests")?)
  if !described(requests, method, parts[0], query.keys()) { fail f"Google has no such request: {method} {url}" }
  let fault = directory() / "fault"
  # A read is lost on its way, and nothing changes.
  if method == "GET" and fault.exists()? and fault.read_text()? == "read" {
    fault.remove()?
    return Err(cloud.CloudError.Unfinished("request timed out"))
  }
  if method != "GET" {
    let log = directory() / "writes"
    log.write((if log.exists()? { log.read_text()? } else { "" }) + f"{method} {parts[0]}\n")?
    let spoiled = if fault.exists()? { fault.read_text()? } else { "" }
    if spoiled != "" { fault.remove()? }
    # The request is lost on its way there, or its answer on the way back.
    if spoiled == "refusal" { return Ok(refusal(403, "Required permission is missing")) }
    if spoiled == "request" { return Err(cloud.CloudError.Unfinished("connection reset")) }
    # Google accepts the request, and fails later.
    if spoiled in ["operation", "stockout"] {
      let before = known()?
      let operation: Map[Any] = {name: f"operation-{before.next}", status: "DONE", clientOperationId: query.get("requestId") ?? "", targetId: "0", place: "", error: {errors: [{code: if spoiled == "stockout" { "ZONE_RESOURCE_POOL_EXHAUSTED" } else { "QUOTA_EXCEEDED" }}]}}
      know({...before, operations: before.operations + [operation], next: before.next + 1})?
      return Ok(answer(200, {...operation, status: "RUNNING"}))
    }
    let reply = change(method, parts[0], query, body ?? {})?
    if spoiled == "answer" { return Err(cloud.CloudError.Unfinished("connection reset")) }
    return Ok(reply)
  }
  let now = known()?
  if parts[0].ends_with("/addresses") {
    let wanted = parts[1].split("%22")[1]
    return Ok(answer(200, {items: [{name: name, address: ip, status: "IN_USE"} for {key: ip, value: name} in reserved()? if ip == wanted]}))
  }
  if "/operations" in parts[0] {
    let place = parts[0].split("/operations")[0].split("/")[2..].join("/")
    if parts.len() > 1 {
      let request = parts[1].split("%22")[1]
      return Ok(answer(200, {items: [operation for operation in now.operations if operation.get("clientOperationId")? == request and operation.get("place")? in [place, ""]]}))
    }
    for operation in now.operations { if operation.get("name")? == parts[0].split("/")[-1] and operation.get("place")? in [place, ""] { return Ok(answer(200, operation)) } }
    return Ok(refusal(404, "no such operation"))
  }
  if parts[0].ends_with("/instances") or parts[0].ends_with("/disks") {
    let wanted = rx"^labels[.]([a-z-]+)%3A%2A$".captures(query.get("filter") ?? "")
    if wanted.is_empty() { fail f"this filter is not understood: {url}" }
    let label = wanted[1]
    return Ok(answer(200, {items: [used(now, target) for target in now.resources.keys() if target.starts_with(f"{parts[0]}/") and label in object(now.resources.get(target)?.get("labels") ?? null)]}))
  }
  Ok(if parts[0] in now.resources { answer(200, used(now, parts[0])) } else { refusal(404, "not found") })
}

# What Google shows of a resource, with those that use it.
pure used(now: Known, target: Str) -> Map[Any] {
  let users = [f"{LINK}{other}" for {key: other, value: fields} in now.resources if f"{LINK}{target}" in [text(object(disk).get("source") ?? null) for disk in items_of(fields.get("disks") ?? null)]]
  let found = shown(target, now.resources.get(target) ?? {})
  if users.is_empty() { found } else { found.set("users", users) }
}
