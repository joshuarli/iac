use cloud_budget
use compute
use compute_command
use compute_offers
use fake_provider

const NOW = 1766750400
const DOLLAR = 1000000000

pure ranked(wanted: compute_offers.Wish, offers: List[compute.Offer]) -> List[compute_offers.Choice] {
  compute_offers.ranked(wanted, {aws: cloud_budget.Days(price: 2, spot: 1, credit: 1)}, {"aws x86_64": "image"}, offers, NOW)
}

proc wish(more: Map[Str] = {}) -> Result[compute_offers.Wish, Error] {
  let flags: Map[Str] = {"--arch": "amd64", "--cpus": "16", "--ttl": "60m", "--max-cost": "5USD"}
  let market = if "--on-demand" in more { "--on-demand" } else { "--spot" }
  compute_command.wish_of({...flags, ...more, [market]: ""})
}

pure names(choices: List[compute_offers.Choice]) -> List[Str] {
  [choice.offer.machine for choice in choices if choice.problems.is_empty()]
}

test what_is_dedicated_comes_first_and_then_the_price_of_a_core {
  let dear = fake_provider.offer("a-dear", 16, 900, NOW)
  let same = fake_provider.offer("z-cheap", 16, 800, NOW)
  let shared = {...fake_provider.offer("shared", 16, 100, NOW), shared: true}
  # The same price for as many vCPUs, but two of them are one core.
  let half = {...fake_provider.offer("half", 16, 700, NOW), cores: 8}
  let unknown = {...half, machine: "unknown", cores: null}
  let twin = {...same, machine: "b-cheap"}
  let wanted = wish(more: {"--shared": ""})?
  let expected = ["b-cheap", "z-cheap", "a-dear", "half", "unknown", "shared"]
  assert names(ranked(wanted, [shared, unknown, half, dear, same, twin])) == expected and names(ranked(wanted, [twin, same, dear, half, unknown, shared])) == expected
  assert names(ranked(wish()?, [shared])) == []
}

test every_offer_that_is_not_taken_says_why {
  let good = fake_provider.offer("good", 16, 1000, NOW)
  let cases = [
    {offer: good, why: ""},
    {offer: {...good, spot: false}, why: "it is not a Spot instance"},
    {offer: {...good, arch: "aarch64"}, why: "its processor is not x86_64"},
    {offer: {...good, vcpus: 8}, why: "it has 8 vCPUs"},
    {offer: {...good, vcpus: 32}, why: "it has 32 vCPUs"},
    {offer: {...good, read: NOW - 3 * 86400}, why: "its price was read 3 days ago"},
    {offer: {...good, machine_hourly: 0}, why: "it has no known price"},
    {offer: {...good, most_hourly: 5 * DOLLAR}, why: "it can cost $6.25 in all"},
    {offer: {...good, provider: "other"}, why: "other has no budget"},
    {offer: {...good, rejected: ["the quota is used up"]}, why: "the quota is used up"},
  ]
  for one in cases {
    let choice = ranked(wish()?, [one.offer])[0]
    assert if one.why == "" { choice.problems.is_empty() } else { one.why in choice.problems }, f"{one.why}: {choice.problems.join(", ")}"
    assert one.why in compute_offers.render([choice])
  }
  assert "no image" in ranked(wish(more: {"--arch": "arm64"})?, [{...good, arch: "aarch64"}])[0].problems[0]
  # Spot is asked for by name, and so is what is not.
  assert names(ranked(wish(more: {"--on-demand": ""})?, [good, {...good, machine: "steady", spot: false}])) == ["steady"]
}

test words_mean_one_thing_or_are_refused {
  let found = wish(more: {"--ram": "64GiB", "--disk": "200GiB", "--idle": "30m", "--ipv4": "a mirror has no IPv6", "--region": "us-east-2,us-west-2", "--cpus": "16-32"})?
  assert found.seconds == 3600 and found.most == 5 * DOLLAR and found.most_vcpus == 32 and found.idle == 1800
  assert found.want.memory_mib == 65536 and found.want.disk_gib == 200 and found.want.ipv4 and found.want.regions == ["us-east-2", "us-west-2"] and found.want.arch == "x86_64"
  # What the request may allow a Spot instance to cost is what was allowed for all of it.
  assert found.want.most_hourly == 4 * DOLLAR
  let wrongs: List[Map[Str]] = [{"--cpus": "0"}, {"--cpus": "32-16"}, {"--ttl": "60"}, {"--ttl": "8d"}, {"--max-cost": "5"}, {"--max-cost": "0USD"}, {"--ram": "64"}, {"--arch": "riscv"}, {"--campaign": "a b"}]
  for wrong in wrongs { assert wish(more: wrong) is Err(_), json.encode(wrong)? }
  let flags: Map[Str] = {"--arch": "amd64", "--cpus": "16", "--ttl": "60m", "--max-cost": "5USD"}
  assert compute_command.wish_of(flags) is Err(_) and compute_command.wish_of({...flags, "--spot": "", "--on-demand": ""}) is Err(_)
}
