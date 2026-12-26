##! Build the control host's disk image and qualify it. Run with `make image-lock`, `make image` and `make image-qualify`.
##! `make bundle` packs only boxes, for a host that already runs.

use bundle
use disk_archive
use hardware

const USAGE = "usage: image.xsh lock | build | qualify | bundle"
const USR = "https://github.com/joshuarli/usr"
const USR_REVISION = "1643f7c5d4fdfea12955bdf1bf1fb44ecffef9fb"

# `work` is below the images because QEMU's sockets allow 104 bytes for a path, and a boxes workspace leaves too few.
type Places = {root: Path, lock: Path, store: Path, images: Path, usr: Path}

pure failed(message: Str) -> Error {
  disk_archive.ImageError.Failed(message)
}

proc places() -> Result[Places, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let home = env.get("HOME")?
  if !home.starts_with("/") { return Err(failed("HOME must be an absolute path")) }
  let alpine = fp"{home}/alpine"
  let here = Places(root:, lock: root / "image" / hardware.hardware(system.uname()?.machine)?.lock, store: alpine / "store", images: alpine / "images", usr: alpine / "images/.usr")
  here.store.mkdir(parents: true)?
  here.images.mkdir(parents: true)?
  Ok(here)
}

# usr's builder at the pinned revision.
proc checkout_usr(here: Places) -> Result[Unit, Error] {
  let git = here.root / ".tools/bin/git"
  let usr = here.usr
  if !usr.exists()? { run $git clone --quiet $USR $usr }
  if !(run.capture --text $git -C $usr cat-file -e f"{USR_REVISION}^{{commit}}").status.ok { run $git -C $usr fetch --quiet origin }
  run $git -C $usr checkout --quiet --detach $USR_REVISION
  Ok()
}

proc build_disk(here: Places, work: Path, argv: List[Str]) -> Result[Unit, Error] {
  let finish = work / "finish"
  finish.write(disk_archive.finishing_script((here.root / "image/finish.sh").read_text()?, (here.root / "image/boxes.pub").read_text()?)?)?
  run sh (here.usr / "host/alpine/disk.sh") @argv --lock (here.lock) --store (here.store) --finish $finish --work $work
  Ok()
}

proc guests(here: Places, argv: List[Str]) -> Result[Unit, Error] {
  run sh (here.usr / "host/alpine/vm/module.sh") run (here.root / "image/guests.xsh") @argv
  Ok()
}

proc installer(here: Places) -> Result[Path, Error] {
  if !here.lock.exists()? { return Err(failed(f"{here.lock} does not exist; run: make image-lock")) }
  let sha256 = disk_archive.installer_digest(here.lock.read_text()?)?
  let iso = here.store / sha256
  if hash.digest_file(iso, "sha256")?.hex() != sha256 { return Err(failed(f"{iso} does not match its name")) }
  Ok(iso)
}

# The files that a virtual machine can read.
proc share(here: Places, work: Path) -> Result[Path, Error] {
  let shared = work / "shared"
  shared.mkdir()?
  let vm = here.usr / "host/alpine/vm"
  for source in [here.root / "image/boxes.pub", here.root / ".tools/bin/xsh", vm / "seal.xsh", vm / "sealed.xsh"] {
    source.resolve()?.copy(to: shared / source.name())?
  }
  Ok(shared)
}

type Built = {arch: Str, usr: Str, lock_sha256: Str, finish_sha256: Str}

proc build(here: Places, work: Path) -> Result[Unit, Error] {
  let shared = share(here, work)?
  let boxes = bundle.pack(here.root, work)?
  (work / bundle.BUNDLE).rename(to: shared / bundle.BUNDLE)?
  let iso = installer(here)?
  let made = work / "made"
  build_disk(here, work, ["build", "--out", made.display()])?
  let disk = work / disk_archive.DISK
  run qemu-img convert -O raw (made / "disk.qcow2") $disk
  let disk_bytes = disk_archive.importable_size(disk)?
  guests(here, ["complete", work.display(), disk.display(), iso.display(), shared.display()])?
  let image = work / "image"
  image.mkdir()?
  disk_archive.pack(work, image / disk_archive.ARCHIVE)?
  let built = json.read(made / "manifest.json")?.require(Built)?
  let manifest = disk_archive.Manifest(
    arch: built.arch, boxes:, usr: built.usr, iso_sha256: iso.name(), lock_sha256: built.lock_sha256, finish_sha256: built.finish_sha256,
    disk_bytes:, disk_sha256: hash.digest_file(disk, "sha256")?.hex(), archive_sha256: hash.digest_file(image / disk_archive.ARCHIVE, "sha256")?.hex(),
  )
  (image / disk_archive.MANIFEST).write(json.encode(manifest)? + "\n")?
  let kept = here.images / time.format_ms(time.now(), "%Y%m%dT%H%M%SZ", utc: true)?
  image.rename(to: kept)?
  print f"{kept}"
  Ok()
}

proc newest_image(images: Path) -> Result[Path, Error] {
  let kept = [entry.path for entry in fs.children(images)? if rx"^[0-9]{8}T[0-9]{6}Z$".matches(entry.name)] |> sort
  if kept.is_empty() { return Err(failed(f"{images} holds no image; run: make image")) }
  Ok(kept[kept.len() - 1])
}

proc qualify(here: Places, work: Path) -> Result[Unit, Error] {
  let image = newest_image(here.images)?
  print --flush f"qualifying {image}"
  let shared = share(here, work)?
  let iso = installer(here)?
  let ssh = here.root / ".tools/bin/ssh"
  let key = work / "throwaway"
  run (ssh.resolve()?.parent() / "ssh-keygen") -q -t ed25519 -N "" -C throwaway -f $key
  (work / "throwaway.pub").copy(to: shared / "throwaway.pub")?
  let disk = disk_archive.unpack(image, work)?
  guests(here, ["qualify", work.display(), disk.display(), iso.display(), shared.display(), ssh.display(), key.display()])?
  print f"{image} is qualified"
  Ok()
}

proc pack_bundle(here: Places) -> Result[Unit, Error] {
  let bundles = here.images.parent() / "bundles"
  bundles.mkdir(parents: true)?
  let work = fp"{(run.text mktemp -d (bundles / ".work.XXXXXX")).trim()}"
  defer work.remove()
  let commit = bundle.pack(here.root, work)?
  let kept = bundles / f"boxes-{commit}.tar"
  (work / bundle.BUNDLE).rename(to: kept)?
  print f"{hash.digest_file(kept, "sha256")?.hex()}  {kept}"
  Ok()
}

proc main() -> Result[Unit, Error] {
  if args.len() != 1 or args[0] not in ["lock", "build", "qualify", "bundle"] { return Err(failed(USAGE)) }
  let here = places()?
  if args[0] == "bundle" { return pack_bundle(here) }
  checkout_usr(here)?
  let work = fp"{(run.text mktemp -d (here.images / ".work.XXXXXX")).trim()}"
  errdefer { eprint f"image: the files and logs are left in {work}" }
  match args[0] {
    "lock" => build_disk(here, work, ["lock"])?
    "build" => build(here, work)?
    else => qualify(here, work)?
  }
  work.remove()
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"image: {failure.message}"
    exit 1
  }
}
