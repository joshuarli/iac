##! Extract from Google's API descriptions what lib/cloud.xsh needs to know about its kinds of resource.
##! Usage:
##!   bootstrap/pinned xsh tools/cloud_schema.xsh -- schema COMPUTE_JSON IAM_JSON >lib/cloud_compute.json
##!   bootstrap/pinned xsh tools/cloud_schema.xsh -- reduce COMPUTE_JSON >tools/cloud_types.json
##!   bootstrap/pinned xsh tools/cloud_schema.xsh -- types tools/cloud_types.json >lib/cloud_types.xsh
##! They are https://www.googleapis.com/discovery/v1/apis/compute/v1/rest and https://iam.googleapis.com/$discovery/rest?version=v1.
##! The first output records their revisions and the SHA-256 of what they say in canonical order, because Google sends the fields in another
##! order each time. It also lists the requests for those kinds, to which the tests hold the engine.
##! The second is the part of COMPUTE_JSON that the types are made from, so that they can be made again without Google. `types` takes either.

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

pure described(schemas: Map[Any], part: Map[Any]) -> Map[Any] {
  let named = text(part.get("$ref") ?? null)
  let whole = if named == "" { part } else { object(schemas.get(named) ?? null) }
  var out: Map[Any] = {type: text(whole.get("type") ?? null)}
  # What only Google sets needs no more detail.
  if is_output(part) { return {...out, output: true} }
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

# The kinds of resource whose declared fields have a type, by Google's names.
const KINDS = ["Disk", "Firewall", "Image", "Instance", "Network", "Subnetwork"]

# The fields that a declaration may have: those that cost nothing, or whose cost the engine names. Whether others cost something is
# unknown to it. Some that are missing here are never reported, so that they would look changed for good. Records that are not listed have
# every field that a client can set.
const FIELDS: Map[List[Str]] = {
  # An address of one's own choice would be a reserved one, which can cost more.
  AccessConfig: ["name", "networkTier", "type"],
  AttachedDisk: ["autoDelete", "boot", "deviceName", "mode", "source"],
  Disk: ["description", "guestOsFeatures", "labels", "provisionedIops", "provisionedThroughput", "sizeGb", "sourceImage", "type"],
  Duration: ["seconds"],
  Image: ["architecture", "description", "family", "guestOsFeatures", "labels", "rawDisk", "storageLocations"],
  Instance: [
    "canIpForward", "deletionProtection", "description", "disks", "hostname", "labels", "machineType", "metadata",
    "networkInterfaces", "scheduling", "serviceAccounts", "shieldedInstanceConfig", "tags",
  ],
  # Google sets the fingerprints of these anew with each change.
  Metadata: ["items"],
  NetworkInterface: ["accessConfigs", "ipv6AccessConfigs", "network", "networkIP", "nicType", "stackType", "subnetwork"],
  Scheduling: ["automaticRestart", "instanceTerminationAction", "maxRunDuration", "onHostMaintenance", "preemptible", "provisioningModel"],
  Subnetwork: ["description", "ipCidrRange", "ipv6AccessType", "network", "privateIpGoogleAccess", "secondaryIpRanges", "stackType"],
  Tags: ["items"],
}

# Google marks some fields as its own only in their description.
pure is_output(part: Map[Any]) -> Bool {
  (part.get("readOnly") ?? false) == true or "[Output Only]" in text(part.get("description") ?? null)
}

# What decides the type of a field.
pure plain(part: Map[Any]) -> Result[Map[Any], Error] {
  var out: Map[Any] = {}
  for name in ["$ref", "type"] { if name in part { out[name] = part.get(name)? } }
  for name in ["additionalProperties", "items"] { if name in part { out[name] = plain(object(part.get(name)?))? } }
  if "enum" in part { out["enum"] = part.get("enum")? }
  if "properties" in part {
    var fields: Map[Any] = {}
    for {key: name, value: inner} in object(part.get("properties")?) { if !is_output(object(inner)) { fields[name] = plain(object(inner))? } }
    out["properties"] = fields
  }
  Ok(out)
}

pure references(part: Map[Any]) -> List[Str] {
  let named = text(part.get("$ref") ?? null)
  if named != "" { return [named] }
  let parts = [value for {key: inner, value} in part if inner in ["additionalProperties", "items"]] + object(part.get("properties") ?? null).values()
  [name for inner in parts for name in references(object(inner))]
}

# The schemas of the kinds and of all that their fields lead to, with those fields only. Reducing the result again gives the same.
pure reduced(schemas: Map[Any]) -> Result[Map[Any], Error] {
  var out: Map[Any] = {}
  var left = KINDS
  while !left.is_empty() {
    let name = left[0]
    left = left[1..]
    if name in out { continue }
    let given = object(object(schemas.get(name)?).get("properties")?)
    # The name of a resource is declared beside its fields.
    let free = [field for {key: field, value: part} in given if !is_output(object(part)) and !(field == "name" and name in KINDS)]
    var fields: Map[Any] = {}
    for field in FIELDS.get(name) ?? free {
      if field not in free { fail f"{name}.{field} is not a field that a client can set" }
      let part = plain(object(given.get(field)?))?
      fields[field] = part
      left += references(part)
    }
    out[name] = {properties: fields}
  }
  Ok(out)
}

# What a schema of Google's is called here. XSH has a type of its own with that name.
pure called(name: Str) -> Str {
  if name == "Duration" { "RunDuration" } else { name }
}

# The type of a field. `named` is the name for an enumeration or a record that Google gives no name.
pure type_of(part: Map[Any], named: Str) -> Result[Str, Error] {
  if "enum" in part or "properties" in part { return Ok(named) }
  let other = text(part.get("$ref") ?? null)
  if other != "" { return Ok(called(other)) }
  match text(part.get("type") ?? null) {
    "string" => Ok("Str")
    "boolean" => Ok("Bool")
    "integer" => Ok("Int")
    "number" => Ok("Float")
    "array" => Ok(f"List[{type_of(object(part.get("items")?), named)?}]")
    "object" => Ok(f"Map[{type_of(object(part.get("additionalProperties")?), named)?}]")
    other_type => fail f"{named}: no type is known for {other_type}"
  }
}

# The lines that define what `type_of` calls `named`. The values of all enumerations in a module need different names.
pure defined(part: Map[Any], named: Str) -> Result[List[Str], Error] {
  if "enum" in part { return Ok(["", f"enum {named}: Str {"{"}"] + [f"  {named}_{value} = {json.encode(value)?}," for value in part.get("enum")?.require(List[Str])?] + ["}"]) }
  if "properties" in part { return record(object(part.get("properties")?), named) }
  for inner in ["additionalProperties", "items"] { if inner in part { return defined(object(part.get(inner)?), named) } }
  Ok([])
}

# The lines that define a record, after those for its fields.
pure record(fields: Map[Any], named: Str) -> Result[List[Str], Error] {
  var before: List[Str] = []
  var lines = [""] + (if named in KINDS { [f"## What can be declared about a resource of the kind {named}.", f"export type {named} = {"{"}"] } else { [f"type {named} = {"{"}"] })
  for {key: field, value} in fields {
    let part = object(value)
    let inner = f"{named}{field[0..1].upper()}{field[1..]}"
    before += defined(part, inner)?
    lines += [f"  {field}: {type_of(part, inner)?}?,"]
  }
  Ok(before + lines + ["}"])
}

# The text of lib/cloud_types.xsh, from Google's description of Compute Engine or from what was reduced from it.
pure typed_module(document: Map[Any]) -> Result[Str, Error] {
  var lines = [
    "##! What can be declared about Google's resources. A field that is not declared is null.",
    f"##! Made by tools/cloud_schema.xsh from revision {document.get("revision")?.require(Str)?} of Google's description. Do not edit it.",
  ]
  let schemas = reduced(object(document.get("schemas")?))?
  for {key: name, value: schema} in schemas { lines += record(object(object(schema).get("properties")?), called(name))? }
  Ok(lines.join("\n"))
}

proc decoded(source: Path) -> Result[Map[Any], Error] {
  json.decode(source.read_text()?)?.require(Map[Any])
}

# Encoding a map puts its keys in order.
pure digest(document: Map[Any]) -> Result[Str, Error] {
  Ok(hash.sha256(bytes.from_text(json.encode(document)?)).hex())
}

cli main reduce(compute: Path) {
  let document = decoded(compute)?
  let part: Map[Any] = {revision: document.get("revision")?, schemas: reduced(object(document.get("schemas")?))?}
  print (json.encode(part, pretty: true)?)
}

cli main types(compute: Path) {
  print (typed_module(decoded(compute)?)?)
}

cli main schema(compute: Path, iam: Path) {
  let accounts = decoded(iam)?
  let document = decoded(compute)?
  let schemas = object(document.get("schemas") ?? null)
  var found: Map[Any] = {revision: document.get("revision")?, sha256: digest(document)?, iam: {revision: accounts.get("revision")?, sha256: digest(accounts)?}}
  for kind in ["network", "subnetwork", "firewall", "disk", "instance", "image"] {
    found[kind] = described(schemas, object(schemas.get(kind[0..1].upper() + kind[1..])?))
  }
  let named = object(accounts.get("schemas") ?? null)
  found["service-account"] = described(named, object(named.get("ServiceAccount")?))
  let collections = ["networks", "subnetworks", "firewalls", "disks", "instances", "images", "addresses", "globalOperations", "regionOperations", "zoneOperations"]
  found["requests"] = requests(object(document.get("resources") ?? null), collections)?
  print (json.encode(found, pretty: true)?)
}
