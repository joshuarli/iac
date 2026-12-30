use aws_xml
use cloud
use compute
use google_machines
use stamp
use tests.support.fake_google

const NOW = 1798761600
const HOUR = 3600
const IMAGE = "iac-trial-worker-aarch64-1"
const INSTANCE = "projects/trial/zones/us-west1-b/instances/iac-trial-w-7f3k2m"
const DISK = "projects/trial/zones/us-west1-b/disks/iac-trial-w-7f3k2m"
const WANT = compute.Want(
  arch: "aarch64", vcpus: 8, memory_mib: 16384, disk_gib: 40, spot: true, shared: false, regions: [], machines: [], most_hourly: 0, ipv4: false,
)

proc rest(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  set_clock(fake_google.clock()? / 1000 + (ms + 999) / 1000)
}

proc set_clock(seconds: Int) [env, fs, error] -> Result[Unit, Error] {
  (Path(env.get(fake_google.VARIABLE) ?? "") / "clock").write(f"{seconds * 1000}")?
  Ok()
}

pure place() -> google_machines.Place {
  google_machines.Place(project: "trial", zone: "us-west1-b", subnet: "boxes-subnet", call: fake_google.call, pause: rest)
}

proc offer(want: compute.Want = WANT) -> Result[compute.Offer, Error] {
  Ok(google_machines.offers(place(), want)?[0])
}

proc order() -> Result[compute.Order, Error] {
  Ok(compute.Order(
    lease: "w-7f3k2m", offer: offer()?, image: IMAGE, disk_gib: 40, ipv4: false, until: NOW + HOUR, campaign: "Native.ARM", boot: b"{\"tailnet_key\": \"tskey-auth-x\"}",
  ))
}

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  env ({IAC_FAKE_GOOGLE: dir}) {
    set_clock(NOW)
    fake_google.know(fake_google.Known(
      resources: {[f"projects/trial/global/images/{IMAGE}"]: {name: IMAGE, status: "READY", architecture: "ARM64"}}, operations: [], seen: {}, next: 1,
    ))
  }
  Ok(dir)
}

proc launch(wish: compute.Order) -> Result[compute.Machine, Error] {
  google_machines.launch(place(), wish, fake_google.clock()? / 1000)
}

proc machines() -> Result[List[compute.Machine], Error] {
  google_machines.machines(place())
}

proc spoil(how: Str) {
  (Path(env.get(fake_google.VARIABLE) ?? "") / "fault").write(how)
}

# The names of everything but the image.
proc present() -> Result[List[Str], Error] {
  Ok([name for name in fake_google.known()?.resources.keys() if "/images/" not in name] |> sort |> collect())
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

test an_offer_says_what_a_spot_instance_costs_now_and_at_most { |_ctx|
  let spot = offer()?
  assert [spot.machine, spot.zone, spot.arch] == ["n4a-standard-8", "us-west1-b", "aarch64"] and spot.vcpus == 8 and spot.cores == 8 and !spot.shared
  assert spot.machine_hourly == 110448000 and spot.most_hourly == 308000000 and spot.other_hourly == 40 * 109589 and spot.rejected == []
  assert spot.read == stamp.parse("2026-12-26T00:00:00Z")
  let full = offer(want: {...WANT, spot: false, ipv4: true})?
  assert full.machine_hourly == 308000000 and full.most_hourly == 308000000 and full.other_hourly == spot.other_hourly + 5000000 and !full.spot
  for want in [{...WANT, arch: "x86_64"}, {...WANT, vcpus: 9}, {...WANT, memory_mib: 40000}, {...WANT, regions: ["us-east1"]}, {...WANT, machines: ["n4a-standard-4"]}] {
    assert google_machines.offers(place(), want)? == []
  }
  # Nobody has read what it costs elsewhere.
  let elsewhere = google_machines.offers({...place(), zone: "us-east1-b"}, WANT)?[0]
  assert elsewhere.rejected.len() == 1 and "no price" in elsewhere.rejected[0]
}

test a_machine_is_made_as_it_was_ordered_and_ends_by_itself { |ctx|
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    let made = launch(order()?)?
    assert made.lease == "w-7f3k2m" and made.id == "iac-trial-w-7f3k2m" and made.stage == .Running and made.until == NOW + HOUR and made.spot
    assert made.offer == "n4a-standard-8" and made.address.starts_with("2001:db8::") and made.launched >= NOW and made.region == "us-west1"
    let item = fake_google.known()?.resources.get(INSTANCE)?
    let expected: Map[Str] = {
      "scheduling/provisioningModel": "SPOT", "scheduling/instanceTerminationAction": "DELETE", "scheduling/terminationTime": "2027-01-01T01:00:00Z",
      "scheduling/onHostMaintenance": "TERMINATE", "scheduling/preemptionNoticeDuration/seconds": "120", "labels/iac-lease": "w-7f3k2m",
    }
    for {key: path, value} in expected { assert f"{path}={aws_xml.text_at(item, path)}" == f"{path}={value}" }
    assert aws_xml.at(item, "scheduling/automaticRestart") == false and "serviceAccounts" not in item
    let wire = aws_xml.list_at(item, "networkInterfaces")[0]
    assert aws_xml.text_at(wire, "nicType") == "GVNIC" and aws_xml.at(wire, "accessConfigs") == null and aws_xml.list_at(wire, "ipv6AccessConfigs").len() == 1
    let told = {[aws_xml.text_at(one, "key")]: aws_xml.text_at(one, "value") for one in aws_xml.list_at(item, "metadata/items")}
    assert told.get("user-data")? == "{\"tailnet_key\": \"tskey-auth-x\"}" and told.get("campaign")? == "Native.ARM"
    assert machines()? == [made] and google_machines.leftovers(place())? == [] and present()? == [DISK, INSTANCE]
    set_clock(NOW + HOUR - 1)
    assert machines()?.len() == 1
    set_clock(NOW + HOUR)
    assert machines()? == [] and present()? == []
  }
}

test asking_twice_makes_one_machine { |ctx|
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    # The answer is lost, so nobody knows; the same order finds out.
    spoil("answer")
    assert outcome(launch(order()?)) == "unknown" and present()? == [DISK, INSTANCE]
    assert outcome(launch(order()?)) == "machine" and outcome(launch(order()?)) == "machine"
    assert present()? == [DISK, INSTANCE] and fake_google.writes()? == 1
  }
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    spoil("request")
    assert outcome(launch(order()?)) == "unknown" and present()? == []
    assert outcome(launch(order()?)) == "machine" and present()? == [DISK, INSTANCE]
  }
}

test a_launch_that_failed_says_what_to_do_next { |ctx|
  for {how, comes} in [{how: "stockout", comes: "full"}, {how: "operation", comes: "refused"}, {how: "refusal", comes: "refused"}] {
    env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
      spoil(how)
      assert f"{how} {outcome(launch(order()?))}" == f"{how} {comes}"
      assert present()? == []
    }
  }
}

test what_cannot_be_ordered_is_refused_before_google_is_asked_for_it { |ctx|
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    let good = order()?
    let bad = [
      {...good, until: NOW + 60}, {...good, until: NOW + 121 * 24 * HOUR}, {...good, image: "debian-12"}, {...good, image: "iac-trial-other"}, {...good, disk_gib: 0},
      {...good, lease: "W_1"}, {...good, offer: {...good.offer, rejected: ["it is too old"]}}, {...good, offer: {...good.offer, zone: "us-east1-b"}},
      {...good, offer: {...good.offer, arch: "x86_64"}},
    ]
    for wish in bad { assert outcome(launch(wish)) == "refused" }
    assert fake_google.writes()? == 0
  }
}

test a_machine_that_google_would_not_end_on_time_does_not_stay { |ctx|
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    let _ = launch(order()?)?
    let known = fake_google.known()?
    let item = known.resources.get(INSTANCE)?
    let open = cloud.object(aws_xml.list_at(item, "networkInterfaces")[0]).set("accessConfigs", [{type: "ONE_TO_ONE_NAT"}])
    let wrong = [
      item.set("scheduling", cloud.object(item.get("scheduling")?).remove("terminationTime")),
      item.set("scheduling", cloud.object(item.get("scheduling")?).set("instanceTerminationAction", "STOP")),
      item.set("networkInterfaces", [open]),
    ]
    for changed in wrong {
      fake_google.know({...known, resources: known.resources.set(INSTANCE, changed)})
      assert outcome(launch(order()?)) == "refused"
      rest(1000)
      let _ = machines()?
      let _ = machines()?
      assert present()? == []
    }
    # Someone else's instance is left alone.
    fake_google.know({...known, resources: known.resources.set(INSTANCE, item.set("labels", {use: "web"}))})
    assert outcome(launch(order()?)) == "unknown" and present()? == [DISK, INSTANCE]
  }
}

test a_machine_that_switched_itself_off_is_seen_and_ended { |ctx|
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    let _ = launch(order()?)?
    let known = fake_google.known()?
    fake_google.know({...known, resources: known.resources.set(INSTANCE, known.resources.get(INSTANCE)?.set("status", "TERMINATED"))})
    # Google has forgotten its end, so only a sweep ends what its disk costs.
    set_clock(NOW + 2 * HOUR)
    let off = machines()?[0]
    assert off.stage == .Off and off.until == null and "its disk still costs" in off.why
    google_machines.end(place(), off)
    assert machines()?[0].stage == .Ending
    let _ = machines()?
    assert machines()? == [] and present()? == []
    google_machines.end(place(), off)
  }
}

test a_disk_that_stayed_is_found_and_removed { |ctx|
  env ({IAC_FAKE_GOOGLE: begun(ctx)?}) {
    let _ = launch(order()?)?
    let known = fake_google.known()?
    fake_google.know({...known, resources: known.resources.remove(INSTANCE)})
    let left = google_machines.leftovers(place())?
    assert left.len() == 1 and left[0].lease == "w-7f3k2m" and left[0].kind == "disk" and left[0].hourly == 40 * 109589 and left[0].since == NOW
    google_machines.remove(place(), left[0])
    google_machines.remove(place(), left[0])
    assert present()? == []
  }
}
