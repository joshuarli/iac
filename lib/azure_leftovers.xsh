##! What is left at Azure of this fleet besides its machines: groups of leases, and in the group of images the disks, snapshots and versions of images.

use aws_prices
use aws_xml
use azure_api
use azure_deploy
use azure_image
use azure_machines
use azure_offers
use azure_prices
use compute

const DISK = "Microsoft.Compute/disks"
const SNAPSHOT = "Microsoft.Compute/snapshots"
const ADDRESS = "Microsoft.Network/publicIPAddresses"

enum What: Str { OfLease = "group", OfUpload = "disk", OfDisk = "snapshot", OfImage = "image" }

pure leftover(region: Str, kind: What, id: Str, lease: Str, hourly: Int, since: Int) -> compute.Leftover {
  compute.Leftover(provider: azure_offers.NAME, region:, kind: f"{kind}", id:, lease:, hourly:, since:)
}

proc disk_price(place: azure_api.Place, disk: Any) -> Result[Int, Error] {
  let kind: azure_prices.Disk = if aws_xml.text_at(disk, "sku/name").starts_with("Premium") { .Premium } else { .Standard }
  Ok(azure_prices.disk(place.world, aws_xml.text_at(disk, "location"), kind, azure_api.number_at(disk, "properties/diskSizeGB"))? ?? 0)
}

# A machine that is switched off but not released costs as much as one that runs.
proc machine_price(place: azure_api.Place, one: azure_machines.Seen) -> Result[Int, Error] {
  return Ok(0) unless azure_machines.is_paid(one.power)
  let size = aws_xml.text_at(one.item, "properties/hardwareProfile/vmSize")
  let spot = aws_xml.text_at(one.item, "properties/priority") == "Spot"
  Ok(azure_prices.machines(place.world, aws_xml.text_at(one.item, "location"), [size], spot)?.get(size) ?? 0)
}

# The groups of leases without a machine that runs or starts, each with what is in it.
proc idle(place: azure_api.Place, disks: List[Any]) -> Result[List[compute.Leftover], Error] {
  let groups = azure_machines.groups(place, azure_machines.PURPOSE)?
  let machines = azure_machines.seen(place, groups)?
  let addresses = if groups.is_empty() { [] } else { [item for item in azure_machines.all_of(place, ADDRESS)? if aws_xml.text_at(item, "properties/publicIPAddressVersion") == "IPv4"] }
  Ok(collect {
    for group in groups {
      let name = aws_xml.text_at(group, "name")
      let region = aws_xml.text_at(group, "location")
      let mine = [one for one in machines if azure_machines.group_in(one.item) == name.lower()]
      continue when true in [one.power in ["", "starting", "running"] for one in mine] or aws_xml.text_at(group, "properties/provisioningState") == "Deleting"
      var hourly = 0
      for one in mine { hourly += machine_price(place, one)? }
      for disk in disks { if azure_machines.group_in(disk) == name.lower() { hourly += disk_price(place, disk)? } }
      for address in addresses { if azure_machines.group_in(address) == name.lower() { hourly += azure_prices.address(place.world, region)? ?? 0 } }
      yield leftover(region, .OfLease, name, aws_xml.text_at(group, f"tags/{azure_machines.LEASE}"), hourly, 0)
    }
  })
}

## Everything that is left. The versions of images are always among it, although they are wanted.
export proc leftovers(place: azure_api.Place) -> Result[List[compute.Leftover], Error] {
  let disks = azure_machines.all_of(place, DISK)?
  let store = azure_image.GROUP.lower()
  Ok(collect {
    yield @idle(place, disks)?
    for disk in disks {
      if azure_machines.group_in(disk) == store {
        yield leftover(aws_xml.text_at(disk, "location"), .OfUpload, aws_xml.text_at(disk, "name"), "", disk_price(place, disk)?, aws_xml.seconds_at(disk, "properties/timeCreated"))
      }
    }
    for snapshot in azure_machines.all_of(place, SNAPSHOT)? {
      continue unless azure_machines.group_in(snapshot) == store
      let region = aws_xml.text_at(snapshot, "location")
      let hourly = aws_prices.hourly(azure_api.number_at(snapshot, "properties/diskSizeGB"), azure_prices.snapshot(place.world, region)? ?? 0)
      yield leftover(region, .OfDisk, aws_xml.text_at(snapshot, "name"), "", hourly, aws_xml.seconds_at(snapshot, "properties/timeCreated"))
    }
    for {name, item} in azure_image.versions(place)? {
      var hourly = 0
      # It is kept once in each region, and this is the most that it can cost there.
      for region in azure_image.regions_of(item) {
        hourly += aws_prices.hourly(azure_api.number_at(item, "properties/storageProfile/osDiskImage/sizeInGB"), azure_prices.snapshot(place.world, region)? ?? 0)
      }
      yield leftover(aws_xml.text_at(item, "location"), .OfImage, name, "", hourly, aws_xml.seconds_at(item, "properties/publishingProfile/publishedDate"))
    }
  })
}

## Remove one of those. What is gone already is no error.
export proc remove(place: azure_api.Place, leftover: compute.Leftover) -> Result[Unit, Error] {
  let what = f"deleting the {leftover.kind} {leftover.id}"
  match leftover.kind {
    "group" => azure_machines.drop(place, leftover.id)
    "disk" => azure_api.drop(place, what, azure_deploy.id(place.access, azure_image.GROUP, DISK, leftover.id))
    "snapshot" => azure_api.drop(place, what, azure_deploy.id(place.access, azure_image.GROUP, SNAPSHOT, leftover.id))
    "image" => azure_api.drop(place, what, azure_image.path_of(place.access, leftover.id))
    else => Err(azure_api.AzureError.Invalid(f"nothing at Azure is a {leftover.kind}"))
  }
}
