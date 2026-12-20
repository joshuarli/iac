use cloud
use cloud_google
use cloud_role
use cloud_upload
use fake_google
use fake_storage

const PROJECT = "trial-project"
const ASKED = "IAC_ASKED"
const POLICY = "IAC_FAKE_POLICY"
const PLACE = cloud.Upload(bucket: "iac-trial-box", location: "US-WEST1", costs: ["1 GB Cloud Storage in US-WEST1"])

# One of each kind, with every field that changes in a way of its own.
const ACCOUNT = """
project = "trial-project"
[[resources]]
kind = "service-account"
location = "global"
name = "robot"
[resources.fields]
displayName = "Robot"

"""
const ALL = ACCOUNT + """
[[resources]]
kind = "network"
location = "global"
name = "iac-trial-net"
[resources.fields]
autoCreateSubnetworks = false
routingConfig = {routingMode = "REGIONAL"}

[[resources]]
kind = "subnetwork"
location = "regions/r"
name = "iac-trial-subnet"
[resources.fields]
network = "@network/iac-trial-net"
ipCidrRange = "10.0.0.0/24"
stackType = "IPV4_ONLY"

[[resources]]
kind = "firewall"
location = "global"
name = "iac-trial-ssh"
[resources.fields]
network = "@network/iac-trial-net"
allowed = [{IPProtocol = "tcp", ports = ["22"]}]

[[resources]]
kind = "image"
location = "global"
name = "iac-trial-image"
protected = false
costs = ["image storage in us-west1"]
[resources.fields]
rawDisk = {source = "https://storage.googleapis.com/iac-trial-box/one.tar.gz"}
storageLocations = ["us-west1"]
description = "one"
labels = {use = "web"}

[[resources]]
kind = "disk"
location = "zones/z-1"
name = "iac-trial-disk"
protected = false
costs = ["10 GB pd-standard"]
[resources.fields]
type = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/diskTypes/pd-standard"
sizeGb = "10"
sourceImage = "@image/iac-trial-image"
labels = {use = "web"}

[[resources]]
kind = "instance"
location = "zones/z-1"
name = "iac-trial-vm"
costs = ["e2-micro"]
[resources.fields]
machineType = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/machineTypes/e2-micro"
disks = [{source = "@disk/iac-trial-disk", boot = true, autoDelete = true}]
networkInterfaces = [{subnetwork = "@subnetwork/iac-trial-subnet"}]
deletionProtection = true
labels = {use = "web"}
tags = {items = ["web"]}
metadata = {items = [{key = "a", value = "web"}]}

"""

pure altered() -> Str {
  ALL.replace("REGIONAL", with: "GLOBAL").replace("IPV4_ONLY", with: "IPV4_IPV6").replace("\"22\"", with: "\"2222\"").replace("\"one\"", with: "\"two\"")
    .replace("\"web\"", with: "\"db\"").replace("= true}", with: "= false}").replace("deletionProtection = true", with: "deletionProtection = false")
}

# The request as the table has it: what is named becomes a star.
proc noted(method: Str, url: Str) [env, fs, error] -> Result[Unit, Error] {
  let log = Path(env.get(ASKED)?)
  log.write((if log.exists()? { log.read_text()? } else { "" }) + f"{method} {url.split("?")[0].split("/v1/")[1]}\n")?
  Ok()
}

proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  noted(method, url)?
  fake_google.call(method, url, body)
}

proc ask(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  noted(method, url)?
  fake_storage.ask(method, url, body)
}

proc put(session: Str, data: Bytes, offset: Int, archive: cloud_upload.Archive) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  noted("PUT", session)?
  fake_storage.put(session, data, offset, archive)
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

proc go_on(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

proc declared(body: Str) -> Result[cloud.Declaration, Error] {
  cloud.declared(json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?, body)
}

# The entry of the table for a request, or an empty text.
pure entry(sent: Str) -> Str {
  let parts = sent.split("/")
  for known in cloud_role.REQUESTS.keys() {
    let wanted = known.split("/")
    if wanted.len() == parts.len() and false not in [wanted[i] == parts[i] or wanted[i] == "*" for i in range(parts.len())] { return known }
  }
  ""
}

proc entries(log: Path) -> Result[List[Str], Error] {
  var found: List[Str] = []
  for sent in log.read_text()?.lines() {
    let known = entry(sent)
    assert known != "", f"no permission is known for: {sent}"
    if known not in found { found += [known] }
  }
  Ok(found)
}

test every_request_has_its_permissions_and_nothing_else_is_asked_for { |ctx|
  let dir = test.temp_dir(ctx)?
  let google = dir / "google"
  let storage = dir / "storage"
  google.mkdir()?
  storage.mkdir()?
  let robot = "robot@trial-project.iam.gserviceaccount.com"
  let account: Map[Any] = {uniqueId: "77", email: robot, displayName: "Robot"}
  let accounts: Map[Map[Any]] = {[robot]: account}
  (google / "accounts").write(json.encode(accounts)?)?
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let world = cloud.World(call:, pause:, uptime: fake_google.uptime, after: go_on)
  let looked = dir / "looked"
  env ({IAC_FAKE_GOOGLE: google, IAC_FAKE_STORAGE: storage}) {
    env ({IAC_ASKED: looked}) { let _ = cloud.adopt(world, schema, declared(ACCOUNT)?, dir / "state")? }?
    for body in [ALL, altered(), ACCOUNT] {
      let wanted = declared(body)?
      let plan = env ({IAC_ASKED: looked}) {
        let state = cloud.load(dir / "state", PROJECT)?
        cloud.plan(schema, wanted, state, cloud.observe(world, wanted, state)?)?
      }?
      assert !plan.steps.is_empty()
      env ({IAC_ASKED: dir / "changed"}) { cloud.apply(world, schema, wanted, dir / "state", plan)? }?
    }
    assert fake_google.known()?.resources.is_empty()
    let source = dir / "image.tar.gz"
    source.write(b"a disk image")?
    let archive = cloud_upload.measured(source, go_on)?
    let cloud_storage = cloud_upload.World(ask:, put:, after: go_on)
    env ({IAC_ASKED: dir / "changed"}) {
      let _ = cloud_upload.upload(cloud_storage, PROJECT, PLACE, archive)?
      cloud_upload.remove(cloud_storage, PROJECT, PLACE, archive)?
    }?
  }?
  let for_looking = entries(looked)?
  let sent = for_looking + entries(dir / "changed")?
  assert [known for known in cloud_role.REQUESTS.keys() if known not in sent] == []
  let verbs = [verb for {key: _kind, value: fields} in cloud.VERBS for verb in fields.values() if verb != ""]
  assert [verb for verb in verbs if true not in [known.ends_with(f"/{verb}") for known in sent]] == []
  # Planning and adopting need the first role only.
  let reading = cloud_role.roles()[0]
  assert reading.role == cloud_role.Read and ([permission for known in for_looking for permission in cloud_role.REQUESTS.get(known)?] |> sort) == reading.permissions
}

test each_permission_is_in_one_role_and_limited_where_google_can { |_ctx|
  let roles = cloud_role.roles()
  let needed = [permission for {key: _request, value: permissions} in cloud_role.REQUESTS for permission in permissions]
  let given = [permission for role in roles for permission in role.permissions]
  assert [permission for permission in needed if permission not in given] == [] and [given[i] for i in range(given.len()) if given[i] not in needed or given[i] in given[..i]] == []
  assert false not in [permission.ends_with(".get") for permission in roles[0].permissions]
  for role in roles {
    for permission in role.permissions {
      # Running something as an account is never granted for the whole project.
      assert permission == "iam.serviceAccounts.actAs" == (role.on == cloud_role.Account), permission
      let words = permission.split(".")
      let nameless = words[1] in ["networks", "subnetworks", "serviceAccounts", "globalOperations", "regionOperations", "zoneOperations"] or words[2] == "list"
      let reading = words[0] == "compute" and words[2] == "get"
      assert role.condition != "" == !(nameless or reading), permission
    }
  }
  assert [permission for permission in cloud_role.OUTSIDE if permission in given] == []
}

test the_committed_roles_are_current { |_ctx|
  assert (fs.cwd()? / "inventory/cloud/roles.json").read_text()? == json.encode(cloud_role.roles(), pretty: true)? + "\n", "run: sh bootstrap/pinned xsh tools/cloud_role.xsh -- show >inventory/cloud/roles.json"
}

test the_commands_hold_nothing_that_a_shell_would_run { |_ctx|
  let robot = "robot@trial-project.iam.gserviceaccount.com"
  let lines = cloud_role.commands(PROJECT, "user:me@example.com", robot)?
  assert lines.len() == 8 and lines[7] == f"gcloud iam service-accounts add-iam-policy-binding {robot} --project=trial-project --member=user:me@example.com --role=projects/trial-project/roles/iacCloudActAs --condition=None"
  # gcloud splits a condition at each comma.
  assert true not in ["," in role.condition or "'" in role.condition for role in cloud_role.roles()]
  for wrong in [["p; id", "user:me@example.com", robot], [PROJECT, "allUsers", robot], [PROJECT, "user:me@example.com$(id)", robot], [PROJECT, "user:me@example.com", "me@example.com"]] {
    assert cloud_role.commands(wrong[0], wrong[1], wrong[2]) is Err(_)
  }
}

# What a condition makes of a resource, as https://docs.cloud.google.com/iam/docs/conditions-attribute-reference says.
pure fulfilled(condition: Str, sort_of: Str, name: Str) -> Bool {
  for clause in condition.split(" || ") {
    let parts = clause.split("\"")
    if parts.len() == 3 and parts[0] == "resource.name.startsWith(" and parts[2] == ")" and name.starts_with(parts[1]) { return true }
    if parts.len() != 7 or [parts[0], parts[2], parts[4], parts[6]] != ["(resource.type == ", " && resource.name.extract(", ").startsWith(", "))"] { continue }
    let before = parts[3].split("{name}")[0]
    if parts[1] == sort_of and before in name and name.split(before)[1..].join(before).starts_with(parts[5]) { return true }
  }
  false
}

test the_condition_tells_names_apart { |_ctx|
  let condition = [role.condition for role in cloud_role.roles() if role.role == cloud_role.ChangeNamed][0]
  for case in [
    {sort_of: "compute.googleapis.com/Disk", name: "projects/p/zones/z-1/disks/iac-trial-disk", ours: true},
    {sort_of: "compute.googleapis.com/Disk", name: "projects/p/zones/z-1/disks/boxes", ours: false},
    {sort_of: "compute.googleapis.com/Instance", name: "projects/p/zones/z-1/instances/iac-trial-vm", ours: true},
    {sort_of: "compute.googleapis.com/Instance", name: "projects/p/zones/z-1/instances/not-iac-trial-vm", ours: false},
    {sort_of: "compute.googleapis.com/Image", name: "projects/p/global/images/iac-trial-image", ours: true},
    {sort_of: "compute.googleapis.com/Firewall", name: "projects/p/global/firewalls/iac-trial-ssh", ours: true},
    {sort_of: "compute.googleapis.com/Firewall", name: "projects/p/global/firewalls/boxes-ssh", ours: false},
    {sort_of: "storage.googleapis.com/Bucket", name: "projects/_/buckets/iac-trial-box", ours: true},
    {sort_of: "storage.googleapis.com/Object", name: "projects/_/buckets/iac-trial-box/objects/a", ours: true},
    {sort_of: "storage.googleapis.com/Bucket", name: "projects/_/buckets/theirs", ours: false},
    {sort_of: "storage.googleapis.com/Object", name: "projects/_/buckets/theirs/objects/x/disks/iac-trial-disk", ours: false},
  ] { assert fulfilled(condition, case.sort_of, case.name) == case.ours, case.name }
}

# What is answered instead, whatever is asked.
type Instead = {status: Int, body: Map[Any]}

proc without_token(url: Str, permissions: List[Str]) -> Result[cloud.Response, Error] {
  env ({GOOGLE_OAUTH_ACCESS_TOKEN: ""}) { cloud_google.permitted(url, permissions)? }
}

# Google with the roles that the file `roles` grants. The file `instead` takes the place of every answer about the project.
proc google(url: Str, permissions: List[Str]) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  let through = failed(without_token(url, permissions))
  if through != "GOOGLE_OAUTH_ACCESS_TOKEN is not set" { fail through }
  let directory = Path(env.get(POLICY)?)
  let of_project = "cloudresourcemanager" in url
  if of_project and (directory / "instead").exists()? {
    let instead = json.decode((directory / "instead").read_text()?)?.require(Instead)?
    return Ok(cloud.Response(status: instead.status, body: instead.body, at: 0))
  }
  let name = if "/compute/v1/" in url { url.split("/compute/v1/")[1].split("/testIamPermissions")[0] } else { "" }
  if name.ends_with("/gone") { return Ok(cloud.Response(status: 404, body: {}, at: 0)) }
  let sorts: Map[Str] = {disks: "Disk", firewalls: "Firewall", images: "Image", instances: "Instance"}
  let sort_of = if name == "" { "" } else { f"compute.googleapis.com/{sorts.get(name.split("/")[-2])?}" }
  let roles = json.decode((directory / "roles").read_text()?)?.require(List[cloud_role.Role])?
  let given = [
    permission for role in roles
    if (role.on == cloud_role.Project or "/serviceAccounts/" in url) and (role.condition == "" or fulfilled(role.condition, sort_of, name))
    for permission in role.permissions if permission in permissions
  ]
  # Google leaves out an empty list.
  let body: Map[Any] = if given.is_empty() { {} } else { {permissions: given} }
  Ok(cloud.Response(status: 200, body:, at: 0))
}

pure failed(result: Result[cloud.Response, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

proc probed(directory: Path, roles: List[cloud_role.Role], body: Str) -> Result[List[cloud_role.Finding], Error] {
  (directory / "roles").write(json.encode(roles)?)?
  env ({IAC_FAKE_POLICY: directory}) { cloud_role.probe(google, declared(body)?)? }
}

pure theirs() -> Str {
  ALL.replace("iac-trial-vm", with: "boxes").replace("iac-trial-ssh", with: "boxes-ssh")
}

test the_probe_accepts_exactly_the_roles { |ctx|
  let dir = test.temp_dir(ctx)?
  for body in [ALL, theirs()] {
    let found = probed(dir, cloud_role.roles(), body)?
    assert [item.text for item in found if !item.as_expected] == [] and [item.text.split(":")[0] for item in found].len() == 6
  }
  # Any permission that is missing, and any that is too much, is named.
  for role in cloud_role.roles() {
    for permission in role.permissions {
      # Only these are never asked: whether something could be made under a name, and what is allowed for a bucket.
      if role.condition != "" and (permission.ends_with(".create") or permission.starts_with("storage.")) { continue }
      let without = [{...item, permissions: [other for other in item.permissions if other != permission]} for item in cloud_role.roles()]
      assert true in [f"refused, but needed: {permission}" in item.text and !item.as_expected for item in probed(dir, without, ALL)?], permission
    }
  }
  for permission in cloud_role.OUTSIDE {
    let more = cloud_role.roles() + [cloud_role.Role(role: cloud_role.Read, on: cloud_role.Project, condition: "", permissions: [permission])]
    assert true in [f"allowed, but should not be: {permission}" in item.text and !item.as_expected for item in probed(dir, more, ALL)?], permission
  }
}

test the_probe_finds_a_condition_that_was_forgotten { |ctx|
  let free = [{...role, condition: ""} for role in cloud_role.roles()]
  let found = probed(test.temp_dir(ctx)?, free, theirs())?
  assert [item.text.split(":")[0] for item in found if !item.as_expected] == ["project trial-project", "firewall boxes-ssh", "instance boxes"]
  # An account that may be used everywhere is found at the project.
  let everywhere = [{...role, on: cloud_role.Project} for role in cloud_role.roles()]
  assert "allowed, but should not be: iam.serviceAccounts.actAs" in probed(test.temp_dir(ctx)?, everywhere, ALL)?[0].text
}

test no_answer_is_not_taken_for_a_good_one { |ctx|
  let dir = test.temp_dir(ctx)?
  for case in [
    {instead: "{\"status\": 200, \"body\": {}}", says: "refused, but needed: compute.disks.get"},
    {instead: "{\"status\": 403, \"body\": {\"error\": {\"message\": \"API is off\"}}}", says: "project trial-project: HTTP 403 API is off"},
    {instead: "{\"status\": 403, \"body\": {\"error\": {\"details\": [{\"reason\": \"ACCESS_TOKEN_SCOPE_INSUFFICIENT\"}]}}}", says: "needs the scope cloud-platform"},
  ] {
    (dir / "instead").write(case.instead)?
    let found = probed(dir, cloud_role.roles(), ALL)?[0]
    assert !found.as_expected and case.says in found.text, found.text
  }
  # Somebody without any role is not taken for somebody who may not touch what is not ours.
  let nobody = test.temp_dir(ctx)? / "nobody"
  nobody.mkdir()?
  assert true not in [item.as_expected for item in probed(nobody, [], theirs())?]
  let gone = [item for item in probed(dir, cloud_role.roles(), ALL.replace("iac-trial-vm", with: "gone"))? if "does not exist" in item.text]
  assert gone.len() == 1 and !gone[0].as_expected
}

test the_probe_can_only_ask { |_ctx|
  for wrong in [
    "https://cloudresourcemanager.googleapis.com/v3/projects/p:setIamPolicy", "https://compute.googleapis.com/compute/v1/projects/p/zones/z/instances/i/stop",
    "https://iam.googleapis.com/v1/projects/p/serviceAccounts/a@p.iam.gserviceaccount.com:setIamPolicy", "https://example.com/projects/p:testIamPermissions",
  ] { assert "not a question about permissions" in failed(without_token(wrong, [])), wrong }
}
