##! Make an image of a raw disk, block by block, without a machine or storage in between:
##! https://docs.aws.amazon.com/ebs/latest/userguide/writesnapshots.html

use aws_api
use aws_network
use aws_offers
use aws_xml

const BLOCK = 524288
const GIB = 1073741824
const ROOT = "/dev/xvda"
const AT_ONCE = 16
# After so many minutes without a block AWS gives the snapshot up by itself.
const PATIENCE = 60
const LOOKS = 180
const PURPOSE = "image"

## An image: its ID in its region, and what it is called in every region.
export type Image = {id: Str, name: Str}

## What the image of a disk is called. The same disk has the same name.
export pure name_of(digest: Str, arch: Str) -> Str {
  f"iac-{arch}-{digest.byte_slice(0, length: 16)}"
}

proc ebs(place: aws_api.Place, what: Str, method: Str, path: Str, headers: Map[Str], body: Bytes) -> Result[aws_api.Reply, Error] {
  aws_api.call(place.world, place.access.keys, aws_api.Ask(service: .Ebs, region: place.region, method:, path:, query: {}, headers:, body:, what: f"ebs {what}", again: true))
}

# The images or snapshots of this name.
proc named(place: aws_api.Place, action: Str, set: Str, name: Str) -> Result[List[Any], Error] {
  aws_api.pages(place, action, {Owner: ["self"], Filter: [{Name: f"tag:{aws_network.TAG}", Value: [PURPOSE]}, {Name: "tag:Name", Value: [name]}]}, set)
}

proc image(place: aws_api.Place, name: Str) -> Result[Str, Error] {
  let found = named(place, "DescribeImages", "imagesSet", name)?
  Ok(if found.is_empty() { "" } else { aws_xml.text_at(found[0], "imageId") })
}

# Write one block, unless it is all zeros, as what was not written is. Returns how many blocks were written.
proc written(place: aws_api.Place, snapshot: Str, disk: Path, size: Int, index: Int, nothing: Str) -> Result[Int, Error] {
  let offset = index * BLOCK
  let length = if size - offset < BLOCK { size - offset } else { BLOCK }
  let data = bytes.concat([bytes.read_at(disk, offset, length)?, bytes.zero(BLOCK - length)?])
  let sum = hash.sha256(data).base64()
  return Ok(0) when sum == nothing
  # The checksum is signed, so the body need not be.
  let headers: Map[Str] = {
    "content-type": "application/octet-stream", "x-amz-content-sha256": "UNSIGNED-PAYLOAD", "x-amz-data-length": f"{BLOCK}", "x-amz-checksum": sum, "x-amz-checksum-algorithm": "SHA256",
  }
  let _ = ebs(place, "PutSnapshotBlock", "PUT", f"/snapshots/{snapshot}/blocks/{index}", headers, data)?
  Ok(1)
}

proc filled(place: aws_api.Place, snapshot: Str, disk: Path, size: Int) {
  let nothing = hash.sha256(bytes.zero(BLOCK)?).base64()
  let blocks = range((size + BLOCK - 1) / BLOCK) |> par-map(jobs: AT_ONCE) { |index| written(place, snapshot, disk, size, index, nothing)? } |> fold(0) { |total, one| total + one }
  if let Err(failure) = ebs(place, "CompleteSnapshot", "POST", f"/snapshots/completion/{snapshot}", {"x-amz-changedblockscount": f"{blocks}"}, b"") {
    # An earlier try, of which nobody heard, may have done it. Then it will be complete.
    let doubted = if let aws_api.AwsError.Refused {doubt} = failure { doubt } else { false }
    return Err(failure) unless doubted
  }
  for _ in range(LOOKS) {
    let now = aws_xml.list_at(aws_api.soon(place, "DescribeSnapshots", {SnapshotId: [snapshot]})?, "snapshotSet")
    let state = if now.is_empty() { "" } else { aws_xml.text_at(now[0], "status") }
    return when state == "completed"
    return Err(aws_api.AwsError.Refused(f"the snapshot {snapshot} failed: {aws_xml.text_at(now[0], "statusMessage")}", code: state, doubt: false)) when state == "error"
    place.world.pause(5000)
  }
  Err(aws_api.AwsError.Unsure(f"the snapshot {snapshot} is still not complete"))
}

# A whole snapshot of the disk: one that is there, or a new one. What an interrupted upload has left is deleted first; if that fails, AWS gives it up later.
proc snapshot_of(place: aws_api.Place, disk: Path, size: Int, name: Str) -> Result[Str, Error] {
  for old in named(place, "DescribeSnapshots", "snapshotSet", name)? {
    let id = aws_xml.text_at(old, "snapshotId")
    return Ok(id) when aws_xml.text_at(old, "status") == "completed"
    let _ = aws_api.ec2(place, "DeleteSnapshot", {SnapshotId: id})
  }
  let tags = [{Key: aws_network.TAG, Value: PURPOSE}, {Key: "Name", Value: name}]
  let token = f"{name}-{place.world.now()?}"
  let fields: Map[Any] = {VolumeSize: (size + GIB - 1) / GIB, ClientToken: token, Timeout: PATIENCE, Tags: tags}
  let started = aws_api.rest(place, .Ebs, "StartSnapshot", "POST", "/snapshots", {}, fields)?
  let id = aws_xml.text_at(started, "SnapshotId")
  if let Err(failure) = filled(place, id, disk, size) {
    # If this fails too, the next upload deletes it, and until then `leftovers` lists it.
    let _ = aws_api.ec2(place, "DeleteSnapshot", {SnapshotId: id})
    return Err(failure)
  }
  Ok(id)
}

## Make an image of a raw disk that starts with UEFI. A disk that has been uploaded is not uploaded again.
export proc upload(place: aws_api.Place, disk: Path, arch: Str) -> Result[Image, Error] {
  let architecture = aws_offers.architecture(arch)?
  let size = fs.stat(disk)?.size
  return Err(aws_api.AwsError.Invalid(f"{disk} is empty")) when size == 0
  let name = name_of(hash.digest_file(disk, "sha256")?.hex(), arch)
  let there = image(place, name)?
  return Ok(Image(id: there, name:)) when there != ""
  let snapshot = snapshot_of(place, disk, size, name)?
  let fields: Map[Any] = {
    Name: name, Architecture: architecture, BootMode: "uefi", EnaSupport: true, ImdsSupport: "v2.0", VirtualizationType: "hvm", RootDeviceName: ROOT,
    BlockDeviceMapping: [{DeviceName: ROOT, Ebs: {SnapshotId: snapshot, VolumeType: "gp3", DeleteOnTermination: true}}],
    TagSpecification: [aws_network.tagged(PURPOSE, PURPOSE, {Name: name})],
  }
  match aws_api.ec2(place, "RegisterImage", fields) {
    Ok(answer) => Ok(Image(id: aws_xml.text_at(answer, "imageId"), name:))
    # An earlier try, of which nobody heard, has made it.
    Err(failure) => {
      let late = if aws_api.code_of(failure) == "InvalidAMIName.Duplicate" { image(place, name)? } else { "" }
      if late == "" { Err(failure) } else { Ok(Image(id: late, name:)) }
    }
  }
}
