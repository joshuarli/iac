##! A pretended AWS over the same effect that real requests go through. It keeps everything in the directory that IAC_FAKE_AWS names, checks each request's
##! signature and parameters against AWS's own service models, and fails as `faults` there says. Its clock moves when someone waits, and with each request.

use aws_api
use aws_sign
use aws_xml
use google_login

## The variable naming the pretended AWS's directory.
export const VARIABLE = "IAC_FAKE_AWS"
## The account that it is.
export const ACCOUNT = "123456789012"
## Its only region that is not forbidden.
export const REGION = "us-east-2"
## The key that lasts.
export const LASTING = aws_sign.Keys(id: "AKIALASTING", secret: "lasting/secret", token: "")
## The key that the role gets.
export const SHORT = aws_sign.Keys(id: "ASIASHORT", secret: "short/secret", token: "short/token==")
## The owner's key, which is the only one that IAM listens to.
export const OWNER = aws_sign.Keys(id: "ASIAOWNER", secret: "owner/secret", token: "owner/token")
## Where it begins: 2027-01-01.
export const START = 1798761600000

## What goes wrong with the next request for `action`, or for any if it is `*`, once `after` of them went through. `how` is `lost` if it is done but the answer does not come,
## `unsent` if it does not arrive, or a code and a status such as `RequestLimitExceeded 503`.
export type Fault = {action: Str, after: Int, how: Str}

## Something that was made. `shown` is as AWS shows it.
export type Made = {kind: Str, at: Int, shown: Map[Any]}

## A user or a role of IAM. `policies` are documents by name, `more` are attached policies and groups, and `keys` say when each was made.
export type Identity = {at: Int, trust: Str, policies: Map[Str], more: List[Str], keys: Map[Int]}

## Everything it knows. `identities` are IAM's, by `user/` or `role/` and the name. `lag` is how many milliseconds pass until a new resource is listed, `full` what has no capacity, as a type and a zone with a blank
## between them, and `orphans` whether disks outlive their instance. `asked` has every request that was understood, as its service and action,
## `forms` the last one of each action, and `wrong` those that AWS would not understand.
export type Known = {
  clock: Int, next: Int, lag: Int, plan: Map[Any], spot_denied: Bool, orphans: Bool, full: List[Str], unsold: List[Str], spot_prices: Map[Str], quotas: Map[Int],
  roles: List[Str], faults: List[Fault], made: Map[Made], tokens: Map[Str], schedules: Map[Map[Any]], identities: Map[Identity], asked: List[Str], forms: Map[Map[Str]], wrong: List[Str],
}

# One request as it was understood.
type Asked = {key: Str, service: Str, action: Str, region: Str, form: Map[Str], body: Bytes}
# What comes back, and what is known then. A `code` is an error.
type Outcome = {known: Known, status: Int, code: Str, message: Str, body: Any}

type Rule = {http: Str, required: List[Str], params: Map[Str]}
type Rules = {source: Str, requests: Map[Rule]}
type Types = {source: Str, types: List[Map[Any]]}
type Products = {source: Str, products: List[Map[Any]]}

const DONE: Map[Str] = {return: "true"}
const ZONES = ["us-east-2a", "us-east-2b", "us-east-2c"]
const BLOCK = 524288
const SCP = "You are not authorized to perform this operation. User: arn:aws:sts::123456789012:assumed-role/iac-compute/iac is not authorized to perform: ec2:X on resource: * with an explicit deny in a service control policy: arn:aws:organizations::aws:policy/o-1/service_control_policy/p-1. Encoded authorization failure message: 5sn3iN"
const NUMBERED = rx"[.][0-9]+(?=[.]|$)"
const TARGETS: Map[Str] = {ServiceQuotasV20190624: "servicequotas", AWSPriceListService: "pricing", AWSFreeTierService: "freetier"}
# What the filters of EC2 look at.
const LOOKS: Map[Str] = {
  "vpc-id": "vpcId", "availability-zone": "availabilityZone", status: "status", state: "state", "instance-state-name": "instanceState/name", name: "name",
  "zone-type": "zoneType", "instance-type": "instanceType", "processor-info.supported-architecture": "processorInfo/supportedArchitectures",
  "vcpu-info.default-vcpus": "vCpuInfo/defaultVCpus", location: "location",
}

# What EC2 can list: the kind, what the list is called, how the IDs are given and called, and the error if there is none.
type Listing = {kind: Str, set: Str, field: Str, id: Str, missing: Str}
const LISTINGS: Map[Listing] = {
  DescribeVpcs: Listing(kind: "vpc", set: "vpcSet", field: "VpcId", id: "vpcId", missing: "InvalidVpcID.NotFound"),
  DescribeSubnets: Listing(kind: "subnet", set: "subnetSet", field: "SubnetId", id: "subnetId", missing: "InvalidSubnetID.NotFound"),
  DescribeInternetGateways: Listing(kind: "internet-gateway", set: "internetGatewaySet", field: "InternetGatewayId", id: "internetGatewayId", missing: "InvalidInternetGatewayID.NotFound"),
  DescribeRouteTables: Listing(kind: "route-table", set: "routeTableSet", field: "RouteTableId", id: "routeTableId", missing: "InvalidRouteTableID.NotFound"),
  DescribeSecurityGroups: Listing(kind: "security-group", set: "securityGroupInfo", field: "GroupId", id: "groupId", missing: "InvalidGroup.NotFound"),
  DescribeVolumes: Listing(kind: "volume", set: "volumeSet", field: "VolumeId", id: "volumeId", missing: "InvalidVolume.NotFound"),
  DescribeNetworkInterfaces: Listing(kind: "network-interface", set: "networkInterfaceSet", field: "NetworkInterfaceId", id: "networkInterfaceId", missing: "InvalidNetworkInterfaceID.NotFound"),
  DescribeAddresses: Listing(kind: "address", set: "addressesSet", field: "AllocationId", id: "allocationId", missing: "InvalidAllocationID.NotFound"),
  DescribeSnapshots: Listing(kind: "snapshot", set: "snapshotSet", field: "SnapshotId", id: "snapshotId", missing: "InvalidSnapshot.NotFound"),
  DescribeImages: Listing(kind: "image", set: "imagesSet", field: "ImageId", id: "imageId", missing: "InvalidAMIID.NotFound"),
  DescribeSpotInstanceRequests: Listing(kind: "spot-instances-request", set: "spotInstanceRequestSet", field: "SpotInstanceRequestId", id: "spotInstanceRequestId", missing: "InvalidSpotInstanceRequestID.NotFound"),
}
# What can be deleted, by the action that does it.
const DELETIONS: Map[Str] = {
  DeleteVolume: "DescribeVolumes", DeleteNetworkInterface: "DescribeNetworkInterfaces", ReleaseAddress: "DescribeAddresses", DeleteSnapshot: "DescribeSnapshots",
  DeregisterImage: "DescribeImages",
}

proc directory() -> Path {
  fp"{env.get(VARIABLE) ?? ""}"
}

## Everything it knows now.
export proc memory() [env, fs, error] -> Result[Known, Error] {
  json.decode((directory() / "known.json").read_text()?)?.require()
}

## Replace what it knows, as time or someone else would.
export proc know(next: Known) [env, fs, error] -> Result[Unit, Error] {
  # Whoever is stopped in the middle of this leaves what was known before.
  let partial = directory() / "known.partial"
  partial.write(json.encode(next)?)
  partial.rename(to: directory() / "known.json", overwrite: true)
}

## What AWS says of an account with the free plan.
export pure free_plan() -> Map[Any] {
  {accountPlanType: "FREE", accountPlanStatus: "ACTIVE", accountPlanRemainingCredits: {amount: 99.5, unit: "USD"}, accountPlanExpirationDate: "2027-06-26T00:00:00Z"}
}

## A new account in a directory, with the paid plan, room for 16 vCPUs on demand and 32 of Spot, and no network yet.
export proc begin(place: Path) [env, fs, error] -> Result[Unit, Error] {
  let each = {[f"{kind} {zone}"]: "0.301200" for kind in ["c8a.4xlarge", "c7i.4xlarge", "c8g.4xlarge", "c6id.4xlarge", "g5.4xlarge"] for zone in ZONES}
  let fresh = Known(
    clock: START, next: 1, lag: 0, plan: {accountPlanType: "PAID", accountPlanStatus: "ACTIVE"},
    spot_denied: false, orphans: false, full: [], unsold: [], spot_prices: each, quotas: {"L-34B43A08": 32, "L-1216C47A": 16}, roles: ["iac-compute", "iac-compute-end"],
    faults: [], made: {}, tokens: {}, schedules: {}, identities: {}, asked: [], forms: {}, wrong: [],
  )
  (place / "known.json").write(json.encode(fresh)?)
}

pure ok(known: Known, body: Any) -> Outcome {
  Outcome(known:, status: 200, code: "", message: "", body:)
}

pure no(known: Known, code: Str, message = "It is so.", status = 400) -> Outcome {
  Outcome(known:, status:, code:, message:, body: null)
}

pure escaped(text: Str) -> Str {
  text.replace("&", with: "&amp;").replace("<", with: "&lt;").replace(">", with: "&gt;").replace("\"", with: "&quot;")
}

pure xml(value: Any) -> Str {
  match value {
    text is Str => escaped(text)
    items is List[Any] => [f"<item>{xml(item)}</item>" for item in items].join("")
    fields is Map[Any] => [f"<{name}>{xml(inner)}</{name}>" for {key: name, value: inner} in fields].join("")
    else => json.encode(value) ?? ""
  }
}

# The values of a list in a form, such as `InstanceId.1`.
pure several(form: Map[Str], name: Str) -> List[Str] {
  [form.get(f"{name}.{index}") ?? "" for index in range(1, 300) if f"{name}.{index}" in form]
}

pure tags_in(form: Map[Str], kind: Str) -> List[Any] {
  for index in range(1, 6) {
    let at = f"TagSpecification.{index}"
    if (form.get(f"{at}.ResourceType") ?? "") == kind {
      return [{key: form.get(f"{at}.Tag.{number}.Key") ?? "", value: form.get(f"{at}.Tag.{number}.Value") ?? ""} for number in range(1, 20) if f"{at}.Tag.{number}.Key" in form]
    }
  }
  []
}

pure visible(known: Known, item: Made) -> Bool {
  item.at + known.lag <= known.clock
}

pure values_at(item: Any, path: Str) -> List[Any] {
  let found = aws_xml.at(item, path)
  if found is List[Any] { aws_xml.list_at(item, path) } else { [found] }
}

pure fits(item: Any, form: Map[Str]) -> Bool {
  for index in range(1, 10) {
    let name = form.get(f"Filter.{index}.Name") ?? ""
    return true when name == ""
    let wanted: List[Any] = [value for value in several(form, f"Filter.{index}.Value")]
    let have = if name == "tag-key" { [aws_xml.at(tag, "key") for tag in aws_xml.list_at(item, "tagSet")] } else if name.starts_with("tag:") {
      [aws_xml.at(tag, "value") for tag in aws_xml.list_at(item, "tagSet") if aws_xml.text_at(tag, "key") == name.byte_slice(4)]
    } else {
      values_at(item, if name == "state" and "zoneState" in (json.encode(item) ?? "") { "zoneState" } else { LOOKS.get(name) ?? "nothing" })
    }
    return false unless true in [value in wanted for value in have]
  }
  true
}

# A list as AWS gives it: in parts of two, if the request can take parts.
pure paged(known: Known, set: Str, items: List[Any], form: Map[Str]) -> Outcome {
  let start = (form.get("NextToken") ?? "part-0").replace("part-", with: "").parse_int() ?? 0
  return ok(known, {[set]: items}) unless "MaxResults" in form
  let some = items[start..if start + 2 < items.len() { start + 2 } else { items.len() }]
  let body: Map[Any] = {[set]: some}
  ok(known, if start + 2 < items.len() { body.set("nextToken", f"part-{start + 2}") } else { body })
}

pure described(known: Known, listing: Listing, form: Map[Str]) -> Outcome {
  let ids = several(form, listing.field)
  for id in ids {
    let there = if let Ok(item) = known.made.get(id) { visible(known, item) } else { false }
    return no(known, listing.missing, f"The ID '{id}' does not exist") unless there
  }
  let found: List[Any] = [item.shown for item in known.made.values() if item.kind == listing.kind and visible(known, item) and (ids.is_empty() or aws_xml.text_at(item.shown, listing.id) in ids) and fits(item.shown, form)]
  paged(known, listing.set, found, form)
}

proc stamp(at: Int) -> Str {
  time.format_ms(at, "%Y-%m-%dT%H:%M:%S.000Z", utc: true) ?? ""
}

# With something new in it.
pure added(known: Known, kind: Str, id: Str, shown: Map[Any]) -> Known {
  {...known, next: known.next + 1, made: known.made.set(id, Made(kind:, at: known.clock, shown:))}
}

pure changed(known: Known, id: Str, fields: Map[Any]) -> Known {
  guard let item = known.made.get(id) else { return known }
  {...known, made: known.made.set(id, {...item, shown: {...item.shown, ...fields}})}
}

# An instance has the same number as its disk and its interface.
pure new_id(known: Known, prefix: Str) -> Str {
  f"{prefix}-{100000 + known.next}"
}

pure instance_type(types: List[Map[Any]], name: Str) -> Map[Any] {
  for item in types { return item when aws_xml.text_at(item, "instanceType") == name }
  {}
}

pure vcpus_used(known: Known, spot: Bool) -> Int {
  var used = 0
  for item in known.made.values() {
    if item.kind == "instance" and aws_xml.text_at(item.shown, "instanceState/name") in ["pending", "running"] and aws_xml.text_at(item.shown, "instanceLifecycle") == "spot" == spot {
      used += aws_xml.number_at(item.shown, "cpuOptions/coreCount") * aws_xml.number_at(item.shown, "cpuOptions/threadsPerCore")
    }
  }
  used
}

# https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-idempotency.html
proc run_instances(known: Known, form: Map[Str], types: List[Map[Any]]) -> Outcome {
  let token = form.get("ClientToken") ?? ""
  let print_of = hash.sha256(bytes.from_text(json.encode(form) ?? "")).hex()
  let before = (known.tokens.get(token) ?? "").split(" ")
  if before.len() == 2 {
    return no(known, "IdempotentParameterMismatch", "The request uses the same client token as a previous, but non-identical request.") when before[0] != print_of
    let shown = known.made.get(before[1])?.shown ?? {}
    return no(known, "IdempotentInstanceTerminated", "The instance is terminated.") when aws_xml.text_at(shown, "instanceState/name") in ["", "shutting-down", "terminated"]
    return ok(known, {reservationId: "r-1", instancesSet: [shown]})
  }
  let spot = (form.get("InstanceMarketOptions.MarketType") ?? "") == "spot"
  return no(known, "UnauthorizedOperation", SCP, 403) when spot and known.spot_denied
  let subnet = known.made.get(form.get("NetworkInterface.1.SubnetId") ?? "")?.shown ?? {}
  return no(known, "InvalidSubnetID.NotFound", "The subnet ID does not exist") when subnet.is_empty()
  return no(known, "InvalidGroup.NotFound", "The security group does not exist") unless (form.get("NetworkInterface.1.SecurityGroupId.1") ?? "") in known.made
  let zone = aws_xml.text_at(subnet, "availabilityZone")
  let kind = form.get("InstanceType") ?? ""
  let type_info = instance_type(types, kind)
  return no(known, "InvalidParameterValue", f"Invalid value '{kind}' for InstanceType.") when type_info.is_empty()
  let barred = aws_xml.text_at(known.plan, "accountPlanType") == "FREE" and !aws_xml.flag_at(type_info, "freeTierEligible")
  return no(known, "InvalidParameterCombination", "The specified instance type is not eligible for Free Tier.") when barred
  return no(known, "Unsupported", f"Your requested instance type ({kind}) is not supported in your requested Availability Zone ({zone}).") when f"{kind} {zone}" in known.unsold
  let vcpus = aws_xml.number_at(type_info, "vCpuInfo/defaultVCpus")
  let quota = known.quotas.get(if spot { "L-34B43A08" } else { "L-1216C47A" }) ?? 0
  return no(known, if spot { "MaxSpotInstanceCountExceeded" } else { "VcpuLimitExceeded" }, "You have requested more vCPU capacity than your current limit allows.") when vcpus_used(known, spot) + vcpus > quota
  let most = form.get("InstanceMarketOptions.SpotOptions.MaxPrice") ?? ""
  return no(known, "SpotMaxPriceTooLow", "Your Spot request price is lower than the minimum required Spot request fulfillment price.") when spot and most < (known.spot_prices.get(f"{kind} {zone}") ?? "9")
  return no(known, "InsufficientInstanceCapacity", f"We currently do not have sufficient {kind} capacity in the Availability Zone you requested ({zone}).", 500) when f"{kind} {zone}" in known.full
  let id = new_id(known, "i")
  let volume = new_id(known, "vol")
  let interface = new_id(known, "eni")
  let address = aws_xml.text_at(aws_xml.list_at(subnet, "ipv6CidrBlockAssociationSet")[0], "ipv6CidrBlock").replace("::/64", with: f"::{known.next}")
  var shown: Map[Any] = {
    instanceId: id, imageId: form.get("ImageId") ?? "", instanceState: {code: 0, name: "pending"}, instanceType: kind, launchTime: stamp(known.clock), clientToken: token,
    placement: {availabilityZone: zone, tenancy: "default"}, subnetId: aws_xml.text_at(subnet, "subnetId"), vpcId: aws_xml.text_at(subnet, "vpcId"),
    networkInterfaceSet: [{networkInterfaceId: interface, ipv6AddressesSet: [{ipv6Address: address}]}],
    cpuOptions: {coreCount: aws_xml.text_at(type_info, "vCpuInfo/defaultCores"), threadsPerCore: aws_xml.text_at(type_info, "vCpuInfo/defaultThreadsPerCore")},
    tagSet: tags_in(form, "instance"),
  }
  var next = known
  if spot {
    let request = new_id(known, "sir")
    shown = {...shown, instanceLifecycle: "spot", spotInstanceRequestId: request}
    next = added(next, "spot-instances-request", request, {spotInstanceRequestId: request, state: "active", instanceId: id, createTime: stamp(known.clock), tagSet: tags_in(form, "spot-instances-request")})
  }
  if (form.get("NetworkInterface.1.AssociatePublicIpAddress") ?? "") == "true" { shown = shown.set("ipAddress", "203.0.113.7") }
  next = added(next, "volume", volume, {volumeId: volume, size: form.get("BlockDeviceMapping.1.Ebs.VolumeSize") ?? "", status: "in-use", createTime: stamp(known.clock), tagSet: tags_in(form, "volume")})
  next = added(next, "network-interface", interface, {networkInterfaceId: interface, status: "in-use", tagSet: tags_in(form, "network-interface")})
  next = added(next, "instance", id, shown)
  ok({...next, tokens: known.tokens.set(token, f"{print_of} {id}")}, {reservationId: "r-1", instancesSet: [shown]})
}

pure is_over(shown: Map[Any]) -> Bool {
  aws_xml.text_at(shown, "instanceState/name") in ["shutting-down", "terminated"]
}

# Begin to end an instance.
pure ending(known: Known, id: Str, why: Str) -> Known {
  guard let item = known.made.get(id) else { return known }
  return known when is_over(item.shown)
  let request = aws_xml.text_at(item.shown, "spotInstanceRequestId")
  let next = {...known, made: known.made.set(id, {...item, at: item.at, shown: {...item.shown, instanceState: {code: 32, name: "shutting-down"}, stateReason: {code: why.split(":")[0], message: why}, over: f"{known.clock}"}})}
  changed(next, request, {state: "closed"})
}

# What time does: instances start and end, and schedules come due.
proc later(known: Known) -> Known {
  var next = known
  for {key: name, value: schedule} in known.schedules {
    let due = stamp(known.clock).byte_slice(0, length: 19) >= aws_xml.text_at(schedule, "ScheduleExpression").replace("at(", with: "").replace(")", with: "")
    if due {
      let input = json.decode(aws_xml.text_at(schedule, "Target/Input")) ?? null
      for id in aws_xml.list_at(input, "InstanceIds") { next = ending(next, id.require(Str) ?? "", "Client.UserInitiatedShutdown: User initiated shutdown") }
      next = {...next, schedules: next.schedules.remove(name)}
    }
  }
  for {key: id, value: item} in next.made {
    let state = aws_xml.text_at(item.shown, "instanceState/name")
    if item.kind == "instance" and state == "pending" and known.clock >= item.at + 10000 { next = changed(next, id, {instanceState: {code: 16, name: "running"}}) }
    if item.kind == "instance" and state == "shutting-down" and known.clock >= aws_xml.number_at(item.shown, "over") + 30000 {
      next = changed(next, id, {instanceState: {code: 48, name: "terminated"}, networkInterfaceSet: []})
      for part in [id.replace("i-", with: "vol-"), id.replace("i-", with: "eni-")] {
        if next.orphans { next = changed(next, part, {status: "available"}) } else { next = {...next, made: next.made.remove(part)} }
      }
    }
    if item.kind == "snapshot" and aws_xml.text_at(item.shown, "status") == "pending" and "sealed" in item.shown and known.clock >= aws_xml.number_at(item.shown, "sealed") + 20000 {
      next = changed(next, id, {status: "completed"})
    }
  }
  next
}

pure vpc_now(known: Known, item: Made) -> Map[Any] {
  let state = if known.clock >= item.at + 3000 { "associated" } else { "associating" }
  let number = aws_xml.text_at(item.shown, "vpcId").split("-")[1]
  {...item.shown, state: if known.clock >= item.at + 1000 { "available" } else { "pending" }, ipv6CidrBlockAssociationSet: [{associationId: f"a-{number}", ipv6CidrBlock: "2600:1f16:a1:b200::/56", ipv6CidrBlockState: {state: state}}]}
}

proc ec2(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let {form, action, ..} = asked
  let types = json.decode(p"tests/fixtures/aws/types.json".read_text()?)?.require(Types)?.types
  if action == "DescribeVpcs" {
    let fresh = {...known, made: {[id]: if item.kind == "vpc" { {...item, shown: vpc_now(known, item)} } else { item } for {key: id, value: item} in known.made}}
    return Ok({...described(fresh, LISTINGS.get(action)?, form), known: known})
  }
  if let Ok(listing) = LISTINGS.get(action) { return Ok(described(known, listing, form)) }
  if action in DELETIONS {
    let what = LISTINGS.get(DELETIONS.get(action)?)?
    let id = form.get(what.field) ?? ""
    guard let item = known.made.get(id) else { return Ok(no(known, what.missing, f"The ID '{id}' does not exist")) }
    let state = aws_xml.text_at(item.shown, "status")
    return Ok(no(known, "VolumeInUse", "It is in use")) when what.kind in ["volume", "network-interface"] and state != "available"
    var used = [aws_xml.text_at(disk, "ebs/snapshotId") for other in known.made.values() if other.kind == "image" for disk in aws_xml.list_at(other.shown, "blockDeviceMapping")]
    return Ok(no(known, "InvalidSnapshot.InUse", f"The snapshot {id} is currently in use by an image")) when what.kind == "snapshot" and id in used
    var made = known.made.remove(id)
    if (form.get("DeleteAssociatedSnapshots") ?? "") == "true" { for disk in aws_xml.list_at(item.shown, "blockDeviceMapping") { made = made.remove(aws_xml.text_at(disk, "ebs/snapshotId")) } }
    return Ok(ok({...known, made: made}, DONE))
  }
  let vpc = form.get("VpcId") ?? ""
  match action {
    "DescribeAvailabilityZones" => {
      let zones: List[Any] = [{zoneName: zone, zoneState: "available", zoneType: "availability-zone", regionName: REGION} for zone in ZONES] + [{zoneName: "us-east-2-xyz-1a", zoneState: "available", zoneType: "local-zone", regionName: REGION}]
      Ok(ok(known, {availabilityZoneInfo: [zone for zone in zones if fits(zone, form)]}))
    }
    "DescribeInstanceTypes" => Ok(paged(known, "instanceTypeSet", [item for item in types if fits(item, form)], form))
    "DescribeInstanceTypeOfferings" => {
      let sold: List[Any] = [{instanceType: aws_xml.text_at(item, "instanceType"), locationType: "availability-zone", location: zone} for item in types for zone in ZONES if f"{aws_xml.text_at(item, "instanceType")} {zone}" not in known.unsold]
      Ok(paged(known, "instanceTypeOfferingSet", [item for item in sold if fits(item, form)], form))
    }
    "DescribeSpotPriceHistory" => {
      let wanted = several(form, "InstanceType")
      let found: List[Any] = collect {
        for {key, value} in known.spot_prices {
          let parts = key.split(" ")
          if parts[0] in wanted {
            let entry: Map[Any] = {instanceType: parts[0], availabilityZone: parts[1], productDescription: "Linux/UNIX", spotPrice: value, timestamp: stamp(known.clock - 60000)}
            yield entry
            yield entry.set("spotPrice", "0.000100").set("timestamp", stamp(known.clock - 7200000))
          }
        }
      }
      Ok(paged(known, "spotPriceHistorySet", found, form))
    }
    "DescribeInstances" => {
      let found: List[Any] = [{reservationId: "r-1", instancesSet: [item.shown.remove("over")]} for item in known.made.values() if item.kind == "instance" and visible(known, item) and fits(item.shown, form)]
      Ok(paged(known, "reservationSet", found, form))
    }
    "CreateVpc" => {
      let id = new_id(known, "vpc")
      let shown: Map[Any] = {vpcId: id, state: "pending", cidrBlock: form.get("CidrBlock")?, tagSet: tags_in(form, "vpc")}
      Ok(ok(added(known, "vpc", id, shown), {vpc: shown}))
    }
    "CreateInternetGateway" => {
      let id = new_id(known, "igw")
      let shown: Map[Any] = {internetGatewayId: id, attachmentSet: [], tagSet: tags_in(form, "internet-gateway")}
      Ok(ok(added(known, "internet-gateway", id, shown), {internetGateway: shown}))
    }
    "AttachInternetGateway" => Ok(ok(changed(known, form.get("InternetGatewayId")?, {attachmentSet: [{vpcId: vpc, state: "available"}]}), DONE))
    "CreateRouteTable" => {
      let id = new_id(known, "rtb")
      let shown: Map[Any] = {routeTableId: id, vpcId: vpc, routeSet: [{destinationCidrBlock: "10.77.0.0/16", gatewayId: "local"}], associationSet: [], tagSet: tags_in(form, "route-table")}
      Ok(ok(added(known, "route-table", id, shown), {routeTable: shown}))
    }
    "CreateRoute" => {
      let id = form.get("RouteTableId")?
      let routes = aws_xml.list_at(known.made.get(id)?.shown, "routeSet")
      let ipv6 = form.get("DestinationIpv6CidrBlock") ?? ""
      let route: Map[Any] = if ipv6 == "" { {destinationCidrBlock: form.get("DestinationCidrBlock")?, gatewayId: form.get("GatewayId")?} } else { {destinationIpv6CidrBlock: ipv6, gatewayId: form.get("GatewayId")?} }
      let there = [aws_xml.at(old, "destinationIpv6CidrBlock") for old in routes] + [aws_xml.at(old, "destinationCidrBlock") for old in routes]
      if (if ipv6 == "" { form.get("DestinationCidrBlock")? } else { ipv6 }) in there { return Ok(no(known, "RouteAlreadyExists")) }
      Ok(ok(changed(known, id, {routeSet: [@routes, route]}), DONE))
    }
    "AssociateRouteTable" => {
      let id = form.get("RouteTableId")?
      let old = aws_xml.list_at(known.made.get(id)?.shown, "associationSet")
      Ok(ok(changed(known, id, {associationSet: [@old, {routeTableId: id, subnetId: form.get("SubnetId")?, main: false}]}), {associationId: "rtbassoc-1"}))
    }
    "CreateSecurityGroup" => {
      for item in known.made.values() { if item.kind == "security-group" and aws_xml.text_at(item.shown, "vpcId") == vpc { return Ok(no(known, "InvalidGroup.Duplicate")) } }
      let id = new_id(known, "sg")
      # Whether AWS adds the rule for IPv6 by itself is not relied on.
      let shown: Map[Any] = {groupId: id, groupName: form.get("GroupName")?, vpcId: vpc, ipPermissions: [], ipPermissionsEgress: [{ipProtocol: "-1", ipRanges: [{cidrIp: "0.0.0.0/0"}], ipv6Ranges: []}], tagSet: tags_in(form, "security-group")}
      Ok(ok(added(known, "security-group", id, shown), {groupId: id}))
    }
    "AuthorizeSecurityGroupEgress" => {
      let id = form.get("GroupId")?
      let rule: Map[Any] = {ipProtocol: form.get("IpPermissions.1.IpProtocol")?, ipv6Ranges: [{cidrIpv6: form.get("IpPermissions.1.Ipv6Ranges.1.CidrIpv6")?}]}
      Ok(ok(changed(known, id, {ipPermissionsEgress: [@aws_xml.list_at(known.made.get(id)?.shown, "ipPermissionsEgress"), rule]}), DONE))
    }
    "CreateSubnet" => {
      let ipv6 = form.get("Ipv6CidrBlock")?
      return Ok(no(known, "InvalidSubnet.Range")) unless ipv6.starts_with("2600:1f16:a1:b20") and ipv6.ends_with("::/64")
      for item in known.made.values() { if item.kind == "subnet" and aws_xml.text_at(item.shown, "cidrBlock") == form.get("CidrBlock")? { return Ok(no(known, "InvalidSubnet.Conflict")) } }
      let id = new_id(known, "subnet")
      let shown: Map[Any] = {subnetId: id, vpcId: vpc, state: "available", availabilityZone: form.get("AvailabilityZone")?, cidrBlock: form.get("CidrBlock")?, ipv6CidrBlockAssociationSet: [{ipv6CidrBlock: ipv6}], tagSet: tags_in(form, "subnet")}
      Ok(ok(added(known, "subnet", id, shown), {subnet: shown}))
    }
    "RunInstances" => Ok(run_instances(known, form, types))
    "TerminateInstances" => {
      let id = form.get("InstanceId.1")?
      let missing = Ok(no(known, "InvalidInstanceID.NotFound", f"The instance ID '{id}' does not exist"))
      guard let item = known.made.get(id) else { return missing }
      return missing when !visible(known, item) or (is_over(item.shown) and known.clock > aws_xml.number_at(item.shown, "over") + 3600000)
      let next = ending(known, id, "Client.UserInitiatedShutdown: User initiated shutdown")
      Ok(ok(next, {instancesSet: [{instanceId: id, currentState: aws_xml.at(next.made.get(id)?.shown, "instanceState"), previousState: aws_xml.at(item.shown, "instanceState")}]}))
    }
    "CancelSpotInstanceRequests" => {
      let id = form.get("SpotInstanceRequestId.1")?
      return Ok(no(known, "InvalidSpotInstanceRequestID.NotFound")) unless id in known.made
      Ok(ok(changed(known, id, {state: "cancelled"}), {spotInstanceRequestSet: [{spotInstanceRequestId: id, state: "cancelled"}]}))
    }
    "RegisterImage" => {
      let name = form.get("Name")?
      let snapshot = form.get("BlockDeviceMapping.1.Ebs.SnapshotId")?
      for item in known.made.values() { if item.kind == "image" and aws_xml.text_at(item.shown, "name") == name { return Ok(no(known, "InvalidAMIName.Duplicate", f"AMI name {name} is already in use")) } }
      guard let source = known.made.get(snapshot) else { return Ok(no(known, "InvalidSnapshot.NotFound")) }
      return Ok(no(known, "IncorrectState", "The snapshot is not completed")) when aws_xml.text_at(source.shown, "status") != "completed"
      let id = new_id(known, "ami")
      let shown: Map[Any] = {
        imageId: id, name: name, imageState: "available", architecture: form.get("Architecture")?, bootMode: form.get("BootMode")?, enaSupport: form.get("EnaSupport")?, imdsSupport: form.get("ImdsSupport")?,
        rootDeviceName: form.get("RootDeviceName")?, creationDate: stamp(known.clock), blockDeviceMapping: [{deviceName: form.get("BlockDeviceMapping.1.DeviceName")?, ebs: {snapshotId: snapshot, volumeSize: aws_xml.at(source.shown, "volumeSize")}}],
        tagSet: tags_in(form, "image"),
      }
      Ok(ok(added(known, "image", id.replace("ami-1", with: "ami-1"), shown), {imageId: id}))
    }
    else => fail f"the pretended AWS has no {action}"
  }
}

pure tree(form: Map[Str], prefix: Str) -> Map[Any] {
  var out: Map[Any] = {}
  for {key, value} in form {
    if key.starts_with(prefix) {
      let rest = key.byte_slice(prefix.byte_len())
      let first = rest.split(".")[0]
      if first == rest { out[rest] = value } else { out[first] = tree(form, f"{prefix}{first}.") }
    }
  }
  out
}

proc scheduler(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let form = asked.form
  let name = form.get("/Name") ?? ""
  let there = name in known.schedules
  # The published description does not require it. AWS does, as was seen on 2026-12-26.
  if asked.action in ["CreateSchedule", "UpdateSchedule"] and (form.get("ClientToken") ?? "") == "" {
    return Ok(no(known, "ValidationException", "ClientToken cannot be empty."))
  }
  match asked.action {
    "CreateSchedule" | "UpdateSchedule" => {
      let making = asked.action == "CreateSchedule"
      return Ok(no(known, "ConflictException", f"Schedule {name} already exists.", 409)) when making and there
      return Ok(no(known, "ResourceNotFoundException", f"Schedule {name} does not exist.", 404)) unless making or there
      let role = (form.get("Target.RoleArn")?).split("/")[-1]
      return Ok(no(known, "ValidationException", "The execution role you provide must allow AWS EventBridge Scheduler to assume the role.")) unless role in known.roles
      Ok(ok({...known, schedules: known.schedules.set(name, tree(form, "").remove("/Name").set("Name", name))}, {ScheduleArn: f"arn:aws:scheduler:{REGION}:{ACCOUNT}:schedule/default/{name}"}))
    }
    "ListSchedules" => {
      let prefix = form.get("?NamePrefix") ?? ""
      let found: List[Any] = [{Name: one, State: aws_xml.at(schedule, "State")} for {key: one, value: schedule} in known.schedules if one.starts_with(prefix)]
      let part = paged(known, "Schedules", found, {MaxResults: form.get("?MaxResults") ?? "", NextToken: form.get("?NextToken") ?? "part-0"})
      Ok({...part, body: {Schedules: aws_xml.list_at(part.body, "Schedules"), NextToken: aws_xml.at(part.body, "nextToken")}})
    }
    else => {
      return Ok(no(known, "ResourceNotFoundException", f"Schedule {name} does not exist.", 404)) unless there
      return Ok(ok(known, known.schedules.get(name)?)) when asked.action == "GetSchedule"
      Ok(ok({...known, schedules: known.schedules.remove(name)}, {}))
    }
  }
}

proc ebs(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let form = asked.form
  if asked.action == "StartSnapshot" {
    let token = f"ebs {form.get("ClientToken") ?? ""}"
    let old = known.tokens.get(token) ?? ""
    return Ok(ok(known, {SnapshotId: old, BlockSize: BLOCK, Status: "pending"})) when old != ""
    let id = new_id(known, "snap")
    let tags: List[Any] = [{key: form.get(f"Tags.{index}.Key")?, value: form.get(f"Tags.{index}.Value")?} for index in range(1, 10) if f"Tags.{index}.Key" in form]
    let shown: Map[Any] = {snapshotId: id, status: "pending", volumeSize: form.get("VolumeSize")?, startTime: stamp(known.clock), tagSet: tags}
    return Ok(ok({...added(known, "snapshot", id, shown), tokens: known.tokens.set(token, id)}, {SnapshotId: id, BlockSize: BLOCK, Status: "pending"}))
  }
  let id = form.get("/snapshotId")?
  guard let item = known.made.get(id) else { return Ok(no(known, "ResourceNotFoundException", "The snapshot does not exist", 404)) }
  return Ok(no(known, "ValidationException", "The snapshot is not pending")) when aws_xml.text_at(item.shown, "status") != "pending" or "sealed" in item.shown
  let blocks = directory() / id
  blocks.mkdir()
  if asked.action == "PutSnapshotBlock" {
    let sum = hash.sha256(asked.body).base64()
    return Ok(no(known, "ValidationException", "The checksum or the length is wrong")) when sum != form.get("@x-amz-Checksum")? or asked.body.len() != BLOCK or form.get("@x-amz-Data-Length")? != f"{BLOCK}"
    let index = form.get("/blockIndex")?
    return Ok(no(known, "ValidationException", "The block is behind the end")) when index as Int >= aws_xml.number_at(item.shown, "volumeSize") * 2048
    (blocks / index).write(asked.body)
    return Ok(ok(known, {Checksum: sum}))
  }
  let have = [1 for _ in fs.files(blocks)].len()
  return Ok(no(known, "ValidationException", f"{have} blocks were written")) when form.get("@x-amz-ChangedBlocksCount")? != f"{have}"
  Ok({...ok(changed(known, id, {sealed: f"{known.clock}"}), {Status: "pending"}), status: 202})
}

proc prices(known: Known, form: Map[Str]) -> Result[Outcome, Error] {
  let all = json.decode(p"tests/fixtures/aws/prices.json".read_text()?)?.require(Products)?.products
  let found: List[Any] = [json.encode(product)? for product in all if aws_xml.text_at(product, "serviceCode") == form.get("ServiceCode")? and sold_as(product, form)]
  let part = paged(known, "PriceList", found, form)
  Ok({...part, body: {PriceList: aws_xml.list_at(part.body, "PriceList"), NextToken: aws_xml.at(part.body, "nextToken")}})
}

pure sold_as(product: Any, form: Map[Str]) -> Bool {
  for index in range(1, 20) {
    let field = form.get(f"Filters.{index}.Field") ?? ""
    return true when field == ""
    let have = if field == "productFamily" { aws_xml.text_at(product, "product/productFamily") } else { aws_xml.text_at(product, f"product/attributes/{field}") }
    return false when have != (form.get(f"Filters.{index}.Value") ?? "")
  }
  true
}

# What IAM answers with. It escapes the documents.
pure policy(text: Str) -> Str {
  google_login.encoded({"": text}).byte_slice(1)
}

proc iam(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let {form, action, ..} = asked
  return Ok(no(known, "AccessDenied", "It is not authorized to perform this", 403)) when asked.key != OWNER.id
  let kind = if "UserName" in form { "user" } else { "role" }
  let name = if action == "CreateServiceLinkedRole" { "AWSServiceRoleForEC2Spot" } else { form.get(if kind == "user" { "UserName" } else { "RoleName" })? }
  let id = f"{kind}/{name}"
  if action.starts_with("Create") and action != "CreateAccessKey" {
    return Ok(no(known, if name.starts_with("AWS") { "InvalidInput" } else { "EntityAlreadyExists" }, f"{id} exists", 409)) when id in known.identities
    let trust = form.get("AssumeRolePolicyDocument") ?? ""
    if ":user/" in trust {
      # A user that was made a moment ago is not known everywhere.
      let user = trust.split(":user/")[1].split("\"")[0]
      let ready = if let Ok(one) = known.identities.get(f"user/{user}") { one.at + 5000 <= known.clock } else { false }
      return Ok(no(known, "MalformedPolicyDocument", "Invalid principal in policy")) unless ready
    }
    let fresh = Identity(at: known.clock, trust:, policies: {}, more: [], keys: {})
    return Ok(ok({...known, identities: known.identities.set(id, fresh), roles: if kind == "role" { [@known.roles, name] } else { known.roles }}, {}))
  }
  guard let there = known.identities.get(id) else { return Ok(no(known, "NoSuchEntity", f"{id} cannot be found.", 404)) }
  let named = form.get("PolicyName") ?? ""
  let text = form.get("PolicyDocument") ?? ""
  match action {
    "GetUser" => Ok(ok(known, {GetUserResult: {User: {UserName: name}}}))
    "GetRole" => Ok(ok(known, {GetRoleResult: {Role: {RoleName: name, AssumeRolePolicyDocument: policy(there.trust)}}}))
    "PutUserPolicy" | "PutRolePolicy" => Ok(ok({...known, identities: known.identities.set(id, {...there, policies: there.policies.set(named, text)})}, {}))
    "UpdateAssumeRolePolicy" => Ok(ok({...known, identities: known.identities.set(id, {...there, trust: text})}, {}))
    "GetUserPolicy" | "GetRolePolicy" => {
      return Ok(no(known, "NoSuchEntity", f"{named} cannot be found.", 404)) unless named in there.policies
      Ok(ok(known, {[f"{action}Result"]: {PolicyName: named, PolicyDocument: policy(there.policies.get(named)?)}}))
    }
    "ListUserPolicies" | "ListRolePolicies" => Ok(ok(known, {[f"{action}Result"]: {PolicyNames: there.policies.keys(), IsTruncated: false}}))
    "ListAttachedUserPolicies" | "ListAttachedRolePolicies" => Ok(ok(known, {[f"{action}Result"]: {AttachedPolicies: [{PolicyName: one} for one in there.more if !one.starts_with("group ")], IsTruncated: false}}))
    "ListGroupsForUser" => Ok(ok(known, {ListGroupsForUserResult: {Groups: [{GroupName: one} for one in there.more if one.starts_with("group ")], IsTruncated: false}}))
    "ListAccessKeys" => Ok(ok(known, {ListAccessKeysResult: {AccessKeyMetadata: [{AccessKeyId: one, Status: "Active"} for one in there.keys.keys()], IsTruncated: false}}))
    "CreateAccessKey" => {
      return Ok(no(known, "LimitExceeded", "Cannot exceed quota for AccessKeysPerUser: 2", 409)) when there.keys.len() == 2
      # The first is the one that lasts here. The secret of another is never of use.
      let key = if LASTING.id in there.keys { "AKIAOTHER" } else { LASTING.id }
      Ok(ok({...known, identities: known.identities.set(id, {...there, keys: there.keys.set(key, known.clock)})}, {CreateAccessKeyResult: {AccessKey: {UserName: name, AccessKeyId: key, SecretAccessKey: LASTING.secret, Status: "Active"}}}))
    }
    "DeleteAccessKey" => Ok(ok({...known, identities: known.identities.set(id, {...there, keys: there.keys.remove(form.get("AccessKeyId")?)})}, {}))
    else => fail f"the pretended AWS has no {action}"
  }
}

proc answered(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let global = asked.service in ["pricing", "freetier", "iam"]
  let denied = asked.region != REGION and !global
  return Ok(no(known, if asked.service == "ec2" { "UnauthorizedOperation" } else { "AccessDeniedException" }, SCP, 403)) when denied
  match asked.service {
    "ec2" => ec2(known, asked)
    "ebs" => ebs(known, asked)
    "scheduler" => scheduler(known, asked)
    "pricing" => prices(known, asked.form)
    "iam" => iam(known, asked)
    "freetier" => Ok(ok(known, known.plan.set("accountId", ACCOUNT)))
    "servicequotas" => {
      let code = asked.form.get("QuotaCode")?
      let name = if code == "L-34B43A08" { "All Standard (A, C, D, H, I, M, R, T, Z) Spot Instance Requests" } else { "Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances" }
      Ok(ok(known, {Quota: {QuotaCode: code, QuotaName: name, Value: json.decode(f"{known.quotas.get(code) ?? 0}.0")?}}))
    }
    "sts" => {
      return Ok(ok(known, {GetCallerIdentityResult: {Account: ACCOUNT, Arn: f"arn:aws:iam::{ACCOUNT}:user/iac-compute"}})) when asked.action == "GetCallerIdentity"
      # A key that was made a moment ago is not known everywhere either.
      if let Ok(user) = known.identities.get("user/iac-compute") {
        return Ok(no(known, "InvalidClientTokenId", "The security token included in the request is invalid.", 403)) unless (user.keys.get(asked.key) ?? known.clock) + 8000 <= known.clock
      }
      let role = (asked.form.get("RoleArn")?).split("/")[-1]
      return Ok(no(known, "AccessDenied", "It may not assume the role", 403)) unless role in known.roles
      Ok(ok(known, {AssumeRoleResult: {Credentials: {AccessKeyId: SHORT.id, SecretAccessKey: SHORT.secret, SessionToken: SHORT.token, Expiration: stamp(known.clock + 3600000)}}}))
    }
    else => fail f"the pretended AWS has no {asked.service}"
  }
}

# How the parameters of a request break the service's own model of it, or an empty text.
pure broken(rule: Rule, form: Map[Str]) -> Str {
  for name in rule.required { return f"{name} is missing" unless true in [key == name or key.starts_with(f"{name}.") for key in form.keys()] }
  for {key: name, value} in form {
    let kind = rule.params.get(NUMBERED.replace(name, with: ".N")) ?? ""
    let right = match kind {
      "" => false
      "string" | "blob" | "timestamp" => true
      "integer" | "long" => value.parse_int() is Ok(_)
      "boolean" => value in ["true", "false"]
      else => value in kind.split("|")
    }
    if !right { return f"{name}={value} is not {if kind == "" { "a parameter" } else { kind }}" }
  }
  ""
}

pure flat(prefix: Str, value: Any) -> Map[Str] {
  let dot = if prefix == "" { "" } else { "." }
  match value {
    text is Str => {[prefix]: text}
    fields is Map[Any] => {[key]: inner for {key: name, value: held} in fields for {key, value: inner} in flat(f"{prefix}{dot}{name}", held)}
    items is List[Any] => {[key]: inner for index in range(items.len()) for {key, value: inner} in flat(f"{prefix}{dot}{index + 1}", items[index])}
    else => {[prefix]: json.encode(value) ?? ""}
  }
}

pure pairs(query: Str, mark: Str) -> Map[Str] {
  {[f"{mark}{pair.split("=")[0]}"]: pair.split("=")[1].percent_decode() ?? "" for pair in query.split("&") if "=" in pair}
}

# The action of a request that is a method and a path, with what the path says.
pure routed(rules: Rules, service: Str, method: Str, path: Str) -> Map[Str] {
  for {key: name, value: rule} in rules.requests {
    if name.starts_with(f"{service}:") and rule.http.split(" ")[0] == method {
      let wanted = rule.http.split(" ")[1].split("/")
      let have = path.split("/")
      if wanted.len() == have.len() and false not in [wanted[index] == have[index] or wanted[index].starts_with("{") for index in range(have.len())] {
        return {action: name.split(":")[1], ...{[f"/{wanted[index].byte_slice(1, length: wanted[index].byte_len() - 2)}"]: have[index] for index in range(have.len()) if wanted[index].starts_with("{")}}
      }
    }
  }
  {}
}

proc understood(rules: Rules, method: Str, url: Str, headers: Map[Str], body: Bytes) -> Result[Asked, Error] {
  let address = url.split("?")[0].replace("https://", with: "")
  let host = address.split("/")[0]
  let path = address.byte_slice(host.byte_len())
  let query = if "?" in url { url.split("?")[1] } else { "" }
  let scope = (headers.get("authorization")?).split("Credential=")[1].split(",")[0].split("/")
  let keys = if scope[0] == LASTING.id { LASTING } else if scope[0] == OWNER.id { OWNER } else { SHORT }
  let plain = {[name]: value for {key: name, value} in headers if name not in ["authorization", "x-amz-date", "x-amz-security-token"]}
  let signed = aws_sign.signed(aws_sign.Request(method:, host:, path:, query: pairs(query, ""), headers: plain, body:), keys, scope[2], scope[3], headers.get("x-amz-date")?)?
  fail "the signature is wrong" when signed.get("authorization")? != headers.get("authorization")? or (headers.get("x-amz-security-token") ?? "") != keys.token
  let text = body.utf8() ?? ""
  let service = scope[3]
  if service in ["ec2", "sts", "iam"] {
    let form = pairs(text, "")
    return Ok(Asked(key: keys.id, service:, action: form.get("Action")?, region: scope[2], form: form.remove("Action").remove("Version"), body:))
  }
  let target = (headers.get("x-amz-target") ?? "").split(".")
  if target.len() == 2 { return Ok(Asked(key: keys.id, service: TARGETS.get(target[0])?, action: target[1], region: scope[2], form: flat("", json.decode(text)?), body:)) }
  let route = routed(rules, service, method, path)
  let action = route.get("action")?
  let inner: Map[Str] = if action == "PutSnapshotBlock" or text == "" { {} } else { flat("", json.decode(text)?) }
  let named = {[name]: headers.get(name.byte_slice(1).lower()) ?? "" for name in rules.requests.get(f"{service}:{action}")?.params.keys() if name.starts_with("@") and name.byte_slice(1).lower() in headers}
  Ok(Asked(key: keys.id, service:, action:, region: scope[2], form: {...inner, ...pairs(query, "?"), ...route.remove("action"), ...named}, body:))
}

pure encoded(asked: Asked, outcome: Outcome) -> aws_api.Reply {
  let text = if asked.service in ["ec2", "sts", "iam"] {
    if outcome.code == "" { f"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<{asked.action}Response xmlns=\"http://ec2.amazonaws.com/doc/2016-11-15/\"><requestId>r</requestId>{xml(outcome.body)}</{asked.action}Response>" } else if asked.service == "ec2" {
      f"<Response><Errors><Error><Code>{outcome.code}</Code><Message>{escaped(outcome.message)}</Message></Error></Errors><RequestID>r</RequestID></Response>"
    } else {
      f"<ErrorResponse><Error><Type>Sender</Type><Code>{outcome.code}</Code><Message>{escaped(outcome.message)}</Message></Error><RequestId>r</RequestId></ErrorResponse>"
    }
  } else {
    json.encode(if outcome.code == "" { outcome.body } else { {message: outcome.message} }) ?? ""
  }
  aws_api.Reply(outcome.status, outcome.code, bytes.from_text(text))
}

# Take the first fault that is meant for this action, and count down the ones that come later.
pure struck(known: Known, action: Str) -> List[Any] {
  var how = ""
  let left = collect {
    for fault in known.faults {
      let meant = fault.action in [action, "*"]
      if meant and how == "" and fault.after == 0 { how = fault.how } else if meant and fault.after > 0 { yield {...fault, after: fault.after - 1} } else { yield fault }
    }
  }
  [how, {...known, faults: left}]
}

## Answer one request, as aws_api.Send.
export proc send(method: Str, url: Str, headers: List[aws_api.Header], body: Bytes) [env, fs, net, time, error] -> Result[aws_api.Reply, Error] {
  let held = fs.lock(directory() / "lock")?
  defer { fs.unlock(held) }
  let before = memory()?
  let rules = json.decode(p"tests/fixtures/aws/requests.json".read_text()?)?.require(Rules)?
  guard let asked = understood(rules, method, url, {[header.name]: header.value for header in headers}, body) else { |failure|
    know({...before, wrong: [@before.wrong, f"{method} {url}: {failure.message}"]})
    fail failure.message
  }
  let name = f"{asked.service}:{asked.action}"
  let mistake = if name in rules.requests { broken(rules.requests.get(name)?, asked.form) } else { "there is no such request" }
  let now = later({...before, clock: before.clock + 50, asked: [@before.asked, name], forms: before.forms.set(asked.action, asked.form), wrong: if mistake == "" { before.wrong } else { [@before.wrong, f"{name}: {mistake}"] }})
  let strike = struck(now, asked.action)
  let how = strike[0].require(Str)?
  let next = strike[1].require(Known)?
  if how == "unsent" {
    know(next)
    fail "the connection was refused"
  }
  if how != "" and how != "lost" {
    know(next)
    return Ok(encoded(asked, no(next, how.split(" ")[0], "It was made to fail.", how.split(" ")[1] as Int)))
  }
  let outcome = answered(next, asked)?
  know(outcome.known)
  fail "the connection was closed" when how == "lost"
  Ok(encoded(asked, outcome))
}

## Let time pass, as aws_api.Pause.
export proc pause(ms: Int) [env, fs, net, time, error] -> Result[Unit, Error] {
  let held = fs.lock(directory() / "lock")?
  defer { fs.unlock(held) }
  let now = memory()?
  know(later({...now, clock: now.clock + ms}))
}

## Its clock, as aws_api.Clock.
export proc clock() [env, fs, net, time, error] -> Result[Int, Error] {
  Ok(memory()?.clock)
}

## The world with this AWS in it.
export pure world() -> aws_api.World {
  aws_api.World(send:, pause:, now: clock)
}

## What the role may use there.
export const ACCESS = aws_api.Access(SHORT, ACCOUNT, [REGION], true)

## AWS takes a Spot instance back.
export proc interrupt(id: Str) [env, fs, error] -> Result[Unit, Error] {
  know(ending(memory()?, id, "Server.SpotInstanceTermination: Instance terminated by a Spot interruption"))
}
