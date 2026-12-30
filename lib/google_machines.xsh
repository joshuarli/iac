##! Machines at Google from their start to their end. Each is one instance with a disk of its own, and Google deletes both at the end of the lease.

use aws_xml
use cloud
use cloud_prices
use compute
use stamp

## Where machines are made, and how Google is asked.
export type Place = {project: Str, zone: Str, subnet: Str, call: cloud.Call, pause: cloud.Pause}

## The name of this provider, which the budget has too.
export const NAME = "google"
## The label with the lease that an instance and its disk were made for.
export const LEASE = "iac-lease"
const NAMED = rx"^[a-z0-9]([a-z0-9-]{0,48}[a-z0-9])?$"
const CAMPAIGN = "campaign"
# https://docs.cloud.google.com/compute/docs/metadata/setting-custom-metadata#limitations
const LARGEST_BOOT = 262144
# An end has to be ahead, and at most 120 days: https://docs.cloud.google.com/compute/docs/instances/limit-vm-runtime
const SOONEST = 180
const LONGEST = 120 * 86400
# How often an operation is asked about, and how long to wait between.
const ASKS = 90
const WAIT = 2000
const DISK = "hyperdisk-balanced"
const ADDRESS = "external IPv4 address"

# A type that is used here. Google sells more; one belongs here once its price is in lib/cloud_prices.xsh.
type Kind = {machine: Str, arch: Str, vcpus: Int, cores: Int, processor: Str, memory_mib: Int}

# https://docs.cloud.google.com/compute/docs/general-purpose-machines#n4a_series says that each vCPU is an entire core.
const KINDS: List[Kind] = [{machine: "n4a-standard-8", arch: "aarch64", vcpus: 8, cores: 8, processor: "Google Axion, Neoverse N3", memory_mib: 32768}]
const ARCHITECTURES: Map[Str] = {aarch64: "ARM64", x86_64: "X86_64"}

# https://docs.cloud.google.com/compute/docs/troubleshooting/troubleshooting-resource-availability
const FULL = ["ZONE_RESOURCE_POOL_EXHAUSTED", "ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS"]

pure region_of(place: Place) -> Str {
  place.zone.byte_slice(0, length: place.zone.byte_len() - 2)
}

pure price_of(what: Str, region: Str) -> cloud_prices.Price? {
  let found = [price for price in cloud_prices.PRICES if price.what == what and price.region == region]
  if found.len() == 1 { found[0] } else { null }
}

proc offer(place: Place, kind: Kind, want: compute.Want) -> Result[compute.Offer, Error] {
  let region = region_of(place)
  let full = price_of(kind.machine, region)
  let now = if want.spot { price_of(f"{kind.machine} Spot", region) } else { full }
  let others = [price_of(DISK, region), if want.ipv4 { price_of(ADDRESS, region) } else { null }]
  let disk = (others[0]?.nanos ?? 0) * want.disk_gib
  # What was read on a day is taken to have been read when the day began.
  let read = stamp.parse(f"{now?.read ?? "1970-01-01"}T00:00:00Z") ?? 0
  let unknown = full == null or now == null or others[0] == null or (want.ipv4 and others[1] == null)
  Ok(compute.Offer(
    provider: NAME, region:, zone: place.zone, machine: kind.machine, arch: kind.arch, vcpus: kind.vcpus, cores: kind.cores, processor: kind.processor, shared: false,
    memory_mib: kind.memory_mib, local_disk_gib: 0, spot: want.spot, machine_hourly: now?.nanos ?? 0,
    # The price of a Spot instance can change every day, up to that of any other: https://docs.cloud.google.com/compute/docs/instances/spot#pricing
    most_hourly: full?.nanos ?? 0, other_hourly: disk + (others[1]?.nanos ?? 0), read:,
    rejected: if unknown { ["lib/cloud_prices.xsh has no price for it, its disk or its address"] } else { [] },
  ))
}

## Every type that is used here and fits a wish. Google is not asked: the prices are those of lib/cloud_prices.xsh, which grow old.
export proc offers(place: Place, want: compute.Want) -> Result[List[compute.Offer], Error] {
  return Ok([]) unless want.regions.is_empty() or region_of(place) in want.regions
  let found = if want.machines.is_empty() {
    [kind for kind in KINDS if kind.arch == want.arch and kind.vcpus >= want.vcpus and kind.vcpus <= 2 * want.vcpus and kind.memory_mib >= want.memory_mib]
  } else { [kind for kind in KINDS if kind.machine in want.machines] }
  Ok([offer(place, kind, want)? for kind in found])
}

pure zone_of(place: Place) -> Str {
  f"https://compute.googleapis.com/compute/v1/projects/{place.project}/zones/{place.zone}"
}

pure instance_name(lease: Str) -> Str {
  f"{cloud.PREFIX}{lease}"
}

pure instance_at(place: Place, name: Str) -> Str {
  f"{zone_of(place)}/instances/{name}"
}

# Google's answers that leave open whether something was done.
pure is_open(status: Int) -> Bool {
  status in [408, 429] or status >= 500
}

# Something that there is, or null.
proc look(place: Place, url: Str) -> Result[Map[Any]?, Error] {
  let reply = place.call("GET", url, null)?
  match reply.status {
    200 => Ok(reply.body)
    404 => Ok(null)
    else => Err(cloud.CloudError.Unfinished(f"reading {url.split("/")[-1]}: {cloud.reason(reply)}"))
  }
}

# Seconds since 1970 of a time as Google writes it, such as 2026-12-30T14:05:55.123-08:00, or null.
proc moment(text: Str) -> Int? {
  return null when text.byte_len() < 20
  guard let whole = stamp.parse(text.byte_slice(0, length: 19) + "Z") else { return null }
  let zone = text.byte_slice(text.byte_len() - 6)
  return whole unless rx"^[+-][0-9]{2}:[0-9]{2}$".matches(zone)
  let ahead = (zone.byte_slice(1, length: 2).parse_int() ?? 0) * 3600 + (zone.byte_slice(4, length: 2).parse_int() ?? 0) * 60
  if zone.starts_with("-") { whole + ahead } else { whole - ahead }
}

pure mistaken(place: Place, order: compute.Order, now: Int) -> Str {
  let wrong = [
    {is: !order.offer.rejected.is_empty(), why: f"the offer was rejected: {order.offer.rejected.join("; ")}"},
    {is: order.offer.zone != place.zone, why: f"{order.offer.zone} is not the zone that is used"},
    {is: !NAMED.matches(order.lease), why: f"not a name for a lease: {order.lease}"},
    {is: !order.image.starts_with(cloud.PREFIX), why: f"{order.image} is not an image of this fleet"},
    {is: order.until < now + SOONEST, why: "it would end before it has started"},
    {is: order.until > now + LONGEST, why: "Google can end it at most 120 days ahead"},
    {is: order.boot.len() > LARGEST_BOOT, why: f"what it reads when it starts is larger than {LARGEST_BOOT} bytes"},
    {is: order.disk_gib < 4, why: "it needs a disk of 4 GB or more"},
  ]
  let found = [one.why for one in wrong if one.is]
  if found.is_empty() { "" } else { found[0] }
}

# The request for an instance: https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/insert
proc wanted(place: Place, order: compute.Order) -> Result[Map[Any], Error] {
  let zone = f"projects/{place.project}/zones/{place.zone}"
  let labels: Map[Any] = {[LEASE]: order.lease}
  let entry = {type: "ONE_TO_ONE_NAT", networkTier: "PREMIUM"}
  let wire: Map[Any] = {
    subnetwork: f"projects/{place.project}/regions/{region_of(place)}/subnetworks/{place.subnet}", nicType: "GVNIC", stackType: "IPV4_IPV6",
    ipv6AccessConfigs: [{type: "DIRECT_IPV6", networkTier: "PREMIUM"}],
  }
  let limits: Map[Any] = {
    terminationTime: stamp.format(order.until * 1000000000)?, instanceTerminationAction: "DELETE", automaticRestart: false, onHostMaintenance: "TERMINATE",
  }
  let items = [{key: "user-data", value: order.boot.utf8()?}, {key: CAMPAIGN, value: order.campaign}, {key: "block-project-ssh-keys", value: "TRUE"}]
  Ok({
    name: instance_name(order.lease), machineType: f"{zone}/machineTypes/{order.offer.machine}", labels: labels,
    disks: [{
      boot: true, autoDelete: true,
      initializeParams: {
        sourceImage: f"projects/{place.project}/global/images/{order.image}", diskType: f"{zone}/diskTypes/{DISK}", diskSizeGb: f"{order.disk_gib}", labels: labels,
        # What every volume has without a price of its own.
        provisionedIops: "3000", provisionedThroughput: "140",
      },
    }],
    networkInterfaces: [if order.ipv4 { wire.set("accessConfigs", [entry]) } else { wire }],
    metadata: {items: items},
    scheduling: if order.offer.spot { limits.set("provisioningModel", "SPOT").set("preemptionNoticeDuration", {seconds: "120"}) } else { limits },
  })
}

# The same request always has the same ID, so Google carries it out once.
proc request_id(body: Map[Any]) -> Result[Str, Error] {
  let digits = hash.sha256(bytes.from_text(json.encode(body)?)).hex()
  Ok(f"{digits[0..8]}-{digits[8..12]}-4{digits[13..16]}-a{digits[17..20]}-{digits[20..32]}")
}

type Failure = {code: Str, message: Str}

pure failures(body: Map[Any]) -> List[Failure] {
  [Failure(code: aws_xml.text_at(item, "code"), message: aws_xml.text_at(item, "message")) for item in aws_xml.list_at(body, "error/errors")]
}

# Wait until Google is done with what it accepted. Returns why it failed, or nothing.
proc settled(place: Place, operation: Map[Any]) -> Result[List[Failure], Error] {
  var now = operation
  for _ in range(ASKS) {
    return Ok(failures(now)) when now.get("status") == Ok("DONE")
    place.pause(WAIT)?
    now = look(place, f"{zone_of(place)}/operations/{aws_xml.text_at(operation, "name")}")? ?? {}
  }
  Err(cloud.CloudError.Unfinished("Google has not finished after three minutes"))
}

type Standing = {stage: compute.Stage, why: Str}

# https://docs.cloud.google.com/compute/docs/instances/instance-lifecycle
pure standing(status: Str) -> Standing {
  match status {
    "RUNNING" | "REPAIRING" => Standing(.Running, "")
    "PROVISIONING" | "STAGING" | "PENDING" => Standing(.Starting, "")
    "PENDING_STOP" | "STOPPING" | "SUSPENDING" | "DEPROVISIONING" => Standing(.Ending, "Google is ending it")
    # Google forgets when to delete an instance that has stopped.
    else => Standing(.Off, f"it is {status.lower()}, and its disk still costs something")
  }
}

pure wire_of(item: Map[Any]) -> Any {
  let wires = aws_xml.list_at(item, "networkInterfaces")
  if wires.is_empty() { null } else { wires[0] }
}

proc machine(place: Place, item: Map[Any]) -> compute.Machine {
  let {stage, why} = standing(aws_xml.text_at(item, "status"))
  let open = aws_xml.list_at(wire_of(item), "ipv6AccessConfigs")
  compute.Machine(
    provider: NAME, region: region_of(place), id: aws_xml.text_at(item, "name"), lease: aws_xml.text_at(item, f"labels/{LEASE}"), stage:, why:,
    address: if open.is_empty() { "" } else { aws_xml.text_at(open[0], "externalIpv6") },
    until: if stage in [compute.Starting, compute.Running] { moment(aws_xml.text_at(item, "scheduling/terminationTime")) } else { null },
    offer: aws_xml.text_at(item, "machineType").split("/")[-1], spot: aws_xml.text_at(item, "scheduling/provisioningModel") == "SPOT",
    launched: moment(aws_xml.text_at(item, "creationTimestamp")) ?? 0,
  )
}

# What an instance has that could cost more than was agreed.
proc amiss(item: Map[Any], order: compute.Order) -> Str {
  let wrong = [
    {is: moment(aws_xml.text_at(item, "scheduling/terminationTime")) != order.until, why: "Google would not end it on time"},
    {is: aws_xml.text_at(item, "scheduling/instanceTerminationAction") != "DELETE", why: "Google would only stop it at its end"},
    {is: order.offer.spot != (aws_xml.text_at(item, "scheduling/provisioningModel") == "SPOT"), why: "it is not of the kind that was asked for"},
    {is: !order.ipv4 and !aws_xml.list_at(wire_of(item), "accessConfigs").is_empty(), why: "it has an IPv4 address that nobody asked for"},
  ]
  let found = [one.why for one in wrong if one.is]
  if found.is_empty() { "" } else { found[0] }
}

proc drop(place: Place, url: Str) -> Result[Unit, Error] {
  let reply = place.call("DELETE", url, null)?
  return Ok() when reply.status in [200, 404]
  Err(cloud.CloudError.Unfinished(f"deleting {url.split("/")[-1]}: {cloud.reason(reply)}"))
}

# Ask for an instance and wait for it. An error of compute.LaunchError means that there is none.
proc ask(place: Place, order: compute.Order, at: Str) -> Result[Unit, Error] {
  let body = wanted(place, order)?
  let reply = place.call("POST", f"{zone_of(place)}/instances?requestId={request_id(body)?}", body)?
  # Another try made it meanwhile.
  return Ok() when reply.status == 409
  return Err(cloud.CloudError.Unfinished(cloud.reason(reply))) when is_open(reply.status)
  return Err(compute.LaunchError.Refused(cloud.reason(reply))) when reply.status != 200
  let failed = settled(place, reply.body)?
  return Ok() when failed.is_empty()
  let why = [f"{one.code} {one.message}".trim() for one in failed].join("; ")
  if look(place, at)? != null { return Err(cloud.CloudError.Unfinished(why)) }
  Err(if true in [one.code in FULL for one in failed] { compute.LaunchError.Full(why) } else { compute.LaunchError.Refused(why) })
}

## Get a machine. Google is told its end with the same request, so there is never one without.
export proc launch(place: Place, order: compute.Order, now: Int) -> Result[compute.Machine, Error] {
  let wrong = mistaken(place, order, now)
  return Err(compute.LaunchError.Refused(wrong)) when wrong != ""
  let at = instance_at(place, instance_name(order.lease))
  var item = look(place, at)?
  if item == null {
    let image = look(place, f"https://compute.googleapis.com/compute/v1/projects/{place.project}/global/images/{order.image}")?
    let fits = image != null and aws_xml.text_at(image, "status") in ["READY", ""] and aws_xml.text_at(image, "architecture") == ARCHITECTURES.get(order.offer.arch)?
    return Err(compute.LaunchError.Refused(f"there is no finished image {order.image} for {order.offer.arch}")) unless fits
    ask(place, order, at)?
    item = look(place, at)?
  }
  guard let found = item else { return Err(compute.LaunchError.Refused(f"the machine of the lease {order.lease} has ended")) }
  if aws_xml.text_at(found, f"labels/{LEASE}") != order.lease { return Err(cloud.CloudError.Refused(f"there is an instance {instance_name(order.lease)} that was not made for this lease")) }
  let problem = amiss(found, order)
  if problem != "" {
    if let Err(failure) = drop(place, at) { return Err(cloud.CloudError.Unfinished(f"{order.lease}: {problem}, and it could not be deleted: {failure.message}")) }
    return Err(compute.LaunchError.Refused(f"the machine of {order.lease} was ended again: {problem}"))
  }
  Ok(machine(place, found))
}

# Everything of a kind that carries the label of a lease.
proc listed(place: Place, kind: Str) -> Result[List[Map[Any]], Error] {
  let base = f"{zone_of(place)}/{kind}?filter=labels.{LEASE}%3A%2A"
  var all: List[Map[Any]] = []
  var page = ""
  while true {
    let reply = place.call("GET", if page == "" { base } else { f"{base}&pageToken={page}" }, null)?
    if reply.status != 200 { return Err(cloud.CloudError.Unfinished(f"listing {kind}: {cloud.reason(reply)}")) }
    all += [cloud.object(item) for item in aws_xml.list_at(reply.body, "items")]
    page = aws_xml.text_at(reply.body, "nextPageToken")
    break when page == ""
  }
  Ok(all)
}

## The machines, also those that are switched off or being deleted. One that Google has taken back is deleted, and so not among them.
export proc machines(place: Place) -> Result[List[compute.Machine], Error] {
  Ok([machine(place, item) for item in listed(place, "instances")?])
}

## End a machine now, with its disk.
export proc end(place: Place, machine: compute.Machine) -> Result[Unit, Error] {
  drop(place, instance_at(place, machine.id))
}

## The disks of leases that no instance uses.
export proc leftovers(place: Place) -> Result[List[compute.Leftover], Error] {
  let region = region_of(place)
  let hourly = price_of(DISK, region)?.nanos ?? 0
  Ok([
    compute.Leftover(
      provider: NAME, region:, kind: "disk", id: aws_xml.text_at(item, "name"), lease: aws_xml.text_at(item, f"labels/{LEASE}"),
      hourly: hourly * (aws_xml.text_at(item, "sizeGb").parse_int() ?? 0), since: moment(aws_xml.text_at(item, "creationTimestamp")) ?? 0,
    )
    for item in listed(place, "disks")? if aws_xml.list_at(item, "users").is_empty()
  ])
}

## Remove one of those.
export proc remove(place: Place, leftover: compute.Leftover) -> Result[Unit, Error] {
  drop(place, f"{zone_of(place)}/disks/{leftover.id}")
}
