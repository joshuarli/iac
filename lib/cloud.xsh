##! Plan and apply changes to Google Cloud resources, as an experiment. Others can be adopted and compared, but only
##! those named `iac-trial-...` and the few in `EXACT` can be changed.
##!
##! What Google fills in by itself is recorded when a resource is made or adopted, so there is no table of its defaults here.
##! Each change is written down before it is sent, under an ID that Google also keeps. After a crash, `settle` asks
##! Google what became of it.

use cloud_types
use files

## Why cloud resources could not be planned or changed.
export error CloudError = Invalid | Refused | Stale | Unsettled | Unfinished | Uncovered

## The kinds of resource that can be declared.
export enum Kind: Str { Network = "network", Subnetwork = "subnetwork", Firewall = "firewall", Disk = "disk", Instance = "instance", Image = "image", ServiceAccount = "service-account" }
## What can be done to one.
export enum Action: Str { Create = "create", Update = "update", Delete = "delete" }

## What Google answered, and when by its own clock, in milliseconds since 1970. Zero means that it did not say.
export type Response = {status: Int, body: Map[Any], at: Int}

## Send one request. An error means that nobody knows whether it arrived.
export type Call = proc(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[Response, Error]
## Wait between two looks at a running operation.
export type Pause = proc(ms: Int) [env, fs, time, error] -> Result[Unit, Error]
## Called as each step of a change is complete, so that a test can stop there.
export type AfterStep = proc(step: Str) [env, fs, process, error] -> Result[Unit, Error]

## Milliseconds since this machine started, including the time it slept.
export type Uptime = proc() [env, fs, time, error] -> Result[Int, Error]

## Why something is about to cost money: it is made, it is started and its time begins anew, or a request for it that was admitted before is sent.
export enum Billing: Str { Adds = "adds", Starts = "starts", Resumes = "resumes" }
## A resource that is about to cost money.
export type Billable = {resource: Resource, why: Billing}
## Count what is about to cost money against the budget, and write that down, before anything is sent for it. An error means that it may not be sent.
## `hours` is how long the plan is for, if it says so. All of it is admitted, or nothing.
export type Admit = proc(directory: Path, project: Str, items: List[Billable], hours: Int?) [env, fs, process, time, error] -> Result[Unit, Error]

## The outside world.
export type World = {call: Call, pause: Pause, uptime: Uptime, after: AfterStep, admit: Admit}

## The steps of one change, in order.
export const STEPS = ["intended", "sent", "finished", "recorded"]

## A resource as declared. Links to other resources are complete. `location` is global, regions/NAME or zones/NAME.
## No plan deletes or replaces it while it is `protected`. `costs` names everything about it that Google may charge for. `detach` is the
## boot disk that a plan may take off a protected instance, for which it stops it; empty for none. `archive` is what an image is made from, as
## `upload` reports it. `external_ipv4` says why an instance has an external IPv4 address, and `internal_only` why it may lose the last external
## address it has; both are empty for no reason.
export type Resource = {
  kind: Kind, location: Str, name: Str, protected: Bool, detach: Str, archive: Archive?, costs: List[Str], external_ipv4: Str, internal_only: Str, fields: Map[Any],
}
## The size and the MD5, in Base64, of the archive of a disk image.
export type Archive = {bytes: Int, md5: Str}
## Where archives of disk images are put. `costs` is as in a resource.
export type Upload = {bucket: Str, location: Str, costs: List[Str]}
## Everything that should exist in a project, each resource after the ones it links to.
export type Declaration = {project: Str, resources: List[Resource], upload: Upload?}

## A value that differs. Null means absent.
export type Change = {path: Str, from: Any, to: Any}

## An archive that Cloud Storage has to have, with this size and MD5, before a step is sent.
export type Needed = {source: Str, bytes: Int, md5: Str}
## One change to one resource, as one request. `id` is the resource's, and empty when it does not exist yet. `verb` is
## the API method that an update needs, and empty for a patch. `fields` and `protected` are what is recorded when it is done. `needs` is the archive that
## an image is made from, also for the deletion that comes before making it anew.
export type Step = {action: Action, kind: Kind, location: Str, name: Str, id: Str, verb: Str, body: Map[Any], fields: Map[Any], protected: Bool, costs: List[Str], changes: List[Change], needs: Needed?}
## Protecting a resource, or lifting that. It changes only what is recorded here.
export type Protection = {kind: Kind, name: Str, protected: Bool}
## A declaration that changed although Google already has all of it, so that only the records change: the new ones, and how the declaration changed.
export type Redeclared = {kind: Kind, name: Str, fields: Map[Any], settled: Map[Any], changes: List[Change]}

## What Google reports, or has changed, although nobody declared it. It is only reported.
export type Drift = {kind: Kind, name: Str, changes: List[Change]}
## The most that everything declared may cost, in billionths of a dollar, and for how many hours.
export type Limit = {nanos: Int, hours: Int}
## A disk that is kept for now, as it is recorded, and what it waits for.
export type Later = {disk: Resource, why: Str}
## What would make Google match a declaration, and what else has changed. `unseen` names, as KIND/NAME, what the access in use does not let
## us read, so that nothing is known about it. `halfway` says how instances are whose boot disk is being changed. `later` holds
## the disks that are no longer declared, but are not deleted while an instance may have to go back to them. `limit` is
## what it was planned under, which whoever applies it has to hold everything declared against once more.
export type Plan = {project: Str, limit: Limit?, protection: List[Protection], redeclared: List[Redeclared], steps: List[Step], later: List[Later], drift: List[Drift], unseen: List[Str], halfway: List[Str]}
## What adopting recorded, with what Google reports beyond the declaration, and what could not be read. `off` names the instances that are off and stay
## so, although the one that each replaces was still to be started again here.
export type Adopted = {added: List[Drift], unseen: List[Str], off: List[Str]}

## A resource that was made or adopted here: the fields then declared, and everything Google then reported that can be chosen. An instance that was to
## be stopped here, and was not started here since, has in `restart` when Google last started it before that.
export type Recorded = {kind: Kind, location: Str, name: Str, id: Str, protected: Bool, restart: Str?, fields: Map[Any], settled: Map[Any]}

## A change that was about to be sent, when by Google's clock, and the ID it was sent under.
export type Intent = {request: Str, at: Int, step: Step}
## A change that was given up without knowing whether it happened, or whose result someone replaced before it was recorded: when, and the ID of the resource that then had its name, or an empty text.
export type Abandoned = {intent: Intent, at: Int, found: Str}
## What Google has of the declared resources, by KIND/NAME. One that does not exist is left out. What could not be read is named in `unseen`. An external
## IPv4 address that an instance is to lose is there too, as address/IP, if someone has reserved it.
export type Live = {resources: Map[Map[Any]], unseen: List[Str]}
## Everything made or adopted here, the change that was interrupted, if any, and the changes that were given up.
export type State = {project: Str, resources: List[Recorded], intent: Intent?, abandoned: List[Abandoned]}

const API = "https://compute.googleapis.com/compute/v1/"
const IAM = "https://iam.googleapis.com/v1/"
const LINK = "https://www.googleapis.com/compute/v1/"
const ARCHIVES = "https://storage.googleapis.com/"
const STORAGE = "https://storage.googleapis.com/storage/v1/b/"
# The address of an archive that `upload` has put into Cloud Storage.
const UPLOADED = rx"^https://storage[.]googleapis[.]com/iac-trial-[a-z0-9-]+/[0-9a-f]{64}[.]tar[.]gz$"
const MD5 = rx"^[A-Za-z0-9+/]{22}==$"
## How the names start that may be changed anywhere. The condition on the engine's role is made from this and from `EXACT`; see lib/cloud_role.xsh.
export const PREFIX = "iac-trial-"
const ONLY = "this experiment changes only what is named iac-trial-... or listed as EXACT in lib/cloud.xsh"
const INTERRUPTED = "an earlier change was interrupted; settle it first"
const NAME = rx"^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$"
const LOCATION = rx"^(global|regions/[a-z0-9-]+|zones/[a-z0-9-]+)$"
const DEVICE = rx"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}$"
const INTERFACE = rx"^nic[0-9]+$"
# The only kind of external IPv4 address: https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/addAccessConfig
const NAT = "ONE_TO_ONE_NAT"
# The method that takes that away. The field has another one that adds it; see `VERBS`.
const CLOSES = "deleteAccessConfig"
# The name of an entry of external addresses. Google's own one has a space in it.
const ACCESS = rx"^[A-Za-z0-9][A-Za-z0-9 _.-]{0,62}$"
const IPV4 = rx"^[0-9]{1,3}([.][0-9]{1,3}){3}$"
const PROJECT = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"
# Google ignores a request whose ID it has seen, but does not say for how long it remembers one.
const REPEATABLE_MS = 600000
# A request that was sent again at the last moment may still be on its way after that.
const ARRIVED_MS = 1200000
# How long what Google said about a change may be relied on before it is sent.
const FRESH_MS = 60000
# What Google calls an instance that runs, and one that has stopped. It has a second word for the latter; see `facts`.
const RUNNING = "RUNNING"
const STOPPED = "TERMINATED"
const POLL_MS = 1000
const POLLS = 300

## A resource that may be changed although its name does not start with `PREFIX`, in this project and at this location only.
export type Exact = {project: Str, kind: Kind, location: Str, name: Str}

## All of them, for moving boxes to another boot disk.
export const EXACT: List[Exact] = [
  Exact(project: "default-512823", kind: Instance, location: "zones/us-west1-b", name: "boxes"),
  Exact(project: "default-512823", kind: Disk, location: "zones/us-west1-b", name: "boxes"),
  Exact(project: "default-512823", kind: Disk, location: "zones/us-west1-b", name: "boxes-alpine"),
  Exact(project: "default-512823", kind: Disk, location: "zones/us-west1-b", name: "boxes-data"),
  Exact(project: "default-512823", kind: Firewall, location: "global", name: "boxes-ssh"),
]

# What a patch can change in place.
const PATCHED: Map[List[Str]] = {
  network: ["routingConfig"],
  subnetwork: ["ipv6AccessType", "secondaryIpRanges", "stackType"],
  firewall: [
    "allowed", "denied", "description", "destinationRanges", "disabled", "logConfig", "priority", "sourceRanges",
    "sourceServiceAccounts", "sourceTags", "targetServiceAccounts", "targetTags",
  ],
}

## These kinds take a request of its own for each field that can change in place: by the method named here, or by a patch if none is.
## The others take one patch. Google's description of images.patch is the one that names an image's fields.
export const VERBS: Map[Map[Str]] = {
  disk: {labels: "setLabels"},
  image: {description: "", family: "", labels: "setLabels"},
  instance: {
    deletionProtection: "setDeletionProtection", disks: "setDiskAutoDelete", labels: "setLabels", metadata: "setMetadata", networkInterfaces: "addAccessConfig",
    shieldedInstanceConfig: "updateShieldedInstanceConfig", tags: "setTags",
  },
}

## The methods that change which disks an instance has, in their order. Between stopping and starting it, `updateShieldedInstanceConfig` can come too.
export const SWAP = ["stop", "detachDisk", "attachDisk", "start"]

# The machine types that may run without an end: that of the boxes host, and the one that the drill replaces it with.
const ENDLESS = ["e2-micro", "e2-small"]
# The most seconds that an instance with an end may run.
const LONGEST = 86400

# Fields that link to another resource, at any depth.
const LINKS = ["machineType", "network", "source", "sourceImage", "subnetwork"]

## Whether this experiment may change a resource. The name and location must also be safe as part of an address.
export pure allowed(project: Str, kind: Kind, location: Str, name: Str) -> Bool {
  if Exact(project:, kind:, location:, name:) in EXACT { return true }
  kind != ServiceAccount and LOCATION.matches(location) and location.starts_with(scope(kind)) and NAME.matches(name) and name.starts_with(PREFIX)
}

type Placed = {place: Str, disk: Any}

# An instance with its disks in an order of our own, the boot disk first, because Google promises none. So two lists of the same disks agree.
pure in_order(kind: Kind, fields: Map[Any]) -> Map[Any] {
  if kind != Instance or "disks" not in fields { return fields }
  let disks = [Placed(place: f"{if is_boot(disk) { 0 } else { 1 }} {source_of(disk)}", disk:) for disk in items_of(fields.get("disks") ?? null)]
  fields.set("disks", [one.disk for one in disks |> sort-by .place])
}

# Why a resource is not changed.
pure limit(kind: Kind) -> Str {
  if kind == ServiceAccount { "service accounts are only compared, never made, changed or deleted here" } else { ONLY }
}

# The fields that Google can change in place. Changing anything else needs a replacement.
pure changeable(kind: Kind) -> List[Str] {
  match VERBS.get(f"{kind}") {
    Ok(verbs) => verbs.keys()
    Err(_) => PATCHED.get(f"{kind}") ?? []
  }
}

## Something that Google may charge for: `cost` as a declaration names it, then what it is, how many or how many GB of it, and the region. The
## amount is zero if the declaration does not tell.
export type Charge = {cost: Str, what: Str, amount: Int, region: Str}
## What Google may charge for in a resource, and what is wrong with how it is declared.
export type Charges = {found: List[Charge], problems: List[Str]}

# A record needs all of its fields, so what is not declared becomes null.
pure filled(schema: Any, value: Any) -> Any {
  match value {
    fields is Map[Any] => {
      var out = fields
      for {key: name, value: part} in object(object(schema).get("fields") ?? null) { out[name] = filled(part, fields.get(name) ?? null) }
      out
    }
    items is List[Any] => [filled(object(schema).get("items") ?? null, item) for item in items]
    else => value
  }
}

# Declared fields that can become a record: only what was read from a text can.
pure complete(schema: Map[Any], kind: Kind, fields: Map[Any]) -> Result[Any, Error] {
  json.decode(json.encode(filled(schema.get(f"{kind}") ?? null, fields))?)
}

# The part of complete fields that lib/cloud_types.xsh knows. An error if a value is none of those that Google lists.
pure typed(kind: Kind, full: Any) -> Result[Any, Error] {
  json.decode(match kind {
    Network => json.encode(full.require_stripped(cloud_types.Network)?)?
    Subnetwork => json.encode(full.require_stripped(cloud_types.Subnetwork)?)?
    Firewall => json.encode(full.require_stripped(cloud_types.Firewall)?)?
    Disk => json.encode(full.require_stripped(cloud_types.Disk)?)?
    Instance => json.encode(full.require_stripped(cloud_types.Instance)?)?
    Image => json.encode(full.require_stripped(cloud_types.Image)?)?
    ServiceAccount => json.encode(full)?
  })
}

# The paths of the declared fields that a complete record does not have, whatever they are declared as.
pure unnamed(record: Any, fields: Any, at: Str) -> List[Str] {
  var found: List[Str] = []
  let known = object(record)
  for {key: name, value: inner} in object(fields) {
    let path = if at == "" { name } else { f"{at}.{name}" }
    found += if name in known { unnamed(known.get(name) ?? null, inner, path) } else { [path] }
  }
  for index, item in items_of(fields) { found += unnamed(items_of(record)[index], item, at) }
  found
}

## A number of bytes in GB, as Google counts them, rounded up.
export pure gigabytes(count: Int) -> Int {
  (count + 1073741823) / 1073741824
}

# The region that a location is or belongs to.
pure region_of(location: Str) -> Str {
  let area = location.split("/")[-1].split("-")
  if location.starts_with("zones/") { area[..area.len() - 1].join("-") } else { area.join("-") }
}

## What Google may charge for in a resource, and what nobody can tell from its declaration.
export pure charges(schema: Map[Any], project: Str, item: Resource) -> Result[Charges, Error] {
  let region = region_of(item.location)
  let full = complete(schema, item.kind, item.fields)?
  let problems = [f"{path}: whether this costs something is not known here" for path in unnamed(typed(item.kind, full)?, item.fields, "")]
  match item.kind {
    Network | Subnetwork | ServiceAccount => Ok(Charges(found: [], problems:))
    Firewall => {
      let logs = full.require(cloud_types.Firewall)?.logConfig
      Ok(Charges(found: if logs != null and (logs.enable ?? false) { [Charge(cost: "firewall logs", what: "firewall logs", amount: 0, region:)] } else { [] }, problems:))
    }
    Disk => {
      let disk = full.require(cloud_types.Disk)?
      let size = disk.sizeGb ?? ""
      let sort_of_disk = (disk.type ?? "").split("/")[-1]
      # Some images have a licence fee.
      let image = disk.sourceImage ?? ""
      # Google charges for these beyond what every volume has, and gives a volume that does not declare them more of both the larger it is:
      # https://docs.cloud.google.com/compute/docs/disks/hd-types/hyperdisk-balanced
      let asked = [disk.provisionedIops ?? "", disk.provisionedThroughput ?? ""]
      let tuned = sort_of_disk == "hyperdisk-balanced"
      let beyond = if tuned { [(asked[0].parse_int() ?? 0) - 3000, (asked[1].parse_int() ?? 0) - 140] } else { [0, 0] }
      let extra = [Charge(cost: f"{beyond[index]} more {unit} hyperdisk-balanced", what: f"hyperdisk-balanced {unit}", amount: beyond[index], region:) for index in range(2) for unit in [["IOPS", "MBps"][index]] if beyond[index] > 0]
      let owner = if "projects/" in image { image.split("projects/")[1].split("/")[0] } else { project }
      Ok(Charges(
        found: [Charge(cost: f"{size} GB {sort_of_disk}", what: sort_of_disk, amount: size.parse_int() ?? 0, region:)] + extra
          + (if owner == project { [] } else { [Charge(cost: f"image of {owner}", what: f"image of {owner}", amount: 1, region:)] }),
        problems: problems + (if size == "" or sort_of_disk == "" { ["type and sizeGb must be declared, because they decide the cost"] } else { [] })
          + (if tuned and true in [value.parse_int() is Err(_) for value in asked] { ["provisionedIops and provisionedThroughput must be declared, because they decide the cost"] } else { [] })
          + (if tuned { [] } else { [f"{field}: whether this costs something is not known here" for field in ["provisionedIops", "provisionedThroughput"] if field in item.fields] }),
      ))
    }
    Image => {
      let archive = item.archive
      let amount = if archive == null { 0 } else { gigabytes(archive.bytes) }
      let places = full.require(cloud_types.Image)?.storageLocations ?? []
      Ok(Charges(
        found: [Charge(cost: f"image storage in {place}", what: "image storage", amount:, region: place) for place in places],
        problems: problems + (if places.len() == 1 { [] } else { ["storageLocations must name one place, because that decides the cost"] }),
      ))
    }
    Instance => {
      let machine = full.require(cloud_types.Instance)?
      let rules = machine.scheduling
      let given = if rules == null { null } else { rules.provisioningModel }
      let terms = if given == null { "STANDARD" } else { f"{given}" }
      let preemptible = rules != null and (rules.preemptible ?? false)
      let model = (machine.machineType ?? "").split("/")[-1] + (if terms == "SPOT" { " Spot" } else { "" })
      let attached = machine.disks ?? []
      let made = [index for index in range(attached.len()) if (attached[index].source ?? "") == ""]
      let external = [address for wire in machine.networkInterfaces ?? [] for address in wire.accessConfigs ?? []]
      Ok(Charges(
        found: [Charge(cost: model, what: model, amount: 1, region:)]
          + [Charge(cost: "external IPv4 address", what: "external IPv4 address", amount: 1, region:) for _address in external],
        problems: problems + [f"disks[{index}]: declare the disk as a resource and link to it" for index in made]
          + (if terms not in ["SPOT", "STANDARD"] or (preemptible and terms != "SPOT") { ["scheduling: the price is known only for provisioningModel SPOT and STANDARD, and preemptible only with SPOT"] } else { [] }),
      ))
    }
  }
}

# Disks that Google would delete together with an instance.
pure tied(disks: List[Any]) -> List[Str] {
  [
    f"Google would delete the disk {text(object(item).get("source") ?? null).split("/")[-1]} with it; set autoDelete to false first"
    for item in disks if (object(item).get("autoDelete") ?? false) == true
  ]
}

# What keeps a resource from being deleted: its disks, and Google's own protection of it.
pure obstacles(live: Map[Any]) -> List[Str] {
  tied(items_of(live.get("disks") ?? null))
    + (if (live.get("deletionProtection") ?? false) == true { ["its deletionProtection is on"] } else { [] })
}

pure collection(kind: Kind) -> Str {
  match kind {
    Network => "networks"
    Subnetwork => "subnetworks"
    Firewall => "firewalls"
    Disk => "disks"
    Instance => "instances"
    Image => "images"
    ServiceAccount => "serviceAccounts"
  }
}

# How the location of a kind starts.
pure scope(kind: Kind) -> Str {
  match kind {
    Network | Firewall | Image | ServiceAccount => "global"
    Subnetwork => "regions/"
    Disk | Instance => "zones/"
  }
}

## How Google names a resource in another one's fields.
export pure link(project: Str, kind: Kind, location: Str, name: Str) -> Str {
  if kind == ServiceAccount { return f"{name}@{project}.iam.gserviceaccount.com" }
  f"{LINK}projects/{project}/{location}/{collection(kind)}/{name}"
}

## The address of a resource in Google's API.
export pure address(project: Str, kind: Kind, location: Str, name: Str) -> Str {
  if kind == ServiceAccount { return f"{IAM}projects/{project}/{collection(kind)}/{link(project, kind, location, name)}" }
  f"{API}projects/{project}/{location}/{collection(kind)}/{name}"
}

## A JSON value as an object. Anything else is an object without fields.
export pure object(value: Any) -> Map[Any] {
  let none: Map[Any] = {}
  match value {
    fields is Map[Any] => fields
    else => none
  }
}

pure merged(base: Map[Any], over: Map[Any]) -> Map[Any] {
  let out: Map[Any] = {...base, ...over}
  out
}

## A JSON value as text. Anything else is empty.
export pure text(value: Any) -> Str {
  match value {
    found is Str => found
    else => ""
  }
}

pure canonical(value: Any) -> Str {
  match value {
    items is List[Any] => "[" + ([canonical(item) for item in items] |> sort).join(",") + "]"
    fields is Map[Any] => "{" + ([f"{name}:{canonical(inner)}" for {key: name, value: inner} in fields] |> sort).join(",") + "}"
    else => json.encode(value) ?? ""
  }
}

# Google leaves out a field that is false or empty. The order of a list means nothing in the kinds above.
pure same(want: Any, have: Any) -> Bool {
  canonical(want) == canonical(have) or (have == null and canonical(want) in ["false", "\"\"", "[]"])
}

## Where `have` departs from `want`. With `whole`, what only `have` has counts too.
export pure differences(want: Any, have: Any, whole: Bool, at: Str = "") -> List[Change] {
  if want is Map[Any] {
    let wanted = object(want)
    let found = object(have)
    var changes: List[Change] = []
    let extra = if whole { [name for name in found.keys() if name not in wanted] } else { [] }
    for name in wanted.keys() + extra {
      let path = if at == "" { name } else { f"{at}.{name}" }
      changes += differences(wanted.get(name) ?? null, found.get(name) ?? null, whole, at: path)
    }
    return changes
  }
  if same(want, have) or (whole and same(have, want)) { return [] }
  [Change(path: at, from: have, to: want)]
}

# Whether `have` is `want` with nothing but details added, at any depth. Lists must have their items in the same order.
pure covers(want: Any, have: Any) -> Bool {
  if same(want, have) { return true }
  if want is Map[Any] and have is Map[Any] {
    let found = object(have)
    return false not in [covers(inner, found.get(name) ?? null) for {key: name, value: inner} in object(want)]
  }
  let wanted = items_of(want)
  let found = items_of(have)
  !wanted.is_empty() and wanted.len() == found.len() and false not in [covers(wanted[i], found[i]) for i in range(wanted.len())]
}

## A JSON value as a list. Anything else is an empty one.
export pure items_of(value: Any) -> List[Any] {
  match value {
    items is List[Any] => items
    else => []
  }
}

# What `have` adds to a `want` that it covers.
pure extras(want: Any, have: Any, at: Str) -> List[Change] {
  if want is Map[Any] and have is Map[Any] {
    var found: List[Change] = []
    for {key: name, value: inner} in object(have) { found += extras(object(want).get(name) ?? null, inner, if at == "" { name } else { f"{at}.{name}" }) }
    return found
  }
  if same(have, want) { return [] }
  if want == null { return [Change(path: at, from: null, to: have)] }
  var found: List[Change] = []
  for index, item in items_of(want) { found += extras(item, items_of(have)[index], f"{at}[{index}]") }
  found
}

# The value at a path such as `disks[0].autoDelete`.
pure value_at(fields: Map[Any], path: Str) -> Any {
  var here: Any = fields
  for part in path.split(".") {
    let words = part.split("[")
    here = object(here).get(words[0]) ?? null
    if words.len() == 2 {
      let listed = items_of(here)
      let found = [index for index in range(listed.len()) if f"{index}]" == words[1]]
      here = if found.is_empty() { null } else { listed[found[0]] }
    }
  }
  here
}

# Where Google departs from a declaration. Google adds details inside a list, so a list that is declared as `before`, or with
# more detail, only has to be covered. Any other has to match exactly: leaving out a detail may be the change.
pure departures(wanted: Map[Any], before: Map[Any], live: Map[Any]) -> List[Change] {
  [
    change
    for change in differences(wanted, live, false)
    if !holds(wanted, before, change.path, change.from)
  ]
}

# Whether the value declared at a path is declared as before or with more detail, and Google has all of it.
pure holds(wanted: Map[Any], before: Map[Any], path: Str, have: Any) -> Bool {
  let want = value_at(wanted, path)
  covers(want, have) and covers(value_at(before, path), want)
}

# Google changes these with every change, and its description does not say that only Google sets them.
const PRINTS = ["etag", "fingerprint", "labelFingerprint"]

# A part of Google's API description: {type, output, fields, values, items}, as tools/cloud_schema.xsh writes it.
pure chosen(schema: Any, value: Any) -> Any {
  match value {
    fields is Map[Any] => {
      let known = object(object(schema).get("fields") ?? null)
      var kept: Map[Any] = {}
      for {key: name, value: inner} in fields {
        let part = known.get(name) ?? object(schema).get("values") ?? null
        if (object(part).get("output") ?? false) != true and name not in PRINTS { kept[name] = chosen(part, inner) }
      }
      kept
    }
    items is List[Any] => [chosen(object(schema).get("items") ?? null, item) for item in items]
    else => value
  }
}

pure kind_of(value: Any) -> Str {
  match value {
    _found is Str => "string"
    _found is Bool => "boolean"
    _found is Int => "integer"
    _found is Float => "number"
    _found is List[Any] => "array"
    _found is Map[Any] => "object"
    else => "null"
  }
}

# Google is not known to say what an image was made from: https://github.com/GoogleCloudPlatform/magic-modules/blob/main/mmv1/products/compute/Image.yaml
# marks rawDisk with ignore_read. What was declared can only be compared with a later declaration.
pure unreported(kind: Kind, path: Str) -> Bool {
  kind == Image and top(path) == "rawDisk"
}

# The one change that Google takes no request ID for: https://docs.cloud.google.com/compute/docs/reference/rest/v1/images/setLabels
# Its fingerprint keeps it from being made twice, and what the image has tells whether it was made.
pure without_id(step: Step) -> Bool {
  step.kind == Image and step.verb == "setLabels"
}

# Whether such a change is done. Whoever did it, a request that is still on its way is refused then, because the fingerprint has changed.
pure labelled(step: Step, live: Map[Any]?) -> Bool {
  live != null and without_id(step) and identity(live) == step.id and canonical(object(live.get("labels") ?? null)) == canonical(object(step.body.get("labels") ?? null))
}

# What is wrong with a declared value, according to Google's description of it.
pure mistakes(schema: Any, value: Any, at: Str) -> List[Str] {
  let part = object(schema)
  let wanted = text(part.get("type") ?? null)
  if (part.get("output") ?? false) == true { return [f"{at}: only Google sets this"] }
  if kind_of(value) != wanted { return [f"{at}: must be {wanted}, not {kind_of(value)}"] }
  match value {
    fields is Map[Any] => {
      let known = object(part.get("fields") ?? null)
      var found: List[Str] = []
      for {key: name, value: inner} in fields {
        let described = known.get(name) ?? part.get("values") ?? null
        if described == null { found += [f"{at}.{name}: Google has no such field"] } else { found += mistakes(described, inner, f"{at}.{name}") }
      }
      found
    }
    items is List[Any] => {
      var found: List[Str] = []
      for index, item in items { found += mistakes(part.get("items") ?? null, item, f"{at}[{index}]") }
      found
    }
    else => []
  }
}

# Google answers with complete links, never with a family, and with the address of an account, so anything else would look changed
# for good.
pure vague(names: List[Str], value: Any, at: Str) -> List[Str] {
  var found: List[Str] = []
  for {key: name, value: inner} in object(value) {
    let word = text(inner)
    if name in names and word != "" and (!word.starts_with(f"{LINK}projects/") or "/family/" in word) { found += [f"{at}.{name}: must be a complete link to one thing, starting with {LINK}projects/"] }
    if name == "email" and "@" not in word { found += [f"{at}.{name}: must be the address of an account"] }
    # A label may have any name, and the type of a feature is a word.
    if name not in ["guestOsFeatures", "labels"] { found += vague(names, inner, f"{at}.{name}") }
  }
  for index, item in items_of(value) { found += vague(names, item, f"{at}[{index}]") }
  found
}

pure linking(kind: Kind) -> List[Str] {
  match kind {
    Disk => LINKS + ["type"]
    Image => [name for name in LINKS if name != "source"]
    else => LINKS
  }
}

type Document = {project: Str, resources: List[Resource], upload: Upload?}

# Fill in what the resources of a document may leave out. A disk holds what cannot be made again, and so does an image once its archive
# is gone, so both are protected unless the document says otherwise. What was put together here becomes a typed record only by way of its text.
pure filled_in(document: Map[Any], defaults: Map[Any]) -> Result[Any, Error] {
  let given = document.get("resources") ?? null
  if !(given is List[Any]) { return Ok(document) }
  let filled = [merged(defaults.set("protected", text(object(item).get("kind") ?? null) in ["disk", "image"]), object(item)) for item in items_of(given)]
  json.decode(json.encode(document.set("resources", filled))?)
}

# Replace each "@KIND/NAME" by the link to that resource.
pure linked(links: Map[Str], value: Any) -> Result[Any, CloudError] {
  match value {
    word is Str if word.starts_with("@") => {
      let found = links.get(word.byte_slice(1)) ?? ""
      if found == "" { return Err(CloudError.Invalid(f"{word} is not declared")) }
      Ok(found)
    }
    fields is Map[Any] => {
      var out: Map[Any] = {}
      for {key: name, value: inner} in fields { out[name] = linked(links, inner)? }
      Ok(out)
    }
    items is List[Any] => {
      var out: List[Any] = []
      for item in items { out += [linked(links, item)?] }
      Ok(out)
    }
    else => Ok(value)
  }
}

## Read a declaration and check it against Google's description, without asking Google.
export pure declared(schema: Map[Any], body: Str) -> Result[Declaration, Error] {
  let unspoken: Map[Any] = {archive: null, costs: [], detach: "", external_ipv4: "", internal_only: ""}
  let without: Map[Any] = {resources: [], upload: null}
  let document = filled_in(merged(without, toml.decode(body)?.require(Map[Any])?), unspoken)?.require(Document)?
  let names = [f"{item.kind}/{item.name}" for item in document.resources]
  var links: Map[Str] = {}
  for item in document.resources { links[f"{item.kind}/{item.name}"] = link(document.project, item.kind, item.location, item.name) }
  var resources: List[Resource] = []
  var found: List[Str] = if PROJECT.matches(document.project) { [] } else { [f"{document.project} is not a project ID"] }
  for index, item in document.resources {
    if names[index] in names[..index] { found += [f"{names[index]} is declared twice"] }
    if !NAME.matches(item.name) { found += [f"{names[index]}: not a name that Google accepts"] }
    if !LOCATION.matches(item.location) or !item.location.starts_with(scope(item.kind)) { found += [f"{names[index]}.location: must start with {scope(item.kind)}"] }
    if "name" in item.fields { found += [f"{names[index]}.name: belongs beside kind"] }
    let fields = object(linked(links, item.fields)?)
    let wrong = mistakes(schema.get(f"{item.kind}") ?? null, fields, names[index])
    found += wrong + vague(linking(item.kind), fields, names[index])
    if wrong.is_empty() {
      match typed(item.kind, complete(schema, item.kind, fields)?) {
        Ok(_) => {}
        Err(failure) => { found += [f"{names[index]}: {failure.message}"] }
      }
    }
    let archive = text(value_at(fields, "rawDisk.source"))
    if item.kind == Image and !archive.starts_with(ARCHIVES) { found += [f"{names[index]}.rawDisk.source: must be the address of an archive, starting with {ARCHIVES}"] }
    let expected = item.archive
    if expected != null and (item.kind != Image or expected.bytes < 1 or !MD5.matches(expected.md5) or !UPLOADED.matches(archive)) {
      found += [f"{names[index]}.archive: must be the size and the MD5 that `upload` prints, for an image made from an archive that it uploaded"]
    }
    if item.detach != "" and (item.kind != Instance or !item.detach.starts_with("@disk/")) { found += [f"{names[index]}.detach: must be a disk of an instance, as @disk/NAME"] }
    found += [f"{names[index]}{problem}" for problem in unexplained(item, fields)]
    resources += [{...item, fields: fields, detach: text(linked(links, item.detach)?)}]
  }
  let upload = document.upload
  if upload != null {
    if !NAME.matches(upload.bucket) or !upload.bucket.starts_with(PREFIX) { found += [f"upload.bucket: must be a name that starts with {PREFIX}"] }
    if !rx"^[A-Z0-9-]+$".matches(upload.location) { found += ["upload.location: must be written as Google reports it, such as US-WEST1"] }
  }
  if !found.is_empty() { return Err(CloudError.Invalid(found.join("\n"))) }
  Ok(Declaration(project: document.project, resources: ordered(document.project, resources)?, upload:))
}

# What is wrong with the reasons that a resource gives for its external addresses. An external IPv4 address costs money and is open to everyone, so
# having one is the exception.
pure unexplained(item: Resource, fields: Map[Any]) -> List[Str] {
  let given = [item.external_ipv4.trim() != "", item.internal_only.trim() != ""]
  if item.kind != Instance { return if true in given { [": only an instance has external_ipv4 or internal_only"] } else { [] } }
  let has = true in [!items_of(object(wire).get("accessConfigs") ?? null).is_empty() for wire in items_of(fields.get("networkInterfaces") ?? null)]
  (if has and !given[0] { [": it has an external IPv4 address, which costs money; declare why, as external_ipv4 = \"...\", or declare accessConfigs = []"] } else { [] })
    + (if !has and given[0] { [".external_ipv4: gives a reason for an external IPv4 address, but none is declared"] } else { [] })
    + (if has and given[1] { [".internal_only: gives a reason to have no external address, but one is declared"] } else { [] })
}

pure mentions(value: Any, wanted: Str) -> Bool {
  match value {
    word is Str => word == wanted
    fields is Map[Any] => true in [mentions(inner, wanted) for {key: _name, value: inner} in fields]
    items is List[Any] => true in [mentions(item, wanted) for item in items]
    else => false
  }
}

# Every resource after the ones that it links to.
pure ordered(project: Str, resources: List[Resource]) -> Result[List[Resource], CloudError] {
  var left = resources
  var done: List[Resource] = []
  while !left.is_empty() {
    let waiting = left
    let ready = [item for item in waiting if true not in [mentions(item.fields, link(project, other.kind, other.location, other.name)) for other in waiting]]
    if ready.is_empty() { return Err(CloudError.Invalid("the resources link to each other in a circle")) }
    done += ready
    left = [item for item in waiting if item not in ready]
  }
  Ok(done)
}

proc read(world: World, project: Str, kind: Kind, location: Str, name: Str) -> Result[Map[Any]?, Error] {
  let reply = world.call("GET", address(project, kind, location, name), null)?
  match reply.status {
    200 => Ok(reply.body)
    404 => Ok(null)
    _ if kind == ServiceAccount and uncovered(reply) => Err(CloudError.Uncovered(f"this access does not cover {kind} {name}"))
    else => Err(CloudError.Refused(f"reading {kind} {name}: {reason(reply)}"))
  }
}

## Whether Google refused because the token was not made for this API, which says nothing about the resource:
## https://docs.cloud.google.com/docs/authentication/troubleshoot-adc
export pure uncovered(reply: Response) -> Bool {
  let details = items_of(object(reply.body.get("error") ?? null).get("details") ?? null)
  reply.status == 403 and "ACCESS_TOKEN_SCOPE_INSUFFICIENT" in [text(object(detail).get("reason") ?? null) for detail in details]
}

## Google's own words for a refusal.
export pure reason(reply: Response) -> Str {
  f"HTTP {reply.status} {text(object(reply.body.get("error") ?? null).get("message") ?? null)}".trim()
}

## The same for Cloud Storage, with what to do if signing in did not ask for access to it.
export pure storage_reason(reply: Response) -> Str {
  reason(reply) + (if uncovered(reply) { ". Sign in again with access to Cloud Storage; see tools/cloud_login.xsh" } else { "" })
}

pure recorded_as(resources: List[Recorded], kind: Kind, name: Str) -> Recorded? {
  for item in resources { if item.kind == kind and item.name == name { return item } }
  null
}

pure top(path: Str) -> Str {
  path.split(".")[0]
}

# Whether a declaration decides the value at a path, or part of it.
pure decides(fields: Map[Any], path: Str) -> Bool {
  var here: Any = fields
  for part in path.split(".") {
    if !(here is Map[Any]) { return true }
    if part not in object(here) { return false }
    here = object(here).get(part) ?? null
  }
  true
}

type Place = {kind: Kind, location: Str, name: Str}

## Read every resource that is declared or recorded.
export proc observe(world: World, wanted: Declaration, state: State) -> Result[Live, Error] {
  var found: Map[Map[Any]] = {}
  var unseen: List[Str] = []
  let places = [Place(kind: item.kind, location: item.location, name: item.name) for item in wanted.resources]
  let others = [Place(kind: item.kind, location: item.location, name: item.name) for item in state.resources if true not in [item.kind == other.kind and item.name == other.name for other in places]]
  for item in places + others {
    match read(world, wanted.project, item.kind, item.location, item.name) {
      Ok(live) => { if live != null { found[f"{item.kind}/{item.name}"] = live } }
      Err(CloudError.Uncovered {..}) => { unseen += [f"{item.kind}/{item.name}"] }
      Err(failure) => { return Err(failure) }
    }
  }
  for item in wanted.resources {
    if item.kind != Instance { continue }
    for address in losing(item.fields, found.get(f"instance/{item.name}") ?? {}) {
      let name = reserved_as(world, wanted.project, item.location, address)?
      if name != "" { found[f"address/{address}"] = {name: name} }
    }
  }
  Ok(Live(resources: found, unseen:))
}

# The external IPv4 addresses of an instance's interfaces that are declared to have none.
pure losing(wanted: Map[Any], live: Map[Any]) -> List[Str] {
  let have = items_of(live.get("networkInterfaces") ?? null)
  var found: List[Str] = []
  for index, item in items_of(wanted.get("networkInterfaces") ?? null) {
    let wire = object(item)
    if index >= have.len() or "accessConfigs" not in wire or !items_of(wire.get("accessConfigs") ?? null).is_empty() { continue }
    found += [text(object(entry).get("natIP") ?? null) for entry in items_of(object(have[index]).get("accessConfigs") ?? null)]
  }
  [address for address in found if IPV4.matches(address)]
}

# The name under which someone has reserved an external IPv4 address, or an empty text. Google charges for a reserved one also while nothing uses it:
# https://cloud.google.com/vpc/network-pricing
proc reserved_as(world: World, project: Str, zone: Str, address: Str) -> Result[Str, Error] {
  let reply = world.call("GET", f"{API}projects/{project}/regions/{region_of(zone)}/addresses?filter=address%3D%22{address}%22", null)?
  if reply.status != 200 { return Err(CloudError.Refused(f"looking whether {address} is reserved: {reason(reply)}")) }
  let found = [object(item) for item in items_of(reply.body.get("items") ?? null) if object(item).get("address") == Ok(address)]
  Ok(if found.is_empty() { "" } else { text(found[0].get("name") ?? null) })
}

pure seen(observed: Live, kind: Kind, name: Str) -> Map[Any]? {
  match observed.resources.get(f"{kind}/{name}") {
    Ok(live) => live
    Err(_) => null
  }
}

pure is_boot(disk: Any) -> Bool {
  (object(disk).get("boot") ?? false) == true
}

# The disk that an instance starts from, which is first in no list that Google promises. Without one, an object without fields.
pure boot_disk(fields: Map[Any]) -> Map[Any] {
  for item in items_of(fields.get("disks") ?? null) { if is_boot(item) { return object(item) } }
  {}
}

pure source_of(disk: Any) -> Str {
  text(object(disk).get("source") ?? null)
}

pure boot_source(fields: Map[Any]) -> Str {
  source_of(boot_disk(fields))
}

pure sources(fields: Map[Any]) -> List[Str] {
  [source_of(disk) for disk in items_of(fields.get("disks") ?? null)]
}

pure short(link: Str) -> Str {
  link.split("/")[-1]
}

# How the steps of an instance name one of its disks: by what it is, because its place in the list can change in between.
pure place_of(disk: Any) -> Str {
  if is_boot(disk) { "boot disk" } else { f"disk {short(source_of(disk))}" }
}

# How the steps of an instance name the external IPv4 address of a network interface.
pure outside_of(name: Str) -> Str {
  f"external IPv4 address of {name}"
}

# An instance with what its steps are judged by: each disk under its own name, whether an interface has an external IPv4 address, and one word for
# being stopped.
pure facts(kind: Kind, live: Map[Any]) -> Map[Any] {
  if kind != Instance { return live }
  var out = live.set("status", if live.get("status") == Ok("STOPPED") { STOPPED } else { live.get("status") ?? null })
  for disk in items_of(live.get("disks") ?? null) { out = out.set(place_of(disk), source_of(disk)).set(f"autoDelete of {place_of(disk)}", object(disk).get("autoDelete") ?? null) }
  for wire in items_of(live.get("networkInterfaces") ?? null) { if !items_of(object(wire).get("accessConfigs") ?? null).is_empty() { out = out.set(outside_of(text(object(wire).get("name") ?? null)), NAT) } }
  out
}

pure status_of(live: Map[Any]) -> Str {
  text(facts(Instance, live).get("status") ?? null)
}

pure last_start(live: Map[Any]) -> Str {
  text(live.get("lastStartTimestamp") ?? null)
}

# What is recorded of an instance, without a start that is no longer owed: it runs, or someone else has started it since, and whoever stopped it
# after that meant to.
pure owing(known: Recorded, live: Map[Any]) -> Recorded {
  if known.restart == last_start(live) and status_of(live) != RUNNING { known } else { {...known, restart: null} }
}

# How an instance is while its boot disk is being changed, or an empty text. After a stop that was given up nobody knows who stopped it.
pure halfway(known: Recorded, live: Map[Any], abandoned: List[Abandoned]) -> Str {
  let source = boot_source(live)
  let owed = owing(known, live).restart != null
  if known.kind != Instance or !(owed or source == "") { return "" }
  let stops = [given_up.intent.step for given_up in abandoned if given_up.intent.step.verb == "stop" and given_up.intent.step.name == known.name]
  let doubt = true in [known.restart == last_start(step.body) for step in stops]
  let ran = if !owed { "" } else { f"; it ran when it was to be stopped here, and was not started here since{if doubt { ". That stop was given up, so someone else may have stopped it: check that before starting it" } else { "" }}" }
  f"instance {known.name} is {status_of(live)}, {if source == "" { "without a boot disk" } else { f"with the boot disk {short(source)}" }}{ran}"
}

# Disks without whether each is deleted with its instance.
pure shape(disks: Any) -> List[Any] {
  [object(item).remove("autoDelete") for item in items_of(disks)]
}

# A declaration in which each field that says the same as before, whatever the order of its lists, is as it was recorded.
pure as_recorded(before: Map[Any], fields: Map[Any]) -> Map[Any] {
  var out = fields
  for {key: name, value: inner} in fields { if name in before and canonical(inner) == canonical(before.get(name) ?? null) { out[name] = before.get(name) ?? null } }
  out
}

# What an instance's lists no longer say about something that they still declare.
pure left_out(before: Map[Any], wanted: Map[Any]) -> List[Change] {
  [
    change
    for {key: field, value: want} in wanted
    if covers(want, before.get(field) ?? null) and !covers(before.get(field) ?? null, want)
    for change in extras(want, before.get(field) ?? null, field)
  ]
}

# What to record of a resource after a change of its declaration or at Google: what is declared as it is `now`, and the rest as it
# was recorded `before`, so that what someone else did to it is still reported.
pure accepted(wanted: Any, before: Any, now: Any) -> Any {
  # What was recorded of another disk says nothing about this one.
  if source_of(before) != source_of(now) { return now }
  if wanted is Map[Any] and before is Map[Any] and now is Map[Any] {
    var out = object(before)
    for {key: name, value: want} in object(wanted) {
      let have = object(now).get(name) ?? null
      out = if have == null { out.remove(name) } else { out.set(name, accepted(want, out.get(name) ?? null, have)) }
    }
    return out
  }
  if wanted is List[Any] and before is List[Any] and now is List[Any] {
    let parts = [items_of(wanted), items_of(before), items_of(now)]
    if parts[0].len() == parts[2].len() and parts[1].len() == parts[2].len() { return [accepted(parts[0][index], parts[1][index], parts[2][index]) for index in range(parts[2].len())] }
  }
  now
}

# The disks that an instance is to get, and those that it is to give up, each time the one that it starts from first.
type Rewiring = {gets: List[Any], gives: List[Any]}

pure rewiring(wanted: Map[Any], live: Map[Any]) -> Rewiring {
  if "disks" not in wanted { return Rewiring(gets: [], gives: []) }
  Rewiring(
    gets: [disk for disk in items_of(wanted.get("disks") ?? null) if source_of(disk) not in sources(live)],
    gives: [disk for disk in items_of(live.get("disks") ?? null) if source_of(disk) not in sources(wanted)],
  )
}

pure starts_from(disks: List[Any]) -> Bool {
  true in [is_boot(disk) for disk in disks]
}

# The disks that are declared where an instance is.
pure nearby(wanted: Declaration, item: Resource) -> List[Str] {
  [link(wanted.project, other.kind, other.location, other.name) for other in wanted.resources if other.kind == Disk and other.location == item.location]
}

# Whether other instances can have a disk at the same time.
pure shareable(disk: Any) -> Bool {
  !is_boot(disk) and object(disk).get("mode") == Ok("READ_ONLY")
}

# Why an instance cannot get `disks`: each can belong to one only, unless all of them only read it.
pure contested(wanted: Declaration, item: Resource, observed: Live, disks: List[Any]) -> List[Str] {
  let others = [other for other in wanted.resources if other.kind == Instance and other.name != item.name]
  # Any other instance that is known here gives up its disks before this one gets them, unless its declaration says nothing about them.
  let holding = [other.name for other in others if "disks" not in other.fields]
  let giving = [short(key) for key in observed.resources.keys() if key.starts_with("instance/") and short(key) not in holding]
  [
    f"its disk {short(source_of(disk))} {problem}"
    for disk in disks
    if source_of(disk) != ""
    for problem in [
      f"is declared for instance {other.name} too" for other in others for held in items_of(other.fields.get("disks") ?? null)
      if source_of(held) == source_of(disk) and !(shareable(disk) and shareable(held))
    ] + [
      f"is in use by instance {short(text(user))}" for user in items_of((seen(observed, Disk, short(source_of(disk))) ?? {}).get("users") ?? null)
      if short(text(user)) not in giving + [item.name] and !shareable(disk)
    ]
  ]
}

# The device names that two disks of an instance would have. Google refuses the second.
pure doubled(disks: List[Any]) -> List[Str] {
  let names = [text(object(disk).get("deviceName") ?? null) for disk in disks]
  [f"its disk {short(source_of(disks[index]))} cannot have the device name {shown(names[index])}, which another of its disks has" for index in range(disks.len()) if names[index] != "" and names[index] in names[..index]]
}

# Why Google would not delete an instance and its disks by itself after some time, also if this program never runs again. A restart would begin that
# time anew: https://docs.cloud.google.com/compute/docs/instances/limit-vm-runtime
# This is asked only of an instance that is to be made, so a later plan can untie its disks and then delete it earlier.
pure endless(wanted: Declaration, item: Resource) -> List[Str] {
  let rules = object(item.fields.get("scheduling") ?? null)
  let model = short(text(item.fields.get("machineType") ?? null))
  if model in ENDLESS and "maxRunDuration" not in rules and "instanceTerminationAction" not in rules { return [] }
  let seconds = text(object(rules.get("maxRunDuration") ?? null).get("seconds") ?? null)
  let limited = rx"^[1-9][0-9]{0,5}$".matches(seconds) and (seconds.parse_int() ?? 0) <= LONGEST
  let kept = [other.name for other in wanted.resources if other.kind == Disk and other.protected and link(wanted.project, Disk, other.location, other.name) in sources(item.fields)]
  let why = "Google has to delete it by itself"
  (if limited { [] } else { [f"{why}; declare scheduling.maxRunDuration.seconds, at most {LONGEST}"] })
    + (if rules.get("instanceTerminationAction") == Ok("DELETE") { [] } else { [f"{why}; declare scheduling.instanceTerminationAction = \"DELETE\""] })
    + (if rules.get("automaticRestart") == Ok(false) { [] } else { [f"{why}, and a restart would begin its time anew; declare scheduling.automaticRestart = false"] })
    + (if item.protected or (item.fields.get("deletionProtection") ?? false) == true { [f"{why}, so it cannot be protected"] } else { [] })
    + [f"{why}, and its disk {short(source_of(disk))} with it; declare autoDelete = true" for disk in items_of(item.fields.get("disks") ?? null) if object(disk).get("autoDelete") != Ok(true)]
    + [f"{why}, and its disk {name} with it; declare that with protected = false" for name in kept]
}

# Why an instance cannot be made as it is declared.
pure unmakeable(wanted: Declaration, item: Resource, observed: Live) -> List[Str] {
  if item.kind != Instance { return [] }
  let disks = items_of(item.fields.get("disks") ?? null)
  let boots = [disk for disk in disks if is_boot(disk)].len()
  let near = nearby(wanted, item)
  (if boots == 1 { [] } else { [f"it must be declared with one boot disk, not {boots}"] })
    + [f"its disk {short(source_of(disk))} must be a declared disk in {item.location}" for disk in disks if source_of(disk) != "" and source_of(disk) not in near]
    + contested(wanted, item, observed, disks) + doubled(disks) + endless(wanted, item)
}

# What a disk says of the system on it: what Google reports, or what it is to be made with.
pure system_on(wanted: Declaration, observed: Live, source: Str) -> Map[Any] {
  let live = seen(observed, Disk, short(source))
  if live != null { return live }
  for disk in wanted.resources {
    if disk.kind != Disk or link(wanted.project, disk.kind, disk.location, disk.name) != source { continue }
    for image in wanted.resources {
      if image.kind != Image or disk.fields.get("sourceImage") != Ok(link(wanted.project, image.kind, image.location, image.name)) { continue }
      let features = items_of(image.fields.get("guestOsFeatures") ?? null) + items_of(disk.fields.get("guestOsFeatures") ?? null)
      let both = merged(image.fields, disk.fields)
      return if features.is_empty() { both } else { both.set("guestOsFeatures", features) }
    }
    return disk.fields
  }
  {}
}

# Why an instance cannot start from another disk than before: https://docs.cloud.google.com/compute/docs/disks/detach-reattach-boot-disk
# A field that one of the two does not say is not judged.
pure unlike(before: Map[Any], now: Map[Any]) -> List[Str] {
  let built = [text(fields.get("architecture") ?? null) for fields in [before, now]]
  let said = "guestOsFeatures" in before and "guestOsFeatures" in now
  let starts = ["UEFI_COMPATIBLE" in [text(object(feature).get("type") ?? null) for feature in items_of(fields.get("guestOsFeatures") ?? null)] for fields in [before, now]]
  (if "" in built or "ARCHITECTURE_UNSPECIFIED" in built or built[0] == built[1] { [] } else { [f"its new boot disk is for {built[1]}, and its present one for {built[0]}"] })
    + (if !said or starts[0] == starts[1] { [] } else { [f"its new boot disk is {if starts[1] { "" } else { "not " }}UEFI_COMPATIBLE, unlike its present one"] })
}

# What keeps `parts`, the steps that change an instance's disks or start it again, from being finished. Nothing is stopped before this is empty.
pure hindrances(wanted: Declaration, item: Resource, known: Recorded, live: Map[Any], observed: Live, parts: List[Step]) -> List[Str] {
  let status = status_of(live)
  let now = rewiring(item.fields, live)
  var found: List[Str] = []
  if status not in [RUNNING, STOPPED] { found += [f"it is {if status == "" { "in an unknown state" } else { status }}; plan again when it is {RUNNING} or {STOPPED}"] }
  found += contested(wanted, item, observed, now.gets)
  for disk in now.gets {
    let label = if is_boot(disk) { "boot disk" } else { "disk" }
    if source_of(disk) not in nearby(wanted, item) { found += [f"its new {label} must be a declared disk in {item.location}"] }
    if is_boot(disk) and (object(disk).get("autoDelete") ?? false) == true { found += ["its new boot disk must be declared with autoDelete = false, which can be changed afterwards"] }
  }
  found += doubled([disk for disk in items_of(live.get("disks") ?? null) if source_of(disk) not in [source_of(gone) for gone in now.gives]] + now.gets)
  # While there is no boot disk, the one that was taken off is the one that is recorded.
  let present = if boot_source(live) == "" { boot_source(known.fields) } else { boot_source(live) }
  if starts_from(now.gets) { found += unlike(system_on(wanted, observed, present), system_on(wanted, observed, boot_source(item.fields))) }
  for part in parts {
    let device = text(part.body.get("deviceName") ?? null)
    if "deviceName" in part.body and !DEVICE.matches(device) { found += [f"its disk {short(text(part.body.get("source") ?? null))} has the device name {shown(device)}, which cannot be asked for here"] }
  }
  if !(known.protected or item.protected) { return found }
  let off = if starts_from(now.gets) and boot_source(live) == "" and boot_source(known.fields) not in sources(item.fields) { [boot_source(known.fields)] } else { [] }
  for source in off + [source_of(disk) for disk in now.gives] {
    let boot = source in [boot_source(live), boot_source(known.fields)]
    if source != item.detach { found += [f"it is protected; declare detach = \"@disk/{short(source)}\" for it to allow that {if boot { "it is stopped and that disk taken off" } else { "that disk is taken off" }}"] }
  }
  if "stop" in [part.verb for part in parts] and !starts_from(now.gives) { found += ["it is protected, and shieldedInstanceConfig can change only while it is stopped; change that together with its boot disk, or stop it first"] }
  found
}

# The steps that change the disks of an instance and its shieldedInstanceConfig, or null if something else about its disks is to change too. They
# follow from what Google has, so that they can be interrupted between any two. `part` is an update that records all that is declared. Until a new
# boot disk is there, the old one is recorded as declared: it is the one to go back to.
pure rewired(part: Step, known: Recorded, live: Map[Any], changes: List[Change], near: List[Str]) -> List[Step]? {
  let shield = "shieldedInstanceConfig"
  let now = rewiring(part.fields, live)
  let moves = starts_from(now.gets)
  let boots = [disk for disk in items_of(part.fields.get("disks") ?? null) if is_boot(disk)]
  if moves and (boots.len() != 1 or (boot_source(live) != "" and !starts_from(now.gives))) { return null }
  if starts_from(now.gives) and !moves { return null }
  # What someone else attached, and nobody declared, is not ours to take off.
  if false in [source_of(disk) in sources(known.fields) + near for disk in now.gives] or "" in [source_of(disk) for disk in now.gets] { return null }
  var kept: List[Step] = []
  for disk in items_of(part.fields.get("disks") ?? null) {
    for have in [have for have in items_of(live.get("disks") ?? null) if source_of(have) == source_of(disk)] {
      if !covers(object(disk).remove("autoDelete"), have) { return null }
      let wanted = object(disk).get("autoDelete") ?? null
      if wanted != null and !same(wanted, object(have).get("autoDelete") ?? null) { kept += [untying(part, have, wanted)] }
    }
  }
  let secure = [change for change in changes if top(change.path) == shield]
  let stops = status_of(live) == RUNNING and (moves or !secure.is_empty())
  let gives = [source_of(disk) for disk in now.gives]
  let disks = [if source_of(disk) in gives { object(disk).set("autoDelete", false) } else { object(disk) } for disk in items_of(known.fields.get("disks") ?? null)]
  let unshielded = if shield in known.fields { part.fields.set(shield, known.fields.get(shield)?) } else { part.fields.remove(shield) }
  let new = {...part, fields: unshielded}
  let old = if "disks" in part.fields { {...part, fields: unshielded.set("disks", disks)} } else { new }
  var steps = [untying(old, disk, false) for disk in now.gives if !tied([disk]).is_empty()]
  if stops { steps += [{...old, verb: "stop", body: {lastStartTimestamp: last_start(live)}, changes: [Change(path: "status", from: RUNNING, to: STOPPED)] + given_back(live)}] }
  for index, disk in now.gives {
    let record = if !moves and index == now.gives.len() - 1 { new } else { old }
    steps += [{...record, verb: "detachDisk", body: {deviceName: object(disk).get("deviceName") ?? null, source: source_of(disk)}, changes: [Change(path: place_of(disk), from: source_of(disk), to: null)]}]
  }
  steps += [
    {...new, verb: "attachDisk", body: merged({autoDelete: false}, object(disk)), changes: [Change(path: place_of(disk), from: null, to: source_of(disk))]}
    for disk in now.gets
  ]
  steps += [{...step, fields: unshielded} for step in kept]
  if !secure.is_empty() { steps += [{...part, verb: VERBS.get("instance")?.get(shield)?, body: object(part.fields.get(shield) ?? null), changes: secure}] }
  steps + (if stops or (known.restart != null and status_of(live) == STOPPED) { [started(part, live)] } else { [] })
}

# Say whether Google deletes a disk together with its instance.
pure untying(part: Step, disk: Any, wanted: Any) -> Step {
  let have = object(disk)
  {
    ...part, verb: VERBS.get("instance")?.get("disks")?, body: {autoDelete: wanted, deviceName: have.get("deviceName") ?? null, source: source_of(disk)},
    changes: [Change(path: f"autoDelete of {place_of(disk)}", from: have.get("autoDelete") ?? null, to: wanted)],
  }
}

pure started(part: Step, live: Map[Any]) -> Step {
  {...part, verb: "start", body: {lastStartTimestamp: last_start(live)}, changes: [Change(path: "status", from: STOPPED, to: RUNNING)]}
}

# The two lists of external addresses in a network interface, and the field that has the address in each.
const ADDRESSES: Map[Str] = {accessConfigs: "natIP", ipv6AccessConfigs: "externalIpv6"}

# The addresses that Google takes back when an instance stops, unless someone has reserved them: https://docs.cloud.google.com/vpc/docs/ip-addresses
pure given_back(live: Map[Any]) -> List[Change] {
  [
    Change(path: f"networkInterfaces[{i}].{list}[{j}].{field}", from: value_at(live, f"networkInterfaces[{i}].{list}[{j}].{field}"), to: null)
    for i in range(items_of(live.get("networkInterfaces") ?? null).len())
    for {key: list, value: field} in ADDRESSES
    for j in range(items_of(value_at(live, f"networkInterfaces[{i}].{list}")).len())
    if value_at(live, f"networkInterfaces[{i}].{list}[{j}].{field}") != null
  ]
}

# A value without the external addresses in it.
pure unaddressed(value: Any) -> Any {
  match value {
    fields is Map[Any] => {
      var out: Map[Any] = {}
      for {key: name, value: inner} in fields { if name not in ["externalIpv6", "externalIpv6PrefixLength", "natIP"] { out[name] = unaddressed(inner) } }
      out
    }
    items is List[Any] => [unaddressed(item) for item in items]
    else => value
  }
}

# The external IPv6 addresses of an instance.
pure outside_ipv6(live: Map[Any]) -> List[Str] {
  [
    text(object(entry).get("externalIpv6") ?? null)
    for wire in items_of(live.get("networkInterfaces") ?? null) for entry in items_of(object(wire).get("ipv6AccessConfigs") ?? null)
    if text(object(entry).get("externalIpv6") ?? null) != ""
  ]
}

# An instance without the external IPv4 addresses of the interfaces with these names.
pure without_ipv4(live: Map[Any], names: List[Str]) -> Map[Any] {
  if names.is_empty() { return live }
  live.set("networkInterfaces", [if text(object(wire).get("name") ?? null) in names { object(wire).remove("accessConfigs") } else { object(wire) } for wire in items_of(live.get("networkInterfaces") ?? null)])
}

# A request that gives a network interface an external IPv4 address, or takes it away.
type Outside = {verb: Str, body: Map[Any], address: Str, changes: List[Change]}

# What to send for each network interface that is to get an external IPv4 address or to lose it, or null if anything else about the interfaces is to
# change. It is empty if an address that is declared as gone is gone already. The instance stays as it is otherwise, so this is done to a protected one too.
pure opened(before: Map[Any], wanted: Map[Any], live: Map[Any]) -> List[Outside]? {
  let field = "networkInterfaces"
  let list = "accessConfigs"
  let had = items_of(before.get(field) ?? null)
  let want = items_of(wanted.get(field) ?? null)
  let have = items_of(live.get(field) ?? null)
  if want.len() != have.len() or (field in before and had.len() != want.len()) { return null }
  var found: List[Outside] = []
  for index, item in want {
    let wire = object(item)
    if field in before and !covers(if list in wire { object(had[index]).remove(list) } else { had[index] }, wire) { return null }
    if covers(wire, have[index]) { continue }
    let entries = items_of(wire.get(list) ?? null)
    let present = items_of(object(have[index]).get(list) ?? null)
    if entries.len() + present.len() != 1 or !covers(wire.remove(list), have[index]) { return null }
    let entry = object((entries + present)[0])
    if (entry.get("type") ?? NAT) != NAT { return null }
    let name = text(object(have[index]).get("name") ?? null)
    if present.is_empty() {
      found += [Outside(verb: "addAccessConfig", body: merged({networkInterface: name, type: NAT}, entry), address: "", changes: [Change(path: outside_of(name), from: null, to: NAT)])]
    } else {
      # Another address than the one in the plan is not taken away.
      let address = text(entry.get("natIP") ?? null)
      found += [Outside(verb: CLOSES, body: {networkInterface: name, accessConfig: entry.get("name") ?? null}, address:, changes: [Change(path: outside_of(name), from: NAT, to: null), Change(path: f"{field}[{index}].{list}[0].natIP", from: address, to: null)])]
    }
  }
  found
}

# An instance with the recorded entries of these lists of external addresses where Google lists none. Google may leave an entry out together with the
# address that it has taken back, and that is no reason to replace the instance.
pure readdressed(before: Map[Any], live: Map[Any], lists: List[Str]) -> Map[Any] {
  if "networkInterfaces" not in live { return live }
  let had = items_of(before.get("networkInterfaces") ?? null)
  var wires: List[Any] = []
  for index, item in items_of(live.get("networkInterfaces") ?? null) {
    var wire = object(item)
    for list in lists {
      let entries = if index < had.len() { items_of(object(had[index]).get(list) ?? null) } else { [] }
      if items_of(wire.get(list) ?? null).is_empty() and !entries.is_empty() { wire = wire.set(list, unaddressed(entries)) }
    }
    wires += [wire]
  }
  live.set("networkInterfaces", wires)
}

# The updates that make a resource match, or null if some change cannot be made in place.
pure updates(item: Resource, known: Recorded, live: Map[Any], observed: Live, changes: List[Change], near: List[Str]) -> List[Step]? {
  let fields_in_place = changeable(item.kind)
  if true in [top(change.path) not in fields_in_place for change in changes] { return null }
  # Google lets a subnetwork choose this once.
  if true in [change.path == "ipv6AccessType" and change.from != null for change in changes] { return null }
  let update = Step(action: Update, kind: item.kind, location: item.location, name: item.name, id: known.id, verb: "", body: {}, fields: item.fields, protected: item.protected, costs: item.costs, changes:, needs: null)
  let verbs = VERBS.get(f"{item.kind}") ?? {}
  if verbs.is_empty() {
    var body: Map[Any] = if item.kind == Subnetwork { {fingerprint: live.get("fingerprint") ?? null} } else { {} }
    for change in changes { body[top(change.path)] = item.fields.get(top(change.path)) ?? null }
    return [{...update, body: body}]
  }
  # One that was stopped for another boot disk runs again before anything else.
  let rewires = true in [top(change.path) in ["disks", "shieldedInstanceConfig"] for change in changes]
  let resumes = item.kind == Instance and known.restart != null and status_of(live) == STOPPED and !rewires
  var steps: List[Step] = if resumes { [started({...update, fields: known.fields}, live)] } else { [] }
  let wires = "networkInterfaces"
  var outsides: List[Outside] = []
  if true in [top(change.path) == wires for change in changes] {
    let found = opened(known.fields, item.fields, live)
    if found == null { return null }
    outsides = found
  }
  let closing = [text(one.body.get("networkInterface") ?? null) for one in outsides if one.verb == CLOSES]
  if !closing.is_empty() and closing.len() != outsides.len() { return null }
  # A new address comes last, because one that an instance has before it is stopped is lost again. One that is to go is taken away first: stopping
  # would change it, and then it would not be the one in the plan.
  let others = [field for field in fields_in_place if field != wires]
  let sequence = if closing.is_empty() { others + [wires] } else { [wires] + others }
  let after = without_ipv4(live, closing)
  var left = [field for field in sequence if true in [top(change.path) == field for change in changes]]
  while !left.is_empty() {
    let field = left[0]
    # Both are changed while the instance is stopped once.
    left = [later for later in left[1..] if field != "disks" or later != "shieldedInstanceConfig"]
    # Until its own request is done, a field is recorded as it was declared before.
    var fields = item.fields
    for later in left { fields = if later in known.fields { fields.set(later, known.fields.get(later) ?? null) } else { fields.remove(later) } }
    let part = {...update, verb: verbs.get(field) ?? "", fields: fields, changes: [change for change in changes if top(change.path) == field]}
    let wanted = item.fields.get(field) ?? null
    let have = live.get(field) ?? null
    match field {
      # Labels that nobody declared stay.
      "labels" => { steps += [{...part, body: {labels: merged(object(have), object(wanted)), labelFingerprint: live.get("labelFingerprint") ?? null}}] }
      "deletionProtection" => { steps += [{...part, body: {deletionProtection: wanted}}] }
      "description" | "family" => {
        var body: Map[Any] = {}
        body[field] = wanted
        steps += [{...part, body: body}]
      }
      "disks" | "shieldedInstanceConfig" => {
        let own = rewired(part, known, after, changes, near)
        if own == null { return null }
        steps += own
      }
      "networkInterfaces" => {
        let left_over = (outside_ipv6(live) + [""])[0]
        for one in outsides {
          let reserved = text((observed.resources.get(f"address/{one.address}") ?? {}).get("name") ?? null)
          let known_too: Map[Any] = if one.verb == CLOSES { {keeps: left_over, reserved: reserved, why: item.internal_only} } else { {} }
          steps += [{...part, verb: one.verb, body: merged(one.body, known_too), changes: one.changes}]
        }
      }
      else => { steps += [{...part, body: {...object(wanted), fingerprint: object(have).get("fingerprint") ?? null}}] }
    }
  }
  steps
}

## What would make Google match the declaration, judging only by what was read.
export pure plan(schema: Map[Any], wanted: Declaration, state: State, observed: Live) -> Result[Plan, CloudError] {
  if state.intent != null { return Err(CloudError.Unsettled(INTERRUPTED)) }
  var steps: List[Step] = []
  var drift: List[Drift] = []
  var protection: List[Protection] = []
  var redeclared: List[Redeclared] = []
  var problems: List[Str] = []
  # Nothing links to an instance, so instances are deleted before anything else, and lose a boot disk before any is attached: another one may need
  # their disks. A new disk is made before that, so that nothing stands still for it.
  var first: List[Step] = []
  var taken: List[Step] = []
  var machines: List[Step] = []
  var between: List[Str] = []
  for declared_item in wanted.resources {
    if f"{declared_item.kind}/{declared_item.name}" in observed.unseen { continue }
    let reported = seen(observed, declared_item.kind, declared_item.name)
    let recorded = recorded_as(state.resources, declared_item.kind, declared_item.name)
    let sorted = if reported == null { null } else { in_order(declared_item.kind, reported) }
    # An instance that runs and has no external IPv4 address can get one again.
    let live = if sorted == null or recorded == null { sorted } else { readdressed(recorded.settled, sorted, if status_of(sorted) == RUNNING { ["ipv6AccessConfigs"] } else { ADDRESSES.keys() }) }
    let known = if recorded == null { null } else {
      let kept = {...recorded, fields: in_order(recorded.kind, recorded.fields), settled: in_order(recorded.kind, recorded.settled)}
      if live == null { kept } else { owing(kept, live) }
    }
    let item = if known == null { declared_item } else { {...declared_item, fields: as_recorded(known.fields, in_order(declared_item.kind, declared_item.fields))} }
    let label = f"{item.kind} {item.name}"
    if known != null and known.location != item.location {
      problems += [f"{label} is recorded in {known.location}, not {item.location}, and cannot move"]
      continue
    }
    if known != null and known.protected != item.protected { protection += [Protection(kind: item.kind, name: item.name, protected: item.protected)] }
    if live == null {
      if !allowed(wanted.project, item.kind, item.location, item.name) {
        problems += [f"{label} does not exist; {limit(item.kind)}"]
        continue
      }
      problems += unpaid(schema, wanted.project, item) + [f"{label}: {problem}" for problem in unmakeable(wanted, item, observed)]
      if item.kind == Instance { machines += [creation(item)] } else { steps += [creation(item)] }
      continue
    }
    let id = identity(live)
    if known == null {
      problems += [f"{label} exists, but was not made here; adopt it first"]
      continue
    }
    if known.id != id {
      problems += [f"{label} is not the one recorded here: someone replaced it; adopt it to accept that"]
      continue
    }
    # Google no longer says what a disk was made from once that image is deleted.
    let forgotten = if item.kind == Disk and "sourceImage" not in live { ["sourceImage"] } else { [] }
    let removed = [gone for gone in differences(known.fields, item.fields, false) if gone.from == null] + (if item.kind == Instance { left_out(known.fields, item.fields) } else { [] })
    problems += [f"{label}: {gone.path} is no longer declared; declare the value it should have" for gone in removed if gone.path not in forgotten]
    let changes = [
      change
      for change in departures(item.fields, known.fields, live)
      if !(change.path in forgotten or unreported(item.kind, change.path)) or canonical(change.to) != canonical(value_at(known.fields, change.path))
    ]
    let now = object(chosen(schema.get(f"{item.kind}") ?? null, live))
    var own: List[Step] = []
    let interrupted = halfway(known, live, state.abandoned)
    if interrupted != "" { between += [interrupted] }
    if !changes.is_empty() and !allowed(wanted.project, item.kind, item.location, item.name) {
      problems += [f"{label}: {change.path} is {shown(change.from)}, not {shown(change.to)}; {limit(item.kind)}" for change in changes]
    } else if !changes.is_empty() or known.restart != null {
      problems += unpaid(schema, wanted.project, item)
      let parts = updates(item, known, live, observed, changes, nearby(wanted, item))
      if parts != null {
        own = parts
        if item.kind != Instance { steps += parts } else {
          if known.restart != null or true in [part.verb in SWAP + ["updateShieldedInstanceConfig"] for part in parts] { problems += [f"{label}: {hindrance}" for hindrance in hindrances(wanted, item, known, live, observed, parts)] }
          let verbs = [part.verb for part in parts]
          if "addAccessConfig" in verbs and "start" not in verbs and status_of(live) != RUNNING { problems += [f"{label}: it is {status_of(live)}, and gets an external IPv4 address only while it runs; plan again when it is {RUNNING}"] }
          for part in parts {
            if part.verb != CLOSES { continue }
            if status_of(live) != RUNNING { problems += [f"{label}: it is {status_of(live)}, and loses its external IPv4 address only while it runs, because only then Google says which one that is; plan again when it is {RUNNING}"] }
            problems += [f"{label}: {problem}" for problem in blocking(part, live)]
            if text(part.body.get("keeps") ?? null) == "" and item.internal_only.trim() == "" { problems += [f"{label}: without its external IPv4 address it has no external address at all, because it has no external IPv6 address; declare why that is right, as internal_only = \"...\", if it is"] }
          }
          let detaching = [index + 1 for index in range(parts.len()) if parts[index].verb == "detachDisk"]
          let free = if detaching.is_empty() { 0 } else { detaching[-1] }
          taken += parts[..free]
          machines += parts[free..]
        }
      } else {
        let fixed = [change.path for change in changes if top(change.path) not in changeable(item.kind) or top(change.path).starts_with("disks") or change.path == "ipv6AccessType" or (change.path == "networkInterfaces" and opened(known.fields, item.fields, live) == null)]
        let why = f"{label}: {fixed.join(", ")} cannot change without replacing it"
        if item.kind not in [Instance, Image] { problems += [f"{why}, which is done only for instances and images; declare one with another name"] }
        if known.protected or item.protected { problems += [f"{why}, and it is protected{if item.protected { "" } else { "; first apply a plan that only lifts that" }}"] }
        if item.kind == Image and item.archive == null { problems += [f"{why}; declare the new one with another name, which keeps this one until then, or declare the archive here as `upload` prints it, which deletes this one first"] }
        problems += [f"{why}: {obstacle}" for obstacle in obstacles(live)] + [f"{label}: {problem}" for problem in unmakeable(wanted, item, observed)]
        first += [Step(action: Delete, kind: item.kind, location: item.location, name: item.name, id:, verb: "", body: {}, fields: {}, protected: false, costs: [], changes:, needs: needed(item))]
        own = [creation(item)]
        if item.kind == Instance { machines += own } else { steps += own }
      }
    }
    let settling = recorded?.restart != known.restart
    if own.is_empty() and (canonical(known.fields) != canonical(item.fields) or settling) {
      problems += unpaid(schema, wanted.project, item)
      let again = if settling { [Change(path: "to be started again", from: true, to: false)] } else { [] }
      redeclared += [Redeclared(kind: item.kind, name: item.name, fields: item.fields, settled: object(accepted(item.fields, known.settled, now)), changes: differences(item.fields, known.fields, true) + again)]
    }
    let undeclared = [
      Change(path: change.path, from: change.to, to: change.from)
      for change in differences(chosen(schema.get(f"{item.kind}") ?? null, known.settled), now, true)
      if !unreported(item.kind, change.path)
      if !decides(item.fields, change.path) or holds(item.fields, known.fields, change.path, change.from)
        or (item.kind == Instance and change.path == "disks" and canonical(shape(change.from)) != canonical(shape(change.to)))
    ]
    # An instance that is off is expected to have no external addresses.
    let lost = [
      Change(path: f"networkInterfaces[{i}].{list}", from: value_at(live, f"networkInterfaces[{i}].{list}"), to: null)
      for i in range(items_of(live.get("networkInterfaces") ?? null).len())
      for list in ADDRESSES.keys()
      if item.kind == Instance and status_of(live) == RUNNING
      if canonical(value_at(live, f"networkInterfaces[{i}].{list}")) != canonical(value_at(sorted ?? {}, f"networkInterfaces[{i}].{list}"))
    ]
    if !(undeclared + lost).is_empty() { drift += [Drift(kind: item.kind, name: item.name, changes: undeclared + lost)] }
  }
  let names = [f"{item.kind}/{item.name}" for item in wanted.resources]
  var surplus: List[Resource] = []
  for item in state.resources {
    if f"{item.kind}/{item.name}" in names { continue }
    surplus += [Resource(kind: item.kind, location: item.location, name: item.name, protected: item.protected, detach: "", archive: null, costs: [], external_ipv4: "", internal_only: "", fields: item.fields)]
    let label = f"{item.kind} {item.name} is no longer declared"
    if !allowed(wanted.project, item.kind, item.location, item.name) { problems += [f"{label}; {limit(item.kind)}"] }
    if item.protected { problems += [f"{label}, but it is protected; declare it as not protected and apply that first"] }
    let live = seen(observed, item.kind, item.name)
    if live != null {
      problems += [f"{label}: {obstacle}" for obstacle in obstacles(live)]
      let interrupted = halfway(item, live, state.abandoned)
      if interrupted != "" { between += [interrupted] }
    }
  }
  if !problems.is_empty() { return Err(CloudError.Refused((problems + between).join("\n"))) }
  var last: List[Step] = []
  var later: List[Later] = []
  # An instance that does not start from its new disk may have to go back to its old one. Which disk that is, nothing records once another one is
  # attached, so no disk is deleted before every instance has been made and runs. One that is off may never have started from its disk.
  let off = [
    f"instance {item.name} is {status_of(seen(observed, item.kind, item.name) ?? {})}, and may have to go back to it; plan again when it is {RUNNING}"
    for item in wanted.resources if item.kind == Instance and status_of(seen(observed, item.kind, item.name) ?? {}) != RUNNING
  ]
  let begins = true in [step.action == Create or step.verb in SWAP + ["updateShieldedInstanceConfig"] for step in taken + machines]
  # What links to a resource has to go before it.
  var i = surplus.len()
  let deleted = ordered(wanted.project, surplus)?
  while i > 0 {
    i -= 1
    let item = deleted[i]
    let known = recorded_as(state.resources, item.kind, item.name)
    let step = Step(action: Delete, kind: item.kind, location: item.location, name: item.name, id: if known == null { "" } else { known.id }, verb: "", body: {}, fields: {}, protected: false, costs: [], changes: [], needs: null)
    if item.kind == Instance { first += [step] } else if item.kind == Disk and (begins or !off.is_empty()) { later += [Later(disk: item, why: if begins { "an instance may have to go back to it; plan again afterwards" } else { off.join("; ") })] } else { last += [step] }
  }
  Ok(Plan(project: wanted.project, limit: null, protection:, redeclared:, steps: first + steps + taken + machines + last, later:, drift:, unseen: observed.unseen, halfway: between))
}

# The archive that must be there before an image is made from it, or deleted to be made anew.
pure needed(item: Resource) -> Needed? {
  let archive = item.archive
  if item.kind != Image or archive == null { null } else { Needed(source: text(value_at(item.fields, "rawDisk.source")), bytes: archive.bytes, md5: archive.md5) }
}

# Why the archive that an image is to be made from cannot be relied on, or an empty text.
proc archive_problem(world: World, step: Step) -> Result[Str, Error] {
  let needs = step.needs
  if needs == null { return Ok("") }
  if !UPLOADED.matches(needs.source) { return Ok(f"{needs.source} is not the address of an archive that was uploaded here") }
  let words = needs.source.replace(ARCHIVES, with: "").split("/")
  let reply = world.call("GET", f"{STORAGE}{words[0]}/o/{words[1]}", null)?
  if reply.status == 404 { return Ok(f"{needs.source}, which the image is to be made from, is not in Cloud Storage; upload it again") }
  if reply.status != 200 { return Ok(f"looking for {needs.source}: {storage_reason(reply)}") }
  let wanted: Map[Str] = {size: f"{needs.bytes}", md5Hash: needs.md5}
  let wrong = [f"{field} is {shown(reply.body.get(field) ?? null)}, not {shown(value)}" for {key: field, value: value} in wanted if text(reply.body.get(field) ?? null) != value]
  Ok(if wrong.is_empty() { "" } else { f"{needs.source} is not the declared archive: {wrong.join(", ")}" })
}

pure creation(item: Resource) -> Step {
  let body: Map[Any] = {...item.fields, name: item.name}
  Step(
    action: Create, kind: item.kind, location: item.location, name: item.name, id: "", verb: "", body:, fields: item.fields, protected: item.protected, costs: item.costs,
    changes: [Change(path: field, from: null, to: inner) for {key: field, value: inner} in item.fields], needs: needed(item),
  )
}

# What is wrong with the costs that a resource declares.
pure unpaid(schema: Map[Any], project: Str, item: Resource) -> List[Str] {
  let label = f"{item.kind} {item.name}"
  let due = match charges(schema, project, item) {
    Ok(found) => found
    Err(failure) => { return [f"{label}: {failure.message}"] }
  }
  let costs = [charge.cost for charge in due.found]
  if canonical(costs) == canonical(item.costs) { return [f"{label}: {problem}" for problem in due.problems] }
  [f"{label}: {problem}" for problem in due.problems] + [f"{label}: Google may charge for {shown(costs)}, and its declaration allows {shown(item.costs)} as costs"]
}

## How many changes a plan makes, in Google Cloud or only in the records.
export pure size(plan: Plan) -> Int {
  plan.protection.len() + plan.redeclared.len() + plan.steps.len()
}

## Record declared resources that exist but were not made here, or that replaced the recorded ones. Changes nothing in Google Cloud. Refuses, recording
## nothing, unless all that can be read are as declared.
export proc adopt(world: World, schema: Map[Any], wanted: Declaration, directory: Path) -> Result[Adopted, Error] {
  let _held = locked(directory)?
  let state = load(directory, wanted.project)?
  if state.intent != null { return Err(CloudError.Unsettled(INTERRUPTED)) }
  var added: List[Recorded] = []
  var found: List[Drift] = []
  var off: List[Str] = []
  var problems: List[Str] = []
  let observed = observe(world, wanted, state)?
  for item in wanted.resources {
    let known = recorded_as(state.resources, item.kind, item.name)
    let label = f"{item.kind} {item.name}"
    if f"{item.kind}/{item.name}" in observed.unseen { continue }
    let reported = seen(observed, item.kind, item.name)
    let live = if reported == null { null } else { in_order(item.kind, reported) }
    if known != null and known.location != item.location {
      problems += [f"{label} is recorded in {known.location}, not {item.location}, and cannot move"]
      continue
    }
    if known != null and (live == null or identity(live) == known.id) { continue }
    if live == null {
      problems += [f"{label} does not exist"]
      continue
    }
    let fields = in_order(item.kind, item.fields)
    let different = departures(fields, fields, live)
    let unsaid = [change for change in different if unreported(item.kind, change.path) and (change.from == null or change.from == "")]
    problems += [f"{label}: {change.path} is {shown(change.from)}, not {shown(change.to)}" for change in different if change not in unsaid]
    let settled = object(chosen(schema.get(f"{item.kind}") ?? null, live))
    if known != null and known.restart != null and status_of(live) != RUNNING { off += [item.name] }
    # Only a plan that says so lifts a protection.
    added += [Recorded(kind: item.kind, location: item.location, name: item.name, id: identity(live), protected: item.protected or (known != null and known.protected), restart: null, fields:, settled:)]
    if problems.is_empty() {
      found += [Drift(kind: item.kind, name: item.name, changes: [change for change in extras(fields, settled, "") if change.path != "name"] + [Change(path: change.path, from: change.to, to: null) for change in unsaid])]
    }
  }
  if !problems.is_empty() { return Err(CloudError.Refused(problems.join("\n"))) }
  let _ = save(directory, {...state, resources: [item for item in state.resources if recorded_as(added, item.kind, item.name) == null] + added})?
  Ok(Adopted(added: found, unseen: observed.unseen, off:))
}

# An intent whose step does not say whether it needs an archive needs none.
pure recalled(intent: Any) -> Any {
  if !(intent is Map[Any]) { return intent }
  object(intent).set("step", merged({needs: null}, object(object(intent).get("step") ?? null)))
}

## The state that a file of the engine holds, also if an earlier engine wrote it.
export pure state_of(body: Str) -> Result[State, Error] {
  let document = json.decode(body)?.require(Map[Any])?
  # The first records say nothing about protection or restarting, nor the first states about changes that were given up.
  let given_up = [object(item).set("intent", recalled(object(item).get("intent") ?? null)) for item in items_of(document.get("abandoned") ?? null)]
  let whole = merged(document, {intent: recalled(document.get("intent") ?? null), abandoned: given_up})
  let state = filled_in(whole, {restart: null})?.require(State)?
  Ok(state)
}

## The state kept in a directory, or an empty one.
export proc load(directory: Path, project: Str) -> Result[State, Error] {
  let source = directory / "state.json"
  if !source.exists()? { return Ok(State(project:, resources: [], intent: null, abandoned: [])) }
  let state = state_of(source.read_text()?)?
  if state.project != project { return Err(CloudError.Invalid(f"the state is for project {state.project}, not {project}")) }
  Ok(state)
}

proc save(directory: Path, state: State) -> Result[State, Error] {
  let _ = files.write_atomic(directory, "state.json", json.encode(state, pretty: true)? + "\n")?
  Ok(state)
}

## Make a state directory if there is none, and hold the lock that every command takes before it changes the state. Fails at once if another has it.
export proc locked(directory: Path) -> Result[FsLock, Error] {
  files.private_directory(directory)?
  match fs.lock(directory / "lock", nonblocking: true) {
    Ok(held) => Ok(held)
    Err(is WouldBlock) => Err(CloudError.Unfinished("another command is changing these resources"))
    Err(failure) => Err(failure)
  }
}

## A unique UUID, the form in which Google takes a request's ID.
# Google takes a repeated ID for a retry, and would report a change as done without making it.
export proc request_id() -> Result[Str, Error] {
  let digits = random.secure_bytes(16)?.hex()
  Ok(f"{digits[0..8]}-{digits[8..12]}-4{digits[13..16]}-a{digits[17..20]}-{digits[20..32]}")
}

## The state after the part of a plan that changes only the records.
export pure only_recorded(state: State, reviewed: Plan) -> State {
  var resources: List[Recorded] = []
  for item in state.resources {
    var now = item
    for change in reviewed.protection { if change.kind == item.kind and change.name == item.name { now = {...now, protected: change.protected} } }
    for change in reviewed.redeclared { if change.kind == item.kind and change.name == item.name { now = {...now, fields: change.fields, settled: change.settled, restart: null} } }
    resources += [now]
  }
  {...state, resources: resources}
}

# What a step makes cost money that did not before, or not at the time. Every other step costs nothing.
pure billing(step: Step) -> Billing? {
  if step.action == Create or step.verb == "addAccessConfig" { return Adds }
  if step.verb == "start" { Starts } else { null }
}

# The declared resources that the steps of a plan make cost money, each once.
pure billed(wanted: Declaration, steps: List[Step]) -> List[Billable] {
  var found: List[Billable] = []
  for item in wanted.resources {
    let reasons = [billing(step) for step in steps if step.kind == item.kind and step.name == item.name]
    if Adds in reasons { found += [Billable(resource: item, why: Adds)] } else if Starts in reasons { found += [Billable(resource: item, why: Starts)] }
  }
  found
}

# What a step is about to make, as a declaration would have it.
pure as_declared(step: Step) -> Resource {
  let needs = step.needs
  let archive = if needs == null { null } else { Archive(bytes: needs.bytes, md5: needs.md5) }
  Resource(kind: step.kind, location: step.location, name: step.name, protected: step.protected, detach: "", archive:, costs: step.costs, external_ipv4: "", internal_only: "", fields: step.fields)
}

## Carry out exactly the reviewed plan. Refuses if the plan would be different now.
export proc apply(world: World, schema: Map[Any], wanted: Declaration, directory: Path, reviewed: Plan) -> Result[Unit, Error] {
  let _held = locked(directory)?
  var state = load(directory, wanted.project)?
  if json.encode(plan(schema, wanted, state, observe(world, wanted, state)?)?)? != json.encode({...reviewed, limit: null})? { return Err(CloudError.Stale("something changed since this plan was made; plan again")) }
  let most = reviewed.limit
  let due = billed(wanted, reviewed.steps)
  if !due.is_empty() { world.admit(directory, wanted.project, due, if most == null { null } else { most.hours })? }
  let resources = only_recorded(state, reviewed).resources
  if resources != state.resources { state = save(directory, {...state, resources: resources})? }
  for step in reviewed.steps {
    let id = request_id()?
    # What cannot be asked for must not be written down, because nothing could finish it.
    let _ = request(wanted.project, step, id)?
    let before = look_up(world, wanted.project, step.location, id)?
    let intent = Intent(request: id, at: before.at, step:)
    state = save(directory, written_down(state, intent))?
    world.after("intended")?
    state = carry_out(world, schema, directory, state, intent, before)?
  }
  Ok()
}

# The state with another record of when the instance that a step stops was last started. Other steps change nothing.
pure owed_from(state: State, step: Step, restart: Str?) -> State {
  if step.kind != Instance or step.verb != "stop" { return state }
  {...state, resources: [if item.kind == Instance and item.name == step.name { {...item, restart: restart} } else { item } for item in state.resources]}
}

## The state with a change that is about to be sent. That an instance runs is written down with the request that stops it, because afterwards nobody
## can tell.
export pure written_down(state: State, intent: Intent) -> State {
  owed_from({...state, intent: intent}, intent.step, text(intent.step.body.get("lastStartTimestamp") ?? null))
}

## The state after a change of which it is known that it had no effect. An instance that is off then was stopped by someone else, and stays off.
export pure without_effect(state: State, step: Step) -> State {
  owed_from({...state, intent: null}, step, null)
}

## How every instance is that was stopped here or has no boot disk, and what brings it back. Empty if there is none.
export proc left_off(world: World, directory: Path, project: Str) -> Result[List[Str], Error] {
  let state = load(directory, project)?
  var lines: List[Str] = []
  for item in state.resources {
    if item.kind != Instance { continue }
    let live = read(world, project, item.kind, item.location, item.name)?
    let how = if live == null { "" } else { halfway(item, live, state.abandoned) }
    if how != "" { lines += [how] }
  }
  if lines.is_empty() { return Ok(lines) }
  Ok(lines + [f"{if state.intent == null { "Plan" } else { "Settle the interrupted change, then plan" }} and apply to go on, or first declare the former boot disk again to go back"])
}

## Finish a change that was interrupted. Returns it, or null if there was none.
export proc settle(world: World, schema: Map[Any], directory: Path, project: Str) -> Result[Step?, Error] {
  let _held = locked(directory)?
  let state = load(directory, project)?
  let intent = state.intent
  if intent == null { return Ok(null) }
  let _ = carry_out(world, schema, directory, state, intent, null)?
  Ok(intent.step)
}

## Give up an interrupted change that can no longer be settled, and keep what is known of it. Changes nothing in Google Cloud.
export proc abandon(world: World, directory: Path, project: Str) -> Result[Abandoned, Error] {
  let _held = locked(directory)?
  let state = load(directory, project)?
  let intent = state.intent
  if intent == null { return Err(CloudError.Refused("nothing was interrupted")) }
  let step = intent.step
  let found = look_up(world, project, step.location, intent.request)?
  if found.operation != null { return Err(CloudError.Refused("Google did this change; settle it")) }
  match standing(intent.at, found.at) {
    Over => {}
    else => return Err(CloudError.Refused("this change may still be on its way, or can still be settled"))
  }
  let live = read(world, project, step.kind, step.location, step.name)?
  if labelled(step, live) { return Err(CloudError.Refused("this change was made; settle it")) }
  let given_up = Abandoned(intent:, at: found.at, found: identity(live))
  let _ = save(directory, gave_up(if live != null and status_of(live) == RUNNING { without_effect(state, step) } else { state }, given_up))?
  Ok(given_up)
}

# Forgetting the interrupted change and keeping what is known of it are one write, so that a crash leaves either both or neither.
pure gave_up(state: State, given_up: Abandoned) -> State {
  {...state, intent: null, abandoned: state.abandoned + [given_up]}
}

pure identity(live: Map[Any]?) -> Str {
  if live == null { "" } else { text(live.get("id") ?? live.get("uniqueId") ?? null) }
}

## Save a plan for review under the SHA-256 of its text, and return that.
export proc save_plan(directory: Path, plan: Plan) -> Result[Str, Error] {
  let body = json.encode(plan, pretty: true)? + "\n"
  let digest = hash.sha256(bytes.from_text(body)).hex()
  let _ = files.write_atomic(directory, f"plan-{digest}.json", body)?
  Ok(digest)
}

## The plan that was saved under a digest.
export proc saved_plan(directory: Path, digest: Str) -> Result[Plan, Error] {
  if !rx"^[0-9a-f]{64}$".matches(digest) { return Err(CloudError.Invalid(f"not the digest of a plan: {digest}")) }
  let source = directory / f"plan-{digest}.json"
  if !source.exists()? { return Err(CloudError.Stale(f"there is no plan {digest}; run plan first")) }
  let body = source.read_bytes()?
  if hash.sha256(body).hex() != digest { return Err(CloudError.Stale(f"{source} is not what was planned; plan again")) }
  json.decode(body.utf8()?)?.require(Plan)
}

## What may be done about a change that Google has no record of: wait until its age is known, send it again, wait until it cannot
## be on its way any more, or give it up.
export enum Standing: Str { Unclear = "unclear", Repeatable = "repeatable", Waiting = "waiting", Over = "over" }

## What may be done about a change that was written down at one time by Google's clock, at a later one.
export pure standing(written: Int, now: Int) -> Standing {
  if now < written { return Unclear }
  if now - written <= REPEATABLE_MS { return Repeatable }
  if now - written <= ARRIVED_MS { Waiting } else { Over }
}

## Whether what Google said is too old to act on, by the times since this machine started.
export pure outdated(asked: Int, now: Int) -> Bool {
  now - asked > FRESH_MS
}

# What Google knew of a request, when by its clock, and how long this machine had then been up.
type Found = {operation: Map[Any]?, at: Int, asked: Int}

proc look_up(world: World, project: Str, location: Str, request: Str) -> Result[Found, Error] {
  let asked = world.uptime()?
  let reply = world.call("GET", f"{API}projects/{project}/{location}/operations?filter=clientOperationId%3D%22{request}%22", null)?
  if reply.status != 200 { return Err(CloudError.Unfinished(f"looking for the interrupted change: {reason(reply)}")) }
  if reply.at == 0 { return Err(CloudError.Unfinished("Google did not say what time it is, so the age of a change cannot be known")) }
  match reply.body.get("items") ?? null {
    items is List[Any] if !items.is_empty() => Ok(Found(operation: object(items[0]), at: reply.at, asked:))
    else => Ok(Found(operation: null, at: reply.at, asked:))
  }
}

type Request = {method: Str, url: Str, body: Map[Any]?}

pure flag(body: Map[Any], name: Str) -> Str {
  if (body.get(name) ?? false) == true { "true" } else { "false" }
}

# The one request that makes a change.
pure request(project: Str, step: Step, id: Str) -> Result[Request, CloudError] {
  let target = address(project, step.kind, step.location, step.name)
  match step.action {
    Create => Ok(Request(method: "POST", url: f"{API}projects/{project}/{step.location}/{collection(step.kind)}?requestId={id}", body: step.body))
    Delete => Ok(Request(method: "DELETE", url: f"{target}?requestId={id}", body: null))
    Update => {
      let verbs = VERBS.get(f"{step.kind}") ?? {}
      if verbs.is_empty() or (step.verb == "" and "" in verbs.values()) { return Ok(Request(method: "PATCH", url: f"{target}?requestId={id}", body: step.body)) }
      let device = text(step.body.get("deviceName") ?? null)
      if without_id(step) { return Ok(Request(method: "POST", url: f"{target}/{step.verb}", body: step.body)) }
      let url = f"{target}/{step.verb}?requestId={id}"
      if step.verb not in verbs.values() and !(step.kind == Instance and step.verb in SWAP + [CLOSES]) { return Err(CloudError.Refused(f"{step.kind}s have no method {step.verb}")) }
      match step.verb {
        "setDeletionProtection" => Ok(Request(method: "POST", url: f"{url}&deletionProtection={flag(step.body, "deletionProtection")}", body: null))
        "setDiskAutoDelete" => {
          if !DEVICE.matches(device) { return Err(CloudError.Refused(f"not a device name: {shown(device)}")) }
          Ok(Request(method: "POST", url: f"{url}&autoDelete={flag(step.body, "autoDelete")}&deviceName={device}", body: null))
        }
        # Google takes no fingerprint for this, and refuses a second address: https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/addAccessConfig
        "addAccessConfig" => {
          let wire = text(step.body.get("networkInterface") ?? null)
          if !INTERFACE.matches(wire) { return Err(CloudError.Refused(f"not the name of a network interface: {shown(wire)}")) }
          Ok(Request(method: "POST", url: f"{url}&networkInterface={wire}", body: step.body.remove("networkInterface")))
        }
        # Google finds the entry by its name: https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/deleteAccessConfig
        "deleteAccessConfig" => {
          let wire = text(step.body.get("networkInterface") ?? null)
          let entry = text(step.body.get("accessConfig") ?? null)
          if !INTERFACE.matches(wire) or !ACCESS.matches(entry) { return Err(CloudError.Refused(f"not the names of a network interface and of its external address: {shown(wire)}, {shown(entry)}")) }
          Ok(Request(method: "POST", url: f"{url}&accessConfig={entry.replace(" ", with: "%20")}&networkInterface={wire}", body: null))
        }
        "updateShieldedInstanceConfig" => Ok(Request(method: "PATCH", url:, body: step.body))
        "detachDisk" => {
          if !DEVICE.matches(device) { return Err(CloudError.Refused(f"not a device name: {shown(device)}")) }
          Ok(Request(method: "POST", url: f"{url}&deviceName={device}", body: null))
        }
        "start" | "stop" => Ok(Request(method: "POST", url:, body: null))
        else => Ok(Request(method: "POST", url:, body: step.body))
      }
    }
  }
}

# End a change that cannot be made. One that was interrupted stays written down: what was sent before may still arrive, and would
# then change whatever has the name by that time.
proc stopped(directory: Path, left: State, before: Found?, step: Step, why: CloudError) -> Result[State, Error] {
  if before == null { return Err(CloudError.Unsettled(f"{why.message}. It was not sent again, but what was sent before the interruption may still arrive. {give_up(step)}")) }
  let _ = save(directory, left)?
  Err(why)
}

pure give_up(step: Step) -> Str {
  f"Look at {step.name} in Google Cloud, then abandon the change, which is possible twenty minutes after it was written down"
}

# Make a change, or finish one that was interrupted. What Google knew before the change was written down is null for the latter.
proc carry_out(world: World, schema: Map[Any], directory: Path, state: State, intent: Intent, before: Found?) -> Result[State, Error] {
  let step = intent.step
  let label = named(step)
  let without = without_effect(state, step)
  let others = others_than(state, step)
  if !allowed(state.project, step.kind, step.location, step.name) or (step.action == Create and text(step.body.get("name") ?? null) != step.name) { return Err(CloudError.Refused(f"{label}: {limit(step.kind)}")) }
  if step.action == Delete and true in [item.protected for item in state.resources if item.kind == step.kind and item.name == step.name] { return Err(CloudError.Refused(f"{label}: it is protected")) }
  let sending = request(state.project, step, intent.request)?
  let found = if before == null { look_up(world, state.project, step.location, intent.request)? } else { before }
  var operation = found.operation
  if operation == null and before == null and without_id(step) and labelled(step, read(world, state.project, step.kind, step.location, step.name)?) {
    let done: Map[Any] = {status: "DONE", targetId: step.id}
    operation = done
  }
  if operation == null {
    match standing(intent.at, found.at) {
      Repeatable => {}
      Unclear => return Err(CloudError.Unfinished(f"{label}: Google's clock is behind the time at which this was written down; settle it later"))
      else => return Err(CloudError.Unsettled(f"{label}: Google has no record of this change, so nobody knows whether it happened, and it is too old to send again safely. Nothing was sent. {give_up(step)}"))
    }
    let live = if step.action == Create { null } else { read(world, state.project, step.kind, step.location, step.name)? }
    if live != null and identity(live) != step.id {
      # The recorded one is gone, so there is nothing left to delete.
      let left = if step.action == Delete { {...without, resources: others} } else { without }
      return stopped(directory, left, before, step, CloudError.Refused(f"{label}: someone replaced it; plan again"))
    }
    let changed = if live == null { [] } else { changed_since(step, live) }
    # Google lists an operation a moment after it has done it, so a change that was sent and done may not be listed yet.
    if !changed.is_empty() and before == null and live != null and made(step, live) { return Err(CloudError.Unfinished(f"{label}: it is as this change makes it, but Google does not list this change yet. Nothing was sent again; settle it again in a minute")) }
    if !changed.is_empty() { return stopped(directory, without, before, step, CloudError.Stale(f"{label}: someone changed {changed.join(", ")} since this was planned; plan again")) }
    if live == null and step.action == Delete {
      # Google lists an operation a moment after it has done it, so one that was sent may not be listed yet.
      if before == null { return Err(CloudError.Unfinished(f"{label}: it is gone, but Google does not list this change yet. Nothing was sent again; settle it again in a minute")) }
      return save(directory, {...without, resources: others})
    }
    let blocked = if live == null { [] } else { blocking(step, live) }
    if !blocked.is_empty() { return stopped(directory, without, before, step, CloudError.Refused(f"{label}: {blocked.join("; ")}")) }
    let archive = archive_problem(world, step)?
    if archive != "" { return stopped(directory, without, before, step, CloudError.Refused(f"{label}: {archive}")) }
    if billing(step) != null {
      if let Err(failure) = world.admit(directory, state.project, [Billable(resource: as_declared(step), why: Resumes)], null) { return stopped(directory, without, before, step, CloudError.Refused(f"{label}: {failure.message}")) }
    }
    if outdated(found.asked, world.uptime()?) { return Err(CloudError.Unfinished(f"{label}: this machine slept or stalled just before sending; settle it")) }
    # Google ignores a request whose ID it has already seen, and refuses labels for an old fingerprint, so sending one again is safe.
    let reply = world.call(sending.method, sending.url, sending.body)?
    # The fingerprint that was sent is no longer the resource's.
    if reply.status == 412 { return stopped(directory, without, before, step, CloudError.Stale(f"{label}: someone changed it since this was planned; plan again")) }
    if reply.status >= 400 and reply.status < 500 and reply.status != 408 { return stopped(directory, without, before, step, CloudError.Refused(f"{label}: {reason(reply)}")) }
    if reply.status != 200 { return Err(CloudError.Unfinished(f"{label}: {reason(reply)}; settle it")) }
    operation = reply.body
  }
  world.after("sent")?
  let finished = completed(world, state.project, step.location, object(operation), label)?
  world.after("finished")?
  let failed = object(finished.get("error") ?? null)
  if !failed.is_empty() {
    # One that failed may still have stopped the instance.
    let live = if step.verb == "stop" { read(world, state.project, step.kind, step.location, step.name)? } else { null }
    let _ = save(directory, if live == null or status_of(live) == RUNNING { without } else { {...state, intent: null} })?
    return Err(CloudError.Refused(f"{label}: {json.encode(failed)?}"))
  }
  if step.action == Delete {
    let left = save(directory, {...without, resources: others})?
    world.after("recorded")?
    return Ok(left)
  }
  let live = read(world, state.project, step.kind, step.location, step.name)?
  let id = text(finished.get("targetId") ?? null)
  if live == null or identity(live) != id {
    let _ = save(directory, gave_up(state, Abandoned(intent:, at: found.at, found: identity(live))))?
    return Err(CloudError.Refused(f"{label}: it was done, but someone has removed or replaced it since"))
  }
  let left = save(directory, done(schema, state, step, live))?
  world.after("recorded")?
  Ok(left)
}

## A step in words.
export pure named(step: Step) -> Str {
  let disk = if step.verb in ["attachDisk", "detachDisk"] { step.changes[0].path } else { "" }
  let words: Map[Str] = {addAccessConfig: "add an external IPv4 address to", deleteAccessConfig: "take the external IPv4 address away from", attachDisk: f"attach {if disk == "boot disk" { "a" } else { "the" }} {disk} to", detachDisk: f"detach the {disk} of", start: "start", stop: "stop"}
  f"{words.get(step.verb) ?? f"{step.action}"} {step.kind} {step.name}"
}

pure others_than(state: State, step: Step) -> List[Recorded] {
  [item for item in state.resources if item.kind != step.kind or item.name != step.name]
}

## What a change would replace that is no longer as it was planned.
export pure changed_since(step: Step, live: Map[Any]) -> List[Str] {
  [change.path for change in step.changes if canonical(value_at(facts(step.kind, live), change.path)) != canonical(change.from)]
}

## Whether everything a change would replace is already as it makes it.
export pure made(step: Step, live: Map[Any]) -> Bool {
  !step.changes.is_empty() and false not in [canonical(value_at(facts(step.kind, live), change.path)) == canonical(change.to) for change in step.changes]
}

## What must be changed first, because Google would delete or refuse something.
export pure blocking(step: Step, live: Map[Any]) -> List[Str] {
  if step.action == Delete { return obstacles(live) }
  if "lastStartTimestamp" in step.body and step.body.get("lastStartTimestamp") != Ok(last_start(live)) { return ["someone has started it since this was planned; plan again"] }
  if step.verb == CLOSES {
    let entry = step.body.get("accessConfig") ?? null
    let keeps = text(step.body.get("keeps") ?? null)
    let lists = [
      list for wire in items_of(live.get("networkInterfaces") ?? null) if object(wire).get("name") == step.body.get("networkInterface")
      for list in ADDRESSES.keys() for found in items_of(object(wire).get(list) ?? null) if object(found).get("name") == Ok(entry)
    ]
    return (if lists == ["accessConfigs"] { [] } else { [f"the name {shown(entry)} does not mean its external IPv4 address alone"] })
      + (if keeps == "" or keeps in outside_ipv6(live) { [] } else { [f"it no longer has the external IPv6 address {keeps}, which it was to keep; plan again"] })
  }
  if step.verb not in ["detachDisk", "setDiskAutoDelete"] { return [] }
  # Google goes by the device name, which can belong to another disk by now.
  let device = step.body.get("deviceName") ?? null
  let wanted = text(step.body.get("source") ?? null)
  let meant = [disk for disk in items_of(live.get("disks") ?? null) if object(disk).get("deviceName") == Ok(device)]
  if [source_of(disk) for disk in meant] != [wanted] { return [f"the disk with the device name {shown(device)} is no longer {short(wanted)}; plan again"] }
  if step.verb == "detachDisk" { tied(meant) } else { [] }
}

# What is recorded of an instance, without the former external IPv4 address of the interface that has got one or lost it: it says nothing about what is
# there now.
pure renewed(settled: Map[Any], live: Map[Any], name: Any) -> Map[Any] {
  let wires = items_of(live.get("networkInterfaces") ?? null)
  let had = items_of(settled.get("networkInterfaces") ?? null)
  if had.is_empty() { return settled }
  settled.set("networkInterfaces", [if index < wires.len() and object(wires[index]).get("name") == Ok(name) { object(had[index]).remove("accessConfigs") } else { object(had[index]) } for index in range(had.len())])
}

## The state after a resource was made or updated, when Google has it as `live`.
export pure done(schema: Map[Any], state: State, step: Step, live: Map[Any]) -> State {
  let recorded = recorded_as(state.resources, step.kind, step.name)
  let known = if recorded == null or step.verb not in ["addAccessConfig", CLOSES] { recorded } else { {...recorded, settled: renewed(recorded.settled, live, step.body.get("networkInterface") ?? null)} }
  let found = in_order(step.kind, object(chosen(schema.get(f"{step.kind}") ?? null, live)))
  let now = if known == null { found } else { readdressed(known.settled, found, ADDRESSES.keys()) }
  var settled = if step.action == Update and known != null { object(accepted(in_order(step.kind, step.fields), in_order(step.kind, known.settled), now)) } else { now }
  let wires = [fields.get("networkInterfaces") ?? null for fields in [settled, now]]
  # Google chooses new external addresses for an instance that starts again. Anything else that is different there is someone's change.
  if step.verb in ["start", "stop"] and canonical(unaddressed(wires[0])) == canonical(unaddressed(wires[1])) and wires[1] != null { settled = settled.set("networkInterfaces", wires[1]) }
  let restart = if step.action == Update and step.verb != "start" and known != null { known.restart } else { null }
  let record = Recorded(kind: step.kind, location: step.location, name: step.name, id: identity(live), protected: step.protected, restart:, fields: step.fields, settled:)
  {...state, intent: null, resources: others_than(state, step) + [record]}
}

proc completed(world: World, project: Str, location: Str, operation: Map[Any], label: Str) -> Result[Map[Any], Error] {
  var found = operation
  for _i in range(POLLS) {
    if text(found.get("status") ?? null) == "DONE" { return Ok(found) }
    world.pause(POLL_MS)?
    let reply = world.call("GET", f"{API}projects/{project}/{location}/operations/{text(found.get("name") ?? null)}", null)?
    if reply.status != 200 { return Err(CloudError.Unfinished(f"{label}: {reason(reply)}; settle it")) }
    found = reply.body
  }
  Err(CloudError.Unfinished(f"{label}: Google has not finished; settle it later"))
}

# Google's values can be thousands of bytes long.
pure shown(value: Any) -> Str {
  if value == null { return "nothing" }
  let full = json.encode(value) ?? ""
  if full.byte_len() <= 400 { return full }
  f"({full.byte_len()} bytes, SHA-256 {hash.sha256(bytes.from_text(full)).hex()[0..12]})"
}

## What was adopted, as text.
export pure render_adopted(found: Adopted) -> Str {
  var lines: List[Str] = []
  for item in found.added {
    lines += [f"adopted {item.kind} {item.name}"]
    for change in item.changes { lines += [if change.to == null { f"  not reported, so taken from the declaration: {change.path}" } else { f"  not declared: {change.path} = {shown(change.to)}" }] }
  }
  for name in found.off { lines += [f"instance {name} is off and stays so; the one that it replaces was stopped here and still to be started again"] }
  if lines.is_empty() { lines = ["nothing to adopt"] }
  (lines + not_seen(found.unseen)).join("\n")
}

pure not_seen(names: List[Str]) -> List[Str] {
  [f"not looked at, because this access does not cover it: {name.replace("/", with: " ")}" for name in names]
}

# What becomes of the external IPv4 address that a step takes away, and what the instance has left.
pure fate(step: Step) -> List[Str] {
  let words = {reserved: text(step.body.get("reserved") ?? null), keeps: text(step.body.get("keeps") ?? null), why: text(step.body.get("why") ?? null)}
  [
    if words.reserved == "" { "  Nobody has reserved this address, so it goes back to Google and cannot be had again" } else { f"  This address is reserved as {words.reserved}, so Google goes on charging for it, more than while it was in use, until someone releases it, which is not done here" },
    if words.keeps == "" { f"  No external address is left: {words.why}" } else { f"  The external IPv6 address {words.keeps} stays" },
  ]
}

## The plan as text.
export pure render(plan: Plan) -> Str {
  var lines = plan.halfway
  for change in plan.protection { lines += [f"{if change.protected { "protect" } else { "stop protecting" }} {change.kind} {change.name}"] }
  for change in plan.redeclared {
    lines += [f"only record, because Google has it: {change.kind} {change.name}"]
    for detail in change.changes { lines += [f"  {detail.path}: {shown(detail.from)} -> {shown(detail.to)}"] }
  }
  for step in plan.steps {
    lines += [f"{named(step)}{if step.action == Delete and !step.changes.is_empty() { ", to make it anew, because these cannot change in place" } else { "" }}"]
    if !step.costs.is_empty() { lines += [f"  Google may charge for: {step.costs.join(", ")}"] }
    for change in step.changes { lines += [f"  {change.path}: {shown(change.from)} -> {shown(change.to)}"] }
    if step.verb == CLOSES { lines += fate(step) }
    if step.verb == "stop" and true in [change.path.starts_with("networkInterfaces") for change in step.changes] { lines += ["  Unless someone has reserved these addresses, the instance gets others when it starts"] }
    let needs = step.needs
    if needs != null { lines += [f"  only if this archive is in Cloud Storage by then: {needs.source}, {needs.bytes} bytes"] }
  }
  for kept in plan.later { lines += [f"not deleted yet, because {kept.why}: {kept.disk.kind} {kept.disk.name}"] }
  for item in plan.drift {
    lines += [f"not declared, but changed: {item.kind} {item.name}"]
    for change in item.changes { lines += [f"  {change.path}: {shown(change.from)} -> {shown(change.to)}"] }
  }
  lines += not_seen(plan.unseen)
  if size(plan) == 0 { lines += ["nothing to change"] }
  lines.join("\n")
}
