use aws_xml
use azure_api
use azure_leftovers
use azure_machines
use compute
use tests.support.fake_azure

const NOW = 1798761600
const HOUR = 3600
const DAY = 86400
const IMAGE = "worker-x86_64/1.5.6"
const OFFER = compute.Offer(
  provider: "azure", region: "eastus2", zone: "eastus2", machine: "Standard_D16ads_v7", arch: "x86_64", vcpus: 16, cores: 8, processor: "", shared: false, memory_mib: 65536,
  local_disk_gib: 880, spot: true, machine_hourly: 168538000, most_hourly: 210670000, other_hourly: 12712466, read: NOW, rejected: [],
)
const ORDER = compute.Order(lease: "w-7f3k2m", offer: OFFER, image: IMAGE, disk_gib: 40, ipv4: false, until: NOW + 2 * HOUR, campaign: "manganese", boot: b"{\"tailnet_key\": \"tskey-auth-x\"}")

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_azure.begin(dir)
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let fresh = fake_azure.memory()?
    let id = f"/subscriptions/{fake_azure.SUBSCRIPTION}/resourceGroups/iac-images/providers/Microsoft.Compute/galleries/iac/images/{IMAGE.replace("/", with: "/versions/")}"
    let shown: Map[Any] = {
      id: id, name: "1.5.6", location: "eastus2", tags: {"iac-compute": "image"},
      properties: {
        provisioningState: "Succeeded", publishingProfile: {publishedDate: "2026-12-26T00:00:00Z", targetRegions: [{name: "East US 2"}]}, storageProfile: {osDiskImage: {sizeInGB: 2}},
      },
    }
    let group = fake_azure.Place(name: "iac-images", region: "eastus2", tags: {"iac-compute": "image"}, at: 0, gone: 0)
    fake_azure.know({...fresh, groups: {"iac-images": group}, items: {[id.lower()]: fake_azure.Item(kind: "version", group: "iac-images", at: 0, power: "", shown:)}})
  }
  Ok(dir)
}

proc launch(order: compute.Order = ORDER) -> Result[compute.Machine, Error] {
  azure_machines.launch(fake_azure.place(), order)
}

proc machines() -> Result[List[compute.Machine], Error] {
  azure_machines.machines(fake_azure.place())
}

# Without the image, which is always there.
proc leftovers() -> Result[List[compute.Leftover], Error] {
  Ok([item for item in azure_leftovers.leftovers(fake_azure.place())? if item.kind != "image"])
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
  Ok([item.group for item in fake_azure.memory()?.items.values() if item.kind == "machine" and item.power in ["starting", "running"]])
}

proc change(faults: List[fake_azure.Fault]) {
  fake_azure.know({...fake_azure.memory()?, faults: faults})
}

proc sound() {
  assert fake_azure.memory()?.wrong == []
}

# When Azure will end machines by scheduled actions, in seconds.
proc ends() -> Result[List[Int], Error] {
  Ok([end.at / 1000 for end in fake_azure.memory()?.ends.values() if end.state == "Scheduled"] |> sort |> collect())
}

proc pass(seconds: Int) {
  fake_azure.pause(seconds * 1000)
}

# Let time pass until a moment.
proc wait_until(at: Int) {
  let left = at * 1000 - fake_azure.memory()?.clock
  if left > 0 { fake_azure.pause(left) }
}

# The resource of a type in what was asked for last.
proc asked_for(kind: Str) -> Result[Any, Error] {
  for one in aws_xml.list_at(fake_azure.memory()?.forms.get("put deployment")?, "properties/template/resources") {
    return Ok(one) when aws_xml.text_at(one, "type") == kind
  }
  fail f"no {kind} was asked for"
}

test a_machine_is_made_as_it_was_ordered_and_ends_by_itself { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let made = launch()?
    sound()
    assert made.lease == "w-7f3k2m" and made.id == "iac-w-7f3k2m" and made.stage == .Starting and made.until == NOW + 2 * HOUR and made.spot and made.offer == "Standard_D16ads_v7"
    assert made.address.starts_with("2603:1030:")
    let machine = asked_for("Microsoft.Compute/virtualMachines")?
    let expected: Map[Str] = {
      "properties/priority": "Spot", "properties/evictionPolicy": "Delete", "properties/billingProfile/maxPrice": "[json('0.21067')]", "properties/userData": "[parameters('boot')]",
      "properties/storageProfile/osDisk/deleteOption": "Delete", "properties/securityProfile/securityType": "Standard",
    }
    for {key: path, value} in expected { assert f"{path}={aws_xml.text_at(machine, path)}" == f"{path}={value}" }
    assert aws_xml.at(machine, "properties/storageProfile/osDisk/diskSizeGB") == 40
    assert aws_xml.at(machine, "properties/osProfile") == null and aws_xml.at(machine, "identity") == null
    let form = json.encode(fake_azure.memory()?.forms.get("put deployment")?)?
    assert aws_xml.text_at(json.decode(form)?, "properties/template/parameters/boot/type") == "secureString"
    assert "tskey" not in form and ORDER.boot.base64() not in json.encode(aws_xml.at(json.decode(form)?, "properties/template"))?
    assert ends()? == [NOW + 2 * HOUR]
    pass(20)
    let now = machines()?
    assert now.len() == 1 and now[0].stage == .Running and now[0].until == NOW + 2 * HOUR and now[0].launched >= NOW and now[0].why == "" and now[0].address == made.address
    assert leftovers()? == []
    let tags = fake_azure.memory()?.groups.get("iac-w-7f3k2m")?.tags
    assert tags.get("iac-compute")? == "lease" and tags.get("iac-lease")? == "w-7f3k2m" and tags.get("iac-campaign")? == "manganese"
    # Nobody does anything any more.
    wait_until(NOW + 2 * HOUR - 60)
    assert alive()? == ["iac-w-7f3k2m"]
    wait_until(NOW + 2 * HOUR)
    assert alive()? == []
    let over = machines()?[0]
    assert over.stage == .Off and "only its disk" in over.why and over.until == null
    let left = leftovers()?
    assert left.len() == 1 and left[0].kind == "group" and left[0].lease == "w-7f3k2m" and left[0].hourly == 12712466
    azure_leftovers.remove(fake_azure.place(), left[0])
    pass(60)
    assert machines()? == [] and leftovers()? == []
    azure_machines.end(fake_azure.place(), over)
    sound()
  }
}

test on_demand_is_asked_for_without_a_spot_price_and_an_address_only_when_ordered { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let made = launch({...ORDER, ipv4: true, offer: {...OFFER, spot: false}})?
    let machine = asked_for("Microsoft.Compute/virtualMachines")?
    assert !made.spot and aws_xml.text_at(machine, "properties/priority") == "Regular" and aws_xml.at(machine, "properties/billingProfile") == null
    assert [item.shown.get("name")? for item in fake_azure.memory()?.items.values() if item.kind == "address"].len() == 2
    sound()
  }
}

test the_network_is_made_once_and_lets_nothing_in { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let _ = launch()?
    let rule = aws_xml.list_at(fake_azure.memory()?.items.get(f"/subscriptions/{fake_azure.SUBSCRIPTION}/resourcegroups/iac-network-eastus2/providers/microsoft.network/networksecuritygroups/iac")?.shown, "properties/securityRules")[0]
    assert aws_xml.text_at(rule, "properties/access") == "Deny" and aws_xml.text_at(rule, "properties/direction") == "Inbound"
    let before = fake_azure.memory()?
    let _ = launch({...ORDER, lease: "w-2"})?
    let after = fake_azure.memory()?
    assert [name for name in after.asked[before.asked.len()..after.asked.len()] if name == "put deployment"].len() == 1
    for {key: id, value: item} in after.items {
      if item.kind == "wall" {
        let open: Map[Any] = {properties: {securityRules: [{name: "ssh", properties: {direction: "Inbound", access: "Allow"}}]}}
        fake_azure.know({...after, items: after.items.set(id, {...item, shown: open})})
      }
    }
    let refused = launch({...ORDER, lease: "w-3"})
    assert outcome(refused) == "refused" and "could get into" in says(refused)
    assert alive()?.len() == 2
    sound()
  }
}

type Case = {code: Str, ends: Str}
const CASES = [
  Case(code: "SkuNotAvailable", ends: "full"),
  Case(code: "AllocationFailed", ends: "full"),
  Case(code: "ZonalAllocationFailed", ends: "full"),
  Case(code: "OverconstrainedAllocationRequest", ends: "full"),
  Case(code: "SpotPriceGreaterThanProvidedMaxPrice", ends: "dear"),
  Case(code: "OperationNotAllowed", ends: "refused"),
  Case(code: "QuotaExceeded", ends: "refused"),
  Case(code: "RequestDisallowedByPolicy", ends: "refused"),
  Case(code: "ReadOnlyDisabledSubscription", ends: "refused"),
  Case(code: "AuthorizationFailed", ends: "refused"),
  Case(code: "SomethingNew", ends: "unknown"),
]

test what_azure_refuses_is_told_apart_at_once_and_after_it_was_accepted { |ctx|
  for case in CASES {
    for how in [f"{case.code} 409", f"later {case.code}"] {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
        change([fake_azure.Fault(request: "put deployment", after: 1, how:)])
        assert f"{how}: {outcome(launch())}" == f"{how}: {case.ends}"
        pass(30)
        assert alive()? == [] and leftovers()? == [] and "iac-w-7f3k2m" not in fake_azure.memory()?.groups
        # Another offer, or the same one later.
        assert outcome(launch()) == "machine"
        sound()
      }
    }
  }
}

test capacity_price_quota_and_the_state_of_the_account_are_told_apart { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let fresh = fake_azure.memory()?
    fake_azure.know({...fresh, full: ["Standard_D16ads_v7"]})
    let full = launch()
    assert outcome(full) == "full" and "AllocationFailed" in says(full)
    fake_azure.know({...fake_azure.memory()?, full: [], spot_price: "0.300000"})
    assert outcome(launch()) == "dear"
    fake_azure.know({...fake_azure.memory()?, spot_price: "0.168538", quota: "FreeTrial_2014-09-01"})
    assert outcome(launch()) == "refused"
    assert outcome(launch({...ORDER, lease: "w-2", offer: {...OFFER, spot: false}})) == "machine"
    fake_azure.know({...fake_azure.memory()?, quotas: {cores: 20, lowPriorityCores: 0, StandardDadsv7Family: 32}})
    assert outcome(launch({...ORDER, lease: "w-3", offer: {...OFFER, spot: false}})) == "refused"
    # Azure stops everything when the credit is used up.
    fake_azure.know({...fake_azure.memory()?, state: "Disabled"})
    pass(1)
    assert alive()? == []
    let disabled = launch({...ORDER, lease: "w-4", offer: {...OFFER, spot: false}})
    assert outcome(disabled) == "refused" and "disabled" in says(disabled)
    let off = machines()?
    assert [one.stage for one in off if one.lease == "w-2"] == [compute.Off]
    azure_machines.end(fake_azure.place(), off[0])
    sound()
  }
}

test an_order_that_makes_no_sense_asks_for_nothing { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    for order in [
      {...ORDER, lease: "W 1"},
      {...ORDER, lease: ""},
      {...ORDER, lease: "[resourceGroup().id]"},
      {...ORDER, until: NOW + 60},
      {...ORDER, until: NOW + 15 * DAY},
      {...ORDER, disk_gib: 0},
      {...ORDER, image: "nobody"},
      {...ORDER, image: "worker-x86_64/1.5.6/../../x"},
      {...ORDER, offer: {...OFFER, arch: "aarch64"}},
      {...ORDER, offer: {...OFFER, region: "westus2"}},
      {...ORDER, offer: {...OFFER, rejected: ["it is too dear"]}},
      {...ORDER, boot: bytes.zero(70000)?},
    ] {
      assert outcome(launch(order)) == "refused"
    }
    assert fake_azure.memory()?.asked == []
    let missing = launch({...ORDER, image: "worker-x86_64/1.9.9"})
    assert outcome(missing) == "refused" and "is not there" in says(missing)
    assert "put group" not in fake_azure.memory()?.asked
  }
}

test an_answer_that_is_lost_never_makes_two_machines_or_one_without_an_end { |ctx|
  for how in ["lost", "unsent", "InternalServerError 500", "TooManyRequests 429 7"] {
    var after = 0
    var going = true
    while going {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
        change([fake_azure.Fault(request: "*", after:, how:)])
        var tries = 0
        while tries < 3 {
          tries += 1
          match launch() {
            Ok(made) => {
              assert made.until == NOW + 2 * HOUR
              break
            }
            Err(failure) => assert f"{how} {after}: {outcome(Err(failure))}" == f"{how} {after}: unknown"
          }
        }
        assert tries < 3 and alive()? == ["iac-w-7f3k2m"]
        assert machines()?[0].until == NOW + 2 * HOUR
        assert false not in [at == NOW + 2 * HOUR for at in ends()?] and !ends()?.is_empty()
        sound()
        going = fake_azure.memory()?.faults.is_empty()
        after += 1
      }
    }
    assert after > 15
  }
}

test a_request_of_which_nobody_knows_is_not_undone { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    change([fake_azure.Fault(request: "put deployment", after:, how: "lost") for after in [1, 1, 1, 1, 1, 1]])
    assert outcome(launch()) == "unknown" and "delete group" not in fake_azure.memory()?.asked
    change([])
    assert outcome(launch()) == "machine" and alive()?.len() == 1
  }
}

# The most that a crash leaves is a machine that ends a little later than it should, or a day before.
test a_crash_at_any_point_leaves_no_machine_without_an_end { |ctx|
  # The first is not on a whole minute, and the time of day of the second comes soon after the launch.
  for last in [NOW + 2 * HOUR + 30, NOW + 5 * DAY + 2400] {
    var after = 0
    var going = true
    while going {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
        change([fake_azure.Fault(request: "*", after:, how: "dead")])
        let result = launch({...ORDER, until: last})
        going = result is Err(_)
        change([])
        wait_until(NOW + 1000)
        for machine in machines()? { assert machine.until != null and machine.until <= last + 60 }
        let made = alive()?.len()
        wait_until(if last < NOW + DAY { last - 1 } else { NOW + 22 * HOUR })
        assert f"{after}: {alive()?.len()}" == f"{after}: {made}"
        wait_until(last + 60)
        assert f"{after}: {alive()?.len()}" == f"{after}: 0"
        after += 1
      }
    }
    assert after > 15
  }
}

test a_lease_of_several_days_ends_on_time_and_never_early { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let last = NOW + 5 * DAY + 1234
    let _ = launch({...ORDER, until: last})?
    for day in range(1, 6) {
      wait_until(NOW + day * DAY)
      assert alive()?.len() == 1 and machines()?[0].until == last
    }
    wait_until(last - 1)
    assert alive()?.len() == 1
    wait_until(last)
    assert alive()? == []
    sound()
  }
}

test an_end_can_be_moved_later_and_earlier { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let made = launch()?
    azure_machines.prolong(fake_azure.place(), made, NOW + 3 * DAY)
    assert ends()? == [NOW + 3 * DAY] and machines()?[0].until == NOW + 3 * DAY
    azure_machines.prolong(fake_azure.place(), made, NOW + 3 * DAY)
    assert ends()? == [NOW + 3 * DAY]
    azure_machines.prolong(fake_azure.place(), made, NOW + HOUR)
    assert ends()? == [NOW + HOUR]
    let tags = fake_azure.memory()?.groups.get("iac-w-7f3k2m")?.tags
    assert [name for name in tags.keys() if name.starts_with("iac-end-")].len() == 1
    for wrong in [NOW, NOW + 30, NOW + 20 * DAY] {
      if let Ok(_) = azure_machines.prolong(fake_azure.place(), made, wrong) { fail "it took an end that cannot be" }
    }
    sound()
  }
}

test an_end_that_is_moved_is_never_missing_whatever_is_lost { |ctx|
  for how in ["lost", "unsent", "dead"] {
    var after = 0
    var going = true
    while going {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
        let made = launch()?
        change([fake_azure.Fault(request: "*", after:, how:)])
        let last = NOW + 4 * HOUR
        var moved = azure_machines.prolong(fake_azure.place(), made, last)
        assert !ends()?.is_empty() and ends()?[0] in [NOW + 2 * HOUR, last]
        going = if how == "dead" { moved is Err(_) } else { fake_azure.memory()?.faults.is_empty() }
        change([])
        # What is asked again comes to the same end.
        moved = azure_machines.prolong(fake_azure.place(), made, last)
        assert f"{how} {after}: {moved is Ok(_)}" == f"{how} {after}: true"
        assert false not in [at == last for at in ends()?] and machines()?[0].until == last
        wait_until(last - 1)
        assert alive()?.len() == 1
        wait_until(last)
        assert alive()? == []
        after += 1
      }
    }
    assert after > 5
  }
}

test an_end_of_which_nobody_knows_is_not_forgotten { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let made = launch()?
    change([fake_azure.Fault(request: "submit end", after: 0, how: "lost")])
    assert azure_machines.prolong(fake_azure.place(), made, NOW + 3 * HOUR) is Err(_)
    let moved = azure_machines.prolong(fake_azure.place(), made, NOW + 6 * HOUR)
    if let Err(failure) = moved { assert "cannot be taken back" in failure.message } else { fail "it says that the machine lives longer than Azure may let it" }
    assert machines()?[0].until == NOW + 3 * HOUR
    sound()
  }
}

test azure_does_not_say_yes_to_an_end { |ctx|
  for how in ["later SchedulingFailed", "AuthorizationFailed 403"] {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
      change([fake_azure.Fault(request: "submit end", after: 0, how:)])
      let result = launch()
      assert f"{how}: {outcome(result)}" == f"{how}: refused" and "would not end it on time" in says(result)
      pass(30)
      assert alive()? == [] and leftovers()? == []
      sound()
    }
  }
}

test a_spot_machine_that_azure_takes_back_leaves_only_its_group { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let _ = launch()?
    pass(20)
    fake_azure.evict("w-7f3k2m")
    assert machines()? == []
    let left = leftovers()?
    assert left.len() == 1 and left[0].id == "iac-w-7f3k2m" and left[0].hourly == 0
    let again = launch()
    assert outcome(again) == "refused" and "has ended" in says(again)
    azure_leftovers.remove(fake_azure.place(), left[0])
    # It waits until the old group is gone.
    assert outcome(launch()) == "machine"
    sound()
  }
}

test a_machine_that_is_stopped_but_not_released_costs_its_full_price { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let _ = launch()?
    let now = fake_azure.memory()?
    fake_azure.know({...now, items: {[id]: if item.kind == "machine" { {...item, power: "stopped"} } else { item } for {key: id, value: item} in now.items}})
    let stopped = machines()?[0]
    assert stopped.stage == .Off and "full price" in stopped.why
    let left = leftovers()?
    assert left.len() == 1 and left[0].hourly == 168538000 + 12712466
  }
}

test a_group_that_cannot_be_deleted_is_not_called_empty { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    change([fake_azure.Fault(request: "put deployment", after: 1, how: "later AllocationFailed"), fake_azure.Fault(request: "delete group", after: 0, how: "AuthorizationFailed 403")])
    let result = launch()
    assert outcome(result) == "unknown" and "could not be deleted" in says(result)
    assert leftovers()?.len() == 1
  }
}

test somebody_elses_group_is_left_alone { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let now = fake_azure.memory()?
    fake_azure.know({...now, groups: now.groups.set("iac-w-7f3k2m", fake_azure.Place(name: "iac-w-7f3k2m", region: "eastus2", tags: {}, at: 0, gone: 0))})
    if let Ok(_) = launch() { fail "it used a group that is not its own" }
    assert machines()? == [] and leftovers()? == [] and "delete group" not in fake_azure.memory()?.asked
  }
}

test what_is_new_may_not_be_listed_yet { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    fake_azure.know({...fake_azure.memory()?, lag: 60000})
    assert launch()?.until == NOW + 2 * HOUR
    assert launch()?.until == NOW + 2 * HOUR and alive()?.len() == 1
    pass(60)
    assert machines()?.len() == 1
  }
}

test every_page_of_every_list_is_read { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    fake_azure.know({...fake_azure.memory()?, quotas: {cores: 200, lowPriorityCores: 200, StandardDadsv7Family: 200}})
    for name in ["w-1", "w-2", "w-3", "w-4", "w-5"] { let _ = launch({...ORDER, lease: name})? }
    assert ([machine.lease for machine in machines()?] |> sort |> collect()) == ["w-1", "w-2", "w-3", "w-4", "w-5"]
    sound()
  }
}
