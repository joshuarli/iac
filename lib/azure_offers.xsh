##! What Azure sells now that could do for a wish, and what cannot be had and why.

use aws_prices
use aws_xml
use azure_api
use azure_prices
use compute

## The name of this provider.
export const NAME = "azure"
const GIB = 1000000000
const ARCHITECTURES: Map[Str] = {x86_64: "x64", aarch64: "Arm64"}
# A free account has no Spot: https://learn.microsoft.com/en-us/azure/virtual-machines/spot-vms#limitations
const FREE = "FreeTrial"
# The B family may use its processors only for a part of the time: https://learn.microsoft.com/en-us/azure/virtual-machines/b-series-cpu-credit-model/b-series-cpu-credit-model
const BURSTABLE = rx"^Standard_B[0-9]"

# A size, with all that speaks against it for a wish. `family` is what its quota is called.
type Kind = {
  name: Str, family: Str, arch: Str, vcpus: Int, cores: Int?, shared: Bool, memory_mib: Int, local_disk_gib: Int, problems: List[Str],
}

## What Azure calls an architecture.
export pure architecture(arch: Str) -> Result[Str, azure_api.AzureError] {
  guard let name = ARCHITECTURES.get(arch) else { fail .Invalid(f"not an architecture that Azure has: {arch}") }
  Ok(name)
}

# What speaks against everything in a subscription: https://learn.microsoft.com/en-us/rest/api/resources/subscriptions/get
pure hindrances(subscription: Any, spot: Bool) -> List[Str] {
  let state = aws_xml.text_at(subscription, "state")
  let quota = aws_xml.text_at(subscription, "subscriptionPolicies/quotaId")
  let wrong = [
    {is: state != "Enabled", why: f"Azure says that the subscription is {if state == "" { "in no state" } else { state }}"},
    {is: spot and quota.starts_with(FREE), why: "a free account may not start Spot machines"},
  ]
  [one.why for one in wrong if one.is]
}

pure capabilities(item: Any) -> Map[Str] {
  {[aws_xml.text_at(one, "name")]: aws_xml.text_at(one, "value") for one in aws_xml.list_at(item, "capabilities")}
}

pure number(can: Map[Str], name: Str) -> Int {
  (can.get(name) ?? "").parse_int() ?? 0
}

pure has(can: Map[Str], name: Str) -> Bool {
  (can.get(name) ?? "").lower() == "true"
}

pure restricted(item: Any) -> List[Str] {
  [
    f"Azure does not offer it to this subscription here: {aws_xml.text_at(one, "reasonCode")}"
    for one in aws_xml.list_at(item, "restrictions")
    if aws_xml.text_at(one, "type") == "Location"
  ]
}

# https://learn.microsoft.com/en-us/rest/api/compute/resource-skus/list
pure kind_of(item: Any, want: compute.Want) -> Kind {
  let name = aws_xml.text_at(item, "name")
  let can = capabilities(item)
  let arch = match can.get("CpuArchitectureType") ?? "" {
    "x64" => "x86_64"
    "Arm64" => "aarch64"
    else => ""
  }
  let available = number(can, "vCPUsAvailable")
  let vcpus = if available > 0 { available } else { number(can, "vCPUs") }
  let threads = number(can, "vCPUsPerCore")
  let memory_mib = (aws_prices.nanos(can.get("MemoryGB") ?? "") ?? 0) * 1024 / GIB
  let nvme = number(can, "NvmeDiskSizeInMiB")
  let shared = BURSTABLE.matches(name)
  let wrong = [
    {is: arch != want.arch, why: f"its processor is not {want.arch}"},
    {is: vcpus < want.vcpus, why: f"it has {vcpus} vCPUs"},
    {is: memory_mib < want.memory_mib, why: f"it has {memory_mib} MiB of memory"},
    {is: shared and !want.shared, why: "it shares its processor with others"},
    {is: want.spot and !has(can, "LowPriorityCapable"), why: "it is not sold as Spot"},
    {is: "V2" not in (can.get("HyperVGenerations") ?? "").split(","), why: "it does not start with UEFI"},
    {is: !has(can, "PremiumIO"), why: "it takes no Premium disk"},
    {is: !has(can, "AcceleratedNetworkingEnabled"), why: "it has no accelerated networking"},
    {is: "ConfidentialComputingType" in can, why: "it is made for confidential machines"},
  ]
  Kind(
    name:, family: aws_xml.text_at(item, "family"), arch:, vcpus:, cores: if threads > 0 { vcpus / threads } else { null }, shared:, memory_mib:,
    local_disk_gib: (if nvme > 0 { nvme } else { number(can, "MaxResourceVolumeMB") }) / 1024, problems: [@restricted(item), @[one.why for one in wrong if one.is]],
  )
}

# The sizes that a wish names, whatever they are, or else those that fit it and do not have more than twice the vCPUs.
proc kinds(place: azure_api.Place, region: Str, want: compute.Want) -> Result[List[Kind], Error] {
  let path = f"/subscriptions/{place.access.subscription}/providers/Microsoft.Compute/skus"
  let items = azure_api.pages(place, f"reading the sizes in {region}", path, query: {"$filter": f"location eq '{region}'"})?
  let found = [kind_of(item, want) for item in items if aws_xml.text_at(item, "resourceType") == "virtualMachines"]
  return Ok([kind for kind in found if kind.name in want.machines]) unless want.machines.is_empty()
  Ok([
    kind
    for kind in found
    if kind.arch == want.arch and kind.vcpus >= want.vcpus and kind.vcpus <= 2 * want.vcpus and kind.memory_mib >= want.memory_mib and (want.shared or !kind.shared)
  ])
}

# How many vCPUs may be used, and are, of all in a region or of one family. The names are in small letters, because Azure is not consistent about them.
type Room = {limit: Int, used: Int}

proc rooms(place: azure_api.Place, region: Str) -> Result[Map[Room], Error] {
  let path = f"/subscriptions/{place.access.subscription}/providers/Microsoft.Compute/locations/{region}/usages"
  Ok({
    [aws_xml.text_at(item, "name/value").lower()]: Room(limit: azure_api.number_at(item, "limit"), used: azure_api.number_at(item, "currentValue"))
    for item in azure_api.pages(place, f"reading the quotas in {region}", path)?
  })
}

# Spot machines have a quota of their own, and no part in those of the region and the family: https://learn.microsoft.com/en-us/azure/quotas/spot-quota
pure crowded(kind: Kind, spaces: Map[Room], spot: Bool) -> List[Str] {
  let quotas = if spot {
    [{name: "lowprioritycores", called: "the quota for Spot in this region"}]
  } else {
    [{name: "cores", called: "the quota of this region"}, {name: kind.family.lower(), called: f"the quota of the family {kind.family}"}]
  }
  collect {
    for {name, called} in quotas {
      guard let space = spaces.get(name) else {
        yield f"Azure does not name {called}"
        continue
      }
      let left = if space.used > space.limit { 0 } else { space.limit - space.used }
      yield f"{called} leaves {left} of {space.limit} vCPUs" when kind.vcpus > left
    }
  }
}

# The most that a Spot machine may come to cost: a quarter more than now, or what the wish allows if that is less. Azure takes five decimals:
# https://learn.microsoft.com/en-us/azure/virtual-machines/spot-vms#pricing
pure ceiling(price: Int, other: Int, want: compute.Want) -> Int {
  return price unless want.spot
  let more = price + price / 4
  let allowed = want.most_hourly - other
  (if want.most_hourly > 0 and allowed >= price and allowed < more { allowed } else { more }) / 10000 * 10000
}

# What one region has. `account` is what speaks against everything.
proc in_region(place: azure_api.Place, region: Str, want: compute.Want, account: List[Str], read: Int) -> Result[List[compute.Offer], Error] {
  let found = kinds(place, region, want)?
  return Ok([]) when found.is_empty()
  let spaces = rooms(place, region)?
  let prices = azure_prices.machines(place.world, region, [kind.name for kind in found], want.spot)?
  let disk = azure_prices.disk(place.world, region, .Premium, want.disk_gib)?
  let address = if want.ipv4 { azure_prices.address(place.world, region)? } else { 0 }
  let other = (disk ?? 0) + (address ?? 0)
  Ok(collect {
    for kind in found |> sort-by .name {
      let price = prices.get(kind.name) ?? 0
      let most = ceiling(price, other, want)
      let wrong = [
        {is: price == 0, why: "Azure names no price for it"},
        {is: disk == null or address == null, why: "Azure names no price for its disk or address"},
        {is: want.most_hourly > 0 and most + other > want.most_hourly, why: "it can cost more than is allowed"},
      ]
      # Azure chooses the zone, which finds room more often than a chosen one.
      yield compute.Offer(
        provider: NAME, region:, zone: region, machine: kind.name, arch: kind.arch, vcpus: kind.vcpus, cores: kind.cores, processor: "", shared: kind.shared,
        memory_mib: kind.memory_mib, local_disk_gib: kind.local_disk_gib, spot: want.spot, machine_hourly: price, most_hourly: most, other_hourly: other, read:,
        rejected: [@account, @kind.problems, @crowded(kind, spaces, want.spot), @[one.why for one in wrong if one.is]],
      )
    }
  })
}

## Every size that a wish names or that fits it, also what cannot be had. Regions that are not used here are left out.
export proc offers(place: azure_api.Place, want: compute.Want) -> Result[List[compute.Offer], Error] {
  let regions = [region for region in place.access.regions if want.regions.is_empty() or region in want.regions]
  return Ok([]) when regions.is_empty()
  let account = hindrances(azure_api.read(place, "reading the subscription", f"/subscriptions/{place.access.subscription}")?, want.spot)
  let read = place.world.now()? / 1000
  Ok(collect {
    for region in regions { yield @in_region(place, region, want, account, read)? }
  })
}
