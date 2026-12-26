use cloud
use cloud_prices
use fake_google

# The resources of boxes as they were declared while it ran Ubuntu, against a pretended Google that has them as Google reported them.

const PROJECT = "default-512823"
const PLACE = "projects/default-512823/zones/us-west1-b"
const LINK = "https://www.googleapis.com/compute/v1/"
const ARCHIVE = "https://storage.googleapis.com/iac-trial-default-512823/1111111111111111111111111111111111111111111111111111111111111111.tar.gz"
const MD5 = "AAAAAAAAAAAAAAAAAAAAAA=="
const STOP = "IAC_FAKE_STOP"
const ALPINE = """
[[resources]]
kind = "image"
location = "global"
name = "iac-trial-alpine-1"
protected = false
costs = ["image storage in us-west1"]
archive = {bytes = 1000, md5 = "AAAAAAAAAAAAAAAAAAAAAA=="}
[resources.fields]
rawDisk = {source = "https://storage.googleapis.com/iac-trial-default-512823/1111111111111111111111111111111111111111111111111111111111111111.tar.gz"}
storageLocations = ["us-west1"]
architecture = "X86_64"
guestOsFeatures = [{type = "UEFI_COMPATIBLE"}]

[[resources]]
kind = "disk"
location = "zones/us-west1-b"
name = "boxes-alpine"
protected = true
costs = ["10 GB pd-standard"]
[resources.fields]
type = "https://www.googleapis.com/compute/v1/projects/default-512823/zones/us-west1-b/diskTypes/pd-standard"
sizeGb = "10"
sourceImage = "@image/iac-trial-alpine-1"
"""

type Site = {schema: Map[Any], google: Path, state: Path}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

proc stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if (env.get(STOP) ?? "") == step { fail "killed" }
  Ok()
}

pure world() -> cloud.World {
  cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after: stop, admit: fake_google.admit)
}

proc committed() -> Result[Str, Error] {
  (fs.cwd()? / "tests/fixtures/cloud/boxes-before-alpine.toml").read_text()
}

# A declaration with one text in place of another, which it must have once.
proc edited(body: Str, old: Str, new: Str) -> Result[Str, Error] {
  if body.split(old).len() != 2 { fail f"not there once: {old}" }
  Ok(body.replace(old, with: new))
}

# A declaration without one resource.
proc without(body: Str, kind: Str, name: Str) -> Result[Str, Error] {
  let parts = body.split("[[resources]]\n")
  let left = [part for part in parts if !(part.starts_with(f"kind = \"{kind}\"\n") and f"\nname = \"{name}\"\n" in part)]
  if left.len() != parts.len() - 1 { fail f"not there once: {kind} {name}" }
  Ok(left.join("[[resources]]\n"))
}

# What Google adds to a resource of boxes that nobody declared.
pure as_reported(item: cloud.Resource, id: Str) -> Map[Any] {
  let same: Map[Any] = {...item.fields, id: id, name: item.name}
  match item.kind {
    cloud.Disk => {...same, status: "READY", architecture: "X86_64", guestOsFeatures: [{type: "UEFI_COMPATIBLE"}, {type: "GVNIC"}], sourceImage: f"{LINK}projects/ubuntu-os-cloud/global/images/ubuntu-1"}
    cloud.Instance => {
      let disk = cloud.object(cloud.items_of(item.fields.get("disks") ?? null)[0])
      let wire = cloud.object(cloud.items_of(item.fields.get("networkInterfaces") ?? null)[0])
      let address: Map[Any] = {networkTier: "PREMIUM", type: "DIRECT_IPV6", name: "external-ipv6", externalIpv6: "2001:db8::1", externalIpv6PrefixLength: 96}
      let attached: Map[Any] = {...disk, type: "PERSISTENT", mode: "READ_WRITE", deviceName: "persistent-disk-0", index: 0, diskSizeGb: "30"}
      let wired: Map[Any] = {...wire, name: "nic0", networkIP: "10.42.0.2", ipv6AccessConfigs: [address]}
      {...same, status: "RUNNING", lastStartTimestamp: "time 0", disks: [attached], networkInterfaces: [wired]}
    }
    else => same
  }
}

proc declared(at: Site, body: Str) -> Result[cloud.Declaration, Error] {
  cloud.declared(at.schema, body)
}

proc known(at: Site) -> Result[fake_google.Known, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.known()? }
}

proc writes(at: Site) -> Result[Int, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.writes()? }
}

# Boxes, adopted from its committed declaration.
proc boxes(dir: Path) -> Result[Site, Error] {
  dir.mkdir(parents: true)?
  let google = dir / "google"
  google.mkdir()?
  let at = Site(schema: json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?, google:, state: dir / "state")
  let wanted = declared(at, committed()?)?
  var resources: Map[Map[Any]] = {}
  for index, item in wanted.resources {
    if item.kind != cloud.ServiceAccount { resources[cloud.link(PROJECT, item.kind, item.location, item.name).replace(LINK, with: "")] = as_reported(item, f"{100 + index}") }
  }
  let robot = f"boxes-compute@{PROJECT}.iam.gserviceaccount.com"
  let account: Map[Any] = {uniqueId: "77", email: robot, displayName: "Unprivileged boxes VM"}
  let accounts: Map[Map[Any]] = {[robot]: account}
  (google / "accounts").write(json.encode(accounts)?)?
  let archive: Map[Any] = {size: "1000", md5Hash: MD5}
  let archives: Map[Map[Any]] = {[ARCHIVE]: archive}
  (google / "archives").write(json.encode(archives)?)?
  env ({IAC_FAKE_GOOGLE: google}) {
    fake_google.know(fake_google.Known(resources:, operations: [], seen: {}, next: 1))?
    let _ = cloud.adopt(world(), at.schema, wanted, at.state)?
  }?
  Ok(at)
}

proc planned(at: Site, body: Str) -> Result[cloud.Plan, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) {
    let wanted = declared(at, body)?
    let state = cloud.load(at.state, PROJECT)?
    cloud.plan(at.schema, wanted, state, cloud.observe(world(), wanted, state)?)?
  }
}

proc applied(at: Site, body: Str, stop_at: Str = "") -> Result[Unit, Error] {
  let plan = planned(at, body)?
  env ({IAC_FAKE_GOOGLE: at.google, IAC_FAKE_STOP: stop_at}) { cloud.apply(world(), at.schema, declared(at, body)?, at.state, plan)? }
}

pure problem(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

pure doings(plan: cloud.Plan) -> List[Str] {
  [cloud.named(step) for step in plan.steps]
}

type Machine = {id: Str, address: Str, status: Str, disks: List[Str], ties: List[Str], secure: Bool}

proc machine(at: Site) -> Result[Machine, Error] {
  let live = known(at)?.resources.get(f"{PLACE}/instances/boxes")?
  let disks = [cloud.object(disk) for disk in cloud.items_of(live.get("disks")?)]
  let names = [cloud.text(disk.get("source") ?? null).split("/")[-1] for disk in disks]
  Ok(Machine(
    id: cloud.text(live.get("id")?), address: cloud.text(cloud.object(cloud.items_of(live.get("networkInterfaces")?)[0]).get("networkIP")?), status: cloud.text(live.get("status")?),
    disks: names, ties: [names[index] for index in range(names.len()) if disks[index].get("autoDelete") == Ok(true)],
    secure: cloud.object(live.get("shieldedInstanceConfig")?).get("enableSecureBoot") == Ok(true),
  ))
}

# The declarations of the move, in their order.

proc kept() -> Result[Str, Error] {
  let priced = edited(committed()?, "protected = true\n[resources.fields]\nmachineType", "protected = true\ncosts = [\"e2-micro\"]\n[resources.fields]\nmachineType")?
  edited(priced, "autoDelete = true", "autoDelete = false")
}

proc prepared() -> Result[Str, Error] {
  Ok(kept()? + ALPINE)
}

proc naming(body: Str, disk: Str) -> Result[Str, Error] {
  edited(body, "costs = [\"e2-micro\"]", f"costs = [\"e2-micro\"]\ndetach = \"@disk/{disk}\"")
}

proc moved() -> Result[Str, Error] {
  let body = edited(prepared()?, "source = \"@disk/boxes\"", "source = \"@disk/boxes-alpine\"")?
  naming(edited(body, "enableSecureBoot = true", "enableSecureBoot = false")?, "boxes")
}

proc returned() -> Result[Str, Error] {
  naming(prepared()?, "boxes-alpine")
}

test what_boxes_declares_is_adopted_and_nothing_is_to_change { |ctx|
  let at = boxes(test.temp_dir(ctx)?)?
  let plan = planned(at, committed()?)?
  assert cloud.render(plan) == "nothing to change" and writes(at)? == 0
}

test boxes_keeps_its_disk_gets_another_and_goes_back { |ctx|
  let at = boxes(test.temp_dir(ctx)?)?
  let before = machine(at)?
  assert before.ties == ["boxes"] and before.secure
  # The instance goes on running while its disk stops being tied to it.
  let first = planned(at, kept()?)?
  assert [step.verb for step in first.steps] == ["setDiskAutoDelete"] and [change.path for change in first.steps[0].changes] == ["autoDelete of boot disk"]
  applied(at, kept()?)?
  assert machine(at)? == {...before, ties: []}
  let second = planned(at, prepared()?)?
  assert doings(second) == ["create image iac-trial-alpine-1", "create disk boxes-alpine"], doings(second).join(", ")
  applied(at, prepared()?)?
  assert machine(at)? == {...before, ties: []}
  let third = planned(at, moved()?)?
  assert doings(third) == [
    "stop instance boxes", "detach the boot disk of instance boxes", "attach a boot disk to instance boxes", "update instance boxes", "start instance boxes",
  ], doings(third).join(", ")
  assert third.steps[3].verb == "updateShieldedInstanceConfig" and "the instance gets others when it starts" in cloud.render(third)
  applied(at, moved()?)?
  assert machine(at)? == {...before, disks: ["boxes-alpine"], ties: [], secure: false}
  assert f"{PLACE}/disks/boxes" in known(at)?.resources and cloud.size(planned(at, moved()?)?) == 0
  # Back to the old system, and forward again.
  applied(at, returned()?)?
  assert machine(at)? == {...before, ties: []} and f"{PLACE}/disks/boxes-alpine" in known(at)?.resources
  applied(at, moved()?)?
  assert machine(at)?.disks == ["boxes-alpine"]
}

test a_move_of_boxes_that_is_killed_anywhere_is_finished_or_taken_back { |ctx|
  for step in cloud.STEPS {
    let at = boxes(test.temp_dir(ctx)? / step)?
    let before = machine(at)?
    applied(at, prepared()?)?
    for wanted in [moved()?, returned()?] {
      var left = 5
      while left > 0 {
        assert planned(at, wanted)?.steps.len() == left
        assert applied(at, wanted, stop_at: step) is Err(_)
        env ({IAC_FAKE_GOOGLE: at.google}) { let _ = cloud.settle(world(), at.schema, at.state, PROJECT)? }?
        left -= 1
      }
      assert cloud.size(planned(at, wanted)?) == 0
    }
    assert machine(at)? == {...before, ties: []}
    # After any part of the way, the old disk leads back.
    for parts in range(1, 5) {
      for _part in range(parts) {
        assert applied(at, moved()?, stop_at: step) is Err(_)
        env ({IAC_FAKE_GOOGLE: at.google}) { let _ = cloud.settle(world(), at.schema, at.state, PROJECT)? }?
      }
      applied(at, returned()?)?
      assert machine(at)? == {...before, ties: []}, f"{step}, after {parts}"
    }
  }
}

test boxes_loses_neither_its_disks_nor_itself { |ctx|
  let at = boxes(test.temp_dir(ctx)?)?
  # In one plan with the move, the disk is still untied before anything stops.
  assert [step.verb for step in planned(at, moved()?)?.steps if step.kind == cloud.Instance] == ["setDiskAutoDelete", "stop", "detachDisk", "attachDisk", "updateShieldedInstanceConfig", "start"]
  applied(at, prepared()?)?
  let count = writes(at)?
  let unnamed = edited(moved()?, "detach = \"@disk/boxes\"\n", "")?
  assert "it is protected; declare detach = \"@disk/boxes\"" in problem(planned(at, unnamed))
  assert "instance boxes is no longer declared, but it is protected" in problem(planned(at, without(prepared()?, "instance", "boxes")?))
  assert "machineType cannot change without replacing it, and it is protected" in problem(planned(at, edited(prepared()?, "machineTypes/e2-micro", "machineTypes/e2-small")?))
  assert "enableSecureBoot" not in problem(planned(at, prepared()?)) and "shieldedInstanceConfig can change only while it is stopped" in problem(planned(at, edited(prepared()?, "enableSecureBoot = true", "enableSecureBoot = false")?))
  # The costs have to be declared for boxes too, and count against the limit.
  assert "Google may charge for [\"e2-micro\"]" in problem(planned(at, edited(moved()?, "costs = [\"e2-micro\"]\n", "")?))
  let estimate = cloud_prices.estimate(at.schema, declared(at, moved()?)?)
  assert estimate.unknown == [] and "and the limit is $1.00" in problem(cloud_prices.checked(estimate, cloud_prices.limit("1", "744")?))
  assert writes(at)? == count
  # Without protection here, Google's own still holds.
  let live = known(at)?
  let held = live.resources.get(f"{PLACE}/instances/boxes")?.set("deletionProtection", true)
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...live, resources: live.resources.set(f"{PLACE}/instances/boxes", held)})? }?
  applied(at, edited(prepared()?, "protected = true\ncosts = [\"e2-micro\"]", "costs = [\"e2-micro\"]")?)?
  assert "its deletionProtection is on" in problem(planned(at, without(prepared()?, "instance", "boxes")?))
  assert writes(at)? == count
}

test the_former_disk_and_the_public_rule_go_last { |ctx|
  let at = boxes(test.temp_dir(ctx)?)?
  applied(at, prepared()?)?
  applied(at, moved()?)?
  let before = machine(at)?
  # What names the former disk goes with it, and nothing asks for the instance to change.
  let settled = edited(moved()?, "detach = \"@disk/boxes\"\n", "")?
  assert cloud.size(planned(at, settled)?) == 0
  assert "disk boxes is no longer declared, but it is protected" in problem(planned(at, without(settled, "disk", "boxes")?))
  let closed = without(settled, "firewall", "boxes-ssh")?
  assert doings(planned(at, closed)?) == ["delete firewall boxes-ssh"]
  applied(at, closed)?
  assert f"projects/{PROJECT}/global/firewalls/boxes-ssh" not in known(at)?.resources and machine(at)? == before
  let released = edited(closed, "name = \"boxes\"\nprotected = true\n[resources.fields]\ntype", "name = \"boxes\"\nprotected = false\n[resources.fields]\ntype")?
  assert planned(at, released)?.protection.len() == 1 and planned(at, released)?.steps.is_empty()
  applied(at, released)?
  let last = without(released, "disk", "boxes")?
  assert doings(planned(at, last)?) == ["delete disk boxes"]
  applied(at, last)?
  assert f"{PLACE}/disks/boxes" not in known(at)?.resources and machine(at)? == before and cloud.size(planned(at, last)?) == 0
}

test nothing_else_of_boxes_can_be_changed { |ctx|
  let at = boxes(test.temp_dir(ctx)?)?
  for case in [
    {body: edited(committed()?, "privateIpGoogleAccess = true", "privateIpGoogleAccess = false")?, about: "subnetwork boxes-subnet"},
    {body: edited(committed()?, "autoCreateSubnetworks = false", "autoCreateSubnetworks = true")?, about: "network boxes-vpc"},
    {body: without(committed()?, "service-account", "boxes-compute")?, about: "service-account boxes-compute"},
    {body: edited(committed()?, "Unprivileged boxes VM", "Other")?, about: "service-account boxes-compute"},
    {body: committed()? + ALPINE.replace("boxes-alpine", with: "boxes-other"), about: "disk boxes-other"},
    {body: committed()? + ALPINE.replace("iac-trial-alpine-1", with: "boxes"), about: "image boxes"},
    {body: committed()? + ALPINE.replace("us-west1-b", with: "us-west1-a"), about: "disk boxes-alpine"},
  ] {
    let said = problem(planned(at, case.body))
    assert case.about in said and ("this experiment changes only what" in said or "service accounts are only compared" in said), f"{case.about}: {said}"
  }
  assert writes(at)? == 0
}
