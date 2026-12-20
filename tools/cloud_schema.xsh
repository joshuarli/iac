##! Extract from Google's API descriptions what lib/cloud.xsh needs to know about its kinds of resource.
##! It also lists the requests for those kinds, to which the tests hold the engine.
##! Usage: bootstrap/pinned xsh tools/cloud_schema.xsh -- COMPUTE_JSON IAM_JSON >lib/cloud_compute.json
##! They are https://www.googleapis.com/discovery/v1/apis/compute/v1/rest and https://iam.googleapis.com/$discovery/rest?version=v1.
##! The output records their revisions and digests.

pure object(value: Any) -> Map[Any] {
  let none: Map[Any] = {}
  match value {
    fields is Map[Any] => fields
    else => none
  }
}

pure text(value: Any) -> Str {
  match value {
    found is Str => found
    else => ""
  }
}

# Google marks some fields as its own only in their description.
pure described(schemas: Map[Any], part: Map[Any]) -> Map[Any] {
  let output = (part.get("readOnly") ?? false) == true or "[Output Only]" in text(part.get("description") ?? null)
  let named = text(part.get("$ref") ?? null)
  let whole = if named == "" { part } else { object(schemas.get(named) ?? null) }
  var out: Map[Any] = {type: text(whole.get("type") ?? null)}
  # What only Google sets needs no more detail.
  if output { return {...out, output: true} }
  let properties = object(whole.get("properties") ?? null)
  if !properties.is_empty() {
    var fields: Map[Any] = {}
    for {key: name, value: inner} in properties { fields[name] = described(schemas, object(inner)) }
    out = {...out, fields: fields}
  }
  # A map with names that the client chooses, such as labels.
  if "additionalProperties" in whole { out = {...out, values: described(schemas, object(whole.get("additionalProperties") ?? null))} }
  if "items" in whole { out = {...out, items: described(schemas, object(whole.get("items") ?? null))} }
  out
}

# "METHOD PATH" and the names that may go in its address.
pure requests(resources: Map[Any], names: List[Str]) -> Result[Map[Any], Error] {
  var found: Map[Any] = {}
  for name in names {
    for {key: _name, value: inner} in object(object(resources.get(name)?).get("methods") ?? null) {
      let method = object(inner)
      found[f"{text(method.get("httpMethod")?)} {text(method.get("path")?)}"] = object(method.get("parameters") ?? null).keys() |> sort
    }
  }
  Ok(found)
}

cli main(compute: Path, iam: Path) {
  let body = compute.read_text()?
  let account = iam.read_text()?
  let accounts = json.decode(account)?.require(Map[Any])?
  let document = json.decode(body)?.require(Map[Any])?
  let schemas = object(document.get("schemas") ?? null)
  var found: Map[Any] = {revision: document.get("revision")?, sha256: hash.sha256(bytes.from_text(body)).hex(), iam: {revision: accounts.get("revision")?, sha256: hash.sha256(bytes.from_text(account)).hex()}}
  for kind in ["network", "subnetwork", "firewall", "disk", "instance", "image"] {
    found[kind] = described(schemas, object(schemas.get(kind[0..1].upper() + kind[1..])?))
  }
  let named = object(accounts.get("schemas") ?? null)
  found["service-account"] = described(named, object(named.get("ServiceAccount")?))
  let collections = ["networks", "subnetworks", "firewalls", "disks", "instances", "images", "globalOperations", "regionOperations", "zoneOperations"]
  found["requests"] = requests(object(document.get("resources") ?? null), collections)?
  print (json.encode(found, pretty: true)?)
}
