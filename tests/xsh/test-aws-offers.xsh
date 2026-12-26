use aws_api
use aws_offers
use aws_prices
use compute
use tests.support.fake_aws

const WANT = compute.Want(arch: "x86_64", vcpus: 16, memory_mib: 16384, disk_gib: 100, spot: true, shared: false, regions: [], machines: [], most_hourly: 0, ipv4: false)
const DISK = 10958905

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_aws.begin(dir)
  Ok(dir)
}

proc offers(want: compute.Want, access: aws_api.Access = fake_aws.ACCESS) -> Result[List[compute.Offer], Error] {
  let found = aws_offers.offers(fake_aws.world(), access, want)?
  assert fake_aws.memory()?.wrong == []
  Ok(found)
}

pure offer_in(listed: List[compute.Offer], machine: Str, zone: Str) -> Result[compute.Offer, Error] {
  for offer in listed { return Ok(offer) when offer.machine == machine and offer.zone == zone }
  fail f"no offer of {machine} in {zone}"
}

test amounts_are_read_exactly_and_rounded_up { |_|
  let known: Map[Int] = {"0.8621600000": 862160000, "0.05": 50000000, "3": 3000000000, "0.0000000001": 1, "0.1000000001": 100000001, "12.000000000": 12000000000}
  for {key: amount, value} in known { assert aws_prices.nanos(amount) == value }
  for amount in ["", "-1", "1e3", "1.", ".5", "$1", "1,5"] { assert aws_prices.nanos(amount) == null }
  assert aws_prices.hourly(100, 80000000) == DISK and aws_prices.hourly(0, 80000000) == 0
}

test spot_offers_have_what_aws_says_of_them { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    let found = offers(WANT)?
    # Everything with 16 to 32 vCPUs of its own that has the memory, in three zones; ARM and flex instances are something else.
    assert [offer.machine for offer in found if offer.zone == "us-east-2a"] == ["c4.4xlarge", "c6id.4xlarge", "c7i.4xlarge", "c8a.4xlarge", "c8a.8xlarge", "g5.4xlarge"]
    assert offer_in(found, "c8a.4xlarge", "us-east-2b")? == compute.Offer(
      provider: "aws", region: "us-east-2", zone: "us-east-2b", machine: "c8a.4xlarge", arch: "x86_64", vcpus: 16, cores: 16, processor: "AMD 4.5 GHz", shared: false, memory_mib: 32768,
      local_disk_gib: 0, spot: true, machine_hourly: 301200000, most_hourly: 376500000, other_hourly: DISK, read: 1798761600, rejected: [],
    )
    let threads = offer_in(found, "c6id.4xlarge", "us-east-2a")?
    assert threads.cores == 8 and threads.local_disk_gib == 884
    assert offer_in(found, "c4.4xlarge", "us-east-2a")?.rejected == ["it is not on Nitro", "it does not start with UEFI", "AWS names no price for it"]
    assert offer_in(found, "g5.4xlarge", "us-east-2a")?.rejected == ["the quota L-34B43A08 does not cover the family G"]
    assert offer_in(found, "c8a.8xlarge", "us-east-2a")?.rejected == ["AWS names no price for it"]
  }
}

test on_demand_offers_have_the_price_without_software { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    let found = offers({...WANT, spot: false, ipv4: true})?
    let offer = offer_in(found, "c8a.4xlarge", "us-east-2a")?
    assert offer.machine_hourly == 862160000 and offer.most_hourly == 862160000 and offer.other_hourly == DISK + 5000000 and offer.rejected == [] and !offer.spot
    assert offer_in(found, "c8a.8xlarge", "us-east-2a")?.rejected == ["the quota L-1216C47A leaves 16 of 16 vCPUs"]
  }
}

test a_named_machine_is_listed_with_every_reason_against_it { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    let found = offers({...WANT, machines: ["t3.xlarge", "c7i-flex.4xlarge", "c8g.4xlarge", "c9z.huge"], spot: false})?
    assert offer_in(found, "t3.xlarge", "us-east-2a")?.rejected == ["it has 4 vCPUs", "it shares its processor with others"]
    assert offer_in(found, "c7i-flex.4xlarge", "us-east-2a")?.rejected == ["it shares its processor with others"] and offer_in(found, "c7i-flex.4xlarge", "us-east-2a")?.shared
    assert offer_in(found, "c8g.4xlarge", "us-east-2a")?.rejected == ["its processor is not x86_64"] and found.len() == 9
    let arm = offers({...WANT, arch: "aarch64"})?
    assert [offer.machine for offer in arm if offer.rejected.is_empty()] == ["c8g.4xlarge", "c8g.4xlarge", "c8g.4xlarge"] and arm[0].arch == "aarch64"
    if let Ok(_) = offers({...WANT, arch: "riscv64"}) { fail "AWS has no such processor" }
  }
}

test the_limit_of_a_wish_becomes_the_highest_price { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    let tight = offer_in(offers({...WANT, most_hourly: 320000000})?, "c8a.4xlarge", "us-east-2a")?
    assert tight.rejected == [] and tight.most_hourly == 309041000 and tight.most_hourly + tight.other_hourly <= 320000000
    assert offer_in(offers({...WANT, most_hourly: 312000000})?, "c8a.4xlarge", "us-east-2a")?.rejected == ["it can cost more than is allowed"]
    assert offer_in(offers({...WANT, spot: false, most_hourly: 800000000})?, "c8a.4xlarge", "us-east-2a")?.rejected == ["it can cost more than is allowed"]
  }
}

test zones_quotas_and_the_plan_can_be_against_it { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    fake_aws.know({...fake_aws.memory()?, unsold: ["c8a.4xlarge us-east-2c"]})
    let found = offers(WANT)?
    assert "it is not sold in us-east-2c" in offer_in(found, "c8a.4xlarge", "us-east-2c")?.rejected and offer_in(found, "c8a.4xlarge", "us-east-2a")?.rejected == []
    # Every instance of the account counts, whosever it is, and each market by itself.
    let shown: Map[Any] = {instanceId: "i-1", instanceState: {name: "running"}, instanceType: "m7a.xlarge", instanceLifecycle: "spot", cpuOptions: {coreCount: "10", threadsPerCore: "2"}, tagSet: []}
    fake_aws.know({...fake_aws.memory()?, made: {"i-1": fake_aws.Made(kind: "instance", at: 0, shown:)}})
    assert offer_in(offers(WANT)?, "c8a.4xlarge", "us-east-2a")?.rejected == ["the quota L-34B43A08 leaves 12 of 32 vCPUs"]
    assert offer_in(offers({...WANT, spot: false})?, "c8a.4xlarge", "us-east-2a")?.rejected == []
    fake_aws.know({...fake_aws.memory()?, made: {}, plan: {accountPlanType: "FREE", accountPlanStatus: "EXPIRED"}})
    assert "the account's plan is free, expired" in offer_in(offers(WANT)?, "c8a.4xlarge", "us-east-2a")?.rejected
  }
}

test the_free_plan_offers_only_types_of_the_free_tier { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    fake_aws.know({...fake_aws.memory()?, plan: fake_aws.free_plan()})
    let found = offers({...WANT, vcpus: 2, memory_mib: 4096, spot: false, shared: true, machines: ["c7i-flex.large", "c8a.4xlarge"]})?
    assert offer_in(found, "c8a.4xlarge", "us-east-2a")?.rejected == ["the free plan does not start it; see docs/aws.md"]
    let small = offer_in(found, "c7i-flex.large", "us-east-2a")?.rejected
    assert "the free plan does not start it; see docs/aws.md" not in small
  }
}

test spot_is_not_offered_where_the_account_may_not_start_it { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    let small = aws_api.Access(fake_aws.SHORT, fake_aws.ACCOUNT, ["us-east-2"], false)
    for offer in offers(WANT, small)? { assert "this account may not start Spot instances; see docs/aws.md" in offer.rejected and offer.spot }
    assert offer_in(offers({...WANT, spot: false}, small)?, "c8a.4xlarge", "us-east-2a")?.rejected == []
  }
}

test only_regions_that_are_used_are_asked { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    assert offers({...WANT, regions: ["us-west-2"]})? == [] and fake_aws.memory()?.asked == []
    assert !offers({...WANT, regions: ["us-west-2", "us-east-2"]})?.is_empty()
    let elsewhere = aws_api.Access(fake_aws.SHORT, fake_aws.ACCOUNT, ["us-west-2"], true)
    if let Err(failure) = offers(WANT, elsewhere) { assert "service control policy" in failure.message } else { fail "a forbidden region answered" }
  }
}

test credit_is_what_aws_says { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir}) {
    let place = aws_api.Place(world: fake_aws.world(), access: fake_aws.ACCESS, region: "us-east-2")
    fake_aws.know({...fake_aws.memory()?, plan: fake_aws.free_plan()})
    assert aws_offers.credit(place)? == compute.Credit(provider: "aws", plan: "free", nanos: 99500000000, expires: 1813968000, read: 1798761600)
    fake_aws.know({...fake_aws.memory()?, plan: {accountPlanType: "PAID", accountPlanStatus: "ACTIVE"}})
    let paid = aws_offers.credit(place)?
    assert paid.plan == "paid" and paid.nanos == 0 and paid.expires == null
  }
}
