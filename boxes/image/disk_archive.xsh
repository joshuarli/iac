##! The archive that Google Cloud imports: one `disk.raw` in a gzip-compressed tar in the old GNU format.

## Why an archive cannot be made or trusted.
export error ImageError = Invalid(message: Str) | Failed(message: Str)

## What an archive was made from, and the digests that identify it. `boxes` and `usr` are commits. `iso_sha256` is the installer image's.
export type Manifest = {
  arch: Str,
  boxes: Str,
  usr: Str,
  iso_sha256: Str,
  lock_sha256: Str,
  finish_sha256: Str,
  disk_bytes: Int,
  disk_sha256: Str,
  archive_sha256: Str,
}

## The archive's name in an image's directory.
export const ARCHIVE = "disk.tar.gz"
## The manifest's name in an image's directory.
export const MANIFEST = "manifest.json"
## The only name that Google Cloud accepts in the archive.
export const DISK = "disk.raw"
const GIB = 1073741824
const KEY_PLACE = "@AUTHORIZED_KEY@"

pure invalid(message: Str) -> Error {
  ImageError.Invalid(message)
}

## The finishing script with the public key that may log in.
export pure finishing_script(template: Str, public_key: Str) -> Result[Str, Error] {
  let key = public_key.trim()
  if !rx"^ssh-ed25519 [A-Za-z0-9+/=]+( [A-Za-z0-9@._-]+)?$".matches(key) { return Err(invalid("the authorized key is not one ssh-ed25519 public key")) }
  if template.split(KEY_PLACE).len() != 2 { return Err(invalid(f"the finishing script must name {KEY_PLACE} once")) }
  Ok(template.replace(KEY_PLACE, with: key))
}

## The digest of the installer image that a package lock lists.
export pure installer_digest(lock: Str) -> Result[Str, Error] {
  let digests = [line.split(" ")[1] for line in lock.lines() if rx"^[^ ]+\.iso [0-9a-f]{64}$".matches(line)]
  if digests.len() != 1 { return Err(invalid(f"the package lock lists {digests.len()} installer images")) }
  Ok(digests[0])
}

## The size of a disk, refusing one that Google Cloud does not import.
export proc importable_size(disk: Path) -> Result[Int, Error] {
  let size = disk.metadata()?.size
  if size == 0 or size % GIB != 0 { return Err(invalid(f"{disk} has {size} bytes, which is not a whole number of GiB")) }
  Ok(size)
}

## The host's tar, if it can write the format that Google Cloud imports.
export proc gnu_tar() -> Result[Path, Error] {
  let tar = process.which("tar")?
  let version = run.capture --text $tar --version
  if "GNU tar" not in version.stdout { return Err(ImageError.Failed(f"{tar} is not GNU tar, which the import format needs")) }
  Ok(tar)
}

## Write the `disk.raw` in `directory` to `archive`.
export proc pack(directory: Path, archive: Path) -> Result[Unit, Error] {
  let tar = gnu_tar()?
  let made = run.capture --text $tar --format=oldgnu --owner=0 --group=0 --mtime=1970-01-01 -C $directory -Sczf $archive $DISK
  if !made.status.ok { return Err(ImageError.Failed(f"tar failed: {made.stderr.trim()}")) }
  Ok()
}

## Check an image that is kept as a disk.
export proc checked_disk(image: Path, disk: Path) -> Result[Unit, Error] {
  if hash.digest_file(disk, "sha256")?.hex() != json.read(image / MANIFEST)?.require(Manifest)?.disk_sha256 { return Err(invalid(f"{disk} does not match its manifest")) }
  Ok()
}

## Unpack the disk of the image in `image` into `directory` and return its path, after checking both digests.
export proc unpack(image: Path, directory: Path) -> Result[Path, Error] {
  let manifest = json.read(image / MANIFEST)?.require(Manifest)?
  let archive = image / ARCHIVE
  if hash.digest_file(archive, "sha256")?.hex() != manifest.archive_sha256 { return Err(invalid(f"{archive} does not match its manifest")) }
  let tar = gnu_tar()?
  let listed = run.text $tar -tzf $archive
  if listed.lines() != [DISK] { return Err(invalid(f"{archive} must hold {DISK} and nothing else")) }
  run $tar -C $directory -xzf $archive
  let disk = directory / DISK
  if importable_size(disk)? != manifest.disk_bytes or hash.digest_file(disk, "sha256")?.hex() != manifest.disk_sha256 {
    return Err(invalid(f"{DISK} does not match the manifest"))
  }
  Ok(disk)
}
