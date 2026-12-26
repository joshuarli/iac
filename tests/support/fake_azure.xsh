##! A pretended Azure over the same effect that real requests go through. It keeps everything in the directory that IAC_FAKE_AZURE names, checks each request
##! against Azure's own specification and against what the role of inventory/cloud/azure-role.json allows, and fails as `faults` there says. Its clock moves
##! when someone waits, and with each request.

use aws_xml
use azure_api
use google_login
use stamp

## The variable naming the pretended Azure's directory.
export const VARIABLE = "IAC_FAKE_AZURE"
## The subscription that it is.
export const SUBSCRIPTION = "11111111-2222-4333-8444-555555555555"
## Its tenant.
export const TENANT = "aaaaaaaa-2222-4333-8444-555555555555"
## The service principal that signs in there.
export const CLIENT = "cccccccc-2222-4333-8444-555555555555"
## The secret of that.
export const SECRET = "se~cret.Value+1/2"
## The region that has machines.
export const REGION = "eastus2"
## The token of the service principal.
export const TOKEN = "robot.token"
## The token of the owner for the Resource Manager.
export const OWNER = "owner.token"
## The token of the owner for Graph.
export const OWNER_GRAPH = "owner.graph"
## The secret address of a disk that is open for writing.
export const ADDRESS = "https://md-impexp-1.z1.blob.storage.azure.net/abcd/abcd?sv=2018-03-28&sr=b&sig=do-not-show"
## Where it begins: 2027-01-01.
export const START = 1798761600000

## What goes wrong with the next request of a name, or with any if it is `*`, once `after` of them went through. `how` is `lost` if it is done but the answer does
## not come, `unsent` if it does not arrive, `dead` if nothing arrives from then on, `later` and a code if it is accepted and then fails, or a code and a status.
export type Fault = {request: Str, after: Int, how: Str}

## A resource group. `gone` is when its deletion ends, or zero.
export type Place = {name: Str, region: Str, tags: Map[Str], at: Int, gone: Int}

## A resource. `power` is that of a machine, or the state of a disk.
export type Item = {kind: Str, group: Str, at: Int, power: Str, shown: Map[Any]}

## A deployment. Its resources come into being at `due`, or at first only fail then with `code`.
export type Deployment = {group: Str, due: Int, state: Str, code: Str, resources: List[Map[Any]]}

## A scheduled action.
export type End = {at: Int, machine: Str, state: Str}

## A long-running operation on a disk.
export type Operation = {due: Int, code: Str, output: Map[Any]}

## Everything it knows. `lag` is how many milliseconds pass until something new is listed, `full` the sizes without capacity, `missed` the ends that were due but did not
## happen, `used` the actions that were needed, `asked` the name of every request, `forms` the last body of each, and `wrong` what Azure would not understand.
export type Known = {
  clock: Int, next: Int, lag: Int, state: Str, quota: Str, full: List[Str], quotas: Map[Int], spot_price: Str, role: List[Str], faults: List[Fault],
  groups: Map[Place], items: Map[Item], deployments: Map[Deployment], ends: Map[End], nets: Map[Int], operations: Map[Operation], providers: Map[Str], graph: Map[Map[Any]],
  used: List[Str], asked: List[Str], forms: Map[Map[Any]], wrong: List[Str],
}

type Rule = {action: Str, also: List[Str], method: Str, path: Str, version: Str, query: List[Str], required: List[Str], params: Map[Str]}
type Rules = {source: Str, requests: Map[Rule]}
type Listed = {source: Str, items: List[Map[Any]]}
# A request as it was understood. `names` are those in its path.
type Asked = {name: Str, path: Str, names: Map[Str], query: Map[Str], body: Map[Any], owner: Bool}
# What comes back, and what is known then. A `code` is an error.
type Outcome = {known: Known, status: Int, code: Str, message: Str, headers: Map[Str], body: Any}

const NUMBERED = rx"[.][0-9]+(?=[.]|$)"
const TAGGED = rx"(^|[.])tags[.].*$"
const SECRET_VALUE = rx"[.]parameters[.][^.]+[.]value$"
const HALF_HOUR = 1800000
const DAY = 86400000
# The kinds of resources by what they are called in the names of requests, and their lists.
const LISTS: Map[Str] = {machines: "machine", disks: "disk", snapshots: "snapshot", addresses: "address", versions: "version"}

proc directory() -> Path {
  fp"{env.get(VARIABLE) ?? ""}"
}

## Everything it knows now.
export proc memory() [env, fs, error] -> Result[Known, Error] {
  json.decode((directory() / "known.json").read_text()?)?.require()
}

## Replace what it knows, as time or someone else would.
export proc know(next: Known) [env, fs, error] -> Result[Unit, Error] {
  # Whoever is stopped in the middle of this leaves what was known before.
  let partial = directory() / "known.partial"
  partial.write(json.encode(next)?)
  partial.rename(to: directory() / "known.json", overwrite: true)
}

## A new account in a directory that has been paid for, with room for 32 vCPUs of each kind, and nothing in it.
export proc begin(place: Path) [env, fs, error] -> Result[Unit, Error] {
  let role = json.decode(p"inventory/cloud/azure-role.json".read_text()?)?
  let fresh = Known(
    clock: START, next: 1, lag: 0, state: "Enabled", quota: "PayAsYouGo_2014-09-01", full: [],
    quotas: {cores: 32, lowPriorityCores: 32, StandardDadsv7Family: 32, StandardDpdsv6Family: 32, standardBSFamily: 32}, spot_price: "0.168538",
    role: [aws_xml.text_at({it: action}, "it") for action in aws_xml.list_at(role, "actions")],
    faults: [], groups: {}, items: {}, deployments: {}, ends: {}, nets: {}, operations: {}, providers: {}, graph: {}, used: [], asked: [], forms: {}, wrong: [],
  )
  (place / "known.json").write(json.encode(fresh)?)
}

pure ok(known: Known, body: Any, status = 200, headers: Map[Str] = {}) -> Outcome {
  Outcome(known:, status:, code: "", message: "", headers:, body:)
}

pure no(known: Known, code: Str, message: Str = "It is so.", status = 400) -> Outcome {
  Outcome(known:, status:, code:, message:, headers: {}, body: null)
}

pure missing(known: Known, path: Str) -> Outcome {
  no(known, "ResourceNotFound", f"The Resource '{path}' was not found.", 404)
}

proc when_is(at: Int) -> Str {
  time.format_ms(at, "%Y-%m-%dT%H:%M:%SZ", utc: true) ?? ""
}

pure text(value: Any, path: Str) -> Str {
  aws_xml.text_at(value, path)
}

pure fields_at(value: Any, name: Str) -> Map[Any] {
  aws_xml.at(value, name).require(Map[Any]) ?? {}
}

pure with_item(known: Known, id: Str, item: Item) -> Known {
  {...known, next: known.next + 1, items: known.items.set(id.lower(), item)}
}

pure without(known: Known, ids: List[Str]) -> Known {
  {...known, items: {[id]: item for {key: id, value: item} in known.items if id not in [one.lower() for one in ids]}}
}

# A resource as Azure shows it, with more of its properties.
proc shown_as(known: Known, id: Str, body: Map[Any], more: Map[Any]) -> Map[Any] {
  let properties: Map[Any] = {...fields_at(body, "properties"), provisioningState: "Succeeded", timeCreated: when_is(known.clock), ...more}
  {...body, id: id, name: id.split("/")[-1], properties: properties}
}

proc sizes() -> Result[List[Map[Any]], Error] {
  Ok(json.decode(p"tests/fixtures/azure/skus.json".read_text()?)?.require(Listed)?.items)
}

pure capability(size: Any, name: Str) -> Int {
  for one in aws_xml.list_at(size, "capabilities") { return text(one, "value").parse_int() ?? 0 when text(one, "name") == name }
  0
}

pure is_on(item: Item) -> Bool {
  item.kind == "machine" and item.power in ["starting", "running", "stopped"]
}

pure is_spot(item: Item) -> Bool {
  text(item.shown, "properties/priority") == "Spot"
}

# How many vCPUs are used of a quota: that of Spot, that of the region, or that of a family.
pure used_of(known: Known, all: List[Map[Any]], quota: Str) -> Int {
  var used = 0
  for item in known.items.values() {
    if is_on(item) {
      for size in all {
        let counts = if is_spot(item) { quota == "lowPriorityCores" } else { quota == "cores" or quota == text(size, "family") }
        if text(size, "name") == text(item.shown, "properties/hardwareProfile/vmSize") and counts { used += capability(size, "vCPUs") }
      }
    }
  }
  used
}

# What a machine lacks to start, as a code of Azure's, or an empty text.
proc lacking(known: Known, body: Map[Any]) -> Result[Str, Error] {
  let all = sizes()?
  let name = text(body, "properties/hardwareProfile/vmSize")
  let spot = text(body, "properties/priority") == "Spot"
  let found = [size for size in all if text(size, "name") == name]
  return Ok("InvalidParameter") when found.is_empty()
  return Ok("SkuNotAvailable") unless aws_xml.list_at(found[0], "restrictions").is_empty()
  return Ok("AzureSpotFeatureNotEnabledForSubscription") when spot and known.quota.starts_with("FreeTrial")
  for quota in if spot { ["lowPriorityCores"] } else { ["cores", text(found[0], "family")] } {
    return Ok("QuotaExceeded") when used_of(known, all, quota) + capability(found[0], "vCPUs") > (known.quotas.get(quota) ?? 0)
  }
  return Ok("SpotPriceGreaterThanProvidedMaxPrice") when spot and (json.encode(aws_xml.at(body, "properties/billingProfile/maxPrice")) ?? "") < known.spot_price
  let image = known.items.get(text(body, "properties/storageProfile/imageReference/id").lower())
  return Ok("ImageNotFound") when image is Err(_)
  for network in aws_xml.list_at(body, "properties/networkProfile/networkInterfaces") { return Ok("NotFound") unless text(network, "id").lower() in known.items }
  Ok(if name in known.full { "AllocationFailed" } else { "" })
}

# When an auto-shutdown will happen that is set now. Azure needs half an hour for it: https://learn.microsoft.com/en-us/azure/virtual-machines/auto-shutdown-vm
pure next_shutdown(now: Int, at: Str) -> Int {
  let today = now / DAY * DAY + (at.byte_slice(0, length: 2).parse_int() ?? 0) * 3600000 + (at.byte_slice(2).parse_int() ?? 0) * 60000
  if today > now + HALF_HOUR { today } else { today + DAY }
}

# Make or change one resource. A code says why not.
proc put(known: Known, name: Str, id: Str, body: Map[Any]) -> Result[Outcome, Error] {
  let kind = name.replace("put ", with: "")
  let words = id.split("/")
  let group = words[4].lower()
  let fresh = Item(kind:, group:, at: known.clock, power: "", shown: {})
  match kind {
    "machine" => {
      let code = lacking(known, body)?
      return Ok(no(known, code, f"The machine cannot be: {code}.", 409)) when code != ""
      let disk_id = id.replace("/virtualMachines/", with: "/disks/")
      let disk = shown_as(known, disk_id, {location: text(body, "location"), sku: {name: "Premium_LRS"}}, {diskSizeGB: aws_xml.at(body, "properties/storageProfile/osDisk/diskSizeGB"), diskState: "Attached"})
      # Its user data is never shown: https://learn.microsoft.com/en-us/azure/virtual-machines/user-data
      let shown = body.set("properties", fields_at(body, "properties").remove("userData"))
      let next = with_item(known, disk_id, {...fresh, kind: "disk", shown: disk})
      Ok(ok(with_item(next, id, {...fresh, power: "starting", shown: shown_as(known, id, shown, {})}), null))
    }
    "address" => {
      let own = if text(body, "properties/publicIPAddressVersion") == "IPv6" { f"2603:1030:c0::{known.next}" } else { f"20.0.0.{known.next}" }
      Ok(ok(with_item(known, id, {...fresh, shown: shown_as(known, id, body, {ipAddress: own})}), null))
    }
    "schedule" => {
      let on = text(body, "properties/status") == "Enabled"
      return Ok(no(known, "TargetNotFound", "There is no such machine.", 404)) unless text(body, "properties/targetResourceId").lower() in known.items
      let nets = if on { known.nets.set(id.lower(), next_shutdown(known.clock, text(body, "properties/dailyRecurrence/time"))) } else { known.nets.remove(id.lower()) }
      let next = with_item(known, id, {...fresh, shown: shown_as(known, id, body, {})})
      Ok(ok({...next, nets: nets}, next.items.get(id.lower())?.shown))
    }
    "interface" => {
      let first = aws_xml.list_at(body, "properties/ipConfigurations")[0]
      return Ok(no(known, "InvalidRequestFormat", "The first configuration must be one of IPv4.")) unless text(first, "properties/privateIPAddressVersion") == "IPv4"
      for one in aws_xml.list_at(body, "properties/ipConfigurations") {
        let subnet = text(one, "properties/subnet/id")
        let network = subnet.split("/subnets/")[0].lower()
        let out = text(one, "properties/publicIPAddress/id").lower()
        return Ok(no(known, "InvalidResourceReference", "There is no such network or address.")) when network not in known.items or (out != "" and out not in known.items)
      }
      Ok(ok(with_item(known, id, {...fresh, shown: shown_as(known, id, body, {})}), null))
    }
    "version" => {
      let source = known.items.get(text(body, "properties/storageProfile/osDiskImage/source/id").lower())
      return Ok(no(known, "InvalidParameter", "The disk is not there or still open for writing.")) unless source is Ok(_) and source?.power == "Unattached"
      let shown = shown_as(known, id, body, {storageProfile: {osDiskImage: {sizeInGB: 2}}, publishingProfile: fields_at(body, "properties/publishingProfile").set("publishedDate", when_is(known.clock))})
      Ok(ok(with_item(known, id, {...fresh, shown: shown}), null))
    }
    else => Ok(ok(with_item(known, id, {...fresh, shown: shown_as(known, id, body, {})}), null))
  }
}

# A deployment comes to its end: what it can make is made, in order, until something fails.
proc finished(known: Known, key: Str, deployment: Deployment) -> Result[Known, Error] {
  var next = known
  var code = deployment.code
  for resource in deployment.resources {
    # A fault is meant for the last and most important one.
    if code == "" or text(resource, "type") != "Microsoft.Compute/virtualMachines" {
      let made = put(next, text(resource, "request"), text(resource, "id"), fields_at(resource, "body"))?
      if made.code != "" { code = made.code } else { next = made.known }
    }
    break when code != "" and text(resource, "type") == "Microsoft.Compute/virtualMachines"
  }
  Ok({...next, deployments: next.deployments.set(key, {...deployment, code: code, state: if code == "" { "Succeeded" } else { "Failed" }, resources: []})})
}

pure off(known: Known, machine: Str) -> Known {
  guard let item = known.items.get(machine) else { return known }
  {...known, items: known.items.set(machine, {...item, power: "deallocated"})}
}

# What time does.
proc later(known: Known) -> Result[Known, Error] {
  var next = known
  for {key, value: deployment} in known.deployments {
    if deployment.state == "Running" and known.clock >= deployment.due { next = finished(next, key, deployment)? }
  }
  for {key: id, value: end} in next.ends {
    if end.state == "Scheduled" and next.clock >= end.at {
      next = off(next, end.machine)
      next = {...next, ends: next.ends.set(id, {...end, state: "Succeeded"})}
    }
  }
  for {key: id, value: at} in next.nets {
    if next.clock >= at {
      let target = if let Ok(net) = next.items.get(id) { text(net.shown, "properties/targetResourceId").lower() } else { "" }
      next = off(next, target)
      next = {...next, nets: next.nets.set(id, at + DAY)}
    }
  }
  for {key: name, value: group} in next.groups {
    if group.gone > 0 and next.clock >= group.gone {
      next = {
        ...next, groups: next.groups.remove(name), items: {[id]: item for {key: id, value: item} in next.items if item.group != name},
        deployments: {[key]: one for {key, value: one} in next.deployments if one.group != name},
      }
    }
  }
  for {key: id, value: item} in next.items {
    if item.kind == "machine" and next.state != "Enabled" { next = off(next, id) } else if item.kind == "machine" and item.power == "starting" and next.clock >= item.at + 10000 {
      next = {...next, items: next.items.set(id, {...item, power: "running"})}
    }
  }
  Ok(next)
}

# A list as Azure gives it: in parts of two.
pure paged(known: Known, asked: Asked, items: List[Any]) -> Outcome {
  let start = (asked.query.get("$skiptoken") ?? "0").parse_int() ?? 0
  let some = items[start..if start + 2 < items.len() { start + 2 } else { items.len() }]
  let more = asked.query.set("$skiptoken", f"{start + 2}")
  let body: Map[Any] = {value: some}
  ok(known, if start + 2 < items.len() { body.set("nextLink", f"{azure_api.MANAGER}{asked.path}?{google_login.encoded(more)}") } else { body })
}

pure group_shown(group: Place) -> Map[Any] {
  {
    id: f"/subscriptions/{SUBSCRIPTION}/resourceGroups/{group.name}", name: group.name, location: group.region, tags: group.tags,
    properties: {provisioningState: if group.gone > 0 { "Deleting" } else { "Succeeded" }},
  }
}

# A machine as the list shows it, which has its power state only if that is all that is asked for.
pure listed(item: Item, query: Map[Str]) -> Any {
  if "statusOnly" in query {
    {id: text(item.shown, "id").upper(), name: text(item.shown, "name"), properties: {instanceView: {statuses: [{code: "ProvisioningState/succeeded"}, {code: f"PowerState/{item.power}"}]}}}
  } else { item.shown }
}

# Take a resource of a template apart: https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/syntax#resources
pure resolved(value: Any, parameters: Map[Any]) -> Any {
  match value {
    word is Str => {
      return value unless word.starts_with("[")
      return aws_xml.at(parameters, f"{word.split("'")[1]}/value") when word.starts_with("[parameters('")
      if word.starts_with("[json('") { json.decode(word.split("'")[1]) ?? null } else { "an expression that is not known here" }
    }
    held is Map[Any] => {
      let out = {[key]: resolved(inner, parameters) for {key, value: inner} in held}
      out
    }
    items is List[Any] => {
      let out = [resolved(item, parameters) for item in items]
      out
    }
    else => value
  }
}

pure resource_id(group: Str, kind: Str, name: Str) -> Str {
  let kinds = kind.split("/")
  let names = name.split("/")
  f"/subscriptions/{SUBSCRIPTION}/resourceGroups/{group}/providers/{kinds[0]}/{[f"{kinds[index + 1]}/{names[index]}" for index in range(names.len())].join("/")}"
}

# What each resource of a template is as a request of its own, or what is wrong with the template.
pure unfolded(rules: Rules, asked: Asked) -> Result[List[Map[Any]], Error] {
  let group = asked.names.get("resourceGroupName")?
  let all = aws_xml.list_at(asked.body, "properties/template/resources")
  let ids = [resource_id(group, text(one, "type"), text(one, "name")) for one in all]
  Ok(collect {
    for index in range(all.len()) {
      let fields = resolved(all[index], fields_at(asked.body, "properties/parameters")).require(Map[Any])?
      let {name, ..} = routed(rules, "PUT", ids[index])?
      let rule = rules.requests.get(name)?
      let body = fields.remove("type").remove("name").remove("apiVersion").remove("dependsOn")
      let mistake = broken(rule, body)
      fail f"{name}: {mistake}" when mistake != ""
      fail f"{name}: the version is {text(fields, "apiVersion")}" when text(fields, "apiVersion") != rule.version
      for one in aws_xml.list_at(fields, "dependsOn") { fail f"{name}: it needs what is not made before it" unless one in ids[..index] }
      yield {type: text(fields, "type"), request: name, id: ids[index], body: body}
    }
  })
}

# The sign-in, as https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-client-creds-grant-flow has it.
pure signed(known: Known, form: Map[Str]) -> Outcome {
  let right: Map[Str] = {client_id: CLIENT, client_secret: SECRET, grant_type: "client_credentials", scope: "https://management.azure.com/.default"}
  return {...no(known, "", "", 401), body: {error: "invalid_client", error_description: "AADSTS7000215: Invalid client secret provided. Trace ID: x"}} unless form == right
  ok(known, {token_type: "Bearer", expires_in: 3599, access_token: TOKEN})
}

# What only the owner asks for: resource providers and rights.
proc governed(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let {names, body, path, ..} = asked
  match asked.name {
    "provider" => {
      let at = known.providers.get(names.get("resourceProviderNamespace")?) ?? "NotRegistered"
      Ok(ok(known, {registrationState: if at.starts_with("until ") { if known.clock >= at.byte_slice(6) as Int { "Registered" } else { "Registering" } } else { at }}))
    }
    "register" => Ok(ok({...known, providers: known.providers.set(names.get("resourceProviderNamespace")?, f"until {known.clock + 12000}")}, {}))
    "role" => Ok(if let Ok(found) = known.graph.get(path) { ok(known, found) } else { no(known, "RoleDefinitionDoesNotExist", "It does not exist.", 404) })
    "put role" => Ok(ok({...known, graph: known.graph.set(path, body), role: [text({it: one}, "it") for one in aws_xml.list_at(aws_xml.list_at(body, "properties/permissions")[0], "actions")]}, body, 201))
    "put assignment" => {
      let there = true in [text(one, "id") == text(body, "properties/principalId") for one in known.graph.values()]
      return Ok(no(known, "PrincipalNotFound", "It does not exist in the directory.")) unless there
      let whole: Map[Any] = {properties: fields_at(body, "properties").set("scope", names.get("scope")?)}
      Ok(ok({...known, graph: known.graph.set(path, whole)}, whole, 201))
    }
    else => {
      let principal = wanted(asked.query.get("$filter")?, "principalId")[0]
      let found: List[Any] = [one for {key, value: one} in known.graph if "/roleAssignments/" in key and text(one, "properties/principalId") == principal]
      Ok(ok(known, {value: found}))
    }
  }
}

# Graph, as far as applications and service principals go: https://learn.microsoft.com/en-us/graph/api/application-upsert
proc graph(known: Known, asked: Asked, token: Str) -> Result[Outcome, Error] {
  return Ok(no(known, "InvalidAuthenticationToken", "", 401)) unless token == OWNER_GRAPH
  let nothing = no(known, "Request_ResourceNotFound", "It does not exist.", 404)
  let key = asked.path.split(")")[0] + ")"
  let there: Map[Any] = known.graph.get(key) ?? {}
  match asked.name {
    "graph GET applications" | "graph GET servicePrincipals" => Ok(if there.is_empty() { nothing } else { ok(known, there) })
    "graph PATCH applications" => Ok(ok({...known, graph: known.graph.set(key, {passwordCredentials: [], ...there, ...asked.body, id: "object-1", appId: CLIENT})}, {}, 201))
    "graph PATCH servicePrincipals" => {
      return Ok(nothing) unless key == f"servicePrincipals(appId='{CLIENT}')"
      Ok(ok({...known, graph: known.graph.set(key, {...there, ...asked.body, id: "principal-1", appId: CLIENT})}, {}, 201))
    }
    "graph POST applications/addPassword" => {
      let all = aws_xml.list_at(there, "passwordCredentials")
      # The first is the one that can sign in here. The secret of another is never of use.
      let secret = if all.is_empty() { SECRET } else { f"other{SECRET}" }
      let made: Map[Any] = {keyId: f"key-{all.len()}", hint: secret.byte_slice(0, length: 3), endDateTime: aws_xml.at(asked.body, "passwordCredential/endDateTime")}
      Ok(ok({...known, graph: known.graph.set(key, there.set("passwordCredentials", [@all, made]))}, made.set("secretText", secret)))
    }
    "graph POST applications/removePassword" => {
      let left = [one for one in aws_xml.list_at(there, "passwordCredentials") if text(one, "keyId") != text(asked.body, "keyId")]
      Ok(ok({...known, graph: known.graph.set(key, there.set("passwordCredentials", left))}, null, 204))
    }
    else => fail f"there is no {asked.name}"
  }
}

# How a body breaks the specification, or an empty text.
pure broken(rule: Rule, body: Map[Any]) -> Str {
  let flat = flattened("", body)
  let names = [named(name) for name in flat.keys()]
  for name in rule.required {
    # Something in a list is needed only where the list has something.
    let within_list = name.split(".N.")[0]
    let expected = ".N." not in name or true in [one.starts_with(f"{within_list}.N") for one in names]
    return f"{name} is missing" when expected and true not in [one == name or one.starts_with(f"{name}.") for one in names]
  }
  for {key: name, value} in flat {
    let kind = rule.params.get(named(name)) ?? ""
    let plain = json.encode(value) ?? ""
    let is_text = plain.starts_with("\"")
    let right = match kind {
      "" => false
      "object" => true
      "string" => is_text
      "integer" => !is_text and plain.parse_int() is Ok(_)
      "number" => !is_text and plain not in ["true", "false", "null"]
      "boolean" => plain in ["true", "false"]
      else => is_text and plain.replace("\"", with: "") in kind.split("|")
    }
    return f"{name}={plain} is not {if kind == "" { "a parameter" } else { kind }}" unless right
  }
  ""
}

pure named(name: Str) -> Str {
  let plain = NUMBERED.replace(name, with: ".N")
  return "properties.template" when plain == "properties.template"
  return SECRET_VALUE.replace(plain, with: ".parameters.*.value") when SECRET_VALUE.matches(plain)
  if TAGGED.matches(plain) { f"{plain.split("tags.")[0]}tags.*" } else { plain }
}

pure flattened(prefix: Str, value: Any) -> Map[Any] {
  let dot = if prefix == "" { "" } else { "." }
  return {[prefix]: value} when prefix == "properties.template"
  match value {
    held is Map[Any] => {
      let out = {[key]: inner for {key: name, value: one} in held for {key, value: inner} in flattened(f"{prefix}{dot}{name}", one)}
      out
    }
    items is List[Any] => {
      let out = {[key]: inner for index in range(items.len()) for {key, value: inner} in flattened(f"{prefix}{dot}{index}", items[index])}
      out
    }
    else => {
      let out: Map[Any] = {[prefix]: value}
      out
    }
  }
}

type Route = {name: Str, names: Map[Str]}

# Which request a method and a path are, and the names in the path.
pure routed(rules: Rules, method: Str, path: Str) -> Result[Route, Error] {
  let all = path.split("/")
  for {key: name, value: rule} in rules.requests {
    if rule.method == method {
      let scoped = rule.path.starts_with("/{scope}/")
      let steps = (if scoped { rule.path.byte_slice(8) } else { rule.path }).split("/")
      if (scoped and all.len() > steps.len()) or all.len() == steps.len() {
        let have = all[all.len() - steps.len()..all.len()]
        let same = [index for index in range(1, steps.len()) if steps[index].lower() == have[index].lower() or steps[index].starts_with("{")]
        if same.len() == steps.len() - 1 {
          let found = {[steps[index].replace("{", with: "").replace("}", with: "")]: have[index] for index in same if steps[index].starts_with("{")}
          return Ok(Route(name:, names: found.set("scope", all[0..all.len() - steps.len() + 1].join("/"))))
        }
      }
    }
  }
  fail f"there is no request {method} {path}"
}

pure pairs(query: Str) -> Map[Str] {
  {[pair.split("=")[0].percent_decode() ?? ""]: pair.split("=")[1].replace("+", with: " ").percent_decode() ?? "" for pair in query.split("&") if "=" in pair}
}

# The value that a filter such as `name eq 'value'` wants.
pure wanted(filter: Str, name: Str) -> List[Str] {
  [part.split("'")[0] for part in filter.split(f"{name} eq '")[1..filter.split(f"{name} eq '").len()]]
}

# Begin something that ends some seconds later.
pure operation(known: Known, region: Str, code: Str, output: Map[Any]) -> Outcome {
  let id = f"op-{known.next}"
  let url = f"{azure_api.MANAGER}/subscriptions/{SUBSCRIPTION}/providers/Microsoft.Compute/locations/{region}/DiskOperations/{id}?api-version=2025-01-02"
  let next = {...known, next: known.next + 1, operations: known.operations.set(id, Operation(due: known.clock + 3000, code:, output:))}
  ok(next, null, 202, {"azure-asyncoperation": url, location: f"{url}&monitor=true"})
}

pure in_group(known: Known, name: Str) -> Bool {
  if let Ok(group) = known.groups.get(name.lower()) { group.gone == 0 } else { false }
}

# What happened to an end, as Azure reports it.
proc end_shown(known: Known, id: Str) -> Map[Any] {
  guard let end = known.ends.get(id) else { return {errorCode: "OperationNotFound", errorDetails: "There is no such operation."} }
  {resourceId: end.machine, operation: {operationId: id, resourceId: end.machine, opType: "Deallocate", deadline: when_is(end.at), deadlineType: "InitiateAt", state: end.state}}
}

proc computed(known: Known, asked: Asked, code: Str) -> Result[Outcome, Error] {
  let {body, name, ..} = asked
  match name {
    "submit end" => {
      let machine = text({it: aws_xml.list_at(body, "resources/ids")[0]}, "it").lower()
      return Ok(ok(known, {results: [{resourceId: machine, errorCode: code, errorDetails: "It was made to fail."}]})) when code != ""
      return Ok(ok(known, {results: [{resourceId: machine, errorCode: "ResourceNotFound", errorDetails: "There is no such machine."}]})) unless machine in known.items
      let id = f"end-{known.next}"
      let at = (stamp.parse(text(body, "schedule/deadline")) ?? 0) * 1000
      return Ok(no(known, "InvalidDeadline", "It must be ahead, and not more than 14 days.")) when at < known.clock or at > known.clock + 14 * DAY
      let next = {...known, next: known.next + 1, ends: known.ends.set(id, End(at:, machine:, state: "Scheduled"))}
      Ok(ok(next, {results: [end_shown(next, id)]}))
    }
    "ends" => Ok(ok(known, {results: [end_shown(known, text({it: id}, "it")) for id in aws_xml.list_at(body, "operationIds")]}))
    else => {
      var next = known
      let ids = [text({it: id}, "it") for id in aws_xml.list_at(body, "operationIds")]
      for id in ids {
        if let Ok(end) = known.ends.get(id) { if end.state == "Scheduled" and code == "" { next = {...next, ends: next.ends.set(id, {...end, state: "Cancelled"})} } }
      }
      Ok(ok(next, {results: [end_shown(next, id) for id in ids]}))
    }
  }
}

proc answered(known: Known, rules: Rules, asked: Asked, code: Str) -> Result[Outcome, Error] {
  let {names, body, path, query, name, ..} = asked
  let group = names.get("resourceGroupName") ?? ""
  let id = path.lower()
  let writes = name.starts_with("put ") or name in ["submit end", "open disk"]
  return Ok(no(known, "ReadOnlyDisabledSubscription", "The subscription is disabled and therefore marked as read only.", 409)) when writes and known.state != "Enabled"
  return Ok(no(known, "ResourceGroupNotFound", f"Resource group '{group}' could not be found.", 404)) when group != "" and name not in ["group", "put group", "delete group"] and group.lower() not in known.groups
  return Ok(no(known, "ResourceGroupBeingDeleted", f"The resource group '{group}' is in deprovisioning state.", 409)) when writes and group != "" and group.lower() in known.groups and !in_group(known, group)
  match name {
    "subscription" => Ok(ok(known, {subscriptionId: SUBSCRIPTION, displayName: "it", state: known.state, subscriptionPolicies: {quotaId: known.quota, spendingLimit: if known.quota.starts_with("FreeTrial") { "On" } else { "Off" }}}))
    "groups" => {
      let found: List[Any] = [
        group_shown(one) for one in known.groups.values()
        if one.at + known.lag <= known.clock and (one.tags.get(wanted(query.get("$filter")?, "tagName")[0]) ?? "") == wanted(query.get("$filter")?, "tagValue")[0]
      ]
      Ok(paged(known, asked, found))
    }
    "group" => Ok(if let Ok(found) = known.groups.get(group.lower()) { ok(known, group_shown(found)) } else { no(known, "ResourceGroupNotFound", "It could not be found.", 404) })
    "put group" => {
      let tags = fields_at(body, "tags").require(Map[Str])?
      let old = known.groups.get(group.lower())
      return Ok(no(known, "InvalidResourceGroupLocation", "It is somewhere else.", 409)) when old is Ok(_) and old?.region != text(body, "location")
      let made = Place(name: group, region: text(body, "location"), tags:, at: if let Ok(before) = old { before.at } else { known.clock }, gone: 0)
      Ok(ok({...known, groups: known.groups.set(group.lower(), made)}, group_shown(made), if old is Ok(_) { 200 } else { 201 }))
    }
    "delete group" => {
      guard let found = known.groups.get(group.lower()) else { return Ok(no(known, "ResourceGroupNotFound", "It could not be found.", 404)) }
      let gone = if found.gone > 0 { found.gone } else { known.clock + (if "forceDeletionTypes" in query { 20000 } else { 200000 }) }
      let url = f"{azure_api.MANAGER}/subscriptions/{SUBSCRIPTION}/operationresults/x"
      Ok(ok({...known, groups: known.groups.set(group.lower(), {...found, gone: gone})}, null, 202, {location: url}))
    }
    "put tags" => {
      let found = known.groups.get(names.get("scope")?.split("/")[-1].lower())?
      let given = fields_at(body, "properties/tags").require(Map[Str])?
      let tags: Map[Str] = if text(body, "operation") == "Merge" { {...found.tags, ...given} } else { {[key]: value for {key, value} in found.tags if (given.get(key) ?? "") != value} }
      Ok(ok({...known, groups: known.groups.set(found.name.lower(), {...found, tags: tags})}, {properties: {tags: tags}}))
    }
    "deployment" => {
      guard let found = known.deployments.get(id) else { return Ok(no(known, "DeploymentNotFound", "It could not be found.", 404)) }
      let inner = json.encode({error: {code: found.code, message: f"Innermost: {found.code}."}})?
      let reason: Any = if found.state == "Failed" {
        {code: "DeploymentFailed", message: "At least one resource deployment operation failed.", details: [{code: "Conflict", message: inner}]}
      } else { null }
      Ok(ok(known, {id: path, properties: {provisioningState: found.state, error: reason}}))
    }
    "put deployment" => {
      if let Ok(there) = known.deployments.get(id) { return Ok(no(known, "DeploymentActive", "The deployment cannot be saved, because it is active.", 409)) when there.state == "Running" }
      guard let resources = unfolded(rules, asked) else { |failure|
        return Ok(no({...known, wrong: [@known.wrong, failure.message]}, "InvalidTemplate", failure.message))
      }
      let made = Deployment(group: group.lower(), due: known.clock + 15000, state: "Running", code:, resources:)
      Ok(ok({...known, deployments: known.deployments.set(id, made)}, {id: path, properties: {provisioningState: "Accepted"}}, 201))
    }
    "usages" => {
      let all = sizes()?
      let found: List[Any] = [{unit: "Count", currentValue: used_of(known, all, quota), limit: limit, name: {value: quota, localizedValue: quota}} for {key: quota, value: limit} in known.quotas]
      Ok(paged(known, asked, found))
    }
    "skus" => Ok(paged(known, asked, if wanted(query.get("$filter")?, "location")[0] == REGION { [size for size in sizes()?] } else { [] }))
    "put disk" => {
      let made = Item(kind: "disk", group: group.lower(), at: known.clock, power: "ReadyToUpload", shown: shown_as(known, path, body, {diskSizeGB: 1, diskState: "ReadyToUpload"}))
      Ok(operation(if code == "" { with_item(known, id, made) } else { known }, text(body, "location"), code, made.shown))
    }
    "open disk" | "close disk" => {
      let disk = path.split(if name == "open disk" { "/beginGetAccess" } else { "/endGetAccess" })[0]
      guard let there = known.items.get(disk.lower()) else { return Ok(missing(known, disk)) }
      let opens = name == "open disk"
      let power = if opens { "ActiveUpload" } else if there.power == "ActiveUpload" { "Unattached" } else { there.power }
      let next = if code == "" { with_item(known, disk, {...there, power: power}) } else { known }
      Ok(operation(next, text(there.shown, "location"), code, if opens { {accessSAS: ADDRESS} } else { {} }))
    }
    "disk operation" => {
      let found = known.operations.get(names.get("operationId")?)?
      return Ok(ok(known, {name: "op", status: "InProgress"}, 200, {"retry-after": "2"})) when known.clock < found.due
      Ok(ok(known, if found.code == "" { {name: "op", status: "Succeeded", properties: {output: found.output}} } else { {name: "op", status: "Failed", error: {code: found.code, message: f"Innermost: {found.code}."}} }))
    }
    "delete disk" | "delete snapshot" | "delete version" => {
      guard let there = known.items.get(id) else { return Ok(ok(known, null, 204)) }
      return Ok(no(known, "OperationNotAllowed", "The disk is open or in use.", 409)) when there.power in ["ActiveUpload", "Attached"]
      Ok(ok(without(known, [id]), null, 202))
    }
    "machines" | "disks" | "snapshots" | "addresses" | "versions" => {
      let kind = LISTS.get(name)?
      let found = [
        listed(item, query) for {key, value: item} in known.items
        if item.kind == kind and item.at + known.lag <= known.clock and (name != "versions" or key.starts_with(id))
      ]
      return Ok(missing(known, path)) when name == "versions" and found.is_empty()
      Ok(paged(known, asked, found))
    }
    "submit end" | "ends" | "cancel ends" => computed(known, asked, code)
    "put schedule" => put(known, name, path, body)
    else => Ok(if let Ok(item) = known.items.get(id) { ok(known, item.shown) } else { missing(known, path) })
  }
}

# What the role does not allow of a request, or an empty text.
pure denied(known: Known, actions: List[Str]) -> Str {
  for action in actions { return action unless action in known.role }
  ""
}

pure needed(rules: Rules, asked: Asked) -> List[Str] {
  let own = rules.requests.get(asked.name) ?? Rule(action: "", also: [], method: "", path: "", version: "", query: [], required: [], params: {})
  let inner = if asked.name == "put deployment" { [text(one, "request") for one in unfolded(rules, asked) ?? []] } else { [] }
  [own.action, @own.also, @[action for name in inner for action in [rules.requests.get(name)?.action, @rules.requests.get(name)?.also]]]
}

pure reply(outcome: Outcome) -> azure_api.Reply {
  let body: Any = if outcome.code == "" { outcome.body } else { {error: {code: outcome.code, message: outcome.message}} }
  azure_api.Reply(outcome.status, outcome.headers, if body == null { b"" } else { bytes.from_text(json.encode(body) ?? "") })
}

# Take the first fault that is meant for this request, and count down the ones that come later.
type Struck = {how: Str, left: List[Fault]}
pure struck(faults: List[Fault], name: Str) -> Struck {
  var how = ""
  let left = collect {
    for fault in faults {
      let meant = fault.request in [name, "*"]
      if meant and how == "" and fault.after == 0 {
        how = fault.how
        yield fault when how == "dead"
      } else if meant and fault.after > 0 { yield {...fault, after: fault.after - 1} } else { yield fault }
    }
  }
  Struck(how:, left:)
}

proc managed(rules: Rules, method: Str, address: Str, token: Str, body: Bytes) -> Result[Asked, Error] {
  let path = address.split("?")[0].byte_slice(azure_api.MANAGER.byte_len())
  let query = pairs(if "?" in address { address.split("?")[1] } else { "" })
  let {name, names} = routed(rules, method, path)?
  let rule = rules.requests.get(name)?
  fail f"{name}: the version is {query.get("api-version") ?? "missing"}" when (query.get("api-version") ?? "") != rule.version
  for key in query.keys() { fail f"{name}: there is no {key}" unless key in ["api-version", "$skiptoken", "monitor", @rule.query] }
  let given: Map[Any] = if body.is_empty() { {} } else { json.decode(body as Str)?.require()? }
  let mistake = broken(rule, given)
  fail f"{name}: {mistake}" when mistake != ""
  fail f"{name}: nobody knows the token" unless token in [TOKEN, OWNER]
  fail f"{name}: only the owner may ask that" when rule.action == "" and token != OWNER
  Ok(Asked(name:, path:, names:, query:, body: given, owner: token == OWNER))
}

# The requests that do not go to the Resource Manager.
proc elsewhere(method: Str, address: Str, body: Bytes) -> Result[Asked, Error] {
  let query = pairs(if "?" in address { address.split("?")[1] } else { "" })
  let path = address.split("?")[0]
  if path == f"https://login.microsoftonline.com/{TENANT}/oauth2/v2.0/token" {
    let form = pairs(body as Str)
    return Ok(Asked(name: "sign in", path:, names: form, query:, body: {}, owner: false))
  }
  if path == "https://prices.azure.com/api/retail/prices" { return Ok(Asked(name: "prices", path:, names: {}, query:, body: {}, owner: false)) }
  if address == f"{ADDRESS}&comp=page" and method == "PUT" { return Ok(Asked(name: "write", path:, names: {}, query:, body: {}, owner: false)) }
  if path.starts_with("https://graph.microsoft.com/v1.0/") {
    return Ok(Asked(name: f"graph {method} {path.byte_slice(33).split("(")[0]}{if path.ends_with("Password") { path.split(")")[1] } else { "" }}", path: path.byte_slice(33), names: {}, query:, body: if body.is_empty() { {} } else { json.decode(body as Str)?.require()? }, owner: true))
  }
  fail f"there is no request {method} {path}"
}

proc priced(known: Known, asked: Asked) -> Result[Outcome, Error] {
  let filter = asked.query.get("$filter")?
  let all = json.decode(p"tests/fixtures/azure/prices.json".read_text()?)?.require(Listed)?.items
  let names = ["armRegionName", "serviceName", "armSkuName", "productName", "skuName"]
  let items: List[Any] = [
    item for item in all
    if false not in [wanted(filter, name).is_empty() or text(item, name) in wanted(filter, name) for name in names] and ("contains(meterName, 'Snapshots')" not in filter or "Snapshots" in text(item, "meterName"))
  ]
  let start = (asked.query.get("$skip") ?? "0") as Int
  let body: Map[Any] = {Items: items[start..if start + 2 < items.len() { start + 2 } else { items.len() }], NextPageLink: null}
  Ok(ok(known, if start + 2 < items.len() { body.set("NextPageLink", f"{asked.path}?{google_login.encoded(asked.query.set("$skip", f"{start + 2}"))}") } else { body }))
}

proc written(known: Known, headers: Map[Str], body: Bytes) -> Result[Outcome, Error] {
  let open = true in [item.power == "ActiveUpload" for item in known.items.values()]
  return Ok(no(known, "AuthenticationFailed", "", 403)) unless open
  let bounds = headers.get("x-ms-range")?.replace("bytes=", with: "").split("-")
  let start = bounds[0] as Int
  let right = bounds[1] as Int - start + 1 == body.len() and start % 512 == 0 and body.len() % 512 == 0 and body.len() <= 4194304
  return Ok(no({...known, wrong: [@known.wrong, "write: the range is wrong"]}, "InvalidPageRange", "", 416)) unless right and (headers.get("content-md5") ?? "") == hash.md5(body).base64()
  (directory() / f"page-{start}").write(body)
  Ok(ok(known, null, 201))
}

## Answer one request, as azure_api.Send.
export proc send(method: Str, url: Str, headers: List[azure_api.Header], body: Bytes) [env, fs, net, time, error] -> Result[azure_api.Reply, Error] {
  let held = fs.lock(directory() / "lock")?
  defer { fs.unlock(held) }
  let before = memory()?
  let rules = json.decode(p"tests/fixtures/azure/requests.json".read_text()?)?.require(Rules)?
  let given = {[header.name]: header.value for header in headers}
  if method == "POST" and body.is_empty() and (given.get("content-length") ?? "") != "0" { return Ok(azure_api.Reply(411, {}, b"")) }
  let token = (given.get("authorization") ?? "").replace("Bearer ", with: "")
  let to_manager = url.starts_with(azure_api.MANAGER)
  guard let asked = if to_manager { managed(rules, method, url, token, body) } else { elsewhere(method, url, body) } else { |failure|
    know({...before, wrong: [@before.wrong, failure.message]})
    fail failure.message
  }
  let needs = if asked.owner or !to_manager { [] } else { needed(rules, asked) }
  let {how, left} = struck(before.faults, asked.name)
  let now = later({
    ...before, clock: before.clock + 50, faults: left, asked: [@before.asked, asked.name], forms: before.forms.set(asked.name, asked.body),
    used: [@before.used, @[action for action in needs if action not in before.used]],
  })?
  if how in ["unsent", "dead"] {
    know(now)
    fail f"no connection to {url}"
  }
  let words = how.split(" ")
  if how not in ["", "lost"] and words[0] != "later" {
    know(now)
    let refused = reply(no(now, words[0], "It was made to fail.", words[1] as Int))
    return Ok(if words.len() > 2 { {...refused, headers: {"retry-after": words[2]}} } else { refused })
  }
  let lacks = denied(now, needs)
  let outcome = if lacks != "" { no(now, "AuthorizationFailed", f"It does not have authorization to perform action '{lacks}'.", 403) } else if to_manager {
    if asked.name in ["provider", "register", "role", "put role", "assignments", "put assignment"] { governed(now, asked)? } else { answered(now, rules, asked, if words[0] == "later" { words[1] } else { "" })? }
  } else if asked.name == "sign in" { signed(now, asked.names) } else if asked.name == "prices" { priced(now, asked)? } else if asked.name == "write" { written(now, given, body)? } else { graph(now, asked, token)? }
  know(outcome.known)
  fail f"the connection to {url} was closed" when how == "lost"
  Ok(reply(outcome))
}

## Let time pass, as azure_api.Pause.
export proc pause(ms: Int) [env, fs, net, time, error] -> Result[Unit, Error] {
  let held = fs.lock(directory() / "lock")?
  defer { fs.unlock(held) }
  let now = memory()?
  know(later({...now, clock: now.clock + ms})?)
}

## Its clock, as azure_api.Clock.
export proc clock() [env, fs, net, time, error] -> Result[Int, Error] {
  Ok(memory()?.clock)
}

## The world with this Azure in it.
export pure world() -> azure_api.World {
  azure_api.World(send:, pause:, now: clock)
}

## How the service principal asks there.
export pure place() -> azure_api.Place {
  azure_api.Place(world: world(), access: azure_api.Access(token: TOKEN, subscription: SUBSCRIPTION, regions: [REGION]))
}

## Azure takes a Spot machine back, and with it what is deleted with it.
export proc evict(lease: Str) [env, fs, error] -> Result[Unit, Error] {
  let now = memory()?
  know({...now, items: {[id]: item for {key: id, value: item} in now.items if item.group != f"iac-{lease}" or item.kind not in ["machine", "disk", "interface"]}})
}
