use azure_offers
use azure_prices
use compute
use tests.support.fake_azure

const WANT = compute.Want(arch: "x86_64", vcpus: 16, memory_mib: 16384, disk_gib: 40, spot: false, shared: false, regions: [], machines: [], most_hourly: 0, ipv4: false)
const EVERY = ["Standard_B16ms", "Standard_D16ads_v7", "Standard_D16pds_v6", "Standard_DC16ads_v6", "Standard_F16s_v2", "Standard_A16_old"]

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_azure.begin(dir)
  Ok(dir)
}

proc offers(want: compute.Want) -> Result[List[compute.Offer], Error] {
  azure_offers.offers(fake_azure.place(), want)
}

proc rejected(want: compute.Want, name: Str) -> Result[Str, Error] {
  Ok([offer for offer in offers({...want, machines: [name]})?][0].rejected.join("; "))
}

test an_offer_has_what_the_size_and_the_price_list_say { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let found = [offer for offer in offers(WANT)? if offer.rejected.is_empty()]
    assert [offer.machine for offer in found] == ["Standard_D16ads_v7"]
    let one = found[0]
    assert one.region == "eastus2" and one.vcpus == 16 and one.cores == 8 and one.memory_mib == 65536 and one.local_disk_gib == 880 and !one.shared
    # That for Windows, for Spot and for low priority are others.
    assert one.machine_hourly == 912000000 and one.most_hourly == 912000000 and one.other_hourly == 12712466 and one.read == 1798761600
    let spot = [offer for offer in offers({...WANT, spot: true})? if offer.machine == "Standard_D16ads_v7"][0]
    assert spot.rejected == [] and spot.machine_hourly == 168538000 and spot.most_hourly == 210670000
    let arm = [offer for offer in offers({...WANT, arch: "aarch64"})? if offer.rejected.is_empty()]
    assert [offer.machine for offer in arm] == ["Standard_D16pds_v6"] and arm[0].cores == 16 and arm[0].machine_hourly == 734000000
    assert offers({...WANT, ipv4: true, machines: ["Standard_D16ads_v7"]})?[0].other_hourly == 12712466 + 5000000
    assert offers({...WANT, regions: ["westus2"]})? == []
    assert fake_azure.memory()?.wrong == []
  }
}

test every_reason_against_a_size_is_named { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    assert [offer.machine for offer in offers({...WANT, machines: EVERY})?].len() == 6
    for case in [
      {name: "Standard_B16ms", why: "shares its processor"},
      {name: "Standard_D16pds_v6", why: "its processor is not x86_64"},
      {name: "Standard_DC16ads_v6", why: "confidential"},
      {name: "Standard_F16s_v2", why: "does not offer it to this subscription here: NotAvailableForSubscription"},
      {name: "Standard_A16_old", why: "does not start with UEFI"},
      {name: "Standard_A16_old", why: "no Premium disk"},
      {name: "Standard_A16_old", why: "no accelerated networking"},
      {name: "Standard_A16_old", why: "does not name the quota of the family"},
      {name: "Standard_A16_old", why: "names no price"},
    ] { assert f"{case.name}: {rejected(WANT, case.name)?}".split(case.why).len() == 2 }
    assert "not sold as Spot" in rejected({...WANT, spot: true}, "Standard_A16_old")?
    assert offers({...WANT, machines: ["Standard_A16_old"]})?[0].cores == null
    assert "it has 16 vCPUs" in rejected({...WANT, vcpus: 32}, "Standard_D16ads_v7")? and "MiB of memory" in rejected({...WANT, memory_mib: 100000}, "Standard_D16ads_v7")?
    assert rejected({...WANT, shared: true}, "Standard_B16ms")? == ""
    assert "more than is allowed" in rejected({...WANT, most_hourly: 900000000}, "Standard_D16ads_v7")?
  }
}

test quotas_and_the_account_speak_against_offers { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let name = "Standard_D16ads_v7"
    let fresh = fake_azure.memory()?
    fake_azure.know({...fresh, quotas: {cores: 10, lowPriorityCores: 3, StandardDadsv7Family: 4}})
    let both = rejected(WANT, name)?
    assert "the quota of this region leaves 10 of 10" in both and "the quota of the family StandardDadsv7Family leaves 4 of 4" in both
    let spot = rejected({...WANT, spot: true}, name)?
    assert "the quota for Spot in this region leaves 3 of 3" in spot and "family" not in spot
    fake_azure.know({...fresh, quota: "FreeTrial_2014-09-01"})
    assert rejected({...WANT, spot: true}, name)? == "a free account may not start Spot machines" and rejected(WANT, name)? == ""
    for state in ["Disabled", "Warned", "PastDue"] {
      fake_azure.know({...fresh, state: state})
      assert f"the subscription is {state}" in rejected(WANT, name)?
    }
  }
}

test a_spot_price_may_rise_by_a_quarter_but_not_above_what_is_allowed { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let limited = offers({...WANT, spot: true, machines: ["Standard_D16ads_v7"], most_hourly: 200000000})?[0]
    assert limited.rejected == [] and limited.most_hourly == 187280000 and limited.most_hourly + limited.other_hourly <= 200000000
    assert "more than is allowed" in rejected({...WANT, spot: true, most_hourly: 150000000}, "Standard_D16ads_v7")?
  }
}

test disks_are_sold_in_sizes { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let world = fake_azure.world()
    # Of 33 to 64 GiB, for 9.2801 dollars a month.
    assert azure_prices.disk(world, "eastus2", .Premium, 33)? == 12712466 and azure_prices.disk(world, "eastus2", .Premium, 64)? == 12712466
    assert azure_prices.disk(world, "eastus2", .Premium, 65)? == null and azure_prices.disk(world, "eastus2", .Premium, 40000)? == null
    assert azure_prices.disk(world, "eastus2", .Standard, 1)? == 2104110
  }
}

test a_price_list_that_cannot_be_read_is_an_error { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    for request in ["prices", "usages", "skus", "subscription"] {
      fake_azure.know({...fake_azure.memory()?, faults: [fake_azure.Fault(request:, after: 0, how: "dead")]})
      assert offers(WANT) is Err(_)
    }
  }
}
