##! Make what docs/azure.md needs at Azure: the resource providers, an application with a service principal, its role, which is in
##! inventory/cloud/azure-role.json, and a secret. This is not part of the provider: the owner starts it, with tokens that are given for that one run.

use aws_xml
use azure_api
use azure_login
use stamp

## What the service principal may do.
export type Role = {name: Str, description: Str, actions: List[Str]}

## The owner's access: `place` for the Resource Manager and `graph` for Graph, whose tokens are not the same. What is asked for is the role, in one subscription.
export type Setup = {place: azure_api.Place, graph: Str, tenant: Str, role: Role}

## What there is. The IDs are empty and `secret` is null if there is none. `others` are secrets of the application that this computer does not have.
export type Seen = {
  unregistered: List[Str], application: Str, principal: Str, defined: Bool, assigned: Bool, secret: azure_login.Kept?, others: List[Str],
}

const PROVIDERS = ["Microsoft.Compute", "Microsoft.Network", "Microsoft.DevTestLab", "Microsoft.ComputeSchedule"]
const DAY = 86400
# How long a secret can be used, and how long before its end a new one is made.
const LASTS = 180 * DAY
const RENEW = 30 * DAY
const SECOND = 1000000000
const LOOK = 5000
const LOOKS = 120
# Azure needs some minutes until all of it knows what is new: https://learn.microsoft.com/en-us/azure/role-based-access-control/troubleshooting#symptom---role-assignment-changes-are-not-being-detected
const SETTLES = [5000, 10000, 20000, 40000, 60000, 60000, 60000, 60000, 60000, 60000, 60000, 60000]
const NOT_YET = ["PrincipalNotFound", "RoleDefinitionDoesNotExist", "Request_ResourceNotFound"]
const NOT_YET_IN = ["invalid_client", "unauthorized_client", "AuthorizationFailed", "SubscriptionNotFound"]

pure scope(setup: Setup) -> Str {
  f"/subscriptions/{setup.place.access.subscription}"
}

pure role_path(setup: Setup) -> Str {
  f"{scope(setup)}/providers/Microsoft.Authorization/roleDefinitions/{azure_api.id_of(f"role {setup.role.name} {scope(setup)}")}"
}

proc graph(setup: Setup, what: Str, method: Str, path: Str, body: Map[Any] = {}, headers: Map[Str] = {}, again = true) -> Result[Any, Error] {
  let reply = azure_api.send_json(setup.place.world, setup.graph, what, method, f"{azure_api.GRAPH}/v1.0/{path}", body:, headers:, again:)?
  Ok(azure_api.decoded(what, reply.body)?)
}

proc graph_look(setup: Setup, what: Str, path: Str) -> Result[Any, Error] {
  match graph(setup, what, "GET", path) {
    Ok(found) => Ok(found)
    Err(failure) => if azure_api.is_missing(failure) { Ok(null) } else { Err(failure) }
  }
}

# https://learn.microsoft.com/en-us/graph/api/application-upsert
pure application_path(setup: Setup) -> Str {
  f"applications(uniqueName='{setup.role.name}')"
}

pure principal_path(application: Str) -> Str {
  f"servicePrincipals(appId='{application}')"
}

# What an application or a service principal is called, or an empty text if there is none.
proc id_at(setup: Setup, what: Str, path: Str, name: Str) -> Result[Str, Error] {
  Ok(aws_xml.text_at(graph_look(setup, what, path)?, name))
}

pure strings(value: Any, path: Str) -> List[Str] {
  aws_xml.at(value, path).require(List[Str]) ?? []
}

# Whether the role allows just what it should, there and nowhere else.
pure is_defined(setup: Setup, found: Any) -> Bool {
  let permissions = aws_xml.list_at(found, "properties/permissions")
  return false unless permissions.len() == 1 and strings(found, "properties/assignableScopes") == [scope(setup)]
  let wanted = setup.role.actions |> sort |> collect()
  let given = strings(permissions[0], "actions") |> sort |> collect()
  given == wanted and strings(permissions[0], "notActions") == [] and strings(permissions[0], "dataActions") == []
}

# Whether the service principal has its role. Any other that it has is refused: this is all that it may do.
proc is_assigned(setup: Setup, principal: Str) -> Result[Bool, Error] {
  return Ok(false) when principal == ""
  let query: Map[Str] = {"$filter": f"principalId eq '{principal}'"}
  let all = azure_api.pages(setup.place, "reading what it may do", f"{scope(setup)}/providers/Microsoft.Authorization/roleAssignments", query:)?
  var own = false
  for one in all {
    let role = aws_xml.text_at(one, "properties/roleDefinitionId")
    let at = aws_xml.text_at(one, "properties/scope")
    let right = role.lower().ends_with(role_path(setup).split("/")[-1]) and at == scope(setup)
    return Err(azure_api.AzureError.Invalid(f"the service principal {setup.role.name} has more than it needs: {role} for {at}; take that away first")) unless right
    own = true
  }
  Ok(own)
}

## Find out what there is. Changes nothing.
export proc seen(setup: Setup) -> Result[Seen, Error] {
  let application = graph_look(setup, "looking for the application", application_path(setup))?
  let id = aws_xml.text_at(application, "appId")
  let principal = if id == "" { "" } else { principal_path(id) |> id_at(setup, "looking for the service principal", _, "id")? }
  let kept = azure_login.kept()?
  if kept != null {
    let own = kept.client == id and kept.tenant == setup.tenant and kept.subscription == setup.place.access.subscription
    return Err(azure_api.AzureError.Invalid(f"{azure_login.source()?} is for another application or subscription; move it away first")) unless own
  }
  # Graph shows how a secret begins, and nothing more of it.
  let others = [
    f"{aws_xml.text_at(one, "keyId")} until {aws_xml.text_at(one, "endDateTime")}"
    for one in aws_xml.list_at(application, "passwordCredentials")
    if kept == null or aws_xml.text_at(one, "hint") == "" or !kept.secret.starts_with(aws_xml.text_at(one, "hint"))
  ]
  let role = azure_api.look(setup.place, "looking for the role", role_path(setup))?
  Ok(Seen(
    unregistered: [
      name for name in PROVIDERS
      if aws_xml.text_at(azure_api.read(setup.place, f"looking at {name}", f"{scope(setup)}/providers/{name}")?, "registrationState") != "Registered"
    ],
    application: id, principal:, defined: is_defined(setup, role), assigned: is_assigned(setup, principal)?, secret: kept, others:,
  ))
}

# Whether there is no secret that can be used for a while.
pure is_due(kept: azure_login.Kept?, now: Int) -> Bool {
  if kept == null { true } else { kept.until < now + RENEW }
}

pure other_regions(setup: Setup, kept: azure_login.Kept?) -> Bool {
  if kept == null { false } else { kept.regions != setup.place.access.regions }
}

## What is missing and what was seen, a line for each.
export proc lines(setup: Setup, seen: Seen) -> Result[List[Str], Error] {
  let name = setup.role.name
  let due = is_due(seen.secret, setup.place.world.now()? / 1000)
  let file = azure_login.source()?
  Ok(collect {
    for one in seen.unregistered { yield f"register the resource provider {one}" }
    yield f"make the application {name}" when seen.application == ""
    yield f"make the service principal {name}" when seen.principal == ""
    yield f"set what the role {name} allows: {setup.role.actions.len()} actions" unless seen.defined
    yield f"give the service principal its role in the subscription" unless seen.assigned
    yield f"make a secret for {LASTS / DAY} days and keep it in {file}" when due
    yield f"write the regions to {file}" when !due and other_regions(setup, seen.secret)
    for one in seen.others { yield f"the application has another secret, {one}; delete it if no other computer uses it" }
  })
}

proc register(setup: Setup, name: Str) {
  let path = f"{scope(setup)}/providers/{name}"
  let _ = azure_api.begin(setup.place, f"registering {name}", "POST", f"{path}/register")?
  for _ in range(LOOKS) {
    return when aws_xml.text_at(azure_api.read(setup.place, f"looking at {name}", path)?, "registrationState") == "Registered"
    setup.place.world.pause(LOOK)
  }
  return Err(azure_api.AzureError.Unsure(f"registering {name}: it has not ended yet; run this again later"))
}

# Make something in Graph unless it is there, and return what it is called.
proc upserted(setup: Setup, what: Str, path: Str, body: Map[Any], name: Str) -> Result[Str, Error] {
  for ms in [@SETTLES, 0] {
    match graph(setup, what, "PATCH", path, body:, headers: {prefer: "create-if-missing"}) {
      Ok(_) => {
        let id = id_at(setup, what, path, name)?
        return Ok(id) when id != ""
      }
      Err(failure) => return Err(failure) unless true in [code in NOT_YET for code in azure_api.codes_of(failure)]
    }
    setup.place.world.pause(ms)
  }
  Err(azure_api.AzureError.Unsure(f"{what}: Azure does not show it yet; run this again later"))
}

# Whether something was done. If not all of Azure knows what was made just before, it waits, and the caller tries again.
proc is_done(setup: Setup, result: Result[Unit, Error], not_yet: List[Str], ms: Int) -> Result[Bool, Error] {
  if let Err(failure) = result {
    return Err(failure) when ms == 0 or true not in [code in not_yet for code in azure_api.codes_of(failure)]
    setup.place.world.pause(ms)
    return Ok(false)
  }
  Ok(true)
}

proc assign(setup: Setup, principal: Str) {
  let path = f"{scope(setup)}/providers/Microsoft.Authorization/roleAssignments/{azure_api.id_of(f"assignment {role_path(setup)} {principal}")}"
  let properties: Map[Any] = {roleDefinitionId: role_path(setup), principalId: principal, principalType: "ServicePrincipal"}
  let _ = azure_api.begin(setup.place, "giving the role", "PUT", path, body: {properties: properties})?
}

# Sign in with what is kept, and read the subscription.
proc proved(setup: Setup, kept: azure_login.Kept) {
  let world = setup.place.world
  let access = azure_api.Access(token: azure_login.signed_in(world, kept)?, subscription: kept.subscription, regions: kept.regions)
  let _ = azure_api.read(azure_api.Place(world:, access:), "reading the subscription", scope(setup))?
}

# Make a secret and keep it. Nothing says what it is.
proc secret(setup: Setup, application: Str) {
  let ends = setup.place.world.now()? / 1000 + LASTS
  let what = "making a secret"
  let own = application_path(setup)
  let asked: Map[Any] = {passwordCredential: {displayName: setup.role.name, endDateTime: stamp.format(ends * SECOND)?}}
  let answer = graph(setup, what, "POST", f"{own}/addPassword", body: asked, again: false)?
  let kept = azure_login.Kept(
    tenant: setup.tenant, subscription: setup.place.access.subscription, client: application, secret: aws_xml.text_at(answer, "secretText"), until: ends, regions: setup.place.access.regions,
  )
  if let Err(failure) = azure_login.keep(kept) {
    # Nobody could use it any more.
    let _ = graph(setup, what, "POST", f"{own}/removePassword", body: {keyId: aws_xml.text_at(answer, "keyId")})
    return Err(failure)
  }
}

## Make what is missing, and see that the service principal can sign in and read the subscription. Can be repeated after an interruption.
export proc apply(setup: Setup, seen: Seen) -> Result[Unit, Error] {
  let world = setup.place.world
  for name in seen.unregistered { register(setup, name) }
  let application = if seen.application != "" { seen.application } else {
    application_path(setup) |> upserted(setup, "making the application", _, {displayName: setup.role.name, signInAudience: "AzureADMyOrg"}, "appId")?
  }
  let principal = if seen.principal != "" { seen.principal } else {
    principal_path(application) |> upserted(setup, "making the service principal", _, {displayName: setup.role.name}, "id")?
  }
  if !seen.defined {
    let properties: Map[Any] = {
      roleName: setup.role.name, description: setup.role.description, type: "CustomRole", permissions: [{actions: setup.role.actions, notActions: []}], assignableScopes: [scope(setup)],
    }
    let _ = azure_api.begin(setup.place, "setting what the role allows", "PUT", role_path(setup), body: {properties: properties})?
  }
  if !seen.assigned {
    for ms in [@SETTLES, 0] { break when is_done(setup, assign(setup, principal), NOT_YET, ms) }
  }
  if is_due(seen.secret, world.now()? / 1000) { secret(setup, application) } else if seen.secret != null and other_regions(setup, seen.secret) {
    azure_login.keep({...seen.secret, regions: setup.place.access.regions})
  }
  let kept = azure_login.kept()?
  return Err(azure_api.AzureError.Invalid(f"{azure_login.source()?} is gone")) when kept == null
  for ms in [@SETTLES, 0] { break when is_done(setup, proved(setup, kept), NOT_YET_IN, ms) }
}
