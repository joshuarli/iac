##! Instances of EC2 from their start to their end, each for one lease, which is their name and the token that keeps a repeated request from making another.

use aws_api
use aws_network
use aws_offers
use aws_schedule
use aws_xml
use compute

## The tag with the lease that something was made for.
export const LEASE = "iac-lease"
const CAMPAIGN = "iac-campaign"
const NAME = rx"^[a-z0-9][a-z0-9-]{0,49}$"
const IMAGE = rx"^ami-[0-9a-f]+$"
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/user-data.html
const LARGEST_BOOT = 16384
# A schedule is kept to the minute, and has to be made before it is due.
const SOONEST = 180
# How long EC2 may not know an instance that it has made.
const NEW = 600

# What AWS says when it has none to give, or not within the quota: https://docs.aws.amazon.com/ec2/latest/devguide/errors-overview.html
const FULL = [
  "InsufficientInstanceCapacity", "InsufficientHostCapacity", "InsufficientReservedInstanceCapacity", "InsufficientCapacity", "InsufficientFreeAddressesInSubnet",
  "UnfulfillableCapacity", "Unsupported", "MaxSpotInstanceCountExceeded", "VcpuLimitExceeded", "InstanceLimitExceeded",
]
const DEAR = ["SpotMaxPriceTooLow"]

pure stage(state: Str) -> compute.Stage {
  match state {
    "pending" => .Starting
    "running" => .Running
    "shutting-down" => .Ending
    "terminated" => .Gone
    else => .Off
  }
}

proc machine(place: aws_api.Place, item: Any, ends: Int?) -> compute.Machine {
  let state = aws_xml.text_at(item, "instanceState/name")
  let interfaces = aws_xml.list_at(item, "networkInterfaceSet")
  let ipv6 = [aws_xml.text_at(entry, "ipv6Address") for interface in interfaces for entry in aws_xml.list_at(interface, "ipv6AddressesSet")]
  compute.Machine(
    provider: aws_offers.NAME, region: place.region, id: aws_xml.text_at(item, "instanceId"), lease: aws_xml.tag_at(item, LEASE), stage: stage(state),
    why: if state in ["pending", "running"] { "" } else { aws_xml.text_at(item, "stateReason/message") },
    address: if ipv6.is_empty() { aws_xml.text_at(item, "ipAddress") } else { ipv6[0] }, until: ends, offer: aws_xml.text_at(item, "instanceType"),
    spot: aws_xml.text_at(item, "instanceLifecycle") == "spot", launched: aws_xml.seconds_at(item, "launchTime"),
  )
}

pure ending(state: Str) -> Bool {
  state in ["shutting-down", "terminated"]
}

# What a refusal means for whoever wants a machine. If an earlier try may have made one, or another request with this token has, nobody knows.
pure judged(failure: Error) -> Error {
  match failure {
    aws_api.AwsError.Refused {message, code, doubt} => {
      return failure when doubt or code == "IdempotentParameterMismatch"
      return compute.LaunchError.Dear(message) when code in DEAR
      if code in FULL { compute.LaunchError.Full(message) } else { compute.LaunchError.Refused(message) }
    }
    aws_api.AwsError.Unsure => failure
    else => compute.LaunchError.Refused(failure.message)
  }
}

pure mistaken(access: aws_api.Access, order: compute.Order, now: Int) -> Str {
  let wrong = [
    {is: !order.offer.rejected.is_empty(), why: f"the offer was rejected: {order.offer.rejected.join("; ")}"},
    {is: order.offer.region not in access.regions, why: f"{order.offer.region} is not one of the regions that are used"},
    {is: !NAME.matches(order.lease), why: f"not a name for a lease: {order.lease}"},
    {is: order.offer.spot and !access.spot, why: "this account may not start Spot instances; see docs/aws.md"},
    {is: order.until < now + SOONEST, why: "it would end before it has started"},
    {is: order.boot.len() > LARGEST_BOOT, why: f"what it reads when it starts is larger than {LARGEST_BOOT} bytes"},
    {is: order.disk_gib < 1, why: "it needs a disk"},
  ]
  let found = [one.why for one in wrong if one.is]
  if found.is_empty() { "" } else { found[0] }
}

# The image, by its ID or by the name that it has in every region.
proc image(place: aws_api.Place, order: compute.Order) -> Result[Any, Error] {
  let which: Map[Any] = if IMAGE.matches(order.image) { {ImageId: [order.image]} } else { {Owner: ["self"], Filter: [{Name: "name", Value: [order.image]}]} }
  let found = aws_xml.list_at(aws_api.ec2(place, "DescribeImages", which)?, "imagesSet")
  return Err(aws_api.AwsError.Invalid(f"there is no image {order.image} in {place.region}")) when found.is_empty()
  let wrong = [
    {is: aws_xml.text_at(found[0], "imageState") != "available", why: "is not ready"},
    {is: aws_xml.text_at(found[0], "architecture") != aws_offers.architecture(order.offer.arch)?, why: f"is not for {order.offer.arch}"},
  ]
  for one in wrong { return Err(aws_api.AwsError.Invalid(f"the image {order.image} {one.why}")) when one.is }
  Ok(found[0])
}

# Billionths of a dollar as AWS wants them, which are whole millionths here.
pure dollars(nanos: Int) -> Str {
  let rest = f"{nanos % 1000000000 / 1000 + 1000000}"
  f"{nanos / 1000000000}.{rest.byte_slice(1)}"
}

# https://docs.aws.amazon.com/AWSEC2/latest/APIReference/API_RunInstances.html
proc request(place: aws_api.Place, order: compute.Order) -> Result[Map[Any], Error] {
  let wrong = mistaken(place.access, order, place.world.now()? / 1000)
  return Err(aws_api.AwsError.Invalid(wrong)) when wrong != ""
  let from = image(place, order)?
  let network = aws_network.ready(place, order.offer.zone)?
  let kinds = ["instance", "volume", "network-interface", @if order.offer.spot { ["spot-instances-request"] } else { [] }]
  let interface: Map[Any] = {
    DeviceIndex: 0, SubnetId: network.subnet, SecurityGroupId: [network.group], Ipv6AddressCount: 1, AssociatePublicIpAddress: order.ipv4, DeleteOnTermination: true,
  }
  let fields: Map[Any] = {
    ClientToken: order.lease, MinCount: 1, MaxCount: 1, ImageId: aws_xml.text_at(from, "imageId"), InstanceType: order.offer.machine, UserData: order.boot.base64(),
    # The instance ends when it turns itself off: that is its own timer.
    InstanceInitiatedShutdownBehavior: "terminate",
    MetadataOptions: {HttpEndpoint: "enabled", HttpTokens: "required", HttpProtocolIpv6: "enabled", HttpPutResponseHopLimit: 1},
    BlockDeviceMapping: [{
      DeviceName: aws_xml.text_at(from, "rootDeviceName"), Ebs: {VolumeSize: order.disk_gib, VolumeType: "gp3", Encrypted: true, DeleteOnTermination: true},
    }],
    NetworkInterface: [interface],
    TagSpecification: [aws_network.tagged(kind, "lease", {[LEASE]: order.lease, [CAMPAIGN]: order.campaign, Name: order.lease}) for kind in kinds],
  }
  return Ok(fields) unless order.offer.spot
  let spot = {SpotInstanceType: "one-time", InstanceInterruptionBehavior: "terminate", MaxPrice: dollars(order.offer.most_hourly)}
  Ok(fields.set("InstanceMarketOptions", {MarketType: "spot", SpotOptions: spot}))
}

# End an instance, and return its state.
proc ended(place: aws_api.Place, id: Str, new: Bool) -> Result[Str, Error] {
  let asked: Map[Any] = {InstanceId: [id]}
  let answer = if new { aws_api.soon(place, "TerminateInstances", asked)? } else { aws_api.ec2(place, "TerminateInstances", asked)? }
  let found = aws_xml.list_at(answer, "instancesSet")
  if found.is_empty() { Ok("") } else { Ok(aws_xml.text_at(found[0], "currentState/name")) }
}

## Get an instance. AWS is asked to end it at the time of the order before anyone hears of it; if AWS cannot do that, the instance does not stay.
export proc launch(world: aws_api.World, access: aws_api.Access, order: compute.Order) -> Result[compute.Machine, Error] {
  let place = aws_api.Place(world:, access:, region: order.offer.region)
  # Nothing that costs money is asked for before this is whole.
  guard let fields = request(place, order) else { |failure| return Err(compute.LaunchError.Refused(failure.message)) }
  guard let answer = aws_api.soon(place, "RunInstances", fields) else { |failure| return Err(judged(failure)) }
  let item = aws_xml.list_at(answer, "instancesSet")
  return Err(aws_api.AwsError.Unsure(f"ec2 RunInstances for {order.lease}: AWS did it, but does not say what it made")) when item.is_empty()
  let id = aws_xml.text_at(item[0], "instanceId")
  # The same token gets the same instance, also after its end.
  return Err(compute.LaunchError.Refused(f"the machine {id} of the lease {order.lease} has ended")) when ending(aws_xml.text_at(item[0], "instanceState/name"))
  if let Err(cause) = aws_schedule.put(place, order.lease, id, order.until) {
    guard let _ = ended(place, id, true) else { |failure|
      return Err(aws_api.AwsError.Unsure(f"the machine {id} runs without an end at AWS: {cause.message}; and it could not be ended: {failure.message}"))
    }
    return Err(compute.LaunchError.Refused(f"the machine {id} was ended again, because AWS made no schedule for its end: {cause.message}"))
  }
  Ok(machine(place, item[0], order.until))
}

proc instances(place: aws_api.Place) -> Result[List[Any], Error] {
  let filters = [{Name: f"tag:{aws_network.TAG}", Value: ["lease"]}]
  let groups = aws_api.pages(place, "DescribeInstances", {Filter: filters, MaxResults: 1000}, "reservationSet")?
  Ok([item for reservation in groups for item in aws_xml.list_at(reservation, "instancesSet")])
}

## The machines of one region, also those that ended within the last hour, which EC2 still lists.
export proc machines(place: aws_api.Place) -> Result[List[compute.Machine], Error] {
  Ok(collect {
    for item in instances(place)? {
      let gone = ending(aws_xml.text_at(item, "instanceState/name"))
      let ends = if gone { null } else { aws_schedule.ending(place, aws_xml.tag_at(item, LEASE), aws_xml.text_at(item, "instanceId"))? }
      yield machine(place, item, ends)
    }
  })
}

proc whose(world: aws_api.World, access: aws_api.Access, region: Str) -> Result[aws_api.Place, Error] {
  return Err(aws_api.AwsError.Invalid(f"{region} is not one of the regions that are used")) unless region in access.regions
  Ok(aws_api.Place(world:, access:, region:))
}

## Let AWS end a machine at another time, in seconds since 1970.
export proc prolong(world: aws_api.World, access: aws_api.Access, machine: compute.Machine, ends: Int) -> Result[Unit, Error] {
  let place = whose(world, access, machine.region)?
  return Err(aws_api.AwsError.Invalid("a machine cannot be given an end that is past or in the next minutes")) when ends < world.now()? / 1000 + SOONEST
  aws_schedule.move(place, machine.lease, machine.id, ends)
}

## End a machine now, and only then forget when it was to end.
export proc end(world: aws_api.World, access: aws_api.Access, machine: compute.Machine) -> Result[Unit, Error] {
  let place = whose(world, access, machine.region)?
  let new = world.now()? / 1000 < machine.launched + NEW
  match ended(place, machine.id, new) {
    Ok(state) => return Err(aws_api.AwsError.Unsure(f"the machine {machine.id} was told to end, and is {state}")) unless ending(state)
    # EC2 forgets an instance an hour after its end.
    Err(failure) => return Err(failure) when new or aws_api.code_of(failure) != "InvalidInstanceID.NotFound"
  }
  aws_schedule.drop(place, machine.lease)
}
