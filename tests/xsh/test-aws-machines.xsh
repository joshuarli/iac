use aws
use aws_api
use aws_leftovers
use aws_machines
use aws_network
use aws_xml
use compute
use tests.support.fake_aws

const NOW = 1798761600
const OFFER = compute.Offer(
  provider: "aws", region: "us-east-2", zone: "us-east-2b", machine: "c8a.4xlarge", arch: "x86_64", vcpus: 16, cores: 16, processor: "AMD 4.5 GHz", shared: false, memory_mib: 32768,
  local_disk_gib: 0, spot: true, machine_hourly: 301200000, most_hourly: 376500000, other_hourly: 0, read: NOW, rejected: [],
)
const ORDER = compute.Order(lease: "w-7f3k2m", offer: OFFER, image: "worker-x86_64", disk_gib: 40, ipv4: false, until: NOW + 7200, campaign: "manganese", boot: b"{}")

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_aws.begin(dir)
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let fresh = fake_aws.memory()?
    let shown: Map[Any] = {
      imageId: "ami-0abc", name: "worker-x86_64", imageState: "available", architecture: "x86_64", rootDeviceName: "/dev/xvda", creationDate: "2026-12-26T00:00:00.000Z",
      blockDeviceMapping: [{deviceName: "/dev/xvda", ebs: {snapshotId: "snap-0abc", volumeSize: "2"}}], tagSet: [{key: "iac-compute", value: "image"}],
    }
    let snapshot: Map[Any] = {snapshotId: "snap-0abc", status: "completed", volumeSize: "2", startTime: "2026-12-26T00:00:00.000Z", tagSet: [{key: "iac-compute", value: "image"}]}
    fake_aws.know({...fresh, made: {"ami-0abc": fake_aws.Made(kind: "image", at: 0, shown:), "snap-0abc": fake_aws.Made("snapshot", 0, snapshot)}})
  }
  Ok(dir)
}

proc launch(order: compute.Order = ORDER) -> Result[compute.Machine, Error] {
  aws_machines.launch(fake_aws.world(), fake_aws.ACCESS, order)
}

proc machines() -> Result[List[compute.Machine], Error] {
  aws.machines(fake_aws.world(), fake_aws.ACCESS)
}

# Without the image, which is always there.
proc leftovers() -> Result[List[compute.Leftover], Error] {
  Ok([item for item in aws.leftovers(fake_aws.world(), fake_aws.ACCESS)? if item.kind != "image"])
}

# What came of a launch, in one word.
pure outcome(result: Result[compute.Machine, Error]) -> Str {
  match result {
    Ok(_) => "machine"
    Err(compute.LaunchError.Full) => "full"
    Err(compute.LaunchError.Dear) => "dear"
    Err(compute.LaunchError.Refused) => "refused"
    Err(_) => "unknown"
  }
}

pure says(result: Result[compute.Machine, Error]) -> Str {
  if let Err(failure) = result { failure.message } else { "" }
}

proc alive() -> Result[List[Str], Error] {
  Ok([key for {key, value: item} in fake_aws.memory()?.made if item.kind == "instance" and aws_xml.text_at(item.shown, "instanceState/name") in ["pending", "running"]])
}

proc count(kind: Str) -> Result[Int, Error] {
  Ok([1 for item in fake_aws.memory()?.made.values() if item.kind == kind].len())
}

proc change(faults: List[fake_aws.Fault]) {
  fake_aws.know({...fake_aws.memory()?, faults: faults})
}

proc sound() {
  assert fake_aws.memory()?.wrong == []
}

test a_machine_is_made_as_it_was_ordered_and_ends_by_itself { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch()?
    assert made.lease == "w-7f3k2m" and made.stage == .Starting and made.until == NOW + 7200 and made.spot and made.offer == "c8a.4xlarge"
    assert made.address.starts_with("2600:1f16:a1:b201:")
    let form = fake_aws.memory()?.forms.get("RunInstances")?
    let expected: Map[Str] = {
      ClientToken: "w-7f3k2m", MinCount: "1", MaxCount: "1", ImageId: "ami-0abc", InstanceInitiatedShutdownBehavior: "terminate", "MetadataOptions.HttpTokens": "required",
      "MetadataOptions.HttpProtocolIpv6": "enabled", "BlockDeviceMapping.1.Ebs.Encrypted": "true", "BlockDeviceMapping.1.Ebs.DeleteOnTermination": "true",
      "BlockDeviceMapping.1.Ebs.VolumeType": "gp3", "BlockDeviceMapping.1.Ebs.VolumeSize": "40", "NetworkInterface.1.AssociatePublicIpAddress": "false",
      "NetworkInterface.1.Ipv6AddressCount": "1", "InstanceMarketOptions.SpotOptions.SpotInstanceType": "one-time", "InstanceMarketOptions.SpotOptions.MaxPrice": "0.376500",
      UserData: "e30=",
    }
    for {key: name, value} in expected { assert f"{name}={form.get(name) ?? "nothing"}" == f"{name}={value}" }
    fake_aws.pause(20000)
    let now = machines()?
    assert now.len() == 1 and now[0].stage == .Running and now[0].until == NOW + 7200 and now[0].launched >= NOW and now[0].why == ""
    assert leftovers()? == []
    # Nobody does anything any more.
    fake_aws.pause(7200000)
    assert alive()? == [] and fake_aws.memory()?.schedules.is_empty()
    fake_aws.pause(60000)
    assert machines()?[0].stage == .Gone and leftovers()? == []
    sound()
  }
}

test on_demand_is_asked_for_without_a_spot_price_and_an_address_only_when_ordered { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch({...ORDER, ipv4: true, offer: {...OFFER, spot: false}})?
    let form = fake_aws.memory()?.forms.get("RunInstances")?
    assert !made.spot and form.get("NetworkInterface.1.AssociatePublicIpAddress")? == "true" and true not in ["Spot" in name or "MarketOptions" in name for name in form.keys()]
    assert "spot-instances-request" not in form.values()
    sound()
  }
}

test the_network_is_made_once_and_lets_nothing_in { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let _ = launch()?
    let before = fake_aws.memory()?.asked.len()
    let _ = launch({...ORDER, lease: "w-2", offer: {...OFFER, spot: false}})?
    let again = fake_aws.memory()?.asked[before..fake_aws.memory()?.asked.len()]
    assert "ec2:CreateVpc" not in again and "ec2:CreateSubnet" not in again and "ec2:CreateRoute" not in again and "ec2:AuthorizeSecurityGroupEgress" not in again
    fake_aws.know({...fake_aws.memory()?, quotas: {"L-34B43A08": 64, "L-1216C47A": 64}})
    let _ = launch({...ORDER, lease: "w-3", offer: {...OFFER, zone: "us-east-2c"}})?
    assert [count(kind)? for kind in ["vpc", "subnet", "internet-gateway", "route-table", "security-group"]] == [1, 2, 1, 1, 1]
    for {key: id, value: item} in fake_aws.memory()?.made {
      if item.kind == "security-group" {
        let open = item.shown.set("ipPermissions", [{ipProtocol: "tcp", fromPort: "22"}])
        fake_aws.know({...fake_aws.memory()?, made: fake_aws.memory()?.made.set(id, {...item, shown: open})})
      }
    }
    let refused = launch({...ORDER, lease: "w-4"})
    assert outcome(refused) == "refused" and "lets something in" in says(refused)
    sound()
  }
}

test addresses_come_from_the_zone { |_|
  assert aws_network.parts("us-east-2a", "2600:1f16:a1:b200::/56")? == ["2600:1f16:a1:b200::/64", "10.77.0.0/20"]
  assert aws_network.parts("us-east-2c", "2600:1f16:a1:500::/56")? == ["2600:1f16:a1:502::/64", "10.77.32.0/20"]
  assert aws_network.parts("us-east-1f", "2600:1f16:a1::/56")? == ["2600:1f16:a1:5::/64", "10.77.80.0/20"]
  for block in ["", "2600:1f16:a1:b200::/48", "10.0.0.0/16"] {
    if let Ok(_) = aws_network.parts("us-east-2a", block) { fail f"accepted {block}" }
  }
}

type Case = {how: Str, ends: Str}

test what_aws_refuses_is_told_apart { |ctx|
  for case in [
    Case(how: "InsufficientInstanceCapacity 500", ends: "full"),
    Case(how: "UnfulfillableCapacity 500", ends: "full"),
    Case(how: "InsufficientFreeAddressesInSubnet 400", ends: "full"),
    Case(how: "MaxSpotInstanceCountExceeded 400", ends: "full"),
    Case(how: "VcpuLimitExceeded 400", ends: "full"),
    Case(how: "Unsupported 400", ends: "full"),
    Case(how: "SpotMaxPriceTooLow 400", ends: "dear"),
    Case(how: "UnauthorizedOperation 403", ends: "refused"),
    Case(how: "PendingVerification 400", ends: "refused"),
    Case(how: "OptInRequired 403", ends: "refused"),
    Case(how: "InvalidParameterValue 400", ends: "refused"),
  ] {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AWS: dir, HOME: dir}) {
      change([fake_aws.Fault(action: "RunInstances", after: 0, how: case.how)])
      assert f"{case.how}: {outcome(launch())}" == f"{case.how}: {case.ends}"
      assert alive()? == []
    }
  }
}

test capacity_price_and_quota_are_told_apart { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    fake_aws.know({...fake_aws.memory()?, full: ["c8a.4xlarge us-east-2b"]})
    assert outcome(launch()) == "full"
    fake_aws.know({...fake_aws.memory()?, full: []})
    assert outcome(launch({...ORDER, offer: {...OFFER, most_hourly: 200000000}})) == "dear"
    assert outcome(launch({...ORDER, offer: {...OFFER, machine: "c8a.8xlarge", spot: false}})) == "full"
    fake_aws.know({...fake_aws.memory()?, spot_denied: true})
    let forbidden = launch()
    assert outcome(forbidden) == "refused" and "service control policy" in says(forbidden)
    assert outcome(launch({...ORDER, offer: {...OFFER, spot: false}})) == "machine"
    sound()
  }
}

test an_order_that_makes_no_sense_asks_for_nothing { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    for order in [
      {...ORDER, lease: "W 1"},
      {...ORDER, lease: ""},
      {...ORDER, until: NOW + 60},
      {...ORDER, disk_gib: 0},
      {...ORDER, image: "nobody"},
      {...ORDER, offer: {...OFFER, arch: "aarch64"}},
      {...ORDER, offer: {...OFFER, region: "us-west-2"}},
      {...ORDER, offer: {...OFFER, rejected: ["it is too dear"]}},
    ] {
      assert outcome(launch(order)) == "refused"
      assert "ec2:RunInstances" not in fake_aws.memory()?.asked and "ec2:CreateVpc" not in fake_aws.memory()?.asked
    }
    let small = aws_api.Access(fake_aws.SHORT, fake_aws.ACCOUNT, ["us-east-2"], false)
    assert outcome(aws_machines.launch(fake_aws.world(), small, ORDER)) == "refused"
  }
}

# Whatever went wrong, whoever hears of a refusal can forget the lease, and whoever asks again gets the one machine.
proc settled(name: Str) {
  let first = launch()
  if outcome(first) in ["full", "dear", "refused"] { assert f"{name}: {alive()?.len()}" == f"{name}: 0" }
  change([])
  let second = outcome(launch())
  if second != "machine" {
    # The lease had a machine that did not stay.
    assert f"{name}: {second} after {outcome(first)}" == f"{name}: refused after {outcome(first)}"
    assert alive()? == [] and leftovers()? == []
  } else {
    let now = machines()?
    assert f"{name}: {alive()?.len()} {now.len()}" == f"{name}: 1 1"
    assert now[0].until == ORDER.until and leftovers()? == []
  }
  for kind in ["vpc", "internet-gateway", "route-table", "security-group", "subnet"] { assert f"{name}: {count(kind)?} {kind}" == f"{name}: 1 {kind}" }
  sound()
}

proc steps(ctx: TestContext) -> Result[List[Str], Error] {
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let _ = launch()?
    fake_aws.memory()?.asked
  }
}

test every_answer_of_a_launch_can_be_lost { |ctx|
  let asked = steps(ctx)?
  assert asked.len() > 20
  for step in range(asked.len()) {
    for how in ["lost", "unsent", "InternalError 500"] {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AWS: dir, HOME: dir}) {
        change([fake_aws.Fault(action: "*", after: step, how:)])
        settled(f"{asked[step]} {step} {how}")
      }
    }
  }
}

test a_refusal_after_a_lost_answer_says_nothing_about_the_first_try { |ctx|
  for how in ["InsufficientInstanceCapacity 500", "SpotMaxPriceTooLow 400", "UnauthorizedOperation 403"] {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AWS: dir, HOME: dir}) {
      change([fake_aws.Fault(action: "RunInstances", after: 0, how: "lost"), fake_aws.Fault(action: "RunInstances", after: 0, how:)])
      assert outcome(launch()) == "unknown" and alive()?.len() == 1
      settled(how)
    }
  }
}

test a_launch_can_be_cut_off_after_every_request { |ctx|
  let asked = steps(ctx)?
  for step in range(asked.len() + 1) {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AWS: dir, HOME: dir}) {
      change([fake_aws.Fault(action: "*", after: step, how: "unsent") for _ in range(60)])
      settled(f"cut off at {step}")
    }
  }
}

test aws_lags_behind_what_it_did { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    fake_aws.know({...fake_aws.memory()?, lag: 3000})
    let made = launch()?
    assert machines()? == []
    aws_machines.end(fake_aws.world(), fake_aws.ACCESS, made)
    assert alive()? == []
    sound()
  }
}

test a_machine_without_a_schedule_does_not_stay { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    fake_aws.know({...fake_aws.memory()?, roles: ["iac-compute"]})
    let refused = launch()
    assert outcome(refused) == "refused" and "no schedule" in says(refused) and alive()? == []
    # Its lease is used up: the same token would only get the instance that has ended.
    fake_aws.know({...fake_aws.memory()?, roles: ["iac-compute", "iac-compute-end"]})
    assert outcome(launch()) == "refused"
    change([fake_aws.Fault(action: "CreateSchedule", after: 0, how: "AccessDeniedException 403"), fake_aws.Fault(action: "TerminateInstances", after: 0, how: "UnauthorizedOperation 403")])
    let unknown = launch({...ORDER, lease: "w-2"})
    assert outcome(unknown) == "unknown" and "runs without an end" in says(unknown) and alive()?.len() == 1
    let found = [item for item in machines()? if item.lease == "w-2"]
    assert found[0].until == null
    sound()
  }
}

test the_same_lease_with_another_wish_is_nobody_s_guess { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let _ = launch()?
    assert outcome(launch({...ORDER, disk_gib: 80})) == "unknown" and alive()?.len() == 1
  }
}

test a_lease_can_be_prolonged_and_ended { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch()?
    aws_machines.prolong(fake_aws.world(), fake_aws.ACCESS, made, NOW + 20000)
    assert machines()?[0].until == NOW + 20000
    fake_aws.pause(8000000)
    assert alive()?.len() == 1
    for ends in [NOW, NOW + 8100] { if let Ok(_) = aws_machines.prolong(fake_aws.world(), fake_aws.ACCESS, made, ends) { fail "it was given an end that is past" } }
    # Someone deleted the schedule.
    fake_aws.know({...fake_aws.memory()?, schedules: {}})
    assert machines()?[0].until == null
    aws_machines.prolong(fake_aws.world(), fake_aws.ACCESS, made, NOW + 30000)
    assert machines()?[0].until == NOW + 30000
    for how in ["lost", "unsent"] {
      change([fake_aws.Fault(action: "TerminateInstances", after: 0, how:), fake_aws.Fault(action: "DeleteSchedule", after: 0, how:)])
      aws_machines.end(fake_aws.world(), fake_aws.ACCESS, made)
      assert alive()? == [] and fake_aws.memory()?.schedules.is_empty()
    }
    # AWS forgets it an hour later, and it can still be ended.
    fake_aws.pause(7200000)
    aws_machines.end(fake_aws.world(), fake_aws.ACCESS, made)
    sound()
  }
}

test a_schedule_stays_until_the_machine_ends { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch()?
    change([fake_aws.Fault(action: "TerminateInstances", after: 0, how: "unsent") for _ in range(6)])
    if let Ok(_) = aws_machines.end(fake_aws.world(), fake_aws.ACCESS, made) { fail "it ended without an answer" }
    assert fake_aws.memory()?.schedules.len() == 1
  }
}

test a_schedule_for_another_instance_ends_nothing_of_this_one { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let _ = launch()?
    let now = fake_aws.memory()?
    let name = now.schedules.keys()[0]
    let other = now.schedules.get(name)?.set("Target", {Input: "{\"InstanceIds\":[\"i-other\"]}"})
    fake_aws.know({...now, schedules: {[name]: other}})
    assert machines()?[0].until == null
    fake_aws.know({...now, schedules: {[name]: now.schedules.get(name)?.set("State", "DISABLED")}})
    assert machines()?[0].until == null
  }
}

test an_interrupted_spot_instance_says_why { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch()?
    fake_aws.interrupt(made.id)
    let now = machines()?[0]
    assert now.stage == .Ending and "Spot" in now.why and now.until == null
    # Its schedule has nothing to end.
    assert [left.kind for left in leftovers()?] == ["schedule"]
  }
}

test what_is_left_is_found_priced_and_removed { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch()?
    let _ = launch({...ORDER, lease: "w-2", offer: {...OFFER, spot: false}})?
    let now = fake_aws.memory()?
    let mine = [{key: "iac-compute", value: "lease"}]
    fake_aws.know({...now, orphans: true, made: {
      ...now.made,
      "eipalloc-1": fake_aws.Made("address", 0, {allocationId: "eipalloc-1", publicIp: "203.0.113.9", tagSet: mine}),
      "sir-1": fake_aws.Made("spot-instances-request", 0, {spotInstanceRequestId: "sir-1", state: "open", tagSet: mine}),
      "vol-theirs": fake_aws.Made("volume", 0, {volumeId: "vol-theirs", status: "available", size: "8", tagSet: []}),
    }})
    fake_aws.interrupt(made.id)
    fake_aws.pause(60000)
    let left = aws.leftovers(fake_aws.world(), fake_aws.ACCESS)?
    assert [f"{item.kind} {item.lease}" for item in left] == ["volume w-7f3k2m", "address ", "network interface w-7f3k2m", "image ", "spot request ", "schedule w-7f3k2m"]
    # 40 GiB at $0.08 and 2 GiB at $0.05 a month, and $0.005 an hour.
    assert [item.hourly for item in left] == [4383562, 5000000, 0, 136987, 0, 0]
    assert left[0].since >= NOW
    for item in left {
      let place = aws_api.Place(world: fake_aws.world(), access: fake_aws.ACCESS, region: item.region)
      for _ in range(2) { aws_leftovers.remove(place, item) }
    }
    assert aws.leftovers(fake_aws.world(), fake_aws.ACCESS)? == [] and "vol-theirs" in fake_aws.memory()?.made and "snap-0abc" not in fake_aws.memory()?.made and alive()?.len() == 1
    let place = aws_api.Place(world: fake_aws.world(), access: fake_aws.ACCESS, region: "us-east-2")
    if let Ok(_) = aws_leftovers.remove(place, {...left[0], kind: "database"}) { fail "it removed what AWS does not have" }
    sound()
  }
}

test another_region_is_never_asked { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    let made = launch()?
    let before = fake_aws.memory()?.asked.len()
    for region in ["us-west-2", "evil.example/"] {
      if let Ok(_) = aws_machines.end(fake_aws.world(), fake_aws.ACCESS, {...made, region: region}) { fail "it ended a machine elsewhere" }
    }
    assert fake_aws.memory()?.asked.len() == before
  }
}
