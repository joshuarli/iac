##! Give the engine an account of its own at Google, with the roles of `cloud_role`, and take it all back.
##!
##! This can change who may do what in a project, and the engine must never be able to. So none of the engine's modules imports this one,
##! this one imports nothing that can read the engine's sign-in, and its access is given to it for one run only.

use cloud
use cloud_role
use files

## Why the account could not be set up or taken back.
export error BootstrapError = Invalid | Refused | Stale | Unfinished

## The outside world.
export type World = {call: cloud.Call, pause: cloud.Pause}

## The project, who gets the roles, as `user:ADDRESS` or `serviceAccount:ADDRESS`, the address of the service account that instances run as, and
## who may sign in as the service account that gets the roles, as `user:ADDRESS`, or an empty text for nobody.
export type Wanted = {project: Str, member: Str, runs_as: Str, signs_in: Str}

## What can be done to one thing.
export enum Deed: Str {
  Enable = "turn on APIs of", CreateAccount = "make service account", RestoreRole = "restore deleted role", CreateRole = "make role",
  ChangeRole = "change role", Grant = "change grants on", DeleteRole = "delete role", DeleteAccount = "delete service account"
}
## One request that changes something, and what it adds and takes away: APIs, permissions or grants.
export type Step = {deed: Deed, name: Str, adds: List[Str], drops: List[Str]}
## What would be changed. The order matters: nothing can be granted before it exists.
export type Plan = {wanted: Wanted, steps: List[Step]}
## A plan, and what else the owner should know before applying it.
export type Planned = {plan: Plan, notes: List[Str]}

## The variable that holds the access token. The engine reads another one, so neither takes what was meant for the other.
export const TOKEN = "IAC_BOOTSTRAP_TOKEN"

const USAGE_API = "https://serviceusage.googleapis.com/v1/"
const IAM = "https://iam.googleapis.com/v1/"
const PROJECTS = "https://cloudresourcemanager.googleapis.com/v3/"
# The APIs that this program and `probe` talk to.
const APIS = ["cloudresourcemanager.googleapis.com", "iam.googleapis.com"]
# The one that gives out tokens of a service account.
const TOKENS_API = "iamcredentials.googleapis.com"
# The role that Google has for asking for such tokens. It is granted on the engine's account only.
const SIGNING_IN = "roles/iam.serviceAccountTokenCreator"
# Only an account that says this is deleted again.
const MARK = "Made by tools/cloud_bootstrap.xsh of iac"
const PROJECT = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"
const PERSON = rx"^user:[a-z0-9._+-]+@[a-z0-9.-]+$"
const ACCOUNT = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"
const SERVICE = "serviceAccount:"
const POLLS = 60
const POLL_MS = 2000
const TRIES = 6
# Members that stand for every account.
const EVERYONE = ["allUsers", "allAuthenticatedUsers"]
const UNSEEN = "not seen: what is granted on a folder, on the organization, on single resources such as buckets, or to a group or another set of accounts"
const RESERVED = "Google keeps the ID of a role that was deleted more than 7 days ago for up to 44 days"

# What a role may be about. Anything else is refused, because Google adds permissions all the time.
const SUBJECTS = [
  "compute.addresses", "compute.disks", "compute.firewalls", "compute.globalOperations", "compute.images", "compute.instances", "compute.networks",
  "compute.regionOperations", "compute.subnetworks", "compute.zoneOperations", "storage.buckets", "storage.objects",
]
# These let their holder give access away, also by a tag that a condition asks for, or work inside an instance as its account.
const GIVING = ["createTagBinding", "deleteTagBinding", "osAdminLogin", "osLogin", "setIamPolicy"]
const ACTING = ["iam.serviceAccounts.actAs", "iam.serviceAccounts.get"]

## The permissions in a role with which its holder could change who may do what, or act as another account than the one that instances run as.
export pure excess(role: cloud_role.Role) -> List[Str] {
  [permission for permission in role.permissions if !harmless(role, permission)]
}

pure harmless(role: cloud_role.Role, permission: Str) -> Bool {
  if role.on == cloud_role.Account { return permission in ACTING }
  let words = permission.split(".")
  if words.len() != 3 or f"{words[0]}.{words[1]}" not in SUBJECTS or words[2] in GIVING { return false }
  # Reserved addresses are only looked at. Making or keeping one costs money.
  if words[1] == "addresses" { return words[2] == "list" }
  # Whoever can change an instance can run programs as its account.
  words[1] != "instances" or words[2] in ["get", "list"] or role.condition != ""
}

pure account_in(project: Str, address: Str) -> Bool {
  address.ends_with(f"@{project}.iam.gserviceaccount.com") and ACCOUNT.matches(address.split("@")[0])
}

# The address of the service account that gets the roles, or an empty text if a person does.
pure account_of(wanted: Wanted) -> Str {
  if wanted.member.starts_with(SERVICE) { wanted.member.byte_slice(SERVICE.byte_len()) } else { "" }
}

pure checked(wanted: Wanted) -> Result[Unit, BootstrapError] {
  if !PROJECT.matches(wanted.project) { return Err(BootstrapError.Invalid(f"not a project ID: {wanted.project}")) }
  if !PERSON.matches(wanted.member) and !account_in(wanted.project, account_of(wanted)) {
    return Err(BootstrapError.Invalid(f"not user:ADDRESS in lower case, nor serviceAccount:ADDRESS of {wanted.project}: {wanted.member}"))
  }
  if !account_in(wanted.project, wanted.runs_as) { return Err(BootstrapError.Invalid(f"not the address of a service account of {wanted.project}: {wanted.runs_as}")) }
  if account_of(wanted) == wanted.runs_as { return Err(BootstrapError.Invalid("the account of the instances must not get the roles: every program on them could use it")) }
  if wanted.signs_in != "" and !PERSON.matches(wanted.signs_in) { return Err(BootstrapError.Invalid(f"not user:ADDRESS in lower case: {wanted.signs_in}")) }
  if wanted.signs_in != "" and account_of(wanted) == "" { return Err(BootstrapError.Invalid(f"{wanted.member} signs in without help; only a service account needs somebody who signs in as it")) }
  Ok()
}

pure role_path(project: Str, role: cloud_role.Role) -> Str {
  f"projects/{project}/roles/{role.role}"
}

pure account_url(project: Str, address: Str) -> Str {
  f"{IAM}projects/{project}/serviceAccounts/{address}"
}

# What makes a role what it is. Google leaves out the first stage, and a role in the stage DISABLED allows nothing.
pure facts(permissions: List[Str], stage: Str) -> List[Str] {
  [permission for permission in permissions |> sort] + [f"stage {if stage == "" { "ALPHA" } else { stage }}"]
}

pure facts_of(role: Map[Any]) -> List[Str] {
  facts([cloud.text(item) for item in cloud.items_of(role.get("includedPermissions") ?? null)], cloud.text(role.get("stage") ?? null))
}

pure less(all: List[Str], without: List[Str]) -> List[Str] {
  [item for item in all if item not in without]
}

pure failed(what: Str, reply: cloud.Response) -> BootstrapError {
  BootstrapError.Refused(f"{what}: {cloud.reason(reply)}")
}

# What is at an address, or null if nothing is.
proc found_at(world: World, url: Str) -> Result[Map[Any]?, Error] {
  let reply = world.call("GET", url, null)?
  if reply.status == 404 { return Ok(null) }
  if reply.status != 200 { return Err(failed(url, reply)) }
  Ok(reply.body)
}

# A role for a member. The condition is empty for none.
type Held = {role: Str, member: Str, title: Str, expression: Str}

pure held(role: Str, member: Str, condition: Any) -> Held {
  let fields = cloud.object(condition)
  Held(role:, member:, title: cloud.text(fields.get("title") ?? null), expression: cloud.text(fields.get("expression") ?? null))
}

pure shown(grant: Held) -> Str {
  f"{grant.role} to {grant.member}{if grant.expression == "" { "" } else { f" if {grant.title}: {grant.expression}" }}"
}

pure held_in(policy: Map[Any]) -> List[Held] {
  [
    held(cloud.text(binding.get("role") ?? null), cloud.text(member), binding.get("condition") ?? null)
    for item in cloud.items_of(policy.get("bindings") ?? null) for binding in [cloud.object(item)]
    for member in cloud.items_of(binding.get("members") ?? null)
  ]
}

# Something that has an IAM policy, and what is granted there.
type Site = {name: Str, read: Str, options: Map[Any]?, write: Str, grants: List[Held]}

const ON_ACCOUNT = "service account "

pure site_named(wanted: Wanted, name: Str) -> Site {
  if !name.starts_with(ON_ACCOUNT) {
    let options: Map[Any] = {options: {requestedPolicyVersion: 3}}
    let project = f"{PROJECTS}projects/{wanted.project}"
    return Site(name:, read: f"{project}:getIamPolicy", options:, write: f"{project}:setIamPolicy", grants: grants(wanted, cloud_role.Project))
  }
  let address = name.byte_slice(ON_ACCOUNT.byte_len())
  let account = account_url(wanted.project, address)
  Site(name:, read: f"{account}:getIamPolicy?options.requestedPolicyVersion=3", options: null, write: f"{account}:setIamPolicy", grants: if address == wanted.runs_as { grants(wanted, cloud_role.Account) } else if address == account_of(wanted) { signing_in(wanted) } else { [] })
}

# What lets somebody sign in as the engine's account.
pure signing_in(wanted: Wanted) -> List[Held] {
  if wanted.signs_in == "" { [] } else { [Held(role: SIGNING_IN, member: wanted.signs_in, title: "", expression: "")] }
}

pure grants(wanted: Wanted, place: cloud_role.Place) -> List[Held] {
  [
    Held(role: role_path(wanted.project, role), member: wanted.member, title: if role.condition == "" { "" } else { f"{role.role}" }, expression: role.condition)
    for role in cloud_role.roles() if role.on == place
  ]
}

# The policy of a site, or null if the site does not exist.
proc policy_of(world: World, site: Site) -> Result[Map[Any]?, Error] {
  let reply = world.call("POST", site.read, site.options)?
  if reply.status == 404 { return Ok(null) }
  if reply.status != 200 { return Err(failed(f"reading the grants on {site.name}", reply)) }
  if cloud.text(reply.body.get("etag") ?? null) == "" { return Err(BootstrapError.Refused(f"Google sent the grants on {site.name} without an etag, so they cannot be changed safely")) }
  Ok(reply.body)
}

# A site, and who has what there now.
type Place = {site: Site, held: List[Held]}
# The service accounts of the project by address, and the places where a role of ours can have been granted.
type Survey = {accounts: Map[Map[Any]], places: List[Place]}

proc accounts_in(world: World, project: Str) -> Result[Map[Map[Any]], Error] {
  var out: Map[Map[Any]] = {}
  var page = "?pageSize=100"
  while page != "" {
    let reply = world.call("GET", f"{IAM}projects/{project}/serviceAccounts{page}", null)?
    if reply.status != 200 { return Err(failed("listing the service accounts", reply)) }
    for item in cloud.items_of(reply.body.get("accounts") ?? null) { out[cloud.text(cloud.object(item).get("email") ?? null)] = cloud.object(item) }
    let next = cloud.text(reply.body.get("nextPageToken") ?? null).replace("%", with: "%25").replace("+", with: "%2B").replace("/", with: "%2F").replace("=", with: "%3D")
    page = if next == "" { "" } else { f"?pageSize=100&pageToken={next}" }
  }
  Ok(out)
}

# Every service account is looked at, because an earlier run may have named another one.
proc surveyed(world: World, wanted: Wanted) -> Result[Survey, Error] {
  let accounts = accounts_in(world, wanted.project)?
  if wanted.runs_as not in accounts { return Err(BootstrapError.Invalid(f"service account {wanted.runs_as} does not exist")) }
  var places: List[Place] = []
  for name in [f"{ON_ACCOUNT}{address}" for address in accounts.keys() |> sort] + [f"project {wanted.project}"] {
    let site = site_named(wanted, name)
    let policy = policy_of(world, site)?
    if policy == null { return Err(BootstrapError.Stale(f"{name} is gone; run this again")) }
    places += [Place(site:, held: held_in(policy))]
  }
  Ok(Survey(accounts:, places:))
}

pure ours(wanted: Wanted) -> List[Str] {
  [role_path(wanted.project, role) for role in cloud_role.roles()]
}

# After an account is deleted, Google shows its grants under another name for up to 60 days.
pure own(wanted: Wanted, member: Str) -> Bool {
  same(wanted.member, member)
}

pure same(name: Str, member: Str) -> Bool {
  member == name or member.starts_with(f"deleted:{name}?uid=")
}

pure is_engine(wanted: Wanted, site: Site) -> Bool {
  account_of(wanted) != "" and site.name == ON_ACCOUNT + account_of(wanted)
}

# Whether a grant is one that this program makes and takes back.
pure managed(wanted: Wanted, site: Site, grant: Held) -> Bool {
  (own(wanted, grant.member) and grant.role in ours(wanted))
    or (is_engine(wanted, site) and grant.role == SIGNING_IN and wanted.signs_in != "" and same(wanted.signs_in, grant.member))
}

# What differs from the grants that there should be. Every grant of our roles to the member counts, so one with an older condition goes.
pure regranting(wanted: Wanted, place: Place, grants: List[Held]) -> List[Step] {
  let have = [shown(grant) for grant in place.held if managed(wanted, place.site, grant)]
  let want = [shown(grant) for grant in grants]
  let step = Step(deed: Grant, name: place.site.name, adds: less(want, have), drops: less(have, want))
  if step.adds.is_empty() and step.drops.is_empty() { [] } else { [step] }
}

# What the member or the account of the instances may do beside our roles. The engine can run programs on its instances, and so use all that their account may do.
pure beyond(wanted: Wanted, places: List[Place]) -> List[Str] {
  [
    f"{shown(grant)} on {place.site.name}" for place in places for grant in place.held
    if grant.member in EVERYONE + [SERVICE + wanted.runs_as] or (grant.member == wanted.member and grant.role not in ours(wanted))
  ]
}

pure difference(step: Step) -> List[Str] {
  [f"+ {item}" for item in step.adds] + [f"- {item}" for item in step.drops]
}

# What the plan means for others who have a role of ours.
pure for_others(wanted: Wanted, places: List[Place], steps: List[Step]) -> List[Str] {
  var out: List[Str] = []
  for place in places {
    for grant in place.held {
      if managed(wanted, place.site, grant) { continue }
      # Whatever others have on the engine's account may let them act as it.
      if is_engine(wanted, place.site) and grant.role not in ours(wanted) { out += [f"left alone on {place.site.name}: {shown(grant)}"] }
      if own(wanted, grant.member) or grant.role not in ours(wanted) { continue }
      let changes = [step for step in steps if step.name == grant.role.split("/")[-1]]
      if changes.is_empty() { out += [f"left alone on {place.site.name}: {shown(grant)}"] }
      for step in changes { out += [f"to {step.deed} {step.name} also changes what {grant.member} may do on {place.site.name}: {difference(step).join(", ")}"] }
    }
  }
  out
}

# A policy with some grants taken out and others put in. Everything else stays as it was. Below version 3 Google would drop the conditions.
pure revised(policy: Map[Any], adds: List[Held], drops: List[Str]) -> Map[Any] {
  var bindings: List[Any] = []
  for item in cloud.items_of(policy.get("bindings") ?? null) {
    let binding = cloud.object(item)
    let members = cloud.items_of(binding.get("members") ?? null)
    let role = cloud.text(binding.get("role") ?? null)
    let condition = binding.get("condition") ?? null
    let joining: List[Any] = [grant.member for grant in adds if shown(grant) == shown(held(role, grant.member, condition)) and grant.member not in members]
    let staying = [member for member in members if shown(held(role, cloud.text(member), condition)) not in drops]
    if staying != members {
      if !staying.is_empty() { bindings += [binding.set("members", staying)] }
    } else if joining.is_empty() { bindings += [item] } else { bindings += [binding.set("members", members + joining)] }
  }
  let there = [shown(grant) for grant in held_in({bindings: bindings})]
  for grant in adds {
    if shown(grant) in there { continue }
    let plain: Map[Any] = {role: grant.role, members: [grant.member]}
    bindings += [if grant.expression == "" { plain } else { plain.set("condition", {title: grant.title, expression: grant.expression}) }]
  }
  {...policy, version: 3, bindings: bindings}
}

## What would give the account what it needs. Only reads.
export proc plan(world: World, wanted: Wanted, roles: List[cloud_role.Role] = cloud_role.roles()) -> Result[Planned, Error] {
  checked(wanted)?
  let over = [permission for role in roles for permission in excess(role)]
  if !over.is_empty() { return Err(BootstrapError.Refused(f"the roles would let the engine change who may do what, or act as another account: {over.join(", ")}")) }
  let off = turned_off(world, wanted.project, APIS + (if wanted.signs_in == "" { [] } else { [TOKENS_API] }))?
  if !off.is_empty() {
    return Ok(Planned(
      plan: Plan(wanted:, steps: [Step(deed: Enable, name: f"project {wanted.project}", adds: off, drops: [])]),
      notes: ["the rest can only be read when these are on: apply this, then plan again"],
    ))
  }
  let survey = surveyed(world, wanted)?
  let more = beyond(wanted, survey.places)
  if !more.is_empty() {
    return Err(BootstrapError.Refused(f"through these grants the engine could do more than its roles allow, itself or with a program on an instance. Take them away, or use another account:\n{more.join("\n")}"))
  }
  var steps: List[Step] = []
  var notes = [UNSEEN]
  let address = account_of(wanted)
  if address != "" {
    if address not in survey.accounts { steps += [Step(deed: CreateAccount, name: address, adds: [], drops: [])] } else if !marked(survey.accounts.get(address)?) {
      notes += [f"{address} was not made by this program, so `undo` will leave it"]
    }
  }
  notes += [f"{name} is disabled" for {key: name, value: account} in survey.accounts if name in [address, wanted.runs_as] and account.get("disabled") == Ok(true)]
  for role in roles {
    let name = f"{role.role}"
    let need = facts(role.permissions, "GA")
    let role_there = found_at(world, f"{IAM}{role_path(wanted.project, role)}")?
    if role_there == null {
      steps += [Step(deed: CreateRole, name:, adds: need, drops: [])]
      continue
    }
    let have = facts_of(role_there)
    if deleted(role_there) { steps += [Step(deed: RestoreRole, name:, adds: have, drops: [])] }
    if have != need { steps += [Step(deed: ChangeRole, name:, adds: less(need, have), drops: less(have, need))] }
  }
  notes += for_others(wanted, survey.places, steps)
  # An account that is made first has no grants yet.
  let unmade = if address == "" or address in survey.accounts { [] } else { [Place(site: site_named(wanted, ON_ACCOUNT + address), held: [])] }
  for place in survey.places + unmade { steps += regranting(wanted, place, place.site.grants) }
  Ok(Planned(plan: Plan(wanted:, steps:), notes:))
}

## What would take everything back that `plan` gives. Only reads. APIs stay on, because others may use them by now.
export proc undoing(world: World, wanted: Wanted) -> Result[Planned, Error] {
  checked(wanted)?
  let survey = surveyed(world, wanted)?
  var steps: List[Step] = []
  var notes = [UNSEEN]
  var still: List[Held] = []
  for place in survey.places {
    steps += regranting(wanted, place, [])
    still += [grant for grant in place.held if !managed(wanted, place.site, grant)]
  }
  for role in cloud_role.roles() {
    let role_there = found_at(world, f"{IAM}{role_path(wanted.project, role)}")?
    if role_there == null or deleted(role_there) { continue }
    let holders = [grant.member for grant in still if grant.role == role_path(wanted.project, role)]
    if holders.is_empty() { steps += [Step(deed: DeleteRole, name: f"{role.role}", adds: [], drops: [])] } else { notes += [f"{role.role} stays, because others have it: {holders.join(", ")}"] }
  }
  let address = account_of(wanted)
  if address != "" and address not in survey.accounts {
    notes += [f"{address} does not exist"]
  } else if address != "" {
    let grants_left = [grant.role for grant in still if grant.member == wanted.member]
    if !marked(survey.accounts.get(address)?) {
      notes += [f"{address} stays, because it was not made by this program"]
    } else if !grants_left.is_empty() {
      notes += [f"{address} stays, because others have granted it: {grants_left.join(", ")}"]
    } else { steps += [Step(deed: DeleteAccount, name: address, adds: [], drops: [])] }
  }
  Ok(Planned(plan: Plan(wanted:, steps:), notes:))
}

pure marked(account: Map[Any]) -> Bool {
  cloud.text(account.get("description") ?? null) == MARK
}

pure deleted(role: Map[Any]) -> Bool {
  (role.get("deleted") ?? false) == true
}

proc turned_off(world: World, project: Str, needed: List[Str]) -> Result[List[Str], Error] {
  let names = [f"projects/{project}/services/{name}" for name in needed]
  let reply = world.call("GET", f"{USAGE_API}projects/{project}/services:batchGet?{[f"names={name}" for name in names].join("&")}", null)?
  if reply.status != 200 { return Err(failed("reading which APIs are on", reply)) }
  # Google may name the project by its number.
  let on = [cloud.text(service.get("name") ?? null).split("/")[-1] for item in cloud.items_of(reply.body.get("services") ?? null) for service in [cloud.object(item)] if service.get("state") == Ok("ENABLED")]
  Ok(less(needed, on))
}

## Save a plan for review under the SHA-256 of its text, and return that.
export proc save(directory: Path, plan: Plan) -> Result[Str, Error] {
  let body = json.encode(plan, pretty: true)? + "\n"
  let digest = hash.sha256(bytes.from_text(body)).hex()
  let _ = files.write_atomic(directory, f"bootstrap-{digest}.json", body)?
  Ok(digest)
}

## The plan that was saved under a digest.
export proc saved(directory: Path, digest: Str) -> Result[Plan, Error] {
  if !rx"^[0-9a-f]{64}$".matches(digest) { return Err(BootstrapError.Invalid(f"not the digest of a plan: {digest}")) }
  let source = directory / f"bootstrap-{digest}.json"
  if !source.exists()? { return Err(BootstrapError.Stale(f"there is no plan {digest}; run plan first")) }
  let body = source.read_bytes()?
  if hash.sha256(body).hex() != digest { return Err(BootstrapError.Stale(f"{source} is not what was planned; plan again")) }
  json.decode(body.utf8()?)?.require(Plan)
}

## Carry out what is left of a reviewed plan, and return how much that was. Refuses if anything else would have to be done by now.
export proc apply(world: World, reviewed: Plan) -> Result[Int, Error] {
  let now = plan(world, reviewed.wanted)?.plan
  if true in [step not in reviewed.steps for step in now.steps] { return Err(BootstrapError.Stale("something changed since this plan was made; plan again")) }
  carry_out(world, now)?
  Ok(now.steps.len())
}

## Carry out a plan that was just made.
export proc carry_out(world: World, plan: Plan) -> Result[Unit, Error] {
  for step in plan.steps { perform(world, plan.wanted, step)? }
  Ok()
}

proc perform(world: World, wanted: Wanted, step: Step) -> Result[Unit, Error] {
  let label = f"{step.deed} {step.name}"
  match step.deed {
    Enable => enable(world, wanted.project, step.adds, label)
    CreateAccount => {
      let account: Map[Any] = {accountId: step.name.split("@")[0], serviceAccount: {displayName: "iac engine", description: MARK}}
      sent(world, label, "POST", f"{IAM}projects/{wanted.project}/serviceAccounts", account, "")?
      # Google can take a minute to know a new account: https://docs.cloud.google.com/iam/docs/service-accounts-create
      for _i in range(POLLS) {
        if found_at(world, account_url(wanted.project, step.name))? != null { return Ok() }
        world.pause(POLL_MS)?
      }
      Err(BootstrapError.Unfinished(f"{label}: it was made, but Google does not show it yet; run this again in some minutes"))
    }
    DeleteAccount => sent(world, label, "DELETE", account_url(wanted.project, step.name), null, "")
    Grant => regrant(world, wanted, step, label)
    CreateRole | RestoreRole | ChangeRole | DeleteRole => change_role(world, wanted.project, step, label)
  }
}

# Send a request that is tried once. The hint is added to a refusal.
proc sent(world: World, label: Str, method: Str, url: Str, body: Map[Any]?, hint: Str) -> Result[Unit, Error] {
  let reply = world.call(method, url, body)?
  if reply.status != 200 { return Err(BootstrapError.Refused(f"{label}: {cloud.reason(reply)}{if hint == "" { "" } else { f". {hint}" }}")) }
  Ok()
}

proc enable(world: World, project: Str, names: List[Str], label: Str) -> Result[Unit, Error] {
  let body: Map[Any] = {serviceIds: names}
  var reply = world.call("POST", f"{USAGE_API}projects/{project}/services:batchEnable", body)?
  for _i in range(POLLS) {
    if reply.status != 200 { return Err(failed(label, reply)) }
    if "error" in reply.body { return Err(BootstrapError.Refused(f"{label}: {cloud.text(cloud.object(reply.body.get("error")?).get("message") ?? null)}")) }
    if (reply.body.get("done") ?? false) == true { return Ok() }
    world.pause(POLL_MS)?
    reply = world.call("GET", f"{USAGE_API}{cloud.text(reply.body.get("name") ?? null)}", null)?
  }
  Err(BootstrapError.Unfinished(f"{label}: Google has not finished; plan again later"))
}

proc change_role(world: World, project: Str, step: Step, label: Str) -> Result[Unit, Error] {
  let url = f"{IAM}projects/{project}/roles/{step.name}"
  let role = [role for role in cloud_role.roles() if f"{role.role}" == step.name][0]
  let definition: Map[Any] = {includedPermissions: role.permissions, stage: "GA"}
  if step.deed == CreateRole {
    let body: Map[Any] = {roleId: step.name, role: definition.set("title", step.name)}
    return sent(world, label, "POST", f"{IAM}projects/{project}/roles", body, RESERVED)
  }
  if step.deed == DeleteRole { return sent(world, label, "DELETE", url, null, "") }
  let now = found_at(world, url)?
  if now == null { return Err(BootstrapError.Stale(f"{label}: it is gone; plan again")) }
  let etag = now.get("etag") ?? null
  let have = facts_of(now)
  let need = facts(role.permissions, "GA")
  let planned = if step.deed == RestoreRole { deleted(now) and have == step.adds } else { less(need, have) == step.adds and less(have, need) == step.drops }
  if !planned { return Err(BootstrapError.Stale(f"{label}: someone changed it; plan again")) }
  if step.deed == RestoreRole {
    let body: Map[Any] = {etag: etag}
    return sent(world, label, "POST", f"{url}:undelete", body, RESERVED)
  }
  sent(world, label, "PATCH", f"{url}?updateMask=includedPermissions,stage", definition.set("etag", etag), "")
}

# Read, change and write the grants of a site. Only when Google says that others changed them in between is that done again, from the start:
# https://docs.cloud.google.com/iam/docs/policies#etag
proc regrant(world: World, wanted: Wanted, step: Step, label: Str) -> Result[Unit, Error] {
  let site = site_named(wanted, step.name)
  let adds = [grant for grant in site.grants if shown(grant) in step.adds]
  var delay_ms = 1000
  for _i in range(TRIES) {
    let policy = policy_of(world, site)?
    if policy == null { return Err(BootstrapError.Stale(f"{label}: it is gone; plan again")) }
    let next: Map[Any] = {policy: revised(policy, adds, step.drops)}
    let reply = world.call("POST", site.write, next)?
    if reply.status == 200 {
      let there = [shown(grant) for grant in held_in(reply.body)]
      let wrong = less(step.adds, there) + [grant for grant in step.drops if grant in there]
      if !wrong.is_empty() { return Err(BootstrapError.Refused(f"{label}: Google took it, but answered with something else about: {wrong.join(", ")}. Look at the grants there")) }
      return Ok()
    }
    if reply.status != 409 or cloud.object(reply.body.get("error") ?? null).get("status") != Ok("ABORTED") {
      return Err(BootstrapError.Refused(f"{label}: {cloud.reason(reply)}. If the account or a role was just made, Google may not know it everywhere yet; run this again in some minutes"))
    }
    world.pause(delay_ms)?
    delay_ms *= 2
  }
  Err(BootstrapError.Unfinished(f"{label}: others kept changing the grants there; run this again"))
}

## A plan as text.
export pure render(found: Planned) -> Str {
  var lines: List[Str] = []
  for step in found.plan.steps {
    lines += [f"{step.deed} {step.name}"]
    lines += [f"  {line}" for line in difference(step)]
  }
  if lines.is_empty() { lines = ["nothing to change"] }
  (lines + [f"note: {note}" for note in found.notes]).join("\n")
}

# The exact requests that this program needs, first those that change nothing.
const READS = [
  rx"^GET https://serviceusage[.]googleapis[.]com/v1/projects/[a-z0-9-]+/services:batchGet[?]names=[a-z0-9/.&=-]+$",
  rx"^GET https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/(roles/iacCloud[A-Za-z]+|serviceAccounts/[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com)$",
  rx"^GET https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/serviceAccounts[?]pageSize=100(&pageToken=[A-Za-z0-9._~%-]+)?$",
  rx"^POST https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/serviceAccounts/[a-z0-9-]+@[a-z0-9.-]+[.]gserviceaccount[.]com:getIamPolicy[?]options[.]requestedPolicyVersion=3$",
  rx"^POST https://cloudresourcemanager[.]googleapis[.]com/v3/projects/[a-z0-9-]+:getIamPolicy$",
]
const CHANGES = [
  rx"^POST https://serviceusage[.]googleapis[.]com/v1/projects/[a-z0-9-]+/services:batchEnable$",
  rx"^GET https://serviceusage[.]googleapis[.]com/v1/operations/[A-Za-z0-9._-]+$",
  rx"^POST https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/(roles|serviceAccounts|roles/iacCloud[A-Za-z]+:undelete|serviceAccounts/[a-z0-9-]+@[a-z0-9.-]+[.]gserviceaccount[.]com:setIamPolicy)$",
  rx"^PATCH https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/roles/iacCloud[A-Za-z]+[?]updateMask=includedPermissions,stage$",
  rx"^DELETE https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/(roles/iacCloud[A-Za-z]+|serviceAccounts/[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com)$",
  rx"^POST https://cloudresourcemanager[.]googleapis[.]com/v3/projects/[a-z0-9-]+:setIamPolicy$",
]

type Header = {name: Str, value: Str}

proc request(method: Str, url: Str, headers: List[Header], payload: Bytes) -> Result[cloud.Response, Error] {
  let reply = net.request({method: method, url: url, headers: headers, body: payload, timeout: 30s, max_body_bytes: 4194304, redirects: 0})?
  Ok(cloud.Response(status: reply.status, body: cloud.object(json.decode(reply.body.utf8() ?? "") ?? null), at: 0))
}

proc transmit(method: Str, url: Str, body: Map[Any]?) -> Result[cloud.Response, Error] {
  let token = env.get_or(TOKEN, "")?
  if token == "" { return Err(BootstrapError.Invalid(f"{TOKEN} is not set")) }
  # Google refuses a POST that does not say how long it is, and the runtime does not say so for an empty one.
  let length = if method == "POST" and body == null { [Header(name: "Content-Length", value: "0")] } else { [] }
  let headers = [Header(name: "Authorization", value: f"Bearer {token}"), Header(name: "Content-Type", value: "application/json")] + length
  request(method, url, headers, bytes.from_text(if body == null { "" } else { json.encode(body)? }))
}

## Send one request with the token from the environment, if it is one that changes nothing.
export proc look(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if true not in [pattern.matches(f"{method} {url}") for pattern in READS] { return Err(BootstrapError.Refused(f"not a request that only reads: {method} {url}")) }
  transmit(method, url, body)
}

## Send one request with the token from the environment, if it is one that is needed here.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if true not in [pattern.matches(f"{method} {url}") for pattern in READS + CHANGES] { return Err(BootstrapError.Refused(f"not a request that is needed here: {method} {url}")) }
  transmit(method, url, body)
}

## An OAuth client for desktop programs, and the project it was made in. Google's console offers it as a file.
export type Client = {project: Str, client_id: Str, client_secret: Str}
## Let the user open an address in a browser, and give back the address that the browser ends at.
export type Browse = proc(address: Str) [env, fs, io, net, process, error] -> Result[Str, Error]
## Post a form to Google's token address.
export type Exchange = proc(form: Str) [env, fs, net, time, error] -> Result[cloud.Response, Error]

## What a sign-in leaves behind. Withdrawing it here would end all that this person allowed any client of the project, and so the engine's sign-in too:
## https://developers.google.com/identity/protocols/oauth2/native-app#tokenrevoke
export const REMAINS = """If you allowed access in the browser, Google still has that on record, although this program kept nothing of it. Whoever had the
refresh token that Google sent along could go on using it. To end it, remove the app at https://myaccount.google.com/permissions.
If the engine signs in as the same person through a client of the same project, that ends its sign-in too."""

const CLOUD = "https://www.googleapis.com/auth/cloud-platform"
# Nothing has to listen there, because the user copies the address from the browser. Whoever does listen cannot use the code without the verifier.
const BACK = "http://127.0.0.1:8085"
# What needs no escaping in a form. A code comes out of an address, so it is escaped already.
const PLAIN = rx"^[A-Za-z0-9._~%/-]+$"

# 32 bytes that nobody can guess, as an address can carry them.
proc secret() -> Result[Str, Error] {
  Ok(url_safe(random.secure_bytes(32)?.base64()))
}

pure url_safe(base64: Str) -> Str {
  base64.replace("+", with: "-").replace("/", with: "_").replace("=", with: "")
}

## An access token from a sign-in that is kept nowhere: https://developers.google.com/identity/protocols/oauth2/native-app
##
## It ends by itself within an hour. Google sends a refresh token with it, unasked, which is dropped here but stays valid.
export proc sign_in(client: Client, browse: Browse, exchange: Exchange) -> Result[Str, Error] {
  for part in [client.client_id, client.client_secret] { if !PLAIN.matches(part) { return Err(BootstrapError.Invalid("the client file is not one that Google made")) } }
  let verifier = secret()?
  let state = secret()?
  let challenge = url_safe(hash.sha256(bytes.from_text(verifier)).base64())
  let ended = browse(f"https://accounts.google.com/o/oauth2/v2/auth?client_id={client.client_id}&redirect_uri={BACK}&response_type=code&scope={CLOUD}&state={state}&code_challenge={challenge}&code_challenge_method=S256&prompt=select_account%20consent")?
  let fields: Map[Str] = map_of(ended)
  if (fields.get("state") ?? "") != state { return Err(BootstrapError.Refused("that is not the address at which this sign-in ended")) }
  let code = fields.get("code") ?? ""
  if !PLAIN.matches(code) { return Err(BootstrapError.Refused(f"Google did not allow it: {fields.get("error") ?? "no reason given"}")) }
  let answer = exchange(f"client_id={client.client_id}&client_secret={client.client_secret}&code={code}&code_verifier={verifier}&grant_type=authorization_code&redirect_uri={BACK}")?
  let token = cloud.text(answer.body.get("access_token") ?? null)
  if answer.status != 200 or token == "" { return Err(BootstrapError.Refused(f"Google gave no access: HTTP {answer.status} {cloud.text(answer.body.get("error") ?? null)}")) }
  if CLOUD not in cloud.text(answer.body.get("scope") ?? null).split(" ") { return Err(BootstrapError.Refused("access to Google Cloud was not granted; tick its box")) }
  Ok(token)
}

# The query of an address.
pure map_of(address: Str) -> Map[Str] {
  var out: Map[Str] = {}
  let parts = address.trim().split("?")
  if parts.len() == 2 { for pair in parts[1].split("&") { if "=" in pair { out[pair.split("=")[0]] = pair.split("=")[1] } } }
  out
}

## Post a form to Google's token address, following no redirect.
export proc post(form: Str) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  request("POST", "https://oauth2.googleapis.com/token", [Header(name: "Content-Type", value: "application/x-www-form-urlencoded")], bytes.from_text(form))
}

## Wait.
export proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  time.sleep(time.millis(ms))?
  Ok()
}
