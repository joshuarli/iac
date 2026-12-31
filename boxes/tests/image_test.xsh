use bundle
use disk_archive
use hardware
use support
use worker_rules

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
  let names = [hardware.hardware(kind, name)?.lock for kind in [hardware.Host, hardware.Worker] for name in ["x86_64", "aarch64", "arm64"]]
  assert names == ["packages.lock", "packages-aarch64.lock", "packages-aarch64.lock", "packages-worker.lock", "packages-worker-aarch64.lock", "packages-worker-aarch64.lock"]
  assert hardware.hardware(.Host, "riscv64") is Err(_)
}

# The images share parts of the script, so a change that is meant for a leased machine can reach the control host too. After one that is meant for
# the control host, build and qualify its image and take the digest from its manifest.
test the_control_host_is_finished_as_when_it_was_qualified {
  let parts = [(p"image/finish" / part).read_text()? for part in hardware.hardware(.Host, "x86_64")?.finish]
  let script = disk_archive.finishing_script(parts.join(""), p"image/boxes.pub".read_text()?)?
  assert bytes.from_text(script).sha256().hex() == "ccb723625f543b0750ae1f6ec08f2b340ee5ba27eb640b0672286d39a40a6081"
}

const NOW = 1767225600
const TAILNET_KEY = "tskey-auth-kABC-DEF--TLsig/nature="

proc orders() -> Result[Map[Any], Error] {
  Ok({schema: 1, lease: "w-7f3k2m", ends: NOW + 3600, campaign: "manganese", tailnet_key: TAILNET_KEY, exit_node: "threadripper", ssh_keys: [f"ssh-ed25519 {"A".repeat(68)?}"]})
}

test a_worker_accepts_its_orders {
  let boot = worker_rules.accepted(json.encode(orders()?)?, NOW)?
  assert boot.lease == "w-7f3k2m" and boot.ends == NOW + 3600 and boot.exit_node == "threadripper"
  assert worker_rules.accepted(json.encode(orders()?.set("exit_node", null))?, NOW)?.exit_node == null
}

test a_worker_refuses_orders_that_are_wrong_and_never_repeats_them {
  let good = orders()?
  let key = f"ssh-ed25519 {"A".repeat(68)?}"
  let wrong: List[Map[Any]] = [
    good.set("schema", 2), good.set("lease", "w-7f3k2m\n"), good.set("lease", "w-7f3k2m; reboot"), good.set("campaign", "$(reboot)"),
    good.set("tailnet_key", "tskey-client-kABC-DEF"), good.set("tailnet_key", f"{TAILNET_KEY} --ssh"), good.set("exit_node", "--ssh"),
    good.set("ssh_keys", []), good.set("ssh_keys", [f"command=\"reboot\" {key}"]), good.set("ssh_keys", [f"{key}\n{key}"]),
    good.set("ends", NOW), good.set("ends", NOW + 700000), good.set("ends", "soon"), good.set("run", "reboot"), good.remove("ends"),
  ]
  for text in [json.encode(orders)? for orders in wrong] + ["", "[]", "null", "#!/bin/sh"] {
    match worker_rules.accepted(text, NOW) {
      Ok(_) => fail f"accepted {text}"
      Err(failure) => assert TAILNET_KEY not in failure.message and "reboot" not in failure.message
    }
  }
}

const SECOND = 1000000000

test a_lease_ends_by_whichever_clock_says_so_first {
  let boot = 50 * SECOND
  let end = worker_rules.end_of(NOW + 600, NOW * 1000, boot)
  assert worker_rules.left(end, NOW * 1000, boot) == 600 * SECOND
  assert worker_rules.left(end, (NOW - 7200) * 1000, boot + 100 * SECOND) == 500 * SECOND
  assert worker_rules.left(end, (NOW + 550) * 1000, boot + 100 * SECOND) == 50 * SECOND
}

test a_worker_drains_two_minutes_before_its_end_or_when_it_is_taken_back {
  let boot = 1000 * SECOND
  assert worker_rules.drain_of(null, 121 * SECOND, null, boot) == null
  let ended = worker_rules.drain_of(null, 120 * SECOND, null, boot)
  assert ended == worker_rules.Drain(reason: .Ended, off: 1120 * SECOND)
  let notice = worker_rules.Notice(reason: .Spot, seconds: worker_rules.NOTICE)
  let spot = worker_rules.drain_of(null, 3600 * SECOND, notice, boot)
  assert spot == worker_rules.Drain(reason: .Spot, off: 1110 * SECOND)
  assert worker_rules.drain_of(spot, 3595 * SECOND, notice, boot + 5 * SECOND) == spot
  assert worker_rules.drain_of(null, 30 * SECOND, worker_rules.Notice(reason: .Rebalance, seconds: worker_rules.NOTICE), boot) == worker_rules.Drain(reason: .Rebalance, off: 1030 * SECOND)
}

test a_worker_understands_azure {
  assert worker_rules.decoded("e30=\n") == Ok("{}")
  for wrong in ["{}", "/w=="] { assert worker_rules.decoded(wrong) is Err(_) }
  assert worker_rules.azure_notice("{\"DocumentIncarnation\": 1, \"Events\": []}") == Ok(null)
  assert worker_rules.azure_notice("{\"Events\": [{\"EventType\": \"Freeze\"}, {\"EventType\": \"Reboot\"}]}") == Ok(null)
  let notice = worker_rules.azure_notice("{\"Events\": [{\"EventType\": \"Freeze\"}, {\"EventType\": \"Preempt\", \"EventStatus\": \"Started\"}]}")?
  assert worker_rules.drain_of(null, 3600 * SECOND, notice, 0) == worker_rules.Drain(reason: .Spot, off: 20 * SECOND)
  assert worker_rules.azure_notice("") is Err(_)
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
    run tar -xp -f (dir / bundle.BUNDLE) -C $elsewhere
    let data = support.data_directory(dir)?
    let home = elsewhere / "opt/boxes"
    for entry in [home, home / "bin", home / "bin/boxes", home / "boxes/.tools/bin/xsh"] {
      assert entry.metadata()?.mode % 512 == 0o755, entry.display()
    }
    assert (home / "boxes/boxes.xsh").metadata()?.mode % 512 == 0o644
    let made = support.boxes_of(home, data, ["new", "box", "--template", "native"])?
    assert made.code == 0
    assert "git version" in support.boxes_of(home, data, ["exec", "box", "--", (home / "boxes/.tools/bin/git").display(), "--version"])?.stdout
    assert support.boxes_of(home, data, ["rm", "box"])?.code == 0
    assert "/var/lib/boxes" in (elsewhere / "usr/local/bin/boxes").read_text()?
    assert (run.capture --text test -x (elsewhere / bundle.HOURLY)).status.ok
  }
}
