use aws_xml
use azure_image
use azure_leftovers
use tests.support.fake_azure

const MIB = 1048576
const PAGES = 4 * MIB
const LAST = 20 * MIB

# A disk of a little more than nine MiB, of which the second four are zeros.
proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_azure.begin(dir)
  (dir / "disk").write(bytes.concat([b"boot".repeat(MIB)?, bytes.zero(PAGES)?, b"root".repeat(MIB / 4)?, b"end"]))
  Ok(dir)
}

proc upload(dir: Path, arch = "x86_64") -> Result[Str, Error] {
  azure_image.upload(fake_azure.place(), dir / "disk", arch)
}

proc count(kind: Str) -> Result[Int, Error] {
  Ok([1 for item in fake_azure.memory()?.items.values() if item.kind == kind].len())
}

proc change(faults: List[fake_azure.Fault]) {
  fake_azure.know({...fake_azure.memory()?, faults: faults})
}

# What was written is the disk and a footer, without the zeros.
proc right(dir: Path) {
  let written = [file.name.byte_slice(5) as Int for file in fs.files(dir) if file.name.starts_with("page-")] |> sort |> collect()
  assert written == [0, 2 * PAGES, LAST]
  assert (dir / "page-0").read_bytes()? == bytes.read_at(dir / "disk", 0, PAGES)?
  let end = (dir / f"page-{2 * PAGES}").read_bytes()?
  assert end.len() == MIB + 512 and end[0..MIB + 3] == bytes.read_at(dir / "disk", 2 * PAGES, MIB + 3)? and end[MIB + 3..end.len()] == bytes.zero(509)?
  assert fake_azure.memory()?.wrong == []
}

test a_disk_becomes_an_image_once { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let name = upload(dir)?
    right(dir)
    assert azure_image.is_for(name, "x86_64") and !azure_image.is_for(name, "aarch64")
    assert count("disk")? == 0 and count("version")? == 1
    let form = fake_azure.memory()?.forms.get("put disk")?
    assert aws_xml.at(form, "properties/creationData/uploadSizeBytes") == LAST + 512 and aws_xml.text_at(form, "properties/supportedCapabilities/architecture") == "x64"
    let parts = aws_xml.list_at(fake_azure.memory()?.forms.get("put deployment")?, "properties/template/resources")
    assert aws_xml.text_at(parts[1], "properties/osState") == "Specialized" and aws_xml.text_at(parts[1], "properties/hyperVGeneration") == "V2"
    assert "NVMe" in json.encode(parts[1])?
    let before = fake_azure.memory()?.asked.len()
    assert upload(dir)? == name and "put disk" not in fake_azure.memory()?.asked[before..fake_azure.memory()?.asked.len()]
    # The same bytes for the other architecture are another image.
    assert upload(dir, arch: "aarch64")? != name and count("version")? == 2
    let left = azure_leftovers.leftovers(fake_azure.place())?
    assert [item.kind for item in left] == ["image", "image"] and left[0].hourly == 136987
    for item in left { azure_leftovers.remove(fake_azure.place(), item) }
    assert count("version")? == 0
  }
}

test an_upload_that_is_interrupted_can_be_repeated_and_leaves_nothing { |ctx|
  for how in ["dead", "lost", "unsent", "InternalServerError 500", "AuthorizationFailed 403"] {
    var after = 0
    var going = true
    while going {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
        change([fake_azure.Fault(request: "*", after:, how:)])
        let first = upload(dir)
        going = if how == "dead" { first is Err(_) } else { fake_azure.memory()?.faults.is_empty() }
        change([])
        let _ = upload(dir)?
        assert f"{how} {after}: {count("disk")?} {count("version")?}" == f"{how} {after}: 0 1"
        right(dir)
        after += 1
      }
    }
    assert after > 15
  }
}

test what_fails_after_azure_accepted_it_leaves_no_disk { |ctx|
  for request in ["put disk", "open disk", "close disk", "put deployment"] {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
      change([fake_azure.Fault(request:, after: 0, how: "later InternalExecutionError")])
      if let Err(failure) = upload(dir) { assert "InternalExecutionError" in failure.message } else { fail f"{request} failed, and nobody said so" }
      assert f"{request} {count("disk")?}" == f"{request} 0"
      let _ = upload(dir)?
      assert count("version")? == 1 and count("disk")? == 0
    }
  }
}

test nothing_is_uploaded_of_what_cannot_be_an_image { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    (dir / "empty").write(b"")
    assert azure_image.upload(fake_azure.place(), dir / "empty", "x86_64") is Err(_)
    assert upload(dir, arch: "riscv64") is Err(_)
    assert fake_azure.memory()?.asked == []
  }
}

# The fields are those of https://learn.microsoft.com/en-us/windows/win32/vstor/about-vhd
test the_footer_is_that_of_a_fixed_disk { |_|
  let id = b"0123456789abcdef"
  let found = azure_image.footer(20 * MIB, id)?
  assert found.len() == 512 and found[0..8] == b"conectix" and found[16..24] == b"\xff\xff\xff\xff\xff\xff\xff\xff" and found[68..84] == id
  assert bytes.unpack_be(found, 8, offset: 40)? == 20 * MIB and bytes.unpack_be(found, 8, offset: 48)? == 20 * MIB and bytes.unpack_be(found, 4, offset: 60)? == 2
  assert found[56..60] == b"\xff\xff\x10\xff"
  let sum = bytes.unpack_be(found, 4, offset: 64)?
  let rest = [byte for byte in bytes.concat([found[0..64], found[68..512]])] |> fold(0) { |total, byte| total + byte }
  assert sum == 4294967295 - rest
}
