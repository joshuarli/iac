##! What AWS sells now that could do for a wish, what cannot be had and why, and how much credit is left.

use aws_api
use aws_prices
use aws_xml
use compute

## The name of this provider.
export const NAME = "aws"
const GIB = 1073741824
# The number of vCPUs that a new account may use at once: https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-quotas.html
const SPOT_QUOTA = "L-34B43A08"
const ON_DEMAND_QUOTA = "L-1216C47A"
const FAMILIES = rx"Standard [(]([A-Z, ]+)[)]"
const FAMILY = rx"^[a-z]+"
const ARCHITECTURES: Map[Str] = {x86_64: "x86_64", aarch64: "arm64"}
const VALUES_AT_ONCE = 200

# A type of instance, with all that speaks against it wherever it is.
type Kind = {
  name: Str, arch: Str, vcpus: Int, cores: Int?, processor: Str, shared: Bool, memory_mib: Int, local_disk_gib: Int, problems: List[Str],
}
# How many more vCPUs may be used, and by instances of which families.
type Room = {families: List[Str], limit: Int, used: Int, name: Str}

## What EC2 calls an architecture.
export pure architecture(arch: Str) -> Result[Str, aws_api.AwsError] {
  guard let name = ARCHITECTURES.get(arch) else { fail .Invalid(f"not an architecture that AWS has: {arch}") }
  Ok(name)
}

pure filter(name: Str, values: List[Str]) -> Map[Any] {
  {Name: name, Value: values}
}

# A number of JSON without what is behind the point.
pure whole(value: Any) -> Int {
  (json.encode(value) ?? "").split(".")[0].parse_int() ?? 0
}

## The credit that is left, as AWS says it: https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/free-tier-plans.html
export proc credit(place: aws_api.Place) -> Result[compute.Credit, Error] {
  let answer = aws_api.read(place, .FreeTier, "GetAccountPlanState", {})?
  let plan = aws_xml.text_at(answer, "accountPlanType").lower()
  let state = aws_xml.text_at(answer, "accountPlanStatus").lower()
  let left = aws_xml.at(answer, "accountPlanRemainingCredits")
  let nanos = if aws_xml.text_at(left, "unit") == "USD" { aws_prices.nanos(json.encode(aws_xml.at(left, "amount"))?) ?? 0 } else { 0 }
  let expires = aws_xml.seconds_at(answer, "accountPlanExpirationDate")
  Ok(compute.Credit(
    provider: NAME, plan: if state in ["", "active"] { plan } else { f"{plan}, {state}" }, nanos:, expires: if expires == 0 { null } else { expires }, read: place.world.now()? / 1000,
  ))
}

pure kind_of(item: Any, want: compute.Want, wanted: Str, free: Bool) -> Kind {
  let name = aws_xml.text_at(item, "instanceType")
  let can = aws_xml.list_at(item, "processorInfo/supportedArchitectures")
  let arch = if "arm64" in can { "aarch64" } else if "x86_64" in can { "x86_64" } else { "" }
  let vcpus = aws_xml.number_at(item, "vCpuInfo/defaultVCpus")
  let cores = aws_xml.number_at(item, "vCpuInfo/defaultCores")
  let memory_mib = aws_xml.number_at(item, "memoryInfo/sizeInMiB")
  let clock = aws_xml.text_at(item, "processorInfo/sustainedClockSpeedInGhz")
  # AWS lets flex instances use the whole processor only most of the time, and says so in their name alone:
  # https://docs.aws.amazon.com/ec2/latest/instancetypes/co.html
  let shared = aws_xml.flag_at(item, "burstablePerformanceSupported") or "-flex." in name
  let market = if want.spot { "spot" } else { "on-demand" }
  let wrong = [
    {is: wanted not in can, why: f"its processor is not {want.arch}"},
    {is: vcpus < want.vcpus, why: f"it has {vcpus} vCPUs"},
    {is: memory_mib < want.memory_mib, why: f"it has {memory_mib} MiB of memory"},
    {is: shared and !want.shared, why: "it shares its processor with others"},
    {is: market not in aws_xml.list_at(item, "supportedUsageClasses"), why: f"it is not sold as {market}"},
    {is: aws_xml.text_at(item, "hypervisor") != "nitro" and !aws_xml.flag_at(item, "bareMetal"), why: "it is not on Nitro"},
    {is: !aws_xml.flag_at(item, "networkInfo/ipv6Supported"), why: "it has no IPv6"},
    {is: "uefi" not in aws_xml.list_at(item, "supportedBootModes"), why: "it does not start with UEFI"},
    {is: free and !aws_xml.flag_at(item, "freeTierEligible"), why: "the free plan does not start it; see docs/aws.md"},
  ]
  Kind(
    name:, arch:, vcpus:, cores: if cores == 0 { null } else { cores },
    processor: f"{aws_xml.text_at(item, "processorInfo/manufacturer")}{if clock == "" { "" } else { f" {clock} GHz" }}",
    shared:, memory_mib:, local_disk_gib: aws_xml.number_at(item, "instanceStorageInfo/totalSizeInGB") * 1000000000 / GIB, problems: [one.why for one in wrong if one.is],
  )
}

# The types that a wish names, whatever they are, or else those that fit it and do not have more than twice the vCPUs. `free` is whether the account
# has the free plan, with which RunInstances takes nothing but the types of the Free Tier.
proc kinds(place: aws_api.Place, want: compute.Want, free: Bool) -> Result[List[Kind], Error] {
  let wanted = architecture(want.arch)?
  let filters = if want.machines.is_empty() {
    let sizes = [f"{count}" for count in range(want.vcpus, want.vcpus + (if want.vcpus < VALUES_AT_ONCE { want.vcpus + 1 } else { VALUES_AT_ONCE }))]
    [filter("processor-info.supported-architecture", [wanted]), filter("vcpu-info.default-vcpus", sizes)]
  } else {
    [filter("instance-type", want.machines)]
  }
  let found = [kind_of(item, want, wanted, free) for item in aws_api.pages(place, "DescribeInstanceTypes", {Filter: filters, MaxResults: 100}, "instanceTypeSet")?]
  Ok([kind for kind in found if !want.machines.is_empty() or (kind.memory_mib >= want.memory_mib and (want.shared or !kind.shared))])
}

proc zones(place: aws_api.Place) -> Result[List[Str], Error] {
  let filters = [filter("zone-type", ["availability-zone"]), filter("state", ["available"])]
  Ok([aws_xml.text_at(item, "zoneName") for item in aws_xml.list_at(aws_api.ec2(place, "DescribeAvailabilityZones", {Filter: filters})?, "availabilityZoneInfo")] |> sort)
}

# Which types are sold in which zone, each as the type and the zone with a blank between them.
proc sold(place: aws_api.Place, names: List[Str]) -> Result[List[Str], Error] {
  Ok(collect {
    for some in (names |> batch(count: VALUES_AT_ONCE)) {
      let asked: Map[Any] = {LocationType: "availability-zone", Filter: [filter("instance-type", some)], MaxResults: 1000}
      for item in aws_api.pages(place, "DescribeInstanceTypeOfferings", asked, "instanceTypeOfferingSet")? {
        yield f"{aws_xml.text_at(item, "instanceType")} {aws_xml.text_at(item, "location")}"
      }
    }
  })
}

pure family(machine: Str) -> Str {
  let found = FAMILY.find(machine)
  if found.is_empty() { "" } else { found[0].text.upper() }
}

# The quota of the account and what all its instances use of it, also those that are not of this fleet.
proc room(place: aws_api.Place, spot: Bool) -> Result[Room, Error] {
  let code = if spot { SPOT_QUOTA } else { ON_DEMAND_QUOTA }
  let quota = aws_xml.at(aws_api.read(place, .Quotas, "GetServiceQuota", {ServiceCode: "ec2", QuotaCode: code})?, "Quota")
  let listed = FAMILIES.find(aws_xml.text_at(quota, "QuotaName"))
  let families = if listed.is_empty() { [] } else { [name.trim() for name in listed[0].text.replace("Standard (", with: "").replace(")", with: "").split(",")] }
  var used = 0
  for reservation in aws_api.pages(place, "DescribeInstances", {Filter: [filter("instance-state-name", ["pending", "running"])], MaxResults: 1000}, "reservationSet")? {
    for item in aws_xml.list_at(reservation, "instancesSet") {
      let is_spot = aws_xml.text_at(item, "instanceLifecycle") == "spot"
      if is_spot == spot and family(aws_xml.text_at(item, "instanceType")) in families {
        used += aws_xml.number_at(item, "cpuOptions/coreCount") * aws_xml.number_at(item, "cpuOptions/threadsPerCore")
      }
    }
  }
  Ok(Room(families:, limit: whole(aws_xml.at(quota, "Value")), used:, name: code))
}

pure crowded(kind: Kind, space: Room) -> Str {
  let name = family(kind.name)
  if name not in space.families { return f"the quota {space.name} does not cover the family {name}" }
  let left = space.limit - space.used
  if kind.vcpus > left { f"the quota {space.name} leaves {if left < 0 { 0 } else { left }} of {space.limit} vCPUs" } else { "" }
}

# The most that a Spot instance may come to cost: a quarter more than now, or what the wish allows if that is less. AWS takes six decimals.
pure ceiling(price: Int, other: Int, want: compute.Want) -> Int {
  return price unless want.spot
  let more = price + price / 4
  let allowed = want.most_hourly - other
  (if want.most_hourly > 0 and allowed >= price and allowed < more { allowed } else { more }) / 1000 * 1000
}

# What one region has. `account` is what speaks against everything.
proc in_region(place: aws_api.Place, want: compute.Want, account: List[Str], plan: compute.Credit) -> Result[List[compute.Offer], Error] {
  let found = kinds(place, want, plan.plan == "free")?
  return Ok([]) when found.is_empty()
  let names = [kind.name for kind in found]
  let there = sold(place, names)?
  let space = room(place, want.spot)?
  var prices: Map[Int] = {}
  if want.spot {
    prices = aws_prices.spot(place, names)?
  } else {
    for vcpus in [kind.vcpus for kind in found] |> sort |> unique-by { |count| count } {
      for {key, value} in aws_prices.on_demand(place, vcpus)? { prices[key] = value }
    }
  }
  let disk = aws_prices.disk(place)?
  let address = if want.ipv4 { aws_prices.address(place)? } else { 0 }
  let other = aws_prices.hourly(want.disk_gib, disk ?? 0) + (address ?? 0)
  let areas = zones(place)?
  Ok(collect {
    for kind in found |> sort-by .name {
      for zone in areas {
        let price = prices.get(if want.spot { f"{kind.name} {zone}" } else { kind.name }) ?? 0
        let most = ceiling(price, other, want)
        let full = crowded(kind, space)
        let wrong = [
          {is: f"{kind.name} {zone}" not in there, why: f"it is not sold in {zone}"},
          {is: full != "", why: full},
          {is: price == 0, why: "AWS names no price for it"},
          {is: disk == null or address == null, why: "AWS names no price for its disk or address"},
          {is: want.most_hourly > 0 and most + other > want.most_hourly, why: "it can cost more than is allowed"},
        ]
        yield compute.Offer(
          provider: NAME, region: place.region, zone:, machine: kind.name, arch: kind.arch, vcpus: kind.vcpus, cores: kind.cores, processor: kind.processor,
          shared: kind.shared, memory_mib: kind.memory_mib, local_disk_gib: kind.local_disk_gib, spot: want.spot, machine_hourly: price, most_hourly: most,
          other_hourly: other, read: plan.read, rejected: [@account, @kind.problems, @[one.why for one in wrong if one.is]],
        )
      }
    }
  })
}

## Every type in every zone that a wish names or that fits it, also what cannot be had. Regions that this account does not use are left out.
export proc offers(world: aws_api.World, access: aws_api.Access, want: compute.Want) -> Result[List[compute.Offer], Error] {
  let regions = [region for region in access.regions if want.regions.is_empty() or region in want.regions]
  return Ok([]) when regions.is_empty()
  let plan = credit(aws_api.Place(world:, access:, region: regions[0]))?
  let wrong = [
    {is: "," in plan.plan, why: f"the account's plan is {plan.plan}"},
    {is: want.spot and !access.spot, why: "this account may not start Spot instances; see docs/aws.md"},
  ]
  Ok(collect {
    for region in regions { yield @in_region(aws_api.Place(world:, access:, region:), want, [one.why for one in wrong if one.is], plan)? }
  })
}
