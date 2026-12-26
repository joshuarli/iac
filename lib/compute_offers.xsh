##! Which machine to take: what is wanted, what each offer lacks, and in which order the others are tried.
##!
##! The order follows from the facts alone, so the same facts always give the same one. Nothing is relaxed here: a Spot instance never becomes
##! one that is not, and a machine of one's own never becomes a shared one.

use cloud
use cloud_budget
use cloud_prices
use compute

## What somebody asked for. `provider` is empty for any. `most_vcpus` is the most vCPUs that it may have, `seconds` how long it is to last, `most` what
## all of that may cost, and `ipv4` why it needs an address that costs money, or empty. `idle` is after how many seconds without work it ends.
export type Wish = {provider: Str, want: compute.Want, most_vcpus: Int, seconds: Int, most: Int, campaign: Str, ipv4: Str, idle: Int?}

## An offer, what it can cost at most for as long as it is wanted, and why it is not taken. It is tried if there is no such reason.
export type Choice = {offer: compute.Offer, cost: Int, problems: List[Str]}

const HOUR = 3600
const DAY = 86400
## How long after its end a machine is still paid for. The provider's own schedule can be a minute late, and ending a machine takes a few more.
export const GRACE = 900

## What an offer costs for an hour with its disk and address, at the most.
export pure hourly(offer: compute.Offer) -> Int {
  offer.most_hourly + offer.other_hourly
}

## The most that a machine costs for some seconds, until it is certainly gone.
export pure most_for(rate: Int, seconds: Int) -> Int {
  cloud_budget.cost(rate, 0, seconds + GRACE, 0, seconds + GRACE)
}

## How many physical cores an offer has. Where the provider does not say, two vCPUs are taken for one, as on most processors.
export pure cores(offer: compute.Offer) -> Int {
  offer.cores ?? (offer.vcpus + 1) / 2
}

## The price of a core for an hour.
export pure per_core(offer: compute.Offer) -> Int {
  offer.machine_hourly / (if cores(offer) > 0 { cores(offer) } else { 1 })
}

## Where an offer's image is found: machines start from one of their own architecture.
export pure image_key(offer: compute.Offer) -> Str {
  f"{offer.provider} {offer.arch}"
}

# Everything about an offer that is not as wanted.
pure lacks(wish: Wish, days: cloud_budget.Days, images: Map[Str], offer: compute.Offer, now: Int) -> List[Str] {
  let want = wish.want
  let old = (now - offer.read) / DAY
  let allowed = if offer.spot { days.spot } else { days.price }
  let cost = hourly(offer) |> most_for(_, wish.seconds)
  let problems: List[Str] = collect {
    yield f"it is not at {wish.provider}" when wish.provider not in ["", offer.provider]
    yield f"its processor is not {want.arch}" when offer.arch != want.arch
    if offer.vcpus < want.vcpus or offer.vcpus > wish.most_vcpus { yield f"it has {offer.vcpus} vCPUs" }
    yield f"it has {offer.memory_mib} MiB of memory" when offer.memory_mib < want.memory_mib
    if offer.spot != want.spot { yield if offer.spot { "it is a Spot instance" } else { "it is not a Spot instance" } }
    yield "it shares its processor with others" when offer.shared and ! want.shared
    if ! want.regions.is_empty() and offer.region not in want.regions { yield f"it is in {offer.region}" }
    if ! want.machines.is_empty() and offer.machine not in want.machines { yield "it is another type" }
    if offer.machine_hourly <= 0 or offer.most_hourly < offer.machine_hourly { yield "it has no known price" }
    if old > allowed or offer.read > now + HOUR { yield f"its price was read {cloud_budget.age(offer.read, now)}" }
    if want.most_hourly > 0 and hourly(offer) > want.most_hourly {
      yield f"it can cost {cloud_prices.dollars(hourly(offer))} an hour"
    }

    if image_key(offer) not in images { yield "it has no image to start from; see inventory/cloud/compute.toml" }
    yield f"it can cost {cloud_prices.dollars(cost)} in all" when cost > wish.most
  }
  # A provider finds some of these by itself.
  offer.rejected + [problem for problem in problems if problem not in offer.rejected]
}

pure digits(value: Int) -> Str {
  let text = f"{value}"
  "00000000000000000000".byte_slice(text.byte_len()) + text
}

# What is one's own comes first, then what costs least for a core, and then the name.
pure rank(choice: Choice) -> Str {
  let offer = choice.offer
  [if choice.problems.is_empty() { "0" } else { "1" }, if offer.shared { "1" } else { "0" }, digits(per_core(offer)), offer.machine, offer.provider, offer.region, offer.zone].join(" ")
}

## Every offer: first those that will be tried, in their order, and then the others with what is wrong with them. `days` says for each provider how
## old a price may be; one without that is not used. `images` has what machines start from, by `image_key`.
export pure ranked(wish: Wish, days: Map[cloud_budget.Days], images: Map[Str], offers: List[compute.Offer], now: Int) -> List[Choice] {
  let found: List[Choice] = collect {
    for offer in offers {
      let problems = if offer.provider in days {
        lacks(wish, days[offer.provider], images, offer, now)
      } else {
        [f"{offer.provider} has no budget"]
      }
      yield Choice(offer:, cost: most_for(hourly(offer), wish.seconds), problems:)
    }
  }
  found |> sort-by(rank)
}

pure amount(text: Str, units: Map[Int]) -> Int? {
  for {key: unit, value: size} in units {
    guard text.ends_with(unit) else { continue }
    let number = text.byte_slice(0, length: text.byte_len() - unit.byte_len())
    return (number.parse_int() ?? 0) * size when rx"^[1-9][0-9]{0,5}$".matches(number)
  }
  null
}

pure misread(name: Str, form: Str, given: Str) -> cloud.CloudError {
  cloud.CloudError.Invalid(f"{name} must be {form}, not {given}")
}

## A time such as 30m, 8h or 2d in seconds.
export pure seconds(name: Str, text: Str) -> Result[Int, cloud.CloudError] {
  let found = amount(text, {m: 60, h: HOUR, d: DAY})
  if found == null { Err(misread(name, "a time such as 30m, 8h or 2d", text)) } else { Ok(found) }
}

## A size such as 64GiB or 1TiB in MiB.
export pure mebibytes(name: Str, text: Str) -> Result[Int, cloud.CloudError] {
  let found = amount(text, {MiB: 1, GiB: 1024, TiB: 1048576})
  if found == null { Err(misread(name, "a size such as 64GiB", text)) } else { Ok(found) }
}

## An amount such as 10USD or 0.50USD in billionths of a dollar.
export pure dollars(name: Str, text: Str) -> Result[Int, cloud.CloudError] {
  let wrong = misread(name, "an amount such as 10USD or 0.50USD", text)
  return Err(wrong) unless text.ends_with("USD")
  match cloud_prices.limit(text.byte_slice(0, length: text.byte_len() - 3), "1") {
    Ok(found) if found.nanos > 0 => Ok(found.nanos)
    else => Err(wrong)
  }
}

## How many vCPUs a machine has at least and at most.
export type Span = {least: Int, most: Int}

## A number of vCPUs, or two such as 16-32. A single one allows less than twice as many, because the next larger machine often costs the same for a
## core, and nobody who asked for 32 wants to pay for 192.
export pure vcpus(name: Str, text: Str) -> Result[Span, cloud.CloudError] {
  let parts = text.split("-")
  for part in parts { guard rx"^[1-9][0-9]{0,3}$".matches(part) else { return Err(misread(name, "a number of vCPUs such as 32, or two such as 16-32", text)) } }
  let least = parts[0].parse_int() ?? 0
  let most = if parts.len() == 1 { 2 * least - 1 } else { parts[-1].parse_int() ?? 0 }
  if parts.len() > 2 or most < least { Err(misread(name, "a number of vCPUs such as 32, or two such as 16-32", text)) } else { Ok(Span(least:, most:)) }
}

## An amount for one hour, exactly enough to compare prices of cores.
export pure fine(nanos: Int) -> Str {
  let part = f"{nanos % 1000000000 / 10000}"
  "$" + f"{nanos / 1000000000}." + "00000".byte_slice(part.byte_len()) + part
}

pure described(choice: Choice, place: Int) -> Str {
  let offer = choice.offer
  let known = offer.cores
  let what = f"{offer.machine} {offer.provider} {offer.zone}: {offer.arch}, {offer.vcpus} vCPUs, {if known == null { "cores unknown" } else { f"{known} cores" }}, {offer.memory_mib / 1024} GiB{if offer.processor == "" { "" } else { f", {offer.processor}" }}; {if offer.spot { "Spot" } else { "on demand" }}, {if offer.shared { "shared" } else { "dedicated" }}; {fine(offer.machine_hourly)} an hour, {fine(per_core(offer))} a core"
  if choice.problems.is_empty() { f"{place}. {what}; at most {cloud_prices.dollars(choice.cost)} in all" } else { f"-  {what}: no: {choice.problems.join(", ")}" }
}

## The offers as text, one on each line.
export pure render(choices: List[Choice]) -> Str {
  let lines = [described(choices[index], index + 1) for index in range(choices.len())]
  let taken = [choice for choice in choices if choice.problems.is_empty()].len()
  [@lines, if taken == 0 { "nothing that is offered will do" } else { f"{taken} of {choices.len()} will do, and are tried in this order: what is dedicated first, then what costs least for a core, then by name" }].join("\n")
}
