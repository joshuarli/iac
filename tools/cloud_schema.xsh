##! Extract from Google's API description what lib/cloud.xsh needs to know about its kinds of resource.
##! It also lists the requests for those kinds, to which the tests hold the engine.
##! Usage: bootstrap/pinned xsh tools/cloud_schema.xsh -- DISCOVERY_JSON >lib/cloud_compute.json
##! DISCOVERY_JSON is https://www.googleapis.com/discovery/v1/apis/compute/v1/rest. The output records its revision and digest.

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

cli main(source: Path) {
  let body = source.read_text()?
  let document = json.decode(body)?.require(Map[Any])?
  let schemas = object(document.get("schemas") ?? null)
  var found: Map[Any] = {revision: document.get("revision")?, sha256: hash.sha256(bytes.from_text(body)).hex()}
  for kind in ["network", "subnetwork", "firewall", "disk", "instance"] {
    found[kind] = described(schemas, object(schemas.get(kind[0..1].upper() + kind[1..])?))
  }
  let collections = ["networks", "subnetworks", "firewalls", "disks", "instances", "globalOperations", "regionOperations", "zoneOperations"]
  found["requests"] = requests(object(document.get("resources") ?? null), collections)?
  print (json.encode(found, pretty: true)?)
}
