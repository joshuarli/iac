use cloud
use cloud_bootstrap
use cloud_role
use fake_iam

const PROJECT = "projects/trial-project"
const ENGINE = "iac-engine@trial-project.iam.gserviceaccount.com"
const ROBOT = "robot-1@trial-project.iam.gserviceaccount.com"
const WANTED = cloud_bootstrap.Wanted(project: "trial-project", member: "serviceAccount:iac-engine@trial-project.iam.gserviceaccount.com", runs_as: ROBOT)
const ON: Map[Str] = {"iam.googleapis.com": "ENABLED", "cloudresourcemanager.googleapis.com": "ENABLED"}
type Context = {core_dir: Path, file: Path, name: Str, temp_root: Path, xsh_bin: Path}

# What others granted before: an owner, a condition of their own, and a setting that is none of our business.
const THEIRS = """
{"etag": "etag-0", "auditConfigs": [{"service": "allServices", "auditLogConfigs": [{"logType": "ADMIN_READ"}]}], "bindings": [
  {"role": "roles/owner", "members": ["user:me@example.com"]},
  {"role": "roles/viewer", "members": ["user:guest@example.com", "group:all@example.com"], "condition": {"title": "for now", "description": "until summer", "expression": "request.time < timestamp('2027-07-01T00:00:00Z')"}}
]}"""

proc text_policy(body: Str) -> Result[Map[Any], Error] {
  json.decode(body)?.require(Map[Any])
}

proc project(ctx: Context) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  let robot: Map[Any] = {email: ROBOT, uniqueId: "77", description: "Runs the boxes"}
  let empty: Map[Any] = {etag: "ACAB"}
  env ({IAC_FAKE_IAM: dir}) {
    fake_iam.know(fake_iam.Known(services: ON, accounts: {[ROBOT]: robot}, roles: {}, policies: {[PROJECT]: text_policy(THEIRS)?, [f"{PROJECT}/serviceAccounts/{ROBOT}"]: empty}, next: 1))?
  }?
  Ok(dir)
}

# Without a token, the real way out refuses every request. It must do so for that reason only, not because it does not know the request.
proc through(method: Str, url: Str, body: Map[Any]?, reading: Bool) -> Result[Unit, Error] {
  let gone = env ({IAC_BOOTSTRAP_TOKEN: ""}) { if reading { cloud_bootstrap.look(method, url, body) } else { cloud_bootstrap.call(method, url, body) } }?
  match gone {
    Err(failure) if failure.message == "IAC_BOOTSTRAP_TOKEN is not set" => Ok()
    Err(failure) => Err(failure)
    Ok(_) => test.fail("sent without a token")
  }
}

proc look(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  through(method, url, body, true)?
  fake_iam.call(method, url, body)
}

proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  through(method, url, body, false)?
  fake_iam.call(method, url, body)
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

pure reading() -> cloud_bootstrap.World {
  cloud_bootstrap.World(call: look, pause:)
}

pure changing() -> cloud_bootstrap.World {
  cloud_bootstrap.World(call:, pause:)
}

proc planned(dir: Path, wanted: cloud_bootstrap.Wanted = WANTED) -> Result[cloud_bootstrap.Planned, Error] {
  env ({IAC_FAKE_IAM: dir}) { cloud_bootstrap.plan(reading(), wanted)? }
}

proc applied(dir: Path, wanted: cloud_bootstrap.Wanted = WANTED) -> Result[Int, Error] {
  carried(dir, planned(dir, wanted)?.plan)
}

proc carried(dir: Path, plan: cloud_bootstrap.Plan) -> Result[Int, Error] {
  env ({IAC_FAKE_IAM: dir}) { cloud_bootstrap.apply(changing(), plan)? }
}

proc undone(dir: Path, wanted: cloud_bootstrap.Wanted = WANTED) -> Result[cloud_bootstrap.Planned, Error] {
  env ({IAC_FAKE_IAM: dir}) {
    let found = cloud_bootstrap.undoing(reading(), wanted)?
    cloud_bootstrap.carry_out(changing(), found.plan)?
    found
  }
}

proc known(dir: Path) -> Result[fake_iam.Known, Error] {
  env ({IAC_FAKE_IAM: dir}) { fake_iam.known()? }
}

proc know(dir: Path, next: fake_iam.Known) -> Result[Unit, Error] {
  env ({IAC_FAKE_IAM: dir}) { fake_iam.know(next)? }
}

proc writes(dir: Path) -> Result[List[Str], Error] {
  env ({IAC_FAKE_IAM: dir}) { fake_iam.writes()? }
}

pure grant(role: Str, member: Str, condition: Any) -> Str {
  f"{role} {member} {json.encode(condition) ?? ""}"
}

# Who has which role under which condition, whatever the order.
pure granted(policy: Map[Any]) -> List[Str] {
  [
    grant(cloud.text(cloud.object(item).get("role") ?? null), cloud.text(member), cloud.object(item).get("condition") ?? null)
    for item in cloud.items_of(policy.get("bindings") ?? null) for member in cloud.items_of(cloud.object(item).get("members") ?? null)
  ] |> sort
}

proc granted_at(dir: Path, place: Str) -> Result[List[Str], Error] {
  Ok(granted(known(dir)?.policies.get(place)?))
}

# Everything that decides who may do what, without numbers that differ each time.
proc outcome(dir: Path) -> Result[Str, Error] {
  let now = known(dir)?
  let roles = [f"{name} {(role.get("deleted") ?? false) == true} {json.encode(role.get("includedPermissions") ?? null) ?? ""}" for {key: name, value: role} in now.roles] |> sort
  let policies = [f"{place} {granted(policy).join(" ")}" for {key: place, value: policy} in now.policies] |> sort
  Ok(json.encode({accounts: now.accounts.keys() |> sort, roles: roles, policies: policies})?)
}

pure message(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

pure condition() -> Map[Any] {
  {title: "iacCloudChangeNamed", expression: [role.condition for role in cloud_role.roles() if role.role == cloud_role.ChangeNamed][0]}
}

test the_account_gets_exactly_its_roles_and_nothing_else_changes { |ctx|
  let dir = project(ctx)?
  let before = known(dir)?
  let plan = planned(dir)?
  assert writes(dir)?.is_empty() and known(dir)? == before
  assert [step.deed for step in plan.plan.steps] == [cloud_bootstrap.CreateAccount, cloud_bootstrap.CreateRole, cloud_bootstrap.CreateRole, cloud_bootstrap.CreateRole, cloud_bootstrap.CreateRole, cloud_bootstrap.Grant, cloud_bootstrap.Grant]
  (dir / "lag").write("3")?
  assert applied(dir)? == 7
  let now = known(dir)?
  assert (now.accounts.keys() |> sort) == [ENGINE, ROBOT]
  for role in cloud_role.roles() {
    let made = now.roles.get(f"{PROJECT}/roles/{role.role}")?
    assert made.get("includedPermissions")? == role.permissions and made.get("stage")? == "GA"
  }
  let member = f"serviceAccount:{ENGINE}"
  let plain = [grant(f"{PROJECT}/roles/{name}", member, null) for name in ["iacCloudRead", "iacCloudChange"]]
  let limited = grant(f"{PROJECT}/roles/iacCloudChangeNamed", member, condition())
  assert granted(now.policies.get(PROJECT)?) == (granted(text_policy(THEIRS)?) + plain + [limited] |> sort)
  assert now.policies.get(PROJECT)?.get("auditConfigs")? == text_policy(THEIRS)?.get("auditConfigs")?
  assert granted_at(dir, f"{PROJECT}/serviceAccounts/{ROBOT}")? == [grant(f"{PROJECT}/roles/iacCloudActAs", member, null)]
  assert planned(dir)?.plan.steps.is_empty() and applied(dir)? == 0
}

test a_person_can_get_the_roles_too { |ctx|
  let dir = project(ctx)?
  let person = {...WANTED, member: "user:engine@example.com"}
  let _ = applied(dir, person)?
  assert known(dir)?.accounts.keys() == [ROBOT] and true in ["user:engine@example.com" in grant for grant in granted_at(dir, PROJECT)?]
  let _ = undone(dir, person)?
  assert granted_at(dir, PROJECT)? == granted(text_policy(THEIRS)?)
}

test an_interruption_anywhere_can_be_repeated { |ctx|
  let smooth = project(ctx)?
  let _ = applied(smooth)?
  let made = outcome(smooth)?
  let count = writes(smooth)?.len()
  let _ = undone(smooth)?
  let gone = outcome(smooth)?
  let all = writes(smooth)?.len()
  assert count == 7 and all == 14
  for kind in ["request", "answer"] {
    for at in range(1, all + 1) {
      let dir = project(ctx)?
      let reviewed = planned(dir)?.plan
      (dir / "fault").write(f"{kind} {at}")?
      env ({IAC_FAKE_IAM: dir}) {
        let first = cloud_bootstrap.apply(changing(), reviewed)
        assert first is Err(_) == (at <= count), f"{kind} {at}"
        # The same reviewed plan is enough to go on.
        if first is Err(_) { let _ = cloud_bootstrap.apply(changing(), reviewed)? }
      }?
      assert outcome(dir)? == made, f"{kind} {at}"
      let back = undone(dir)
      assert back is Err(_) == (at > count), f"{kind} {at}"
      if back is Err(_) { let _ = undone(dir)? }
      assert outcome(dir)? == gone, f"{kind} {at}"
    }
  }
}

test only_a_conflict_of_etags_is_tried_again { |ctx|
  let dir = project(ctx)?
  let plan = planned(dir)?.plan
  (dir / "meddle").write("3")?
  let _ = carried(dir, plan)?
  # What the others did in between is still there.
  let now = granted_at(dir, f"{PROJECT}/serviceAccounts/{ROBOT}")?
  assert [grant for grant in now if "user:other-" in grant].len() == 3 and now.len() == 4
  assert writes(dir)?.len() == 10
  let endless = project(ctx)?
  (endless / "meddle").write("99")?
  assert "others kept changing the grants" in message(applied(endless))
  assert granted_at(endless, PROJECT)? == granted(text_policy(THEIRS)?)
  # Another refusal with the same number is not a conflict.
  let refused = project(ctx)?
  (refused / "refuse").write("")?
  assert "not a conflict of etags" in message(applied(refused))
  assert [line for line in writes(refused)? if "setIamPolicy" in line].len() == 1
}

proc carried_out(dir: Path, plan: cloud_bootstrap.Plan) -> Result[Unit, Error] {
  env ({IAC_FAKE_IAM: dir}) { cloud_bootstrap.carry_out(changing(), plan)? }
}

test a_policy_without_an_etag_is_not_written { |ctx|
  let dir = project(ctx)?
  (dir / "no-etag").write("")?
  assert "without an etag" in message(planned(dir))
  (dir / "no-etag").remove()?
  let plan = planned(dir)?.plan
  (dir / "no-etag").write("")?
  assert "without an etag" in message(carried_out(dir, plan))
  assert [line for line in writes(dir)? if "setIamPolicy" in line].is_empty()
}

test a_deleted_role_is_restored_instead_of_made { |ctx|
  let dir = project(ctx)?
  let _ = applied(dir)?
  let _ = undone(dir)?
  # What it allowed when it was deleted is not what it should allow now.
  let now = known(dir)?
  let reading = f"{PROJECT}/roles/iacCloudRead"
  know(dir, {...now, roles: now.roles.set(reading, now.roles.get(reading)?.set("includedPermissions", ["compute.disks.get", "compute.zones.get"]))})?
  let steps = planned(dir)?.plan.steps
  assert [step.deed for step in steps if step.name == "iacCloudRead"] == [cloud_bootstrap.RestoreRole, cloud_bootstrap.ChangeRole]
  let change = [step for step in steps if step.deed == cloud_bootstrap.ChangeRole][0]
  assert change.drops == ["compute.zones.get"] and "compute.disks.list" in change.adds and "compute.disks.get" not in change.adds
  let _ = applied(dir)?
  let role = known(dir)?.roles.get(reading)?
  assert "deleted" not in role and role.get("includedPermissions")? == cloud_role.roles()[0].permissions and planned(dir)?.plan.steps.is_empty()
  # After some days Google gives the ID to nobody.
  let _ = undone(dir)?
  (dir / "purged").write("iacCloudRead\n")?
  let refused = message(applied(dir))
  assert "marked for deletion" in refused and "44 days" in refused
}

test a_disabled_role_is_put_right { |ctx|
  let dir = project(ctx)?
  let _ = applied(dir)?
  let now = known(dir)?
  let name = f"{PROJECT}/roles/iacCloudChange"
  know(dir, {...now, roles: now.roles.set(name, now.roles.get(name)?.set("stage", "DISABLED"))})?
  let steps = planned(dir)?.plan.steps
  assert steps.len() == 1 and steps[0].adds == ["stage GA"] and steps[0].drops == ["stage DISABLED"]
  let _ = applied(dir)?
  assert known(dir)?.roles.get(name)?.get("stage")? == "GA"
}

test a_grant_with_an_older_condition_is_replaced_and_those_of_others_stay { |ctx|
  let dir = project(ctx)?
  let _ = applied(dir)?
  let now = known(dir)?
  let wide = condition().set("expression", "true")
  let shared: Map[Any] = {role: f"{PROJECT}/roles/iacCloudChangeNamed", members: ["user:friend@example.com", f"serviceAccount:{ENGINE}"], condition: wide}
  let policy = text_policy(THEIRS)?
  know(dir, {...now, policies: now.policies.set(PROJECT, policy.set("bindings", cloud.items_of(policy.get("bindings")?) + [shared]))})?
  let plan = planned(dir)?
  assert plan.plan.steps.len() == 1 and plan.plan.steps[0].drops.len() == 1 and plan.plan.steps[0].drops[0].ends_with("if iacCloudChangeNamed: true")
  assert plan.notes.len() == 1 and "user:friend@example.com" in plan.notes[0]
  let _ = applied(dir)?
  let grants = granted_at(dir, PROJECT)?
  assert grant(f"{PROJECT}/roles/iacCloudChangeNamed", "user:friend@example.com", wide) in grants
  assert grant(f"{PROJECT}/roles/iacCloudChangeNamed", f"serviceAccount:{ENGINE}", condition()) in grants
  assert [grant for grant in grants if ENGINE in grant].len() == 3
  # A role that somebody else has is not deleted from under them.
  let back = undone(dir)?
  assert "iacCloudChangeNamed stays, because others have it: user:friend@example.com" in back.notes
  let roles = known(dir)?.roles
  assert "deleted" not in roles.get(f"{PROJECT}/roles/iacCloudChangeNamed")? and roles.get(f"{PROJECT}/roles/iacCloudRead")?.get("deleted")? == true
  assert grant(f"{PROJECT}/roles/iacCloudChangeNamed", "user:friend@example.com", wide) in granted_at(dir, PROJECT)?
}

test a_grant_joins_one_that_is_the_same { |ctx|
  let dir = project(ctx)?
  let _ = applied(dir, {...WANTED, member: "user:engine@example.com"})?
  let count = cloud.items_of(known(dir)?.policies.get(PROJECT)?.get("bindings")?).len()
  let _ = applied(dir)?
  assert cloud.items_of(known(dir)?.policies.get(PROJECT)?.get("bindings")?).len() == count
  let _ = undone(dir)?
  assert [grant for grant in granted_at(dir, PROJECT)? if "user:engine@example.com" in grant].len() == 3
}

test undoing_leaves_an_account_that_is_not_only_ours { |ctx|
  let dir = project(ctx)?
  let now = known(dir)?
  let older: Map[Any] = {email: ENGINE, uniqueId: "78"}
  know(dir, {...now, accounts: now.accounts.set(ENGINE, older)})?
  assert true in ["was not made by this program" in note for note in planned(dir)?.notes]
  let _ = applied(dir)?
  let _ = undone(dir)?
  assert ENGINE in known(dir)?.accounts
  # One that was made here, but that somebody has given more to.
  let given = project(ctx)?
  let _ = applied(given)?
  let after = known(given)?
  let policy = after.policies.get(PROJECT)?
  let more: Map[Any] = {role: "roles/browser", members: [f"serviceAccount:{ENGINE}"]}
  know(given, {...after, policies: after.policies.set(PROJECT, policy.set("bindings", cloud.items_of(policy.get("bindings")?) + [more]))})?
  assert f"{ENGINE} stays, because others have granted it: roles/browser" in undone(given)?.notes
  assert ENGINE in known(given)?.accounts and [grant for grant in granted_at(given, PROJECT)? if ENGINE in grant].len() == 1
}

test only_the_reviewed_plan_is_applied { |ctx|
  let dir = project(ctx)?
  let place = dir / "plans"
  let digest = cloud_bootstrap.save(place, planned(dir)?.plan)?
  let reviewed = cloud_bootstrap.saved(place, digest)?
  assert reviewed == planned(dir)?.plan
  let now = known(dir)?
  let theirs: Map[Any] = {name: f"{PROJECT}/roles/iacCloudRead", includedPermissions: ["compute.disks.get"], stage: "GA", etag: "etag-x"}
  know(dir, {...now, roles: now.roles.set(f"{PROJECT}/roles/iacCloudRead", theirs)})?
  assert "something changed since this plan was made" in message(carried(dir, reviewed))
  assert writes(dir)?.is_empty()
  assert "there is no plan" in message(cloud_bootstrap.saved(place, hash.sha256(b"x").hex())) and "not the digest" in message(cloud_bootstrap.saved(place, "../x"))
  let file = place / f"bootstrap-{digest}.json"
  file.write(file.read_text()?.replace("iac-engine", with: "iac-other1"))?
  assert "is not what was planned" in message(cloud_bootstrap.saved(place, digest))
}

test apis_are_turned_on_before_anything_else_is_read { |ctx|
  let dir = project(ctx)?
  know(dir, {...known(dir)?, services: {"iam.googleapis.com": "ENABLED"}})?
  let plan = planned(dir)?.plan
  assert plan.steps.len() == 1 and plan.steps[0].adds == ["cloudresourcemanager.googleapis.com"]
  (dir / "fault").write("operation 1")?
  assert "billing is off" in message(carried(dir, plan))
  know(dir, {...known(dir)?, services: {"iam.googleapis.com": "ENABLED"}})?
  assert applied(dir)? == 1 and planned(dir)?.plan.steps.len() == 7
}

test wrong_names_are_refused_before_anything_is_asked { |ctx|
  let dir = test.temp_dir(ctx)?
  for wrong in [
    {...WANTED, project: "p/../q"}, {...WANTED, member: "allUsers"}, {...WANTED, member: "user:Me@example.com"}, {...WANTED, member: "user:me@example.com/x"},
    {...WANTED, member: "serviceAccount:engine@elsewhere.iam.gserviceaccount.com"}, {...WANTED, runs_as: "me@example.com"},
    {...WANTED, runs_as: "robot-1@elsewhere.iam.gserviceaccount.com"}, {...WANTED, member: f"serviceAccount:{ROBOT}"},
  ] {
    assert planned(dir, wrong) is Err(cloud_bootstrap.BootstrapError.Invalid {..}), json.encode(wrong)?
    assert undone(dir, wrong) is Err(cloud_bootstrap.BootstrapError.Invalid {..}), json.encode(wrong)?
  }
}

test nothing_but_the_needed_requests_is_sent { |_ctx|
  for case in [
    {method: "POST", url: "https://iam.googleapis.com/v1/projects/p/serviceAccounts/a@p.iam.gserviceaccount.com/keys"},
    {method: "POST", url: "https://iam.googleapis.com/v1/projects/p/roles/theirs:undelete"},
    {method: "DELETE", url: "https://iam.googleapis.com/v1/projects/p/roles/theirs"},
    {method: "DELETE", url: "https://cloudresourcemanager.googleapis.com/v3/projects/p"},
    {method: "POST", url: "https://cloudresourcemanager.googleapis.com.example.com/v3/projects/p:setIamPolicy"},
    {method: "POST", url: "https://cloudresourcemanager.googleapis.com/v3/folders/1:setIamPolicy"},
  ] { assert "not a request that is needed here" in message(cloud_bootstrap.call(case.method, case.url, null)), case.url }
  for url in ["https://cloudresourcemanager.googleapis.com/v3/projects/p:setIamPolicy", "https://iam.googleapis.com/v1/projects/p/roles"] {
    assert "not a request that only reads" in message(cloud_bootstrap.look("POST", url, null)), url
  }
}

# Who may do what must stay out of the engine's reach.

# From https://docs.cloud.google.com/iam/docs/roles-permissions/iam, and the same for compute, resourcemanager and storage: each permission to change
# policies, roles, service accounts, their keys, or tags that conditions ask for, and each to act or work as another account.
const FORBIDDEN = [
  "compute.addresses.createTagBinding", "compute.addresses.deleteTagBinding", "compute.backendBuckets.createTagBinding",
  "compute.backendBuckets.deleteTagBinding", "compute.backendBuckets.setIamPolicy", "compute.backendServices.createTagBinding",
  "compute.backendServices.deleteTagBinding", "compute.backendServices.setIamPolicy", "compute.commitments.createTagBinding",
  "compute.commitments.deleteTagBinding", "compute.disks.createTagBinding", "compute.disks.deleteTagBinding", "compute.disks.setIamPolicy",
  "compute.externalVpnGateways.createTagBinding", "compute.externalVpnGateways.deleteTagBinding", "compute.firewallPolicies.createTagBinding",
  "compute.firewallPolicies.deleteTagBinding", "compute.firewallPolicies.setIamPolicy", "compute.firewalls.createTagBinding",
  "compute.firewalls.deleteTagBinding", "compute.forwardingRules.createTagBinding", "compute.forwardingRules.deleteTagBinding",
  "compute.futureReservations.createTagBinding", "compute.futureReservations.deleteTagBinding", "compute.futureReservations.setIamPolicy",
  "compute.globalAddresses.createTagBinding", "compute.globalAddresses.deleteTagBinding", "compute.globalForwardingRules.createTagBinding",
  "compute.globalForwardingRules.deleteTagBinding", "compute.globalNetworkEndpointGroups.createTagBinding",
  "compute.globalNetworkEndpointGroups.deleteTagBinding", "compute.globalOperations.setIamPolicy", "compute.healthChecks.createTagBinding",
  "compute.healthChecks.deleteTagBinding", "compute.httpHealthChecks.createTagBinding", "compute.httpHealthChecks.deleteTagBinding",
  "compute.httpsHealthChecks.createTagBinding", "compute.httpsHealthChecks.deleteTagBinding", "compute.images.createTagBinding",
  "compute.images.deleteTagBinding", "compute.images.setIamPolicy", "compute.instanceGroupManagers.createTagBinding",
  "compute.instanceGroupManagers.deleteTagBinding", "compute.instanceGroups.createTagBinding", "compute.instanceGroups.deleteTagBinding",
  "compute.instanceTemplates.setIamPolicy", "compute.instances.createTagBinding", "compute.instances.deleteTagBinding",
  "compute.instances.osAdminLogin", "compute.instances.osLogin", "compute.instances.setIamPolicy", "compute.instantSnapshotGroups.setIamPolicy",
  "compute.instantSnapshots.createTagBinding", "compute.instantSnapshots.deleteTagBinding", "compute.instantSnapshots.setIamPolicy",
  "compute.interconnectAttachments.createTagBinding", "compute.interconnectAttachments.deleteTagBinding", "compute.interconnects.createTagBinding",
  "compute.interconnects.deleteTagBinding", "compute.licenseCodes.setIamPolicy", "compute.licenses.createTagBinding",
  "compute.licenses.deleteTagBinding", "compute.licenses.setIamPolicy", "compute.machineImages.createTagBinding",
  "compute.machineImages.deleteTagBinding", "compute.machineImages.setIamPolicy", "compute.networkAttachments.createTagBinding",
  "compute.networkAttachments.deleteTagBinding", "compute.networkAttachments.setIamPolicy", "compute.networkEdgeSecurityServices.createTagBinding",
  "compute.networkEdgeSecurityServices.deleteTagBinding", "compute.networkEndpointGroups.createTagBinding",
  "compute.networkEndpointGroups.deleteTagBinding", "compute.networks.createTagBinding", "compute.networks.deleteTagBinding",
  "compute.nodeGroups.setIamPolicy", "compute.nodeTemplates.setIamPolicy", "compute.packetMirrorings.createTagBinding",
  "compute.packetMirrorings.deleteTagBinding", "compute.projects.setCommonInstanceMetadata", "compute.projects.setDefaultServiceAccount",
  "compute.publicDelegatedPrefixes.createTagBinding", "compute.publicDelegatedPrefixes.deleteTagBinding",
  "compute.recoverableSnapshots.setIamPolicy", "compute.regionBackendBuckets.createTagBinding", "compute.regionBackendBuckets.deleteTagBinding",
  "compute.regionBackendBuckets.setIamPolicy", "compute.regionBackendServices.createTagBinding", "compute.regionBackendServices.deleteTagBinding",
  "compute.regionBackendServices.setIamPolicy", "compute.regionFirewallPolicies.createTagBinding", "compute.regionFirewallPolicies.deleteTagBinding",
  "compute.regionFirewallPolicies.setIamPolicy", "compute.regionHealthChecks.createTagBinding", "compute.regionHealthChecks.deleteTagBinding",
  "compute.regionNetworkEndpointGroups.createTagBinding", "compute.regionNetworkEndpointGroups.deleteTagBinding",
  "compute.regionOperations.setIamPolicy", "compute.regionSecurityPolicies.createTagBinding", "compute.regionSecurityPolicies.deleteTagBinding",
  "compute.regionSslCertificates.createTagBinding", "compute.regionSslCertificates.deleteTagBinding", "compute.regionSslPolicies.createTagBinding",
  "compute.regionSslPolicies.deleteTagBinding", "compute.regionSslPolicies.setIamPolicy", "compute.regionTargetHttpProxies.createTagBinding",
  "compute.regionTargetHttpProxies.deleteTagBinding", "compute.regionTargetHttpsProxies.createTagBinding",
  "compute.regionTargetHttpsProxies.deleteTagBinding", "compute.regionTargetTcpProxies.createTagBinding",
  "compute.regionTargetTcpProxies.deleteTagBinding", "compute.regionUrlMaps.createTagBinding", "compute.regionUrlMaps.deleteTagBinding",
  "compute.reservations.createTagBinding", "compute.reservations.deleteTagBinding", "compute.resourcePolicies.setIamPolicy",
  "compute.routers.createTagBinding", "compute.routers.deleteTagBinding", "compute.routes.createTagBinding", "compute.routes.deleteTagBinding",
  "compute.securityPolicies.createTagBinding", "compute.securityPolicies.deleteTagBinding", "compute.serviceAttachments.createTagBinding",
  "compute.serviceAttachments.deleteTagBinding", "compute.serviceAttachments.setIamPolicy", "compute.snapshotGroups.setIamPolicy",
  "compute.snapshots.createTagBinding", "compute.snapshots.deleteTagBinding", "compute.snapshots.setIamPolicy",
  "compute.sslCertificates.createTagBinding", "compute.sslCertificates.deleteTagBinding", "compute.sslPolicies.createTagBinding",
  "compute.sslPolicies.deleteTagBinding", "compute.sslPolicies.setIamPolicy", "compute.storagePools.createTagBinding",
  "compute.storagePools.deleteTagBinding", "compute.storagePools.setIamPolicy", "compute.subnetworks.createTagBinding",
  "compute.subnetworks.deleteTagBinding", "compute.subnetworks.setIamPolicy", "compute.targetGrpcProxies.createTagBinding",
  "compute.targetGrpcProxies.deleteTagBinding", "compute.targetHttpProxies.createTagBinding", "compute.targetHttpProxies.deleteTagBinding",
  "compute.targetHttpsProxies.createTagBinding", "compute.targetHttpsProxies.deleteTagBinding", "compute.targetInstances.createTagBinding",
  "compute.targetInstances.deleteTagBinding", "compute.targetPools.createTagBinding", "compute.targetPools.deleteTagBinding",
  "compute.targetSslProxies.createTagBinding", "compute.targetSslProxies.deleteTagBinding", "compute.targetTcpProxies.createTagBinding",
  "compute.targetTcpProxies.deleteTagBinding", "compute.targetVpnGateways.createTagBinding", "compute.targetVpnGateways.deleteTagBinding",
  "compute.urlMaps.createTagBinding", "compute.urlMaps.deleteTagBinding", "compute.vpnGateways.createTagBinding",
  "compute.vpnGateways.deleteTagBinding", "compute.vpnTunnels.createTagBinding", "compute.vpnTunnels.deleteTagBinding",
  "compute.zoneOperations.setIamPolicy", "iam.accesspolicies.bind", "iam.accesspolicies.create", "iam.accesspolicies.delete",
  "iam.accesspolicies.unbind", "iam.accesspolicies.update", "iam.denypolicies.create", "iam.denypolicies.delete", "iam.denypolicies.update",
  "iam.principalaccessboundarypolicies.bind", "iam.principalaccessboundarypolicies.create", "iam.principalaccessboundarypolicies.delete",
  "iam.principalaccessboundarypolicies.unbind", "iam.principalaccessboundarypolicies.update", "iam.roles.create", "iam.roles.createTagBinding",
  "iam.roles.delete", "iam.roles.deleteTagBinding", "iam.roles.undelete", "iam.roles.update", "iam.serviceAccountApiKeyBindings.create",
  "iam.serviceAccountApiKeyBindings.delete", "iam.serviceAccountApiKeyBindings.undelete", "iam.serviceAccountKeys.create",
  "iam.serviceAccountKeys.delete", "iam.serviceAccountKeys.disable", "iam.serviceAccountKeys.enable", "iam.serviceAccounts.create",
  "iam.serviceAccounts.createTagBinding", "iam.serviceAccounts.delete", "iam.serviceAccounts.deleteTagBinding", "iam.serviceAccounts.disable",
  "iam.serviceAccounts.enable", "iam.serviceAccounts.getAccessToken", "iam.serviceAccounts.getOpenIdToken", "iam.serviceAccounts.implicitDelegation",
  "iam.serviceAccounts.setIamPolicy", "iam.serviceAccounts.signBlob", "iam.serviceAccounts.signJwt", "iam.serviceAccounts.undelete",
  "iam.serviceAccounts.update", "iam.workloadIdentityPools.createPolicyBinding", "iam.workloadIdentityPools.deletePolicyBinding",
  "iam.workloadIdentityPools.updatePolicyBinding", "resourcemanager.folders.createPolicyBinding", "resourcemanager.folders.deletePolicyBinding",
  "resourcemanager.folders.setIamPolicy", "resourcemanager.folders.updatePolicyBinding", "resourcemanager.hierarchyNodes.createTagBinding",
  "resourcemanager.hierarchyNodes.deleteTagBinding", "resourcemanager.organizations.createPolicyBinding",
  "resourcemanager.organizations.deletePolicyBinding", "resourcemanager.organizations.setIamPolicy",
  "resourcemanager.organizations.updatePolicyBinding", "resourcemanager.projects.createPolicyBinding",
  "resourcemanager.projects.deletePolicyBinding", "resourcemanager.projects.setIamPolicy", "resourcemanager.projects.updatePolicyBinding",
  "resourcemanager.tagKeys.setIamPolicy", "resourcemanager.tagValueBindings.create", "resourcemanager.tagValueBindings.delete",
  "resourcemanager.tagValues.setIamPolicy", "storage.buckets.createTagBinding", "storage.buckets.deleteTagBinding", "storage.buckets.setIamPolicy",
  "storage.hmacKeys.create", "storage.hmacKeys.delete", "storage.hmacKeys.update", "storage.managedFolders.setIamPolicy",
  "storage.objects.setIamPolicy",
]

pure excessive(roles: List[cloud_role.Role]) -> List[Str] {
  [f"{role.role}: {permission}" for role in roles for permission in cloud_bootstrap.excess(role)]
}

proc committed() -> Result[List[cloud_role.Role], Error] {
  json.decode((fs.cwd()? / "inventory/cloud/roles.json").read_text()?)?.require(List[cloud_role.Role])
}

test no_role_lets_the_engine_give_itself_more { |_ctx|
  let roles = committed()?
  assert roles.len() == 4 and excessive(roles) == []
  for permission in FORBIDDEN + ["iam.serviceAccounts.*", "newservice.things.create", "cloudbuild.builds.create", "run.services.setIamPolicy"] {
    for index, role in roles {
      let worse = roles[..index] + [{...role, permissions: role.permissions + [permission]}] + roles[index + 1..]
      assert excessive(worse) == [f"{role.role}: {permission}"]
    }
  }
  # To act as the account of the instances is allowed, but only as that one.
  for permission in ["iam.serviceAccounts.actAs", "iam.serviceAccounts.get"] {
    for role in roles { if role.on == cloud_role.Project { assert excessive([{...role, permissions: [permission]}]) == [f"{role.role}: {permission}"] } }
  }
  # Without the condition, the metadata of every instance could be changed, and with it what runs there.
  assert "iacCloudChangeNamed: compute.instances.setMetadata" in excessive([{...role, condition: ""} for role in roles])
}

# The modules that a source text uses.
pure used(source: Str) -> List[Str] {
  [line.trim().replace("export use", with: "use").split(" ")[1].split(".")[-1] for line in source.lines() if line.trim().starts_with("use ") or line.trim().starts_with("export use ")]
}

proc sources() -> Result[Map[Str], Error] {
  var out: Map[Str] = {}
  let root = fs.cwd()?
  for directory in ["bin", "lib", "tools"] {
    for found in fs.files(root / directory) { if found.path.display().ends_with(".xsh") { out[found.path.relative_to(root).display()] = found.path.read_text()? } }
  }
  Ok(out)
}

const APART = ["lib/cloud_bootstrap.xsh", "tools/cloud_bootstrap.xsh"]

# The files that name the bootstrap, however they would reach it.
pure reaching(all: Map[Str]) -> List[Str] {
  [name for {key: name, value: source} in all if name not in APART and "cloud_bootstrap" in source]
}

# Every module that the bootstrap's program uses, also through others.
pure behind(all: Map[Str]) -> List[Str] {
  var found = ["cloud_bootstrap"]
  var at = 0
  while at < found.len() {
    for name in used(all.get(f"lib/{found[at]}.xsh") ?? "") + (if at == 0 { used(all.get("tools/cloud_bootstrap.xsh") ?? "") } else { [] }) { if name not in found { found += [name] } }
    at += 1
  }
  found |> sort
}

# What the bootstrap must not be able to read the engine's sign-in with.
pure borrowing(all: Map[Str]) -> List[Str] {
  let words = [word for path in APART for word in [".config/iac", "GOOGLE_OAUTH_ACCESS_TOKEN"] if word in (all.get(path) ?? "")]
  [name for name in behind(all) if name in ["google_login", "cloud_google"]] + words
}

test the_engine_and_the_bootstrap_do_not_reach_each_other { |_ctx|
  let all = sources()?
  assert "lib/cloud.xsh" in all and "tools/cloud.xsh" in all and "bin/iac.xsh" in all and "lib/adapters/scope.xsh" in all
  assert reaching(all) == [] and borrowing(all) == []
  assert behind(all) == ["cloud", "cloud_bootstrap", "cloud_role", "files"]
  for name in all.keys() {
    if name in APART { continue }
    for line in ["use cloud_bootstrap", "use lib.cloud_bootstrap as other"] { assert reaching(all.set(name, f"{line}\n{all.get(name)?}")) == [name], name }
  }
  for path in APART + ["lib/cloud.xsh", "lib/cloud_role.xsh", "lib/files.xsh"] {
    for name in ["google_login", "cloud_google"] { assert name in borrowing(all.set(path, f"use {name}\n{all.get(path)?}")), path }
  }
}

# Signing in for one run.

const CLIENT = cloud_bootstrap.Client(project: "trial-project", client_id: "client-1.apps.googleusercontent.com", client_secret: "secret-1")

proc browse(address: Str) [env, fs, io, net, process, error] -> Result[Str, Error] {
  let dir = Path(env.get("IAC_FAKE_OAUTH")?)
  (dir / "asked").write(address)?
  let state = address.split("&state=")[1].split("&")[0]
  Ok((dir / "ended").read_text()?.replace("STATE", with: state))
}

proc exchange(form: Str) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  let dir = Path(env.get("IAC_FAKE_OAUTH")?)
  (dir / "form").write(form)?
  Ok(cloud.Response(status: 200, body: json.decode((dir / "answer").read_text()?)?.require(Map[Any])?, at: 0))
}

proc signed(dir: Path) -> Result[Str, Error] {
  env ({IAC_FAKE_OAUTH: dir, HOME: dir}) { cloud_bootstrap.sign_in(CLIENT, browse, exchange)? }
}

test a_sign_in_is_for_one_run_and_is_kept_nowhere { |ctx|
  let dir = test.temp_dir(ctx)?
  let wide = "https://www.googleapis.com/auth/cloud-platform"
  (dir / "answer").write(json.encode({access_token: "access-1", scope: wide})?)?
  (dir / "ended").write("http://127.0.0.1:8085/?state=STATE&code=4%2Fcode&scope=x\n")?
  assert signed(dir)? == "access-1"
  let asked = (dir / "asked").read_text()?
  let form = (dir / "form").read_text()?
  let verifier = form.split("&code_verifier=")[1].split("&")[0]
  let challenge = hash.sha256(bytes.from_text(verifier)).base64().replace("+", with: "-").replace("/", with: "_").replace("=", with: "")
  assert f"&code_challenge={challenge}&" in asked and "&code=4%2Fcode&" in form
  # Nothing is asked for that would outlive the run.
  assert "offline" not in asked
  assert ([item.path.name() for item in fs.files(dir)] |> sort) == ["answer", "asked", "ended", "form"]
  (dir / "form").remove()?
  for case in [
    {ended: "http://127.0.0.1:8085/?state=guess&code=stolen", says: "not the address at which this sign-in ended"},
    {ended: "http://127.0.0.1:8085/?state=STATE&error=access_denied", says: "Google did not allow it: access_denied"},
    {ended: "http://127.0.0.1:8085/?state=STATE&code=a b", says: "Google did not allow it"},
    {ended: "", says: "not the address at which this sign-in ended"},
  ] {
    (dir / "ended").write(case.ended)?
    assert case.says in message(signed(dir)) and !(dir / "form").exists()?, case.ended
  }
  (dir / "ended").write("http://127.0.0.1:8085/?state=STATE&code=1")?
  (dir / "answer").write(json.encode({access_token: "access-1", scope: "email"})?)?
  assert message(signed(dir)) == "access to Google Cloud was not granted; tick its box"
}

test the_tool_takes_only_the_token_that_was_meant_for_it { |ctx|
  let plans = test.temp_dir(ctx)?
  let tool = fs.cwd()? / "tools/cloud_bootstrap.xsh"
  let runner = fs.cwd()? / "bootstrap/pinned"
  let out = env ({GOOGLE_OAUTH_ACCESS_TOKEN: "engine-token", IAC_BOOTSTRAP_TOKEN: ""}) {
    run.capture --text sh $runner xsh $tool -- plan trial-project ${WANTED.member} $ROBOT $plans
  }?
  assert out.status.exit_code()? == 1 and "IAC_BOOTSTRAP_TOKEN is not set, and no CLIENT_FILE" in out.stderr, out.stderr
  assert "engine-token" not in out.stdout + out.stderr
}
