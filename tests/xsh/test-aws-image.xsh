use aws
use aws_api
use aws_image
use aws_leftovers
use aws_xml
use tests.support.fake_aws

const BLOCK = 524288

# A disk of a little more than five blocks. Two are zeros, and have to be written all the same.
proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_aws.begin(dir)
  let zeros = bytes.zero(BLOCK)?
  let parts = [b"boot".repeat(BLOCK / 4)?, zeros, b"\x00\x00\x00a".repeat(BLOCK / 4)?, zeros, b"root".repeat(BLOCK / 4)?, b"end"]
  (dir / "disk").write(bytes.concat(parts))
  Ok(dir)
}

proc place() -> aws_api.Place {
  aws_api.Place(world: fake_aws.world(), access: fake_aws.ACCESS, region: fake_aws.REGION)
}

proc of(kind: Str) -> Result[List[Map[Any]], Error] {
  Ok([item.shown for item in fake_aws.memory()?.made.values() if item.kind == kind])
}

# There is the image, with one snapshot under it that is the disk, and nothing else.
proc right(dir: Path, name: Str, id: Str) {
  let images = of("image")?
  let snapshots = of("snapshot")?
  assert f"{name}: {images.len()} {snapshots.len()}" == f"{name}: 1 1"
  assert aws_xml.text_at(images[0], "imageId") == id and aws_xml.text_at(snapshots[0], "status") == "completed"
  let snapshot = aws_xml.text_at(snapshots[0], "snapshotId")
  assert aws_xml.text_at(aws_xml.list_at(images[0], "blockDeviceMapping")[0], "ebs/snapshotId") == snapshot
  let kept = [file.name for file in fs.files(dir / snapshot)] |> sort
  assert f"{name}: {kept.join(" ")}" == f"{name}: 0 1 2 3 4 5"
  for index in kept {
    let offset = index as Int * BLOCK
    let length = if index == "5" { 3 } else { BLOCK }
    let block = bytes.read_at(dir / snapshot / index, 0, BLOCK)?
    assert block[0..length] == bytes.read_at(dir / "disk", offset, length)? and block[length..BLOCK] == bytes.zero(BLOCK - length)?
  }
  assert fake_aws.memory()?.wrong == []
}

proc fail_with(faults: List[fake_aws.Fault]) {
  fake_aws.know({...fake_aws.memory()?, faults: faults})
}

test a_disk_becomes_an_image_once { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let image = aws_image.upload(place(), dir / "disk", "x86_64")?
    right(dir, "first", image.id)
    let form = fake_aws.memory()?.forms.get("RegisterImage")?
    let expected: Map[Str] = {
      Architecture: "x86_64", BootMode: "uefi", EnaSupport: "true", ImdsSupport: "v2.0", VirtualizationType: "hvm", RootDeviceName: "/dev/xvda", "BlockDeviceMapping.1.DeviceName": "/dev/xvda",
      "BlockDeviceMapping.1.Ebs.VolumeType": "gp3", Name: image.name,
    }
    for {key: name, value} in expected { assert f"{name}={form.get(name) ?? "nothing"}" == f"{name}={value}" }
    let before = fake_aws.memory()?.asked.len()
    assert aws_image.upload(place(), dir / "disk", "x86_64")? == image and fake_aws.memory()?.asked.len() == before + 1
    # The same bytes for the other architecture are another image.
    assert aws_image.upload(place(), dir / "disk", "aarch64")?.id != image.id
    let left = aws.leftovers(fake_aws.world(), fake_aws.ACCESS)?
    assert [item.kind for item in left] == ["image", "image"]
    for item in left { aws_leftovers.remove(place(), item) }
    assert of("image")? == [] and of("snapshot")? == []
  }
}

proc steps(ctx: TestContext) -> Result[Int, Error] {
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let _ = aws_image.upload(place(), dir / "disk", "x86_64")?
    fake_aws.memory()?.asked.len()
  }
}

test every_answer_of_an_upload_can_be_lost { |ctx|
  let count = steps(ctx)?
  assert count > 9
  for step in range(count) {
    for how in ["lost", "unsent", "InternalError 500", "RequestThrottledException 400"] {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AWS: dir, HOME: dir}) {
        fail_with([fake_aws.Fault(action: "*", after: step, how:)])
        right(dir, f"{step} {how}", aws_image.upload(place(), dir / "disk", "x86_64")?.id)
      }
    }
  }
}

test an_upload_can_be_cut_off_after_every_request { |ctx|
  for step in range(steps(ctx)?) {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AWS: dir, HOME: dir}) {
      fail_with([fake_aws.Fault(action: "*", after: step, how: "unsent") for _ in range(100)])
      if let Ok(_) = aws_image.upload(place(), dir / "disk", "x86_64") { fail f"it was not cut off at {step}" }
      fail_with([])
      right(dir, f"cut off at {step}", aws_image.upload(place(), dir / "disk", "x86_64")?.id)
    }
  }
}

test a_failed_upload_leaves_nothing { |ctx|
  for action in ["PutSnapshotBlock", "CompleteSnapshot"] {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AWS: dir, HOME: dir}) {
      fail_with([fake_aws.Fault(action:, after: 0, how: "AccessDeniedException 403")])
      let done = aws_image.upload(place(), dir / "disk", "x86_64")
      assert (if let Err(failure) = done { aws_api.code_of(failure) } else { "" }) == "AccessDeniedException"
      assert of("snapshot")? == [] and of("image")? == []
    }
  }
}

test what_is_no_disk_is_not_uploaded { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    (dir / "empty").write("")
    let wishes: Map[Str] = {empty: "x86_64", disk: "riscv64", missing: "x86_64"}
    for {key: name, value: arch} in wishes {
      if let Ok(_) = aws_image.upload(place(), dir / name, arch) { fail f"{name} was uploaded" }
    }
    assert fake_aws.memory()?.asked == []
  }
}
