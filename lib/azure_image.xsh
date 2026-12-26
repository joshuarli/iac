##! Make an image of a raw disk, without a machine or a storage account in between.
##!
##! The disk is written as a VHD into a managed disk that is made for that: https://learn.microsoft.com/en-us/azure/virtual-machines/linux/disks-upload-vhd-to-managed-disk-cli
##! It becomes a version of an image in a gallery, because Azure starts a machine with an Arm64 processor or NVMe disks from nothing else:
##! https://learn.microsoft.com/en-us/azure/virtual-machines/shared-image-galleries and https://learn.microsoft.com/en-us/azure/virtual-machines/enable-nvme-interface
##! The image is specialized, which means that it is complete: Azure sets no name and no password, and needs no agent in it.

use aws_xml
use azure_api
use azure_deploy
use azure_offers

## The group with the images.
export const GROUP = "iac-images"
const PURPOSE = "image"
const GALLERIES = "Microsoft.Compute/galleries"
const DISK = "Microsoft.Compute/disks"
const GALLERY = "iac"
const NAMES: Map[Str] = {x86_64: "worker-x86_64", aarch64: "worker-aarch64"}
const IMAGE = rx"^worker-(x86_64|aarch64)/[0-9]{1,10}[.][0-9]{1,10}[.][0-9]{1,10}$"
const LIMIT = 2147483648
const MIB = 1048576
const FOOTER = 512
# https://learn.microsoft.com/en-us/rest/api/compute/disks/create-or-update#creationdata
const SMALLEST = 20 * MIB
# The largest part that is written at once: https://learn.microsoft.com/en-us/rest/api/storageservices/put-page
const PAGES = 4 * MIB
const AT_ONCE = 16
const STORAGE = "2021-08-06"
# For how many seconds the disk may be written.
const OPEN = 86400

## A version of an image, by the name that is ordered.
export type Version = {name: Str, item: Any}

## Whether a name is that of an image for an architecture.
export pure is_for(image: Str, arch: Str) -> Bool {
  IMAGE.matches(image) and Ok(image.split("/")[0]) == NAMES.get(arch)
}

## The path of an image such as `worker-x86_64/1.2.3`.
export pure path_of(access: azure_api.Access, image: Str) -> Str {
  azure_deploy.id(access, GROUP, f"{GALLERIES}/images/versions", f"{GALLERY}/{image}")
}

## The regions that a version is in.
export pure regions_of(item: Any) -> List[Str] {
  [aws_xml.text_at(target, "name").lower().replace(" ", with: "") for target in aws_xml.list_at(item, "properties/publishingProfile/targetRegions")]
}

## The ID of an image that machines in a region can start from.
export proc ready(place: azure_api.Place, image: Str, region: Str) -> Result[Str, Error] {
  let path = path_of(place.access, image)
  let item = azure_api.look(place, f"looking for the image {image}", path)?
  let wrong = [
    {is: item == null, why: "is not there"},
    {is: aws_xml.text_at(item, "properties/provisioningState") != "Succeeded", why: "is not ready"},
    {is: region not in regions_of(item), why: f"is not in {region}"},
  ]
  for one in wrong { return Err(azure_api.AzureError.Invalid(f"the image {image} {one.why}")) when one.is }
  Ok(path)
}

## Every version of every image.
export proc versions(place: azure_api.Place) -> Result[List[Version], Error] {
  Ok(collect {
    for name in NAMES.values() {
      let path = f"{azure_deploy.id(place.access, GROUP, f"{GALLERIES}/images", f"{GALLERY}/{name}")}/versions"
      let found = match azure_api.pages(place, f"listing the versions of {name}", path) {
        Ok(items) => items
        Err(failure) => if azure_api.is_missing(failure) { [] } else { return Err(failure) }
      }
      for item in found { yield Version(name: f"{name}/{aws_xml.text_at(item, "name")}", item:) }
    }
  })
}

# What the image of a disk is called, by its SHA-256. The same disk has the same name. Azure takes three numbers of at most 31 bits.
pure name_of(digest: Bytes, arch: Str) -> Result[Str, Error] {
  let _ = azure_offers.architecture(arch)?
  Ok(f"{NAMES.get(arch)?}/1.{bytes.unpack_be(digest, 4)? % LIMIT}.{bytes.unpack_be(digest, 4, offset: 4)? % LIMIT}")
}

pure footer_with(size: Int, id: Bytes, sum: Int) -> Result[Bytes, Error] {
  bytes.concat([
    # What it is, version 1.0, no other header, no time, made by "iac " 1.0 on Windows.
    bytes.from_text("conectix"), bytes.pack_be(2, 4)?, bytes.pack_be(65536, 4)?, bytes.from_ints([255, 255, 255, 255, 255, 255, 255, 255])?, bytes.pack_be(0, 4)?,
    bytes.from_text("iac "), bytes.pack_be(65536, 4)?, bytes.from_text("Wi2k"),
    # Its size at first and now, the largest shape so that only the size counts, as `qemu-img -o force_size=on` writes it, and 2 for a fixed size.
    bytes.pack_be(size, 8)?, bytes.pack_be(size, 8)?, bytes.from_ints([255, 255, 16, 255])?, bytes.pack_be(2, 4)?,
    bytes.pack_be(sum, 4)?, id, bytes.zero(428)?,
  ])
}

## The last 512 bytes of a VHD of a fixed size, which are all that it has more than a raw disk:
## https://learn.microsoft.com/en-us/windows/win32/vstor/about-vhd
export pure footer(size: Int, id: Bytes) -> Result[Bytes, Error] {
  let plain = footer_with(size, id, 0)?
  footer_with(size, id, 4294967295 - ([byte for byte in plain] |> fold(0) { |total, byte| total + byte }))
}

# Write one part of the disk. The address allows everybody who has it to write there, so nothing shows it.
proc written(place: azure_api.Place, address: Str, offset: Int, data: Bytes) {
  let _ = azure_api.call(place.world, azure_api.Ask(
    method: "PUT", url: f"{address}&comp=page", what: "writing the disk", again: true, secrets: [address], body: data,
    headers: {
      "content-type": "application/octet-stream", "content-md5": hash.md5(data).base64(), "x-ms-page-write": "update", "x-ms-range": f"bytes={offset}-{offset + data.len() - 1}",
      "x-ms-version": STORAGE,
    },
  ))?
}

# How long the raw disk is, and the one in Azure without its footer.
type Lengths = {disk: Int, whole: Int}

# Write the disk and its footer. Parts that are all zeros are left out, as what was not written is zero.
proc filled(place: azure_api.Place, address: Str, disk: Path, lengths: Lengths, digest: Bytes) {
  let nothing = bytes.zero(PAGES)?
  let _ = range((lengths.disk + PAGES - 1) / PAGES) |> par-map(jobs: AT_ONCE) { |index|
    let offset = index * PAGES
    let part = if lengths.disk - offset < PAGES { lengths.disk - offset } else { PAGES }
    let data = bytes.concat([bytes.read_at(disk, offset, part)?, bytes.zero((FOOTER - part % FOOTER) % FOOTER)?])
    if data != nothing.slice(0, data.len()) { written(place, address, offset, data) }
    index
  } |> collect()
  written(place, address, lengths.whole, footer(lengths.whole, digest[..16])?)
}

pure image_parts(access: azure_api.Access, arch: Str, name: Str, source: Str) -> Result[List[Map[Any]], Error] {
  let region = access.regions[0]
  let kind = NAMES.get(arch)?
  let gallery = azure_deploy.id(access, GROUP, GALLERIES, GALLERY)
  let definition: Map[Any] = {
    osType: "Linux", osState: "Specialized", hyperVGeneration: "V2", architecture: azure_offers.architecture(arch)?,
    identifier: {publisher: GALLERY, offer: "worker", sku: arch},
    features: [{name: "DiskControllerTypes", value: "SCSI, NVMe"}, {name: "IsAcceleratedNetworkSupported", value: "True"}],
  }
  let version: Map[Any] = {
    storageProfile: {osDiskImage: {source: {id: source}}},
    publishingProfile: {targetRegions: [{name: target, regionalReplicaCount: 1, storageAccountType: "Standard_LRS"} for target in access.regions]},
  }
  Ok([
    azure_deploy.resource(GALLERIES, GALLERY, region, PURPOSE, [], {properties: {}}),
    azure_deploy.resource(f"{GALLERIES}/images", f"{GALLERY}/{kind}", region, PURPOSE, [gallery], {properties: definition}),
    azure_deploy.resource(f"{GALLERIES}/images/versions", f"{GALLERY}/{name}", region, PURPOSE, [f"{gallery}/images/{kind}"], {properties: version}),
  ])
}

# Whether the image is there and whole. One that has failed is deleted, so that it can be made again.
proc there(place: azure_api.Place, name: Str) -> Result[Bool, Error] {
  let what = f"looking for the image {name}"
  let path = path_of(place.access, name)
  let item = azure_api.look(place, what, path)?
  return Ok(false) when item == null
  match aws_xml.text_at(item, "properties/provisioningState") {
    "Succeeded" => Ok(true)
    "Failed" | "Canceled" | "Deleting" => {
      azure_api.drop(place, what, path)
      azure_api.gone(place, what, path)
      Ok(false)
    }
    else => {
      let _ = azure_api.settled(place, what, path)?
      Ok(true)
    }
  }
}

# Take the right to write away and delete the disk. If that fails, the next upload does it, and until then `leftovers` lists it.
proc tidy(place: azure_api.Place, path: Str) {
  let _ = azure_api.change(place, "closing the disk", "POST", f"{path}/endGetAccess")
  let _ = azure_api.drop(place, "deleting the disk that was written", path)
}

proc made_from(place: azure_api.Place, path: Str, disk: Path, lengths: Lengths, digest: Bytes, arch: Str) {
  let fields: Map[Any] = {
    osType: "Linux", hyperVGeneration: "V2", creationData: {createOption: "Upload", uploadSizeBytes: lengths.whole + FOOTER},
    supportedCapabilities: {architecture: azure_offers.architecture(arch)?},
  }
  let body: Map[Any] = {location: place.access.regions[0], tags: {[azure_api.TAG]: PURPOSE}, sku: {name: "Standard_LRS"}, properties: fields}
  let _ = azure_api.change(place, "making a disk to write to", "PUT", path, body:)?
  let opened = azure_api.change(place, "opening the disk", "POST", f"{path}/beginGetAccess", body: {access: "Write", durationInSeconds: OPEN})?
  let address = aws_xml.text_at(opened, "accessSAS")
  return Err(azure_api.AzureError.Unsure("opening the disk: the answer has no address")) when address == ""
  filled(place, address, disk, lengths, digest)
  let _ = azure_api.change(place, "closing the disk", "POST", f"{path}/endGetAccess")?
  let making = f"image-{arch}"
  azure_deploy.ask(place, GROUP, making, image_parts(place.access, arch, name_of(digest, arch)?, path)?, {})
  azure_deploy.ready(place, GROUP, making)
}

## Make an image of a raw disk that starts with UEFI, in every region that is used, and return its name. A disk that has been uploaded is not uploaded again.
export proc upload(place: azure_api.Place, disk: Path, arch: Str) -> Result[Str, Error] {
  let length = fs.stat(disk)?.size
  return Err(azure_api.AzureError.Invalid(f"{disk} is empty")) when length == 0
  let digest = hash.digest_file(disk, "sha256")?.base64().base64_decode()?
  let name = name_of(digest, arch)?
  # Azure takes only disks of whole MiB.
  let whole = (length + MIB - 1) / MIB * MIB
  let size = if whole < SMALLEST { SMALLEST } else { whole }
  let path = azure_deploy.id(place.access, GROUP, DISK, name.replace("/", with: "-"))
  let what = "making a disk to write to"
  let made_before = there(place, name)?
  # An upload that was interrupted has left it.
  if azure_api.look(place, what, path)? != null {
    tidy(place, path)
    azure_api.gone(place, what, path)
  }
  return Ok(name) when made_before
  azure_api.put_group(place, GROUP, place.access.regions[0], {[azure_api.TAG]: PURPOSE})
  let made = made_from(place, path, disk, Lengths(disk: length, whole: size), digest, arch)
  tidy(place, path)
  made?
  Ok(name)
}
