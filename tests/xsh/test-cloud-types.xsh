use cloud

# What `types` of tools/cloud_schema.xsh makes of a description, or what it says if it makes nothing.
proc made(source: Path) -> Result[Str, Error] {
  let root = fs.cwd()?
  let out = run.capture --text sh ${root / "bootstrap/pinned"} xsh ${root / "tools/cloud_schema.xsh"} -- types $source ?
  Ok(if out.status.ok { out.stdout } else { out.stderr })
}

proc read(name: Str) -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / name).read_text()?)?.require(Map[Any])
}

# A description with these fields in the disk, in place of its own if they have the same name.
pure with_disk(document: Map[Any], fields: Map[Any]) -> Result[Map[Any], Error] {
  let schemas = document.get("schemas")?.require(Map[Any])?
  var properties = schemas.get("Disk")?.require(Map[Any])?.get("properties")?.require(Map[Any])?
  for {key: name, value: part} in fields { properties[name] = part }
  Ok(document.set("schemas", schemas.set("Disk", {properties: properties})))
}

test the_committed_types_are_what_the_generator_makes { |_ctx|
  let source = fs.cwd()? / "tools/cloud_types.json"
  assert made(source)? == (fs.cwd()? / "lib/cloud_types.xsh").read_text()?, "run: sh bootstrap/pinned xsh tools/cloud_schema.xsh -- types tools/cloud_types.json >lib/cloud_types.xsh"
  assert read("tools/cloud_types.json")?.get("revision")? == read("lib/cloud_compute.json")?.get("revision")?
}

test only_what_a_client_can_set_decides_the_types { |ctx|
  let source = read("tools/cloud_types.json")?
  let before = made(fs.cwd()? / "tools/cloud_types.json")?
  let place = test.temp_dir(ctx)? / "compute.json"
  let more = with_disk(source, {
    status: {type: "string", enum: ["READY"], description: "[Output Only] The status."},
    provisionedIops: {type: "string", format: "int64"},
    type: {type: "string", description: "The type of the disk."},
  })?
  place.write_atomic(json.encode(more)?)?
  assert made(place)? == before
  place.write_atomic(json.encode(with_disk(source, {type: {type: "string", enum: ["SLOW", "FAST"]}})?)?)?
  assert "type: DiskType?" in made(place)?
}

test a_description_that_cannot_give_the_types_is_refused { |ctx|
  let source = read("tools/cloud_types.json")?
  let place = test.temp_dir(ctx)? / "compute.json"
  let output: Map[Any] = {type: "string", readOnly: true}
  for case in [
    {part: output, says: "Disk.type is not a field that a client can set"},
    {part: output.set("readOnly", false).set("type", "any"), says: "DiskType: no type is known for any"},
  ] {
    place.write_atomic(json.encode(with_disk(source, {type: case.part})?)?)?
    let said = made(place)?
    assert case.says in said, said
  }
}

test a_value_that_google_does_not_list_is_refused { |_ctx|
  let schema = read("lib/cloud_compute.json")?
  let body = (fs.cwd()? / "tests/fixtures/cloud/compare/declared.toml").read_text()?
  let _ = cloud.declared(schema, body)?
  for case in [
    {from: "\"INGRESS\"", to: "\"INGRES\"", says: "firewall/iac-trial-ssh: schema check failed at direction: "},
    {from: "\"REGIONAL\"", to: "\"regional\"", says: "network/iac-trial-net: schema check failed at routingConfig.routingMode: "},
    {from: "\"IPV4_ONLY\"\nprivate", to: "\"IPV4\"\nprivate", says: "subnetwork/iac-trial-subnet: schema check failed at stackType: "},
    {from: "family =", to: "architecture = \"AMD64\"\nfamily =", says: "image/iac-trial-image: schema check failed at architecture: "},
    {from: "boot = true", to: "boot = true, mode = \"READ\"", says: "instance/iac-trial-vm: schema check failed at disks[0].mode: "},
  ] {
    match cloud.declared(schema, body.replace(case.from, with: case.to)) {
      Ok(_) => { assert false, f"accepted {case.to}" }
      Err(failure) => { assert failure.message.starts_with(case.says), failure.message }
    }
  }
}
