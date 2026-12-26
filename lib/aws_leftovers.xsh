##! What is left at AWS of this fleet besides its machines: disks, addresses, network interfaces, snapshots, images, schedules and Spot requests.

use aws_api
use aws_machines
use aws_network
use aws_offers
use aws_prices
use aws_schedule
use aws_xml
use compute

# One kind of thing: how EC2 lists it, in which state it belongs to nobody, and how it is removed.
type Kind = {name: Str, find: Str, set: Str, id: Str, since: Str, state: Str, remove: Str, field: Str}

const KINDS = [
  Kind(name: "volume", find: "DescribeVolumes", set: "volumeSet", id: "volumeId", since: "createTime", state: "available", remove: "DeleteVolume", field: "VolumeId"),
  Kind(name: "address", find: "DescribeAddresses", set: "addressesSet", id: "allocationId", since: "", state: "", remove: "ReleaseAddress", field: "AllocationId"),
  Kind(
    name: "network interface", find: "DescribeNetworkInterfaces", set: "networkInterfaceSet", id: "networkInterfaceId", since: "", state: "available",
    remove: "DeleteNetworkInterface", field: "NetworkInterfaceId",
  ),
  Kind(name: "image", find: "DescribeImages", set: "imagesSet", id: "imageId", since: "creationDate", state: "", remove: "DeregisterImage", field: "ImageId"),
  Kind(name: "snapshot", find: "DescribeSnapshots", set: "snapshotSet", id: "snapshotId", since: "startTime", state: "", remove: "DeleteSnapshot", field: "SnapshotId"),
  Kind(
    name: "spot request", find: "DescribeSpotInstanceRequests", set: "spotInstanceRequestSet", id: "spotInstanceRequestId", since: "createTime", state: "open",
    remove: "CancelSpotInstanceRequests", field: "SpotInstanceRequestId",
  ),
]
const SCHEDULE = "schedule"
const GONE = ["InvalidAMIID.Unavailable", "InvalidAllocationID.NotFound"]

pure disks(image: Any) -> List[Any] {
  [aws_xml.at(entry, "ebs") for entry in aws_xml.list_at(image, "blockDeviceMapping")]
}

pure sizes(kind: Str, item: Any) -> Int {
  match kind {
    "volume" => aws_xml.number_at(item, "size")
    "snapshot" => aws_xml.number_at(item, "volumeSize")
    "image" => [aws_xml.number_at(disk, "volumeSize") for disk in disks(item)] |> fold(0) { |total, size| total + size }
    else => 0
  }
}

# What one costs in an hour. A snapshot costs as much as is in it, which is at most its size.
proc hourly(place: aws_api.Place, kind: Str, found: List[Any]) -> Result[List[Int], Error] {
  let monthly = match kind {
    "volume" => aws_prices.disk(place)?
    "snapshot" | "image" => aws_prices.snapshot(place)?
    else => 0
  }
  let address = if kind == "address" { aws_prices.address(place)? ?? 0 } else { 0 }
  Ok([aws_prices.hourly(sizes(kind, item), monthly ?? 0) + address for item in found])
}

proc listed(place: aws_api.Place, kind: Kind) -> Result[List[Any], Error] {
  let mine = {Name: "tag-key", Value: [aws_network.TAG]}
  let state = if kind.state == "" { [] } else { [{Name: if kind.name == "spot request" { "state" } else { "status" }, Value: [kind.state]}] }
  aws_api.pages(place, kind.find, {Filter: [mine, @state]}, kind.set)
}

## What is left in one region. `machines` are the ones that it has.
export proc leftovers(place: aws_api.Place, machines: List[compute.Machine]) -> Result[List[compute.Leftover], Error] {
  var out: List[compute.Leftover] = []
  var held = []
  for kind in KINDS {
    # A snapshot under an image goes with it.
    let found = [item for item in listed(place, kind)? if aws_xml.text_at(item, kind.id) not in held]
    if kind.name == "image" { held = [aws_xml.text_at(disk, "snapshotId") for image in found for disk in disks(image)] }
    continue when found.is_empty()
    let costs = hourly(place, kind.name, found)?
    for index, item in found {
      out += [compute.Leftover(
        provider: aws_offers.NAME, region: place.region, kind: kind.name, id: aws_xml.text_at(item, kind.id), lease: aws_xml.tag_at(item, aws_machines.LEASE),
        hourly: costs[index], since: aws_xml.seconds_at(item, kind.since),
      )]
    }
  }
  let alive = [machine.lease for machine in machines if machine.stage not in [compute.Ending, compute.Gone]]
  for lease in aws_schedule.leases(place)? {
    continue when lease in alive
    out += [compute.Leftover(provider: aws_offers.NAME, region: place.region, kind: SCHEDULE, id: lease, lease:, hourly: 0, since: 0)]
  }
  Ok(out)
}

## Remove one of those, with the snapshots under it if it is an image. What is gone already is no error.
export proc remove(place: aws_api.Place, leftover: compute.Leftover) -> Result[Unit, Error] {
  return aws_schedule.drop(place, leftover.id) when leftover.kind == SCHEDULE
  for kind in KINDS {
    continue when kind.name != leftover.kind
    let id: Any = if kind.name == "spot request" { [leftover.id] } else { leftover.id }
    let fields: Map[Any] = if kind.name == "image" { {ImageId: id, DeleteAssociatedSnapshots: true} } else { {[kind.field]: id} }
    if let Err(failure) = aws_api.ec2(place, kind.remove, fields) {
      let code = aws_api.code_of(failure)
      return Err(failure) unless code.ends_with(".NotFound") or code in GONE
    }
    return
  }
  Err(aws_api.AwsError.Invalid(f"nothing at AWS is a {leftover.kind}"))
}
