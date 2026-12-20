##! What Google has to allow for the engine, so that it can refuse everything else: the permissions behind each request, the roles that follow
##! from them, and a way to ask Google whether it really is so.

use cloud

## Each request that the engine sends, by its method and what its address has after the version, with the permissions that Google's reference
## names for it and for the fields that the engine may put into it. Where the reference says "one or more of", those for what the
## engine never does are left out: making a disk together with an instance or with attaching it, interfaces for Private Service Connect, replacing an object.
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
  "POST projects/*/zones/*/instances/*/stop": ["compute.instances.stop"],
  "POST projects/*/zones/*/instances/*/detachDisk": ["compute.instances.detachDisk"],
  "PATCH projects/*/zones/*/instances/*/updateShieldedInstanceConfig": ["compute.instances.updateShieldedInstanceConfig"],
  "POST projects/*/zones/*/instances/*/attachDisk": ["compute.disks.use", "compute.instances.attachDisk"],
  "POST projects/*/zones/*/instances/*/start": ["compute.instances.start"],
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
  # What `probe` sends. Compute Engine answers only those who may list resources of the kind:
  # https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/testIamPermissions, and the same for the other kinds
  "POST projects/*/zones/*/disks/*/testIamPermissions": ["compute.disks.list"],
  "POST projects/*/global/firewalls/*/testIamPermissions": ["compute.firewalls.list"],
  "POST projects/*/global/images/*/testIamPermissions": ["compute.images.list"],
  "POST projects/*/zones/*/instances/*/testIamPermissions": ["compute.instances.list"],
  # https://docs.cloud.google.com/resource-manager/reference/rest/v3/projects/testIamPermissions
  "POST projects/*:testIamPermissions": [],
  # https://docs.cloud.google.com/iam/docs/reference/rest/v1/projects.serviceAccounts/testIamPermissions
  "POST projects/*/serviceAccounts/*:testIamPermissions": [],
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
  if words[0] == "iam" { return ActAs }
  if words[0] == "storage" { return if words[2] == "list" { Change } else { ChangeNamed } }
  if !words[1].ends_with("Operations") and words[2] in ["get", "list"] { return Read }
  if words[1] in NAMED { ChangeNamed } else { Change }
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

# The end of a gcloud command that grants a role, or takes it back. gcloud needs the condition for both.
pure binding(project: Str, member: Str, runs_as: Str, role: Role, change: Str) -> Str {
  let condition = if role.condition == "" { "None" } else { f"'title={role.role},expression={role.condition}'" }
  let where = if role.on == Project { f"projects {change} {project}" } else { f"iam service-accounts {change} {runs_as} --project={project}" }
  f"gcloud {where} --member={member} --role=projects/{project}/roles/{role.role} --condition={condition} --quiet"
}

pure checked(project: Str, member: Str, runs_as: Str) -> Result[Unit, cloud.CloudError] {
  if !PROJECT.matches(project) { return Err(cloud.CloudError.Invalid(f"not a project ID: {project}")) }
  if !MEMBER.matches(member) { return Err(cloud.CloudError.Invalid(f"not user:ADDRESS or serviceAccount:ADDRESS: {member}")) }
  if !RUNS_AS.matches(runs_as) { return Err(cloud.CloudError.Invalid(f"not the address of a service account: {runs_as}")) }
  Ok()
}

## The commands with which the owner makes the roles and grants them to a member such as `user:...` or `serviceAccount:...`. `runs_as` is the
## address of the service account that instances run as. No command asks anything, because a question would swallow the next pasted line.
export pure granting(project: Str, member: Str, runs_as: Str) -> Result[List[Str], cloud.CloudError] {
  checked(project, member, runs_as)?
  Ok([
    line for role in roles()
    for line in [
      f"gcloud iam roles create {role.role} --project={project} --title={role.role} --stage=GA --permissions={role.permissions.join(",")} --quiet",
      binding(project, member, runs_as, role, "add-iam-policy-binding"),
    ]
  ])
}

## The commands that take back what `granting` grants: first every grant, then the roles.
export pure revoking(project: Str, member: Str, runs_as: Str) -> Result[List[Str], cloud.CloudError] {
  checked(project, member, runs_as)?
  Ok([binding(project, member, runs_as, role, "remove-iam-policy-binding") for role in roles()] + [f"gcloud iam roles delete {role.role} --project={project} --quiet" for role in roles()])
}

## Things that the engine never does, some of which would let it give itself more. Only a sample: Google has thousands.
export const OUTSIDE = [
  "compute.addresses.create", "compute.disks.createSnapshot", "compute.disks.setIamPolicy", "compute.instances.addAccessConfig", "compute.instances.osAdminLogin",
  "compute.instances.setIamPolicy", "compute.instances.setMachineType", "compute.projects.setCommonInstanceMetadata", "compute.routes.create", "iam.roles.create",
  "iam.roles.update", "iam.serviceAccountKeys.create", "iam.serviceAccounts.create", "iam.serviceAccounts.getAccessToken",
  "iam.serviceAccounts.implicitDelegation", "iam.serviceAccounts.setIamPolicy", "iam.serviceAccounts.signBlob", "iam.serviceAccounts.signJwt",
  "resourcemanager.projects.setIamPolicy", "secretmanager.versions.access", "serviceusage.services.enable", "storage.buckets.setIamPolicy",
  "storage.buckets.update", "storage.objects.update",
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

# What can be asked about a resource that exists, which is not whether it may be made.
pure about_existing(permissions: List[Str], start: Str) -> List[Str] {
  [permission for permission in permissions if permission.starts_with(start) and !permission.ends_with(".create")]
}

## What to ask about a project and about each declared resource whose name a condition or a grant of its own can limit.
export pure questions(project: Str, resources: List[cloud.Resource]) -> List[Question] {
  # Google looks at no name when it is asked about the project, so there it must refuse what the condition limits.
  var out = [Question(
    about: f"project {project}", url: f"https://cloudresourcemanager.googleapis.com/v3/projects/{project}:testIamPermissions",
    allowed: held(Read) + held(Change), refused: held(ChangeNamed) + held(ActAs) + OUTSIDE,
  )]
  for item in resources {
    let target = cloud.address(project, item.kind, item.location, item.name)
    let about = f"{item.kind} {item.name}"
    match item.kind {
      cloud.Network | cloud.Subnetwork => {}
      cloud.ServiceAccount => {
        out += [Question(about:, url: f"{target}:testIamPermissions", allowed: held(ActAs), refused: about_existing(OUTSIDE, "iam.serviceAccounts."))]
      }
      cloud.Disk | cloud.Firewall | cloud.Image | cloud.Instance => {
        let start = f"compute.{target.split("/")[-2]}."
        let changes = about_existing(held(ChangeNamed), start)
        let never = about_existing(OUTSIDE, start)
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

## Ask Google all of it, about what one or more declarations of the same project name. The last findings say what the others leave open.
export proc probe(ask: Ask, declarations: List[cloud.Declaration]) -> Result[List[Finding], Error] {
  let project = declarations[0].project
  for other in declarations { fail f"the declarations are for different projects: {project} and {other.project}" if other.project != project }
  var out: List[Finding] = []
  var asked: List[Str] = []
  for question in questions(project, [item for wanted in declarations for item in wanted.resources]) {
    out += [judged(question, ask(question.url, question.allowed + question.refused)?)]
    asked += question.allowed
  }
  let open = [permission for permission in held(ChangeNamed) if permission not in asked]
  let none = open.len() == held(ChangeNamed).len()
  Ok(out + [
    Finding(
      as_expected: !none,
      text: if none { f"{ChangeNamed}: not asked about, because nothing declared is ours to change; declare something named {cloud.PREFIX}... too" } else { f"not asked about: {open.join(", ")}" },
    ),
    Finding(as_expected: true, text: "what should be refused is only a sample; only reading the IAM policies of the project and of its service accounts shows everything that is granted"),
  ])
}
