use cloud
use cloud_google
use cloud_role
use cloud_upload
use fake_google
use fake_storage
use google_machines
use compute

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
shieldedInstanceConfig = {enableSecureBoot = true}
deletionProtection = true
labels = {use = "web"}
tags = {items = ["web"]}
metadata = {items = [{key = "a", value = "web"}]}

"""

pure altered() -> Str {
  ALL.replace("REGIONAL", with: "GLOBAL").replace("IPV4_ONLY", with: "IPV4_IPV6").replace("\"22\"", with: "\"2222\"").replace("\"one\"", with: "\"two\"")
    .replace("iac-trial-subnet\"}]", with: "iac-trial-subnet\", accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]}]").replace("[\"e2-micro\"]", with: "[\"e2-micro\", \"external IPv4 address\"]\nexternal_ipv4 = \"a test\"")
    .replace("\"web\"", with: "\"db\"").replace("= true}", with: "= false}").replace("deletionProtection = true", with: "deletionProtection = false")
}

# The same without the external IPv4 address again.
pure shut() -> Str {
  altered().replace("accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]", with: "accessConfigs = []").replace(", \"external IPv4 address\"]\nexternal_ipv4", with: "]\ninternal_only")
}

# The same with another boot disk for the instance.
pure moved() -> Str {
  let disk = altered().split("[[resources]]\nkind = \"disk\"")[1].split("[[resources]]")[0]
  altered().replace("@disk/iac-trial-disk", with: "@disk/iac-trial-next") + f"[[resources]]\nkind = \"disk\"{disk.replace("iac-trial-disk", with: "iac-trial-next")}"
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

# Google's answer to the probe does not matter here.
proc asked_about(url: Str, permissions: List[Str]) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  assert !permissions.is_empty()
  noted("POST", url.replace("/v3/", with: "/v1/"))?
  Ok(cloud.Response(status: 200, body: {}, at: 0))
}

# The entry of the table for a request, or an empty text.
pure entry(sent: Str) -> Str {
  let parts = sent.split("/")
  for known in cloud_role.REQUESTS.keys() {
    let wanted = known.split("/")
    if wanted.len() == parts.len() and false not in [wanted[i] == parts[i] or (wanted[i].starts_with("*") and parts[i].ends_with(wanted[i][1..])) for i in range(parts.len())] { return known }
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

# A machine from its lease to its end, and a disk that stayed.
proc leased() {
  let place = google_machines.Place(project: PROJECT, zone: "us-west1-b", subnet: "boxes-subnet", call:, pause:)
  let want = compute.Want(arch: "aarch64", vcpus: 8, memory_mib: 1024, disk_gib: 10, spot: true, shared: false, regions: [], machines: [], most_hourly: 0, ipv4: false)
  let image = "iac-trial-worker"
  let before = fake_google.known()?
  fake_google.know({...before, resources: {[f"projects/{PROJECT}/global/images/{image}"]: {name: image, status: "READY", architecture: "ARM64"}}})?
  let order = compute.Order(lease: "w-1", offer: google_machines.offers(place, want)?[0], image:, disk_gib: 10, ipv4: false, until: 3600, campaign: "c", boot: b"{}")
  let made = google_machines.launch(place, order, 0)?
  assert google_machines.machines(place)? == [made]
  google_machines.end(place, made)?
  let left = google_machines.leftovers(place)?
  assert left == []
  google_machines.remove(place, compute.Leftover(provider: "google", region: made.region, kind: "disk", id: made.id, lease: "w-1", hourly: 0, since: 0))?
  fake_google.know({...fake_google.known()?, resources: {}})?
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
  let world = cloud.World(call:, pause:, uptime: fake_google.uptime, after: go_on, admit: fake_google.admit)
  let looked = dir / "looked"
  env ({IAC_FAKE_GOOGLE: google, IAC_FAKE_STORAGE: storage}) {
    env ({IAC_ASKED: looked}) { let _ = cloud.adopt(world, schema, declared(ACCOUNT)?, dir / "state")? }?
    for body in [ALL, altered(), shut(), moved(), ACCOUNT] {
      let wanted = declared(body)?
      let plan = env ({IAC_ASKED: looked}) {
        let state = cloud.load(dir / "state", PROJECT)?
        cloud.plan(schema, wanted, state, cloud.observe(world, wanted, state)?)?
      }?
      assert !plan.steps.is_empty()
      env ({IAC_ASKED: dir / "changed"}) { cloud.apply(world, schema, wanted, dir / "state", plan)? }?
    }
    assert fake_google.known()?.resources.is_empty()
    env ({IAC_ASKED: dir / "changed"}) { leased()? }?
    let source = dir / "image.tar.gz"
    source.write(b"a disk image")?
    let archive = cloud_upload.measured(source, go_on)?
    let cloud_storage = cloud_upload.World(ask:, put:, after: go_on)
    env ({IAC_ASKED: dir / "changed"}) {
      let _ = cloud_upload.upload(cloud_storage, PROJECT, PLACE, archive)?
      cloud_upload.remove(cloud_storage, PROJECT, PLACE, archive)?
    }?
    env ({IAC_ASKED: dir / "probed"}) { let _ = cloud_role.probe(asked_about, [declared(ALL)?])? }?
  }?
  let for_looking = entries(looked)?
  let for_probing = entries(dir / "probed")?
  let sent = for_looking + entries(dir / "changed")? + for_probing
  assert [known for known in cloud_role.REQUESTS.keys() if known not in sent] == []
  let verbs = [verb for {key: _kind, value: fields} in cloud.VERBS for verb in fields.values() if verb != ""] + cloud.SWAP
  assert [verb for verb in verbs if true not in [known.ends_with(f"/{verb}") for known in sent]] == []
  # Planning, adopting and probing need the first role only, and to look at the service account.
  let reading = cloud_role.roles()[0]
  let looking = [permission for known in for_looking + for_probing for permission in cloud_role.REQUESTS.get(known)?]
  assert reading.role == cloud_role.Read and (looking |> sort) == (reading.permissions + ["iam.serviceAccounts.get"] |> sort)
}

test each_permission_is_in_one_role_and_limited_where_google_can { |_ctx|
  let roles = cloud_role.roles()
  let needed = [permission for {key: _request, value: permissions} in cloud_role.REQUESTS for permission in permissions]
  let given = [permission for role in roles for permission in role.permissions]
  assert [permission for permission in needed if permission not in given] == [] and [given[i] for i in range(given.len()) if given[i] not in needed or given[i] in given[..i]] == []
  assert false not in [permission.starts_with("compute.") and (permission.ends_with(".get") or permission.ends_with(".list")) for permission in roles[0].permissions]
  for role in roles {
    for permission in role.permissions {
      # Nothing about service accounts is granted for the whole project.
      assert permission.starts_with("iam.") == (role.on == cloud_role.Account), permission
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

# The parts of an expression between an operator that is in no parentheses.
pure split_at(expression: Str, operator: Str) -> List[Str] {
  var parts: List[Str] = []
  var open: List[Str] = []
  for piece in expression.split(operator) {
    open += [piece]
    let sofar = open.join(operator)
    if sofar.split("(").len() == sofar.split(")").len() {
      parts += [sofar]
      open = []
    }
  }
  parts
}

# What a condition makes of a resource, as https://docs.cloud.google.com/iam/docs/conditions-attribute-reference says. Anything unknown in it is false.
pure fulfilled(condition: Str, sort_of: Str, name: Str) -> Bool {
  let either = split_at(condition, " || ")
  if either.len() > 1 { return true in [fulfilled(part, sort_of, name) for part in either] }
  let both = split_at(condition, " && ")
  if both.len() > 1 { return false not in [fulfilled(part, sort_of, name) for part in both] }
  if condition.starts_with("(") { return fulfilled(condition[1..condition.count_chars() - 1], sort_of, name) }
  let parts = condition.split("\"")
  if parts.len() == 3 and parts[2] == ")" and parts[0] == "resource.name.startsWith(" { return name.starts_with(parts[1]) }
  if parts.len() == 3 and parts[2] == "" and parts[0] == "resource.name == " { return name == parts[1] }
  if parts.len() == 3 and parts[2] == "" and parts[0] == "resource.service == " { return sort_of.split("/")[0] == parts[1] }
  if parts.len() != 5 or [parts[0], parts[2], parts[4]] != ["resource.name.extract(", ").startsWith(", ")"] { return false }
  let before = parts[1].split("{name}")[0]
  before in name and name.split(before)[1..].join(before).starts_with(parts[3])
}

pure limiting() -> Str {
  [role.condition for role in cloud_role.roles() if role.role == cloud_role.ChangeNamed][0]
}

test the_condition_tells_names_apart { |_ctx|
  let condition = limiting()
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

test google_and_the_engine_allow_the_same_names_of_boxes { |_ctx|
  let zone = "zones/us-west1-b"
  let mine = "default-512823"
  let kinds: Map[Str] = {disk: "Disk", firewall: "Firewall", image: "Image", instance: "Instance", network: "Network", subnetwork: "Subnetwork"}
  for case in [
    {project: mine, kind: cloud.Instance, location: zone, name: "boxes", ours: true},
    {project: mine, kind: cloud.Disk, location: zone, name: "boxes", ours: true},
    {project: mine, kind: cloud.Disk, location: zone, name: "boxes-alpine", ours: true},
    {project: mine, kind: cloud.Disk, location: zone, name: "boxes-data", ours: true},
    {project: mine, kind: cloud.Firewall, location: "global", name: "boxes-ssh", ours: true},
    {project: "default-512824", kind: cloud.Instance, location: zone, name: "boxes", ours: false},
    {project: "default-512824", kind: cloud.Firewall, location: "global", name: "boxes-ssh", ours: false},
    {project: mine, kind: cloud.Instance, location: "zones/us-west1-a", name: "boxes", ours: false},
    {project: mine, kind: cloud.Instance, location: zone, name: "boxes-alpine", ours: false},
    {project: mine, kind: cloud.Instance, location: zone, name: "boxes-2", ours: false},
    {project: mine, kind: cloud.Disk, location: zone, name: "boxes-data-2", ours: false},
    {project: mine, kind: cloud.Disk, location: zone, name: "my-boxes", ours: false},
    {project: mine, kind: cloud.Firewall, location: "global", name: "boxes", ours: false},
    {project: mine, kind: cloud.Image, location: "global", name: "boxes", ours: false},
    {project: mine, kind: cloud.Network, location: "global", name: "boxes-vpc", ours: false},
    {project: mine, kind: cloud.Subnetwork, location: "regions/us-west1", name: "boxes-subnet", ours: false},
  ] {
    let name = cloud.link(case.project, case.kind, case.location, case.name).split("/compute/v1/")[1]
    assert cloud.allowed(case.project, case.kind, case.location, case.name) == case.ours, name
    assert fulfilled(limiting(), f"compute.googleapis.com/{kinds.get(f"{case.kind}")?}", name) == case.ours, name
  }
  assert !cloud.allowed(mine, cloud.ServiceAccount, "global", "boxes-compute") and cloud.EXACT.len() == 5
}

test the_probe_asks_about_what_may_be_changed_of_boxes { |ctx|
  let dir = test.temp_dir(ctx)?
  let body = (fs.cwd()? / "inventory/cloud/boxes.toml").read_text()?
  assert [item.text for item in probed(dir, cloud_role.roles(), body)? if !item.as_expected] == []
  let without = [role for role in cloud_role.roles() if role.role != cloud_role.ChangeNamed]
  assert [item.text.split(": refused, but needed")[0] for item in probed(dir, without, body)? if !item.as_expected] == ["disk boxes-alpine", "disk boxes-data", "instance boxes"]
}

# https://docs.cloud.google.com/iam/quotas: "Logic operators in a role binding's condition expression", read on 2026-12-22.
test the_condition_has_no_more_operators_than_google_takes { |_ctx|
  let condition = limiting()
  assert condition.split(" || ").len() - 1 + (condition.split(" && ").len() - 1) + (condition.split("!").len() - 1) <= 12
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
  let everywhere = [permission for role in roles if role.on == cloud_role.Project and role.condition == "" for permission in role.permissions]
  if sort_of != "" and f"compute.{name.split("/")[-2]}.list" not in everywhere {
    let body = json.decode("{\"error\": {\"message\": \"may not list\"}}")?.require(Map[Any])?
    return Ok(cloud.Response(status: 403, body:, at: 0))
  }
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
  asked(directory, [body])
}

proc asked(directory: Path, bodies: List[Str]) -> Result[List[cloud_role.Finding], Error] {
  env ({IAC_FAKE_POLICY: directory}) { cloud_role.probe(google, [declared(body)? for body in bodies])? }
}

pure theirs() -> Str {
  ALL.replace("iac-trial-vm", with: "boxes").replace("iac-trial-ssh", with: "boxes-ssh")
}

test the_probe_accepts_exactly_the_roles { |ctx|
  let dir = test.temp_dir(ctx)?
  for body in [ALL, theirs()] {
    let found = probed(dir, cloud_role.roles(), body)?
    assert [item.text for item in found if !item.as_expected] == [] and found.len() == 8
    assert "not asked about: " in found[6].text and "compute.disks.create" in found[6].text and "compute.disks.delete" not in found[6].text
    assert "only a sample" in found[7].text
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
  let grave = [
    "compute.instances.osAdminLogin", "iam.roles.create", "iam.serviceAccounts.implicitDelegation", "iam.serviceAccounts.signBlob",
    "iam.serviceAccounts.signJwt", "secretmanager.versions.access", "storage.objects.update",
  ]
  assert [permission for permission in grave if permission not in cloud_role.OUTSIDE] == []
  for permission in cloud_role.OUTSIDE {
    let more = cloud_role.roles() + [cloud_role.Role(role: cloud_role.Read, on: cloud_role.Project, condition: "", permissions: [permission])]
    assert true in [f"allowed, but should not be: {permission}" in item.text and !item.as_expected for item in probed(dir, more, ALL)?], permission
    # The same if it is granted on the service account only, or on what is not ours.
    if permission.starts_with("iam.serviceAccounts.") and permission != "iam.serviceAccounts.create" {
      let there = cloud_role.roles() + [cloud_role.Role(role: cloud_role.ActAs, on: cloud_role.Account, condition: "", permissions: [permission])]
      assert [item.text for item in probed(dir, there, ALL)? if !item.as_expected] == [f"service-account robot: allowed, but should not be: {permission}"]
    }
  }
}

test the_probe_fails_if_it_asks_about_nothing_of_ours { |ctx|
  let dir = test.temp_dir(ctx)?
  let others = ALL.replace("iac-trial-", with: "boxes-")
  let without = [role for role in cloud_role.roles() if role.role != cloud_role.ChangeNamed]
  for roles in [cloud_role.roles(), without] {
    let wrong = [item.text for item in probed(dir, roles, others)? if !item.as_expected]
    assert wrong.len() == 1 and wrong[0].starts_with("iacCloudChangeNamed: not asked about"), wrong.join("\n")
  }
  # A second declaration with something of ours makes up for it, and finds that the role is missing.
  let ours = ALL.split("[[resources]]\nkind = \"image\"")[0]
  (dir / "roles").write(json.encode(cloud_role.roles())?)?
  let both = asked(dir, [others, ours])?
  assert [item.text for item in both if !item.as_expected] == [] and both.len() == 10
  (dir / "roles").write(json.encode(without)?)?
  let missing = asked(dir, [others, ours])?
  assert [item.text.split(":")[0] for item in missing if !item.as_expected] == ["firewall iac-trial-ssh"]
  let elsewhere = match asked(dir, [others, ours.replace("trial-project", with: "other-project")]) {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
  assert "different projects" in elsewhere, elsewhere
}

test the_probe_finds_a_condition_that_covers_what_is_not_ours { |ctx|
  for start in ["", "b"] {
    let wide = [{...role, condition: if role.condition == "" { "" } else { f"{role.condition} || {role.condition.replace("iac-trial-", with: start)}" }} for role in cloud_role.roles()]
    let found = probed(test.temp_dir(ctx)?, wide, theirs())?
    assert [item.text.split(", but should not be")[0] for item in found if !item.as_expected] == ["firewall boxes-ssh: allowed", "instance boxes: allowed"]
  }
}

test the_probe_cannot_ask_about_what_it_may_not_list { |ctx|
  let dir = test.temp_dir(ctx)?
  for kind in ["disk", "firewall", "image", "instance"] {
    let without = [{...role, permissions: [permission for permission in role.permissions if permission != f"compute.{kind}s.list"]} for role in cloud_role.roles()]
    assert true in [item.text.starts_with(f"{kind} iac-trial-") and "HTTP 403 may not list" in item.text and !item.as_expected for item in probed(dir, without, ALL)?], kind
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
    {instead: "{\"status\": 200, \"body\": {}}", says: "refused, but needed: compute.addresses.list, compute.disks.get"},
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
  assert true not in [item.as_expected for item in probed(nobody, [], theirs())?[..6]]
  let gone = [item for item in probed(dir, cloud_role.roles(), ALL.replace("iac-trial-vm", with: "gone"))? if "does not exist" in item.text]
  assert gone.len() == 1 and !gone[0].as_expected
}

test the_probe_can_only_ask { |_ctx|
  for wrong in [
    "https://cloudresourcemanager.googleapis.com/v3/projects/p:setIamPolicy", "https://compute.googleapis.com/compute/v1/projects/p/zones/z/instances/i/stop",
    "https://iam.googleapis.com/v1/projects/p/serviceAccounts/a@p.iam.gserviceaccount.com:setIamPolicy", "https://example.com/projects/p:testIamPermissions",
  ] { assert "not a question about permissions" in failed(without_token(wrong, [])), wrong }
}
