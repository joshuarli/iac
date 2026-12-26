##! Machines at Azure from their start to their end. Each has a resource group with everything that was made for its lease, so deleting that ends all of it.

use aws_xml
use azure_api
use azure_deploy
use azure_end
use azure_image
use azure_network
use azure_offers
use compute
use stamp

## The tag with the lease that a group was made for.
export const LEASE = "iac-lease"
## What the tag of everything here says about a group with a machine.
export const PURPOSE = "lease"
const CAMPAIGN = "iac-campaign"
const PREFIX = "iac-"
# What one group is made with.
const MAKING = "machine"
const NAME = rx"^[a-z0-9][a-z0-9-]{0,49}$"
const MACHINE = "Microsoft.Compute/virtualMachines"
const INTERFACE = "Microsoft.Network/networkInterfaces"
const ADDRESS = "Microsoft.Network/publicIPAddresses"
# https://learn.microsoft.com/en-us/azure/virtual-machines/user-data
const LARGEST_BOOT = 65536
# An end has to be made before it is due.
const SOONEST = 180

# What Azure says when it has none to give, or not at this price:
# https://learn.microsoft.com/en-us/troubleshoot/azure/virtual-machines/windows/allocation-failure and https://learn.microsoft.com/en-us/azure/virtual-machines/error-codes-spot
const FULL = ["SkuNotAvailable", "AllocationFailed", "ZonalAllocationFailed", "OverconstrainedAllocationRequest", "OverconstrainedZonalAllocationRequest"]
const DEAR = ["SpotPriceGreaterThanProvidedMaxPrice"]
# What asking again does not change: https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/common-deployment-errors
const REFUSED = [
  "OperationNotAllowed", "QuotaExceeded", "ResourceQuotaExceeded", "RequestDisallowedByPolicy", "SubscriptionNotRegistered", "MissingSubscriptionRegistration",
  "SubscriptionNotFound", "ReadOnlyDisabledSubscription", "AuthorizationFailed", "LinkedAuthorizationFailed", "AzureSpotFeatureNotEnabledForSubscription",
  "AzureSpotIsNotSupportedForThisVMSize",
]

# The group of a lease.
pure group_of(lease: Str) -> Str {
  f"{PREFIX}{lease}"
}

pure mistaken(access: azure_api.Access, order: compute.Order, now: Int) -> Str {
  let wrong = [
    {is: !order.offer.rejected.is_empty(), why: f"the offer was rejected: {order.offer.rejected.join("; ")}"},
    {is: order.offer.region not in access.regions, why: f"{order.offer.region} is not one of the regions that are used"},
    {is: !NAME.matches(order.lease), why: f"not a name for a lease: {order.lease}"},
    {is: !azure_image.is_for(order.image, order.offer.arch), why: f"{order.image} is not an image for {order.offer.arch}"},
    {is: order.until < now + SOONEST, why: "it would end before it has started"},
    {is: order.until > now + azure_end.LONGEST, why: "Azure can end it at most 14 days ahead"},
    {is: order.boot.len() > LARGEST_BOOT, why: f"what it reads when it starts is larger than {LARGEST_BOOT} bytes"},
    {is: order.disk_gib < 1, why: "it needs a disk"},
  ]
  let found = [one.why for one in wrong if one.is]
  if found.is_empty() { "" } else { found[0] }
}

# Billionths of a dollar as Azure wants them, with five decimals. A template has no numbers with a fraction of its own:
# https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/data-types#floats
pure dollars(nanos: Int) -> Str {
  let rest = f"{nanos % 1000000000 / 10000 + 100000}"
  f"[json('{nanos / 1000000000}.{rest.byte_slice(1)}')]"
}

pure public(version: Str, region: Str) -> Map[Any] {
  azure_deploy.resource(ADDRESS, version.lower(), region, PURPOSE, [], {
    sku: {name: "Standard"}, properties: {publicIPAddressVersion: version, publicIPAllocationMethod: "Static"},
  })
}

# Everything that a machine consists of, in the order that it is made: https://learn.microsoft.com/en-us/rest/api/compute/virtual-machines/create-or-update
proc parts(place: azure_api.Place, order: compute.Order, now: Int) -> Result[List[Map[Any]], Error] {
  let access = place.access
  let region = order.offer.region
  let group = group_of(order.lease)
  let image = azure_image.ready(place, order.image, region)?
  let subnet = azure_network.ready(place, region)?
  let versions = if order.ipv4 { ["IPv6", "IPv4"] } else { ["IPv6"] }
  # The first configuration has to be one of IPv4.
  let configurations = [
    {
      let fields: Map[Any] = {primary: version == "IPv4", privateIPAddressVersion: version, privateIPAllocationMethod: "Dynamic", subnet: {id: subnet}}
      let out = {id: azure_deploy.id(access, group, ADDRESS, version.lower()), properties: {deleteOption: "Delete"}}
      {name: version.lower(), properties: if version in versions { fields.set("publicIPAddress", out) } else { fields }}
    }
    for version in ["IPv4", "IPv6"]
  ]
  let interface = azure_deploy.id(access, group, INTERFACE, order.lease)
  let spot: Map[Any] = if order.offer.spot { {priority: "Spot", evictionPolicy: "Delete", billingProfile: {maxPrice: dollars(order.offer.most_hourly)}} } else { {priority: "Regular"} }
  let whole: Map[Any] = {
    ...spot,
    hardwareProfile: {vmSize: order.offer.machine},
    storageProfile: {
      imageReference: {id: image},
      osDisk: {name: order.lease, createOption: "FromImage", diskSizeGB: order.disk_gib, deleteOption: "Delete", managedDisk: {storageAccountType: "Premium_LRS"}},
    },
    networkProfile: {networkInterfaces: [{id: interface, properties: {primary: true, deleteOption: "Delete"}}]},
    # Trusted launch starts only what Microsoft has signed: https://learn.microsoft.com/en-us/azure/virtual-machines/trusted-launch
    securityProfile: {securityType: "Standard"},
    userData: "[parameters('boot')]",
  }
  Ok([
    @[public(version, region) for version in versions],
    azure_deploy.resource(INTERFACE, order.lease, region, PURPOSE, [azure_deploy.id(access, group, ADDRESS, version.lower()) for version in versions], {
      properties: {enableAcceleratedNetworking: true, ipConfigurations: configurations},
    }),
    azure_deploy.resource(MACHINE, order.lease, region, PURPOSE, [interface], {properties: whole}),
    azure_end.net_under(access, group, order.lease, region, order.until, now)?,
  ])
}

pure nobody_knows(failure: Error) -> Bool {
  match failure {
    azure_api.AzureError.Unsure => true
    azure_api.AzureError.Refused {doubt} => doubt
    else => false
  }
}

# Why a launch went no further than its group. If the group was there before, an earlier try may have gone further.
pure nothing_yet(there: Any, failure: Error) -> Error {
  if there == null and !nobody_knows(failure) { compute.LaunchError.Refused(failure.message) } else { failure }
}

# There is no machine and will be none. What was made of it is deleted, and then the reason is told in the words of lib/compute.xsh.
proc given_up(place: azure_api.Place, lease: Str, cause: Error, codes: List[Str]) -> Result[compute.Machine, Error] {
  if let Err(failure) = drop(place, group_of(lease)) {
    return Err(azure_api.AzureError.Unsure(f"{cause.message}; and what was made for {lease} could not be deleted: {failure.message}"))
  }
  return Err(compute.LaunchError.Full(cause.message)) when true in [code in FULL for code in codes]
  return Err(compute.LaunchError.Dear(cause.message)) when true in [code in DEAR for code in codes]
  return Err(compute.LaunchError.Refused(cause.message)) when true in [code in REFUSED for code in codes]
  Err(azure_api.AzureError.Unsure(cause.message))
}

## Delete a group with everything in it.
export proc drop(place: azure_api.Place, group: Str) [env, fs, net, time, error] -> Result[Unit, Error] {
  # Without this Azure shuts the machine down in peace first: https://learn.microsoft.com/en-us/rest/api/resources/resource-groups/delete
  azure_api.drop(place, f"deleting {group}", azure_api.group_path(place.access, group), query: {forceDeletionTypes: "Microsoft.Compute/virtualMachines"})
}

# See that there is a group for this lease, and make it if there is none. One that was given up before has to be gone first.
proc grouped(place: azure_api.Place, order: compute.Order, there: Any) {
  let group = group_of(order.lease)
  if there == null {
    return azure_api.put_group(place, group, order.offer.region, {[azure_api.TAG]: PURPOSE, [LEASE]: order.lease, [CAMPAIGN]: order.campaign})
  }
  return Err(azure_api.AzureError.Invalid(f"there is a group {group} that was not made for this lease")) unless aws_xml.text_at(there, f"tags/{LEASE}") == order.lease
}

## Get a machine. It comes with an auto-shutdown, and its exact end is asked for before anyone hears of it; if Azure refuses that, the machine does not stay.
export proc launch(place: azure_api.Place, order: compute.Order) -> Result[compute.Machine, Error] {
  let group = group_of(order.lease)
  let now = place.world.now()? / 1000
  let wrong = mistaken(place.access, order, now)
  return Err(compute.LaunchError.Refused(wrong)) when wrong != ""
  let what = f"looking for {group}"
  let path = azure_api.group_path(place.access, group)
  var there = azure_api.look(place, what, path)?
  if aws_xml.text_at(there, "properties/provisioningState") == "Deleting" {
    azure_api.gone(place, what, path)
    there = null
  }
  let made: Any = if there == null { null } else { azure_deploy.known(place, group, MAKING)? }
  if made == null {
    # Nothing that costs money is asked for before this is whole.
    guard let resources = parts(place, order, now) else { |failure| return Err(nothing_yet(there, failure)) }
    if let Err(failure) = grouped(place, order, there) { return Err(nothing_yet(there, failure)) }
    if let Err(failure) = azure_deploy.ask(place, group, MAKING, resources, {boot: order.boot.base64()}) {
      return Err(failure) when nobody_knows(failure)
      return given_up(place, order.lease, failure, azure_api.codes_of(failure))
    }
  }
  if let Err(failure) = azure_deploy.ready(place, group, MAKING) {
    return if nobody_knows(failure) { Err(failure) } else { given_up(place, order.lease, failure, azure_api.codes_of(failure)) }
  }
  let item = azure_api.look(place, f"reading the machine of {order.lease}", azure_deploy.id(place.access, group, MACHINE, order.lease))?
  return Err(compute.LaunchError.Refused(f"the machine of the lease {order.lease} has ended")) when item == null
  if let Err(failure) = azure_end.put(place, order.offer.region, group, order.lease, order.until, place.world.now()? / 1000) {
    # It has its auto-shutdown, and asking for the same order again asks for the end again.
    return Err(failure) when nobody_knows(failure)
    return given_up(place, order.lease, compute.LaunchError.Refused(f"the machine of {order.lease} was ended again, because Azure would not end it on time: {failure.message}"), REFUSED)
  }
  Ok(machine(item, "Starting", address(azure_api.look(place, what, azure_deploy.id(place.access, group, ADDRESS, "ipv6"))?), order.until))
}

pure address(item: Any) -> Str {
  aws_xml.text_at(item, "properties/ipAddress")
}

type Standing = {stage: compute.Stage, why: Str}

## What of a machine a power state costs: https://learn.microsoft.com/en-us/azure/virtual-machines/states-billing
export pure is_paid(power: Str) -> Bool {
  power not in ["deallocated", "deallocating"]
}

pure standing(state: Str) -> Standing {
  match state {
    "running" => Standing(.Running, "")
    "starting" | "Creating" | "Starting" | "" => Standing(.Starting, "")
    "Deleting" => Standing(.Ending, "it is being deleted")
    "deallocated" | "deallocating" => Standing(.Off, "Azure has released its processor, and only its disk costs something")
    else => Standing(.Off, f"it is {state}, but Azure has not released its processor, so it still costs its full price")
  }
}

proc machine(item: Any, state: Str, at: Str, ends: Int?) -> compute.Machine {
  let lease = aws_xml.text_at(item, "name")
  let {stage, why} = standing(state)
  compute.Machine(
    provider: azure_offers.NAME, region: aws_xml.text_at(item, "location"), id: group_of(lease), lease:, stage:, why:, address: at, until: ends,
    offer: aws_xml.text_at(item, "properties/hardwareProfile/vmSize"), spot: aws_xml.text_at(item, "properties/priority") == "Spot",
    launched: aws_xml.seconds_at(item, "properties/timeCreated"),
  )
}

pure power_of(item: Any) -> Str {
  for status in aws_xml.list_at(item, "properties/instanceView/statuses") {
    let code = aws_xml.text_at(status, "code")
    return code.byte_slice(11) when code.starts_with("PowerState/")
  }
  ""
}

## The group that a resource is in, in small letters, because Azure is not consistent about them.
export pure group_in(item: Any) -> Str {
  let words = aws_xml.text_at(item, "id").lower().split("/")
  if words.len() > 4 and words[3] == "resourcegroups" { words[4] } else { "" }
}

## Every resource of a kind in the subscription.
export proc all_of(place: azure_api.Place, kind: Str, query: Map[Str] = {}) -> Result[List[Any], Error] {
  azure_api.pages(place, f"listing {kind.split("/")[1]}", f"/subscriptions/{place.access.subscription}/providers/{kind}", query:)
}

## The groups of this fleet with a purpose.
export proc groups(place: azure_api.Place, purpose: Str) -> Result[List[Any], Error] {
  let query: Map[Str] = {"$filter": f"tagName eq '{azure_api.TAG}' and tagValue eq '{purpose}'"}
  azure_api.pages(place, "listing resource groups", f"/subscriptions/{place.access.subscription}/resourceGroups", query:)
}

## A machine as Azure shows it: its group, itself, and its power state.
export type Seen = {group: Any, item: Any, power: Str}

## Every machine of this fleet, with its power state, which is in a list of its own.
export proc seen(place: azure_api.Place, all: List[Any]) -> Result[List[Seen], Error] {
  return Ok([]) when all.is_empty()
  let items = all_of(place, MACHINE)?
  let powers = {[aws_xml.text_at(item, "id").lower()]: power_of(item) for item in all_of(place, MACHINE, query: {statusOnly: "true"})?}
  Ok([
    Seen(group:, item:, power: powers.get(aws_xml.text_at(item, "id").lower()) ?? "")
    for group in all
    for item in items
    if group_in(item) == aws_xml.text_at(group, "name").lower()
  ])
}

## The machines, also those that are switched off or being deleted. One that Azure has taken back is deleted, and so not among them.
export proc machines(place: azure_api.Place) -> Result[List[compute.Machine], Error] {
  let found = seen(place, groups(place, PURPOSE)?)?
  return Ok([]) when found.is_empty()
  let addresses = {[group_in(item)]: address(item) for item in all_of(place, ADDRESS)? if aws_xml.text_at(item, "properties/publicIPAddressVersion") == "IPv6"}
  let now = place.world.now()? / 1000
  Ok(collect {
    for {group, item, power} in found {
      let lease = aws_xml.text_at(item, "name")
      let going = "Deleting" in [aws_xml.text_at(one, "properties/provisioningState") for one in [group, item]]
      let state = if going { "Deleting" } else { power }
      let ends = if standing(state).stage in [compute.Starting, compute.Running] {
        azure_end.earliest(place, aws_xml.text_at(item, "location"), aws_xml.text_at(group, "name"), lease, aws_xml.at(group, "tags"), now)?
      } else { null }
      yield machine(item, state, addresses.get(group_in(item)) ?? "", ends)
    }
  })
}

## Let Azure end a machine at another time, in seconds since 1970.
export proc prolong(place: azure_api.Place, machine: compute.Machine, ends: Int) -> Result[Unit, Error] {
  let now = place.world.now()? / 1000
  return Err(azure_api.AzureError.Invalid("a machine cannot be given an end that is past or in the next minutes, or more than 14 days ahead")) when ends < now + SOONEST or ends > now + azure_end.LONGEST
  azure_end.put(place, machine.region, group_of(machine.lease), machine.lease, ends, now)
}

## End a machine now, with everything that was made for it.
export proc end(place: azure_api.Place, machine: compute.Machine) -> Result[Unit, Error] {
  drop(place, group_of(machine.lease))
}
