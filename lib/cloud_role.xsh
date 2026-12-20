##! What Google has to allow for the engine, so that it can refuse everything else: the permissions behind each request, the roles that follow
##! from them, and a way to ask Google whether it really is so.

use cloud

## Each request that the engine sends, by its method and what its address has after the version, with the permissions that Google's reference
## names for it and for the fields that the engine may put into it. Where the reference says "one or more of", those for what the
## engine never does are left out: making a disk together with an instance, interfaces for Private Service Connect, replacing an object.
export const REQUESTS: Map[List[Str]] = {
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/networks
  "GET projects/*/global/networks/*": ["compute.networks.get"],
  "POST projects/*/global/networks": ["compute.networks.create"],
  "PATCH projects/*/global/networks/*": ["compute.networks.get", "compute.networks.update"],
  "DELETE projects/*/global/networks/*": ["compute.networks.delete"],
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/subnetworks
  "GET projects/*/regions/*/subnetworks/*": ["compute.subnetworks.get"],
  "POST projects/*/regions/*/subnetworks": ["compute.networks.updatePolicy", "compute.subnetworks.create"],
  "PATCH projects/*/regions/*/subnetworks/*": ["compute.subnetworks.get", "compute.subnetworks.update"],
  "DELETE projects/*/regions/*/subnetworks/*": ["compute.subnetworks.delete"],
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/firewalls
  "GET projects/*/global/firewalls/*": ["compute.firewalls.get"],
  "POST projects/*/global/firewalls": ["compute.firewalls.create", "compute.networks.updatePolicy"],
  "PATCH projects/*/global/firewalls/*": ["compute.firewalls.get", "compute.firewalls.update", "compute.networks.updatePolicy"],
  "DELETE projects/*/global/firewalls/*": ["compute.firewalls.delete", "compute.networks.updatePolicy"],
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/disks
  "GET projects/*/zones/*/disks/*": ["compute.disks.get"],
  "POST projects/*/zones/*/disks": ["compute.disks.create", "compute.disks.setLabels", "compute.images.useReadOnly"],
  "POST projects/*/zones/*/disks/*/setLabels": ["compute.disks.setLabels"],
  "DELETE projects/*/zones/*/disks/*": ["compute.disks.delete"],
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/images
  "GET projects/*/global/images/*": ["compute.images.get"],
  "POST projects/*/global/images": ["compute.images.create", "compute.images.setLabels"],
  "PATCH projects/*/global/images/*": ["compute.images.get", "compute.images.update"],
  "POST projects/*/global/images/*/setLabels": ["compute.images.setLabels"],
  "DELETE projects/*/global/images/*": ["compute.images.delete"],
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances
  "GET projects/*/zones/*/instances/*": ["compute.instances.get"],
  "POST projects/*/zones/*/instances": [
    "compute.disks.use", "compute.instances.create", "compute.instances.setDeletionProtection", "compute.instances.setLabels",
    "compute.instances.setMetadata", "compute.instances.setServiceAccount", "compute.instances.setTags", "compute.networks.use",
    "compute.networks.useExternalIp", "compute.subnetworks.use", "compute.subnetworks.useExternalIp", "iam.serviceAccounts.actAs",
  ],
  "POST projects/*/zones/*/instances/*/setDeletionProtection": ["compute.instances.setDeletionProtection"],
  "POST projects/*/zones/*/instances/*/setDiskAutoDelete": ["compute.disks.update", "compute.instances.setDiskAutoDelete"],
  "POST projects/*/zones/*/instances/*/setLabels": ["compute.instances.setLabels"],
  # For an instance that has a service account: https://docs.cloud.google.com/compute/docs/metadata/setting-custom-metadata
  "POST projects/*/zones/*/instances/*/setMetadata": ["compute.instances.get", "compute.instances.setMetadata", "iam.serviceAccounts.actAs"],
  "POST projects/*/zones/*/instances/*/setTags": ["compute.instances.setTags"],
  "DELETE projects/*/zones/*/instances/*": ["compute.instances.delete"],
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/globalOperations, and the same for regions and zones
  "GET projects/*/global/operations": ["compute.globalOperations.list"],
  "GET projects/*/global/operations/*": ["compute.globalOperations.get"],
  "GET projects/*/regions/*/operations": ["compute.regionOperations.list"],
  "GET projects/*/regions/*/operations/*": ["compute.regionOperations.get"],
  "GET projects/*/zones/*/operations": ["compute.zoneOperations.list"],
  "GET projects/*/zones/*/operations/*": ["compute.zoneOperations.get"],
  # https://docs.cloud.google.com/iam/docs/reference/rest/v1/projects.serviceAccounts/get
  "GET projects/*/serviceAccounts/*": ["iam.serviceAccounts.get"],
  # https://docs.cloud.google.com/storage/docs/access-control/iam-json
  "GET b": ["storage.buckets.list"],
  "POST b": ["storage.buckets.create"],
  "DELETE b/*": ["storage.buckets.delete"],
  "GET b/*/o/*": ["storage.objects.get"],
  "POST b/*/o": ["storage.objects.create"],
  "DELETE b/*/o/*": ["storage.objects.delete"],
  # The address of an upload is enough by itself: https://docs.cloud.google.com/storage/docs/resumable-uploads#session-uris
  "PUT b/*/o": [],
}

# The kinds of resource whose names Google can look at in a condition, besides buckets and objects:
# https://docs.cloud.google.com/iam/docs/conditions-resource-attributes
const NAMED: Map[Str] = {disks: "Disk", firewalls: "Firewall", images: "Image", instances: "Instance"}

## The roles that the engine's account gets.
export enum Grant: Str { Read = "iacCloudRead", Change = "iacCloudChange", ChangeNamed = "iacCloudChangeNamed", ActAs = "iacCloudActAs" }
## Where a role is granted. `Account` is the service account that instances run as.
export enum Place: Str { Project = "project", Account = "service-account" }
## A role as Google takes it, and the condition under which it is granted, which is empty for none.
export type Role = {role: Grant, on: Place, condition: Str, permissions: List[Str]}

# A change goes into the role with the condition if Google can look at the name of what is changed. Lists are asked of the project, which has no
# name there: https://docs.cloud.google.com/iam/docs/configuring-resource-based-access#parent-only_permissions
pure grant_of(permission: Str) -> Grant {
  let words = permission.split(".")
  if permission == "iam.serviceAccounts.actAs" { return ActAs }
  if words[0] != "storage" and !words[1].ends_with("Operations") and words[2] == "get" { return Read }
  if (words[0] == "storage" or words[1] in NAMED) and words[2] != "list" { ChangeNamed } else { Change }
}

# Only what the engine may change. The types are needed because the name of an object can look like anything.
pure condition() -> Str {
  let parts = [
    f"(resource.type == \"compute.googleapis.com/{sort_of}\" && resource.name.extract(\"/{collection}/" + "{name}" + f"\").startsWith(\"{cloud.PREFIX}\"))"
    for {key: collection, value: sort_of} in NAMED
  ]
  (parts + [f"resource.name.startsWith(\"projects/_/buckets/{cloud.PREFIX}\")"]).join(" || ")
}

## The roles that follow from the requests.
export pure roles() -> List[Role] {
  var all: List[Str] = []
  for {key: _request, value: permissions} in REQUESTS { all += [permission for permission in permissions if permission not in all] }
  [
    Role(
      role:, on: if role == ActAs { Account } else { Project }, condition: if role == ChangeNamed { condition() } else { "" },
      permissions: [permission for permission in all if grant_of(permission) == role] |> sort,
    )
    for role in [Read, Change, ChangeNamed, ActAs]
  ]
}

const PROJECT = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"
const MEMBER = rx"^(user|serviceAccount):[A-Za-z0-9._+-]+@[A-Za-z0-9.-]+$"
const RUNS_AS = rx"^[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com$"

## The commands with which the owner makes the roles and grants them to a member such as `user:...` or `serviceAccount:...`. `runs_as` is the
## address of the service account that instances run as.
export pure commands(project: Str, member: Str, runs_as: Str) -> Result[List[Str], cloud.CloudError] {
  if !PROJECT.matches(project) { return Err(cloud.CloudError.Invalid(f"not a project ID: {project}")) }
  if !MEMBER.matches(member) { return Err(cloud.CloudError.Invalid(f"not user:ADDRESS or serviceAccount:ADDRESS: {member}")) }
  if !RUNS_AS.matches(runs_as) { return Err(cloud.CloudError.Invalid(f"not the address of a service account: {runs_as}")) }
  var out: List[Str] = []
  for role in roles() {
    let condition = if role.condition == "" { "None" } else { f"'title={role.role},expression={role.condition}'" }
    let where = if role.on == Project { f"projects add-iam-policy-binding {project}" } else { f"iam service-accounts add-iam-policy-binding {runs_as} --project={project}" }
    out += [
      f"gcloud iam roles create {role.role} --project={project} --title={role.role} --stage=GA --permissions={role.permissions.join(",")}",
      f"gcloud {where} --member={member} --role=projects/{project}/roles/{role.role} --condition={condition}",
    ]
  }
  Ok(out)
}

## Things that the engine never does, some of which would let it give itself more.
export const OUTSIDE = [
  "compute.addresses.create", "compute.disks.createSnapshot", "compute.disks.setIamPolicy", "compute.instances.attachDisk", "compute.instances.setIamPolicy",
  "compute.instances.stop", "compute.projects.setCommonInstanceMetadata", "compute.routes.create", "iam.roles.update", "iam.serviceAccountKeys.create",
  "iam.serviceAccounts.create", "iam.serviceAccounts.getAccessToken", "iam.serviceAccounts.setIamPolicy", "resourcemanager.projects.setIamPolicy",
  "serviceusage.services.enable", "storage.buckets.setIamPolicy", "storage.buckets.update",
]

## Ask Google which of some permissions the access in use has for the thing at an address. Changes nothing.
export type Ask = proc(url: Str, permissions: List[Str]) [env, fs, net, time, error] -> Result[cloud.Response, Error]
## What is asked about one thing, and what the answer should be.
export type Question = {about: Str, url: Str, allowed: List[Str], refused: List[Str]}
## What came of a question.
export type Finding = {as_expected: Bool, text: Str}

pure held(role: Grant) -> List[Str] {
  [permission for item in roles() if item.role == role for permission in item.permissions]
}

## What to ask about a project and about each declared resource whose name a condition or a grant of its own can limit.
export pure questions(wanted: cloud.Declaration) -> List[Question] {
  # Google looks at no name when it is asked about the project, so there it must refuse what the condition limits.
  var out = [Question(
    about: f"project {wanted.project}", url: f"https://cloudresourcemanager.googleapis.com/v3/projects/{wanted.project}:testIamPermissions",
    allowed: held(Read) + held(Change), refused: held(ChangeNamed) + held(ActAs) + OUTSIDE,
  )]
  for item in wanted.resources {
    let target = cloud.address(wanted.project, item.kind, item.location, item.name)
    let about = f"{item.kind} {item.name}"
    match item.kind {
      cloud.Network | cloud.Subnetwork => {}
      cloud.ServiceAccount => {
        out += [Question(about:, url: f"{target}:testIamPermissions", allowed: ["iam.serviceAccounts.get"] + held(ActAs), refused: ["iam.serviceAccounts.getAccessToken", "iam.serviceAccounts.setIamPolicy"])]
      }
      cloud.Disk | cloud.Firewall | cloud.Image | cloud.Instance => {
        let start = f"compute.{target.split("/")[-2]}."
        # Making one says nothing about one that is there.
        let changes = [permission for permission in held(ChangeNamed) if permission.starts_with(start) and !permission.ends_with(".create")]
        let never = [permission for permission in OUTSIDE if permission.starts_with(start)]
        let ours = cloud.allowed(item.kind, item.location, item.name)
        # Reading is always allowed, so an answer that says nothing at all is never taken for a refusal.
        out += [Question(about:, url: f"{target}/testIamPermissions", allowed: [f"{start}get"] + (if ours { changes } else { [] }), refused: if ours { never } else { changes + never })]
      }
    }
  }
  out
}

pure judged(question: Question, reply: cloud.Response) -> Finding {
  if reply.status == 404 { return Finding(as_expected: false, text: f"{question.about}: does not exist, so nothing is known about it") }
  if cloud.uncovered(reply) { return Finding(as_expected: false, text: f"{question.about}: not looked at, because this token does not cover the question; it needs the scope cloud-platform") }
  if reply.status != 200 { return Finding(as_expected: false, text: f"{question.about}: {cloud.reason(reply)}") }
  let given = [cloud.text(item) for item in cloud.items_of(reply.body.get("permissions") ?? null)]
  let missing = [permission for permission in question.allowed if permission not in given]
  let surplus = [permission for permission in question.refused if permission in given]
  let wrong = (if missing.is_empty() { [] } else { [f"refused, but needed: {missing.join(", ")}"] }) + (if surplus.is_empty() { [] } else { [f"allowed, but should not be: {surplus.join(", ")}"] })
  Finding(as_expected: wrong.is_empty(), text: f"{question.about}: {if wrong.is_empty() { f"{question.allowed.len()} allowed and {question.refused.len()} refused, as they should be" } else { wrong.join("; ") }}")
}

## Ask Google all of it.
export proc probe(ask: Ask, wanted: cloud.Declaration) -> Result[List[Finding], Error] {
  var out: List[Finding] = []
  for question in questions(wanted) { out += [judged(question, ask(question.url, question.allowed + question.refused)?)] }
  Ok(out)
}
