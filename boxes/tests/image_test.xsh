use bundle
use disk_archive
use hardware
use support

const PUBLIC_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFake boxes"

test the_finishing_script_takes_exactly_one_public_key {
  let script = disk_archive.finishing_script("key='@AUTHORIZED_KEY@'\n", PUBLIC_KEY + "\n")?
  assert script == f"key='{PUBLIC_KEY}'\n"
  assert disk_archive.finishing_script("key='@AUTHORIZED_KEY@'\n", "ssh-ed25519 AAAA it's") is Err(_)
  assert disk_archive.finishing_script("key='@AUTHORIZED_KEY@'\n", f"{PUBLIC_KEY}\n{PUBLIC_KEY}\n") is Err(_)
  assert disk_archive.finishing_script("no place for it\n", PUBLIC_KEY) is Err(_)
}

test the_committed_lock_names_one_installer_image {
  assert disk_archive.installer_digest(p"image/packages.lock".read_text()?)?.count_chars() == 64
}

test an_image_is_built_only_for_a_known_architecture {
  let names = [hardware.hardware(name)?.lock for name in ["x86_64", "aarch64", "arm64"]]
  assert names == ["packages.lock", "packages-aarch64.lock", "packages-aarch64.lock"]
  assert hardware.hardware("riscv64") is Err(_)
}

# An image's directory, made the way the build makes it.
proc packed_image(dir: Path) -> Result[Path, Error] {
  let image = dir / "image"
  image.mkdir()?
  let disk = dir / disk_archive.DISK
  run truncate -s 1G $disk
  let disk_sha256 = hash.digest_file(disk, "sha256")?.hex()
  disk_archive.pack(dir, image / disk_archive.ARCHIVE)?
  let archive_sha256 = hash.digest_file(image / disk_archive.ARCHIVE, "sha256")?.hex()
  let manifest = disk_archive.Manifest(arch: "x86_64", boxes: "", usr: "", iso_sha256: "", lock_sha256: "", finish_sha256: "", disk_bytes: 1073741824, disk_sha256:, archive_sha256:)
  (image / disk_archive.MANIFEST).write(json.encode(manifest)?)?
  disk.remove()?
  Ok(image)
}

test an_archive_has_the_import_format_and_unpacks_to_the_same_disk {
  if disk_archive.gnu_tar() is Err(_) { test.skip("images are packed with GNU tar, which is not here") }
  tempdir dir {
    let image = packed_image(dir)?
    let header = dir / "header"
    run sh -c "gzip -dc \"$1\" 2>/dev/null | head -c 512 >\"$2\"" sh (image / disk_archive.ARCHIVE) $header
    assert header.read_bytes()?.slice(0, length: 9) == b"disk.raw\0"
    assert header.read_bytes()?.slice(257, length: 8) == b"ustar  \0"
    assert disk_archive.unpack(image, dir)? == dir / "disk.raw"
  }
}

test an_archive_that_differs_from_its_manifest_is_refused {
  if disk_archive.gnu_tar() is Err(_) { test.skip("images are packed with GNU tar, which is not here") }
  tempdir dir {
    let image = packed_image(dir)?
    let archive = image / disk_archive.ARCHIVE
    archive.write(bytes.concat([archive.read_bytes()?, b"\0"]))?
    assert disk_archive.unpack(image, dir) is Err(_)
    assert !(dir / "disk.raw").exists()?
  }
}

test a_disk_that_is_not_whole_gibibytes_is_refused {
  tempdir dir {
    let disk = dir / "disk.raw"
    run truncate -s 1025M $disk
    assert disk_archive.importable_size(disk) is Err(_)
  }
}

test the_bundle_holds_a_boxes_that_runs_elsewhere {
  if disk_archive.gnu_tar() is Err(_) { test.skip("images are packed with GNU tar, which is not here") }
  tempdir dir {
    let commit = bundle.pack(fs.cwd()?, dir)?
    assert commit.count_chars() == 40
    let elsewhere = dir / "root"
    elsewhere.mkdir()?
    run tar -x -f (dir / bundle.BUNDLE) -C $elsewhere
    let data = support.data_directory(dir)?
    let home = elsewhere / "opt/boxes"
    let made = support.boxes_of(home, data, ["new", "box", "--template", "native"])?
    assert made.code == 0
    assert "git version" in support.boxes_of(home, data, ["exec", "box", "--", (home / "boxes/.tools/bin/git").display(), "--version"])?.stdout
    assert support.boxes_of(home, data, ["rm", "box"])?.code == 0
    assert "/var/lib/boxes" in (elsewhere / "usr/local/bin/boxes").read_text()?
    assert (run.capture --text test -x (elsewhere / bundle.HOURLY)).status.ok
  }
}
