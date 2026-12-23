##! Put what the cloud engine, OpenTofu and Terraform plan for the same declaration into the same words, and compare it.
##! `tools/cloud_compare.xsh` runs the programs.

use cloud

# What the provider calls each kind. The schema of OpenTofu's and Terraform's builds of it is the same.
const TYPES: Map[Str] = {
  network: "google_compute_network", subnetwork: "google_compute_subnetwork", firewall: "google_compute_firewall", disk: "google_compute_disk",
  instance: "google_compute_instance", image: "google_compute_image", "service-account": "google_service_account",
}

# Where the provider's name is not Google's with underscores.
const RENAMED: Map[Str] = {
  IPProtocol: "protocol", accessConfigs: "access_config", allowed: "allow", denied: "deny", ipv6AccessConfigs: "ipv6_access_config", natIP: "nat_ip",
  networkIP: "network_ip", networkInterfaces: "network_interface", secondaryIpRanges: "secondary_ip_range", serviceAccounts: "service_account",
  sizeGb: "size", sourceImage: "image",
}

# Where one of Google's fields is several of the provider's, or the provider repeats one.
const PARTS: Map[Str] = {
  attached_disk: "disks", boot_disk: "disks", effective_labels: "labels", routing_mode: "routingConfig", terraform_labels: "labels",
}

# How the engine names a disk that it attaches, detaches or keeps from being deleted with its instance.
const DISK = rx"^(autoDelete of )?(boot disk|disk .+)$"
const OUTSIDE = rx"^external IPv4 address of "

## A program or provider to download, as it is pinned.
export type Archive = {name: Str, platform: Str, url: Str, size: Int, sha256: Str}

## What a file holds, if that is the pinned archive.
export proc verified(pin: Archive, source: Path) -> Result[Bytes, Error] {
  let body = source.read_bytes()?
  let digest = hash.sha256(body).hex()
  if body.len() != pin.size or digest != pin.sha256 { fail f"{source}: {body.len()} bytes with the SHA-256 {digest} are not what is pinned for {pin.url}; delete it to download it again" }
  Ok(body)
}

## Fields of one resource that a case declares otherwise, and fields it no longer declares. `beside` replaces what stands beside them.
export type Edit = {resource: Str, fields: Map[Any], without: List[Str], beside: Map[Any]}
## What someone else has changed at Google.
export type Deed = {resource: Str, fields: Map[Any]}
## A change to compare, by what differs from the common beginning. `created` are declared but exist nowhere yet, `unrecorded` exist but
## are in no state, `undeclared` are no longer declared, and `gone` were deleted by someone else.
export type Case = {name: Str, edits: List[Edit], deeds: List[Deed], created: List[Str], unrecorded: List[Str], undeclared: List[Str], gone: List[Str]}

## What a program plans for a resource. A replacement names the fields that force it, and a refusal says why. Only the engine reports that
## someone else has changed a field which nobody declared, or leaves a disk that is no longer declared to a later plan.
export enum Outcome { Nothing, Report(List[Str]), Create, Delete, Update(List[Str]), Replace(List[Str]), Refuse(Str), Later }
## What OpenTofu or Terraform says that a resource will have: its arguments, and which of them it knows only once the change is made.
export type Foreseen = {after: Map[Any], unknown: Map[Any]}
## What each program plans for one resource in a case. `apart` says where they would leave it with different values.
export type Verdict = {case: Str, resource: Str, engine: Outcome, opentofu: Outcome, terraform: Outcome, apart: List[Str]}
## A difference as the table has it: what the engine, OpenTofu and Terraform plan, in this order, as `said` writes it.
export type Difference = {case: Str, resource: Str, plans: List[Str]}
## Differences that have been looked at, and why they are right.
export type Reviewed = {reason: Str, differences: List[Difference]}

## The cases and the reviewed differences.
export type Table = {cases: List[Case], reviewed: List[Reviewed]}

## An outcome as the table of differences has it.
export pure said(outcome: Outcome) -> Str {
  match outcome {
    Nothing => "nothing"
    Report(fields) => f"report: {fields.join(", ")}"
    Create => "create"
    Delete => "delete"
    Later => "delete later"
    Update(fields) => f"update: {fields.join(", ")}"
    Replace(fields) => f"replace: {fields.join(", ")}"
    Refuse(why) => f"refuse: {why}"
  }
}

pure argument(field: Str) -> Str {
  RENAMED.get(field) ?? rx"([A-Z])".replace(field, with: "_$1").lower()
}

# Values with the provider's names, and with links to declared resources as references, which decide the order.
pure translated(references: Map[Str], value: Any) -> Any {
  match value {
    word is Str => references.get(word) ?? word
    fields is Map[Any] => {
      var out: Map[Any] = {}
      for {key: name, value: inner} in fields { out[argument(name)] = translated(references, inner) }
      out
    }
    items is List[Any] => [translated(references, item) for item in items]
    else => value
  }
}

pure arguments(references: Map[Str], item: cloud.Resource) -> Map[Any] {
  let area = item.location.split("/")[-1]
  var out: Map[Any] = match item.kind {
    cloud.Subnetwork => {name: item.name, region: area}
    cloud.Disk | cloud.Instance => {name: item.name, zone: area}
    cloud.ServiceAccount => {account_id: item.name}
    else => {name: item.name}
  }
  if item.protected { out["lifecycle"] = {prevent_destroy: true} }
  for {key: field, value: inner} in item.fields {
    match field {
      "labels" => { out["labels"] = inner }
      "tags" => { out["tags"] = cloud.object(inner).get("items") ?? null }
      "metadata" => {
        var pairs: Map[Any] = {}
        for pair in cloud.items_of(cloud.object(inner).get("items") ?? null) { pairs[cloud.text(cloud.object(pair).get("key") ?? null)] = cloud.object(pair).get("value") ?? null }
        out["metadata"] = pairs
      }
      "routingConfig" => { for {key: name, value: mode} in cloud.object(inner) { out[argument(name)] = mode } }
      "disks" => {
        var others: List[Any] = []
        for disk in cloud.items_of(inner) {
          let attached = cloud.object(translated(references, cloud.object(disk).remove("boot")))
          # The provider never deletes other disks with an instance, and has no word for that.
          if decided(cloud.object(disk).get("boot") ?? null) { out["boot_disk"] = attached } else { others += [if attached.get("auto_delete") == Ok(false) { attached.remove("auto_delete") } else { attached }] }
        }
        if !others.is_empty() { out["attached_disk"] = others }
      }
      else => { out[argument(field)] = translated(references, inner) }
    }
  }
  out
}

pure label(item: cloud.Resource) -> Str {
  f"{item.kind}/{item.name}"
}

## A declaration as OpenTofu's and Terraform's configuration in JSON. With `import`, the resources are taken over from Google; an image without
## regard to its archive, which Google does not report.
export pure configuration(declaration: cloud.Declaration, import: Bool) -> Result[Map[Any], Error] {
  var references: Map[Str] = {}
  for item in declaration.resources {
    references[cloud.link(declaration.project, item.kind, item.location, item.name)] = f"\${{{TYPES.get(f"{item.kind}")?}.{item.name}.{if item.kind == cloud.ServiceAccount { "email" } else { "self_link" }}}}"
  }
  var resources: Map[Map[Any]] = {}
  var imports: List[Any] = []
  for item in declaration.resources {
    let name = TYPES.get(f"{item.kind}")?
    let told = arguments(references, item)
    resources[name] = (resources.get(name) ?? {}).set(item.name, if import and item.kind == cloud.Image { told.set("lifecycle", {ignore_changes: ["raw_disk"]}) } else { told })
    let taken: Map[Any] = {to: f"{name}.{item.name}", id: cloud.address(declaration.project, item.kind, item.location, item.name).split("/v1/")[1]}
    imports += [taken]
  }
  let out: Map[Any] = {resource: resources}
  Ok(if import { out.set("import", imports) } else { out })
}

## A state with what the program would have written down itself if it had made an image: the archive, which it cannot ask Google for.
export pure remembering(state: Map[Any], declaration: cloud.Declaration) -> Map[Any] {
  var entries: List[Any] = []
  for entry in cloud.items_of(state.get("resources") ?? null) {
    var item = cloud.object(entry)
    for image in declaration.resources {
      if image.kind != cloud.Image or item.get("type") != Ok("google_compute_image") or item.get("name") != Ok(image.name) { continue }
      let source = cloud.object(image.fields.get("rawDisk") ?? null).get("source") ?? null
      let one = cloud.object(cloud.items_of(item.get("instances") ?? null)[0])
      let archive: Map[Any] = {container_type: "TAR", sha1: "", source: source}
      item = item.set("instances", [one.set("attributes", cloud.object(one.get("attributes") ?? null).set("raw_disk", [archive]))])
    }
    entries += [item]
  }
  state.set("resources", entries)
}

## A state that has never heard of some resources, given by KIND/NAME.
export pure forgetting(state: Map[Any], names: List[Str]) -> Map[Any] {
  var entries: List[Any] = []
  for entry in cloud.items_of(state.get("resources") ?? null) {
    let item = cloud.object(entry)
    let mine = [f"{kind}/{cloud.text(item.get("name") ?? null)}" for {key: kind, value: name} in TYPES if item.get("type") == Ok(name)]
    if true not in [name in names for name in mine] { entries += [entry] }
  }
  state.set("resources", entries)
}

pure decided(value: Any) -> Bool {
  match value {
    flag is Bool => flag
    else => false
  }
}

# Whether two values of the provider differ. What is not known before the change is made, such as the address of something new, counts too.
pure differ(before: Any, after: Any, unknown: Any) -> Bool {
  if decided(unknown) { return true }
  if before is Map[Any] and after is Map[Any] {
    let names = cloud.object(before).keys() + cloud.object(after).keys()
    return true in [differ(cloud.object(before).get(name) ?? null, cloud.object(after).get(name) ?? null, cloud.object(unknown).get(name) ?? null) for name in names]
  }
  if before is List[Any] and after is List[Any] {
    let have = cloud.items_of(before)
    let want = cloud.items_of(after)
    let open = cloud.items_of(unknown)
    return have.len() != want.len() or true in [differ(have[i], want[i], if i < open.len() { open[i] } else { null }) for i in range(have.len())]
  }
  (json.encode(before) ?? "") != (json.encode(after) ?? "")
}

# Google's name of a field that the provider changes.
pure field_of(known: List[Str], name: Str) -> Str {
  if name in PARTS { return PARTS.get(name) ?? "" }
  for field in known { if argument(field) == name { return field } }
  f"the provider's own {name}"
}

pure once(fields: List[Str]) -> List[Str] {
  var out: List[Str] = []
  for field in fields { if field not in out { out += [field] } }
  out |> sort
}

## What OpenTofu or Terraform plans, by KIND/NAME, from the plan as they print it in JSON.
export pure planned(schema: Map[Any], plan: Map[Any]) -> Result[Map[Outcome], Error] {
  var out: Map[Outcome] = {}
  for entry in cloud.items_of(plan.get("resource_changes") ?? null) {
    let item = cloud.object(entry)
    let kinds = [kind for {key: kind, value: name} in TYPES if item.get("type") == Ok(name)]
    if kinds.is_empty() { fail f"a plan has something that was not declared: {json.encode(item)?}" }
    let change = cloud.object(item.get("change") ?? null)
    let before = cloud.object(change.get("before") ?? null)
    let after = cloud.object(change.get("after") ?? null)
    let unknown = cloud.object(change.get("after_unknown") ?? null)
    let known = cloud.object(cloud.object(schema.get(kinds[0])?).get("fields")?).keys()
    let forcing = [cloud.text(cloud.items_of(path)[0]) for path in cloud.items_of(change.get("replace_paths") ?? null)]
    let changed = [name for name in before.keys() + after.keys() if differ(before.get(name) ?? null, after.get(name) ?? null, unknown.get(name) ?? null)]
    let actions = [cloud.text(action) for action in cloud.items_of(change.get("actions") ?? null)] |> sort
    out[f"{kinds[0]}/{cloud.text(item.get("name") ?? null)}"] = match actions.join(" ") {
      "no-op" => Nothing
      "create" => Create
      "delete" => Delete
      "create delete" => Replace(once([field_of(known, name) for name in forcing]))
      "update" => Update(once([field_of(known, name) for name in changed]))
      other => { fail f"a plan has the unknown actions {other}" }
    }
  }
  Ok(out)
}

## What OpenTofu or Terraform says that the resources will have, by KIND/NAME, from the plan as they print it in JSON.
export pure foreseen(plan: Map[Any]) -> Map[Foreseen] {
  var out: Map[Foreseen] = {}
  for entry in cloud.items_of(plan.get("resource_changes") ?? null) {
    let item = cloud.object(entry)
    let change = cloud.object(item.get("change") ?? null)
    for {key: kind, value: name} in TYPES {
      if item.get("type") != Ok(name) { continue }
      out[f"{kind}/{cloud.text(item.get("name") ?? null)}"] = Foreseen(after: cloud.object(change.get("after") ?? null), unknown: cloud.object(change.get("after_unknown") ?? null))
    }
  }
  out
}

# The provider leaves out where a type of machine or disk is.
const TYPE = rx"^projects/[^/]+/zones/[^/]+/(diskTypes|machineTypes)/"

# One value in the same words for all: without the start that all links have, and a number as a text. What is false or empty may be left out.
pure plain(value: Any) -> Str {
  match value {
    word is Str => TYPE.replace(word.replace("https://www.googleapis.com/compute/v1/", with: ""), with: "")
    flag is Bool => if flag { "true" } else { "" }
    null => ""
    else => json.encode(value) ?? ""
  }
}

# Where `ours` is not `theirs`, at each place that is `declared`. The provider has a single block as a list of one.
pure departs(declared: Any, ours: Any, theirs: Any, unknown: Any, at: Str) -> List[Str] {
  if decided(unknown) { return [] }
  if declared is Map[Any] {
    let other = cloud.object(if theirs is List[Any] and cloud.items_of(theirs).len() == 1 { cloud.items_of(theirs)[0] } else { theirs })
    let open = cloud.object(if unknown is List[Any] and cloud.items_of(unknown).len() == 1 { cloud.items_of(unknown)[0] } else { unknown })
    return [
      problem for {key: name, value: inner} in cloud.object(declared)
      for problem in departs(inner, cloud.object(ours).get(name) ?? null, other.get(name) ?? null, open.get(name) ?? null, f"{at}.{name}")
    ]
  }
  if declared is List[Any] {
    let want = cloud.items_of(declared)
    let have = cloud.items_of(ours)
    let other = cloud.items_of(theirs)
    let open = cloud.items_of(unknown)
    if have.len() == want.len() and other.len() == want.len() and true in [item is Map[Any] for item in want] {
      return [problem for i in range(want.len()) for problem in departs(want[i], have[i], other[i], if i < open.len() { open[i] } else { null }, f"{at}[{i}]")]
    }
    let lists = [[plain(item) for item in list] |> sort for list in [have, other]]
    return if lists[0] == lists[1] { [] } else { [f"{at}: {lists[0].join(", ")}, not {lists[1].join(", ")}"] }
  }
  if plain(ours) == plain(theirs) { [] } else { [f"{at}: {plain(ours)}, not {plain(theirs)}"] }
}

## Where a declared resource has another value once the engine has changed it, as Google then shows it, than another program plans. All labels and
## metadata count, also what nobody declared.
export pure apart(item: cloud.Resource, left: Map[Any], other: Foreseen) -> List[Str] {
  var reported: Map[Any] = {}
  for field in item.fields.keys() { reported[field] = left.get(field) ?? null }
  let ours = arguments({}, {...item, fields: reported})
  var declared = arguments({}, item).remove("lifecycle")
  # Google does not report it. One that does not exist makes the pretended Google refuse the image.
  if item.kind == cloud.Image { declared = declared.remove("raw_disk") }
  var found: List[Str] = []
  for {key: name, value: inner} in declared {
    let there = if name == "labels" { "effective_labels" } else { name }
    let theirs = other.after.get(there) ?? null
    var wanted = inner
    if name in ["labels", "metadata"] {
      var all = cloud.object(theirs)
      for {key: entry, value: one} in cloud.object(ours.get(name) ?? null) { all[entry] = one }
      wanted = all
    }
    found += departs(wanted, ours.get(name) ?? null, theirs, other.unknown.get(there) ?? null, name)
  }
  found
}

## What OpenTofu or Terraform refuses, by KIND/NAME, from what `plan -json` prints. The only refusal that is known here is that of
## `prevent_destroy`, which they name in prose alone. Anything else is a mistake in a case.
export pure diagnosed(lines: Str) -> Result[Map[Outcome], Error] {
  var out: Map[Outcome] = {}
  for line in lines.lines() {
    let entry = cloud.object(json.decode(line)?)
    if entry.get("@level") != Ok("error") { continue }
    let detail = cloud.text(cloud.object(entry.get("diagnostic") ?? null).get("detail") ?? null)
    let parts = rx"(google_[a-z_]+)\.([a-z0-9-]+)\s+has\s+(lifecycle\.)?prevent_destroy\s+set".captures(detail)
    let kinds = [kind for {key: kind, value: name} in TYPES if !parts.is_empty() and name == parts[1]]
    if kinds.is_empty() { fail f"a plan failed: {line}" }
    out[f"{kinds[0]}/{parts[2]}"] = Refuse("prevent_destroy")
  }
  if out.is_empty() { fail f"a plan failed without saying why: {lines}" }
  Ok(out)
}

pure top(path: Str) -> Str {
  path.split(".")[0].split("[")[0]
}

## What the engine plans, by KIND/NAME.
export pure steps(plan: cloud.Plan) -> Map[Outcome] {
  var out: Map[Outcome] = {}
  for step in plan.steps {
    let name = f"{step.kind}/{step.name}"
    let fields = [if DISK.matches(change.path) { "disks" } else if OUTSIDE.matches(change.path) { "networkInterfaces" } else { top(change.path) } for change in step.changes]
    let before = out.get(name) ?? Nothing
    out[name] = match step.action {
      # The deletion before it has said what makes this a replacement.
      cloud.Create => if before == Nothing { Create } else { before }
      cloud.Update => match before {
        Update(others) => Update(once(others + fields))
        else => Update(once(fields))
      }
      cloud.Delete => if fields.is_empty() { Delete } else { Replace(once(fields)) }
    }
  }
  for kept in plan.later { out[f"{kept.disk.kind}/{kept.disk.name}"] = Later }
  for item in plan.drift {
    let name = f"{item.kind}/{item.name}"
    if name not in out { out[name] = Report(once([top(change.path) for change in item.changes])) }
  }
  out
}

## What the engine refuses, by KIND/NAME, from the message of a refused plan: "KIND NAME: WHY" or "KIND NAME WHY" on each line. Nothing else is
## changed by a refused plan either.
export pure refusals(message: Str) -> Result[Map[Outcome], Error] {
  var reasons: Map[Str] = {}
  for line in message.lines() {
    let parts = rx"^([a-z-]+) ([a-z0-9-]+):? (.+)$".captures(line)
    if parts.is_empty() or parts[1] not in TYPES { fail f"the engine refused in words that are not known here: {line}" }
    let name = f"{parts[1]}/{parts[2]}"
    reasons[name] = if name in reasons { f"{reasons.get(name)?}; {parts[3]}" } else { parts[3] }
  }
  var out: Map[Outcome] = {}
  for {key: name, value: why} in reasons { out[name] = Refuse(why) }
  Ok(out)
}

## The common beginning with the changes of one case, as a declaration. With `before`, as it was when the state was recorded.
export pure declared(schema: Map[Any], base: Str, case: Case, before: Bool) -> Result[cloud.Declaration, Error] {
  let document = toml.decode(base)?.require(Map[Any])?
  let names = [f"{cloud.text(cloud.object(item).get("kind") ?? null)}/{cloud.text(cloud.object(item).get("name") ?? null)}" for item in cloud.items_of(document.get("resources") ?? null)]
  for name in [edit.resource for edit in case.edits] + [deed.resource for deed in case.deeds] + case.created + case.unrecorded + case.undeclared + case.gone {
    if name not in names { fail f"{case.name}: {name} is not declared" }
  }
  var resources: List[Any] = []
  var edited = 0
  for entry in cloud.items_of(document.get("resources") ?? null) {
    var item = cloud.object(entry)
    let name = f"{cloud.text(item.get("kind") ?? null)}/{cloud.text(item.get("name") ?? null)}"
    if before and name in case.created + case.unrecorded { continue }
    if !before and name in case.undeclared { continue }
    if !before {
      for edit in case.edits {
        if edit.resource != name { continue }
        var fields = cloud.object(item.get("fields") ?? null)
        for field in edit.without { fields = fields.remove(field) }
        for {key: field, value: inner} in edit.fields { fields = fields.set(field, inner) }
        for {key: field, value: inner} in edit.beside { item = item.set(field, inner) }
        item = item.set("fields", fields)
        edited += 1
      }
    }
    resources += [item]
  }
  if !before and edited != case.edits.len() { fail f"{case.name}: edits a resource that is not declared" }
  cloud.declared(schema, toml.encode(document.set("resources", resources))?)
}

## Where a resource is in what Google answers.
export pure place(declaration: cloud.Declaration, name: Str) -> Result[Str, Error] {
  for item in declaration.resources { if label(item) == name { return Ok(cloud.address(declaration.project, item.kind, item.location, item.name).split(f"projects/{declaration.project}/")[1]) } }
  fail f"{name} is not declared"
}

# What a case or an edit may leave out.
pure filled(entry: Any, lists: List[Str], maps: List[Str]) -> Map[Any] {
  var out = cloud.object(entry)
  let none: List[Any] = []
  let nothing: Map[Any] = {}
  for name in lists { if name not in out { out = out.set(name, none) } }
  for name in maps { if name not in out { out = out.set(name, nothing) } }
  out
}

## Read the cases and the reviewed differences.
export pure table(cases: Str, differences: Str) -> Result[Table, Error] {
  var read: List[Any] = []
  for entry in cloud.items_of(toml.decode(cases)?.require(Map[Any])?.get("cases")?) {
    let one = filled(entry, ["edits", "deeds", "created", "unrecorded", "undeclared", "gone"], [])
    read += [one.set("edits", [filled(edit, ["without"], ["fields", "beside"]) for edit in cloud.items_of(one.get("edits")?)])]
  }
  let whole: Map[Any] = {cases: read, reviewed: toml.decode(differences)?.require(Map[Any])?.get("reviewed")?}
  json.decode(json.encode(whole)?)?.require_exact(Table)
}

## The differences between the programs that nobody has looked at, the entries of the reviewed table that do not occur, and other values, which no
## review can excuse.
export pure judged(verdicts: List[Verdict], reviewed: List[Reviewed]) -> List[Str] {
  let all = [Difference(case: item.case, resource: item.resource, plans: [said(item.engine), said(item.opentofu), said(item.terraform)]) for item in verdicts]
  let found = [item for item in all if item.plans != [item.plans[0], item.plans[0], item.plans[0]]]
  let known = [item for group in reviewed for item in group.differences]
  [f"not reviewed: {shown(item)}" for item in found if item not in known]
    + [f"reviewed, but does not occur: {shown(item)}" for item in known if item not in found]
    + [f"reviewed twice: {shown(known[i])}" for i in range(known.len()) if known[i] in known[..i]]
    + [f"no reason given: {shown(item)}" for group in reviewed if group.reason.trim() == "" for item in group.differences]
    + [f"other values: {item.case}: {item.resource} {problem}" for item in verdicts for problem in item.apart]
}

pure shown(item: Difference) -> Str {
  f"{item.case}: {item.resource} = {json.encode(item.plans) ?? ""}"
}
