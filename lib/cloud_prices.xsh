##! What the resources of a declaration cost at Google's list prices, and whether that is within a limit. Amounts are whole billionths of a
##! dollar. Nothing is guessed: what has no price here is refused.

use cloud

## What one of something, or one GB of it, costs for an hour, in billionths of a US dollar, with the day and the page it was read. What ends in " Spot"
## can change every day, up to the price of the same without that word.
export type Price = {what: Str, region: Str, nanos: Int, read: Str, page: Str}

## List prices for what the engine can make, without discounts. The pages show other regions too; only those that something is declared in are here.
export const PRICES: List[Price] = [
  {what: "e2-micro", region: "us-west1", nanos: 8376428, read: "2026-12-20", page: "https://cloud.google.com/products/compute/pricing/general-purpose"},
  # The drill makes one for some minutes.
  {what: "e2-small", region: "us-west1", nanos: 16752855, read: "2026-12-20", page: "https://cloud.google.com/products/compute/pricing/general-purpose"},
  {what: "e2-standard-2", region: "us-west1", nanos: 67011420, read: "2026-12-23", page: "https://cloud.google.com/products/compute/pricing/general-purpose"},
  # Google shows prices for whole machines and for each vCPU and GB; these are for the machine.
  {what: "n4a-standard-8", region: "us-west1", nanos: 308000000, read: "2026-12-26", page: "https://cloud.google.com/products/compute/pricing/general-purpose"},
  {what: "n4a-standard-8 Spot", region: "us-west1", nanos: 110448000, read: "2026-12-26", page: "https://cloud.google.com/spot-vms/pricing"},
  {what: "hyperdisk-balanced", region: "us-west1", nanos: 109589, read: "2026-12-26", page: "https://cloud.google.com/compute/disks-image-pricing"},
  # For each beyond the 3,000 IOPS and 140 MBps that every volume has.
  {what: "hyperdisk-balanced IOPS", region: "us-west1", nanos: 6849, read: "2026-12-26", page: "https://cloud.google.com/compute/disks-image-pricing"},
  {what: "hyperdisk-balanced MBps", region: "us-west1", nanos: 54795, read: "2026-12-26", page: "https://cloud.google.com/compute/disks-image-pricing"},
  {what: "pd-standard", region: "us-west1", nanos: 54795, read: "2026-12-20", page: "https://cloud.google.com/compute/disks-image-pricing"},
  {what: "pd-balanced", region: "us-west1", nanos: 136986, read: "2026-12-20", page: "https://cloud.google.com/compute/disks-image-pricing"},
  {what: "image storage", region: "us-west1", nanos: 68493, read: "2026-12-20", page: "https://cloud.google.com/compute/disks-image-pricing"},
  {what: "Cloud Storage", region: "us-west1", nanos: 27397, read: "2026-12-20", page: "https://cloud.google.com/storage/pricing"},
  # One that an instance uses. One that is reserved and unused costs more, but the engine cannot reserve any.
  {what: "external IPv4 address", region: "us-west1", nanos: 5000000, read: "2026-12-20", page: "https://cloud.google.com/vpc/network-pricing"},
]

## What is said beside an estimate, because it depends on more than a declaration.
export type Note = {text: Str, read: Str, page: Str}
## What an estimate leaves out.
export const NOTES: List[Note] = [
  {
    text: "free each month for all projects of a billing account together, and not subtracted: one e2-micro, 30 GB pd-standard and 5 GB Cloud Storage", read: "2026-12-20",
    page: "https://docs.cloud.google.com/free/docs/free-cloud-features",
  },
  {
    text: "not counted: traffic to the internet, of which 1 GB each month is free and more costs $0.12 a GB within North America, and more than that to some places", read: "2026-12-20",
    page: "https://cloud.google.com/vpc/network-pricing",
  },
]

## The longest month. An estimate for a month is for this many hours.
export const MONTH = 744
const DOLLAR = 1000000000
const CENT = 10000000

## One thing that costs something, for an hour. `amount` is how many or how many GB of `what` it is. `most` is what it can cost if its price changes, which
## only that of a Spot instance does from day to day. `read` is the day on which the price was read.
export type Line = {name: Str, cost: Str, nanos: Int, what: Str, amount: Int, most: Int, spot: Bool, read: Str}
## What everything declared costs for an hour, and what has no price.
export type Estimate = {lines: List[Line], unknown: List[Str]}

const SPOT = " Spot"

# What one charge costs for an hour, or null if there is no price for it, or more than one.
pure priced(prices: List[Price], name: Str, charge: cloud.Charge) -> Line? {
  let spot = charge.what.ends_with(SPOT)
  let highest = if spot { charge.what.replace(SPOT, with: "") } else { charge.what }
  let found = [price for what in [charge.what, highest] for price in prices if price.what == what and price.region == charge.region]
  if found.len() != 2 or found[0].what != charge.what or found[1].what != highest or charge.amount <= 0 { return null }
  Line(name:, cost: charge.cost, nanos: found[0].nanos * charge.amount, what: charge.what, amount: charge.amount, most: found[1].nanos * charge.amount, spot:, read: found[0].read)
}

# The archives in a bucket until Cloud Storage deletes them: as large as `upload` may make one, or as all that images are made from, if that is more.
pure stored(wanted: cloud.Declaration, upload: cloud.Upload) -> cloud.Charge {
  var sizes: Map[Int] = {}
  for item in wanted.resources {
    let archive = item.archive
    if archive != null { sizes[cloud.text(cloud.object(item.fields.get("rawDisk") ?? null).get("source") ?? null)] = cloud.gigabytes(archive.bytes) }
  }
  var amount = 0
  for {key: source, value: part} in sizes { if f"/{upload.bucket}/" in source { amount += part } }
  for cost in upload.costs {
    let words = cost.split(" ")
    if words[1..].join(" ") == f"GB Cloud Storage in {upload.location}" {
      let most = words[0].parse_int() ?? 0
      if most > amount { amount = most }
    }
  }
  cloud.Charge(cost: "archives in Cloud Storage", what: "Cloud Storage", amount:, region: upload.location.lower())
}

## What everything in a declaration costs, whether it exists already or not, and every disk that a plan keeps although it is no longer declared.
export pure estimate(schema: Map[Any], wanted: cloud.Declaration, later: List[cloud.Later] = [], prices: List[Price] = PRICES) -> Estimate {
  var lines: List[Line] = []
  var unknown: List[Str] = []
  for item in wanted.resources + [kept.disk for kept in later] {
    let name = f"{item.kind} {item.name}"
    let due = match cloud.charges(schema, wanted.project, item) {
      Ok(found) => found
      Err(failure) => {
        unknown += [f"{name}: {failure.message}"]
        continue
      }
    }
    unknown += [f"{name}: {problem}" for problem in due.problems]
    for charge in due.found {
      let line = priced(prices, name, charge)
      if line == null { unknown += [unpriced(name, charge)] } else { lines += [line] }
    }
  }
  let upload = wanted.upload
  if upload != null {
    let charge = stored(wanted, upload)
    let line = priced(prices, "upload", charge)
    let missing = if charge.amount == 0 { f"; add costs = [\"N GB Cloud Storage in {upload.location}\"] under [upload], with the size of the archive in whole GB" } else { "" }
    if line == null { unknown += [unpriced("upload", charge) + missing] } else { lines += [line] }
  }
  Estimate(lines:, unknown:)
}

pure unpriced(name: Str, charge: cloud.Charge) -> Str {
  if charge.amount == 0 { return f"{name}: how much {charge.what} there will be is not declared, so its cost is not known" }
  f"{name}: the price of {charge.what} in {charge.region} is not known here, or there is more than one; see lib/cloud_prices.xsh"
}

## What an estimate comes to for some hours, in billionths of a dollar.
export pure total(found: Estimate, hours: Int) -> Int {
  var nanos = 0
  for line in found.lines { nanos += line.nanos * hours }
  nanos
}

## An amount in dollars and cents, rounded up.
export pure dollars(nanos: Int) -> Str {
  let cents = (nanos + CENT - 1) / CENT
  let rest = cents % 100
  "$" + f"{cents / 100}.{if rest < 10 { "0" } else { "" }}{rest}"
}

## A limit from what was typed: an amount such as 0.50, and whole hours.
export pure limit(amount: Str, hours: Str) -> Result[cloud.Limit, cloud.CloudError] {
  if !rx"^[0-9]{1,6}([.][0-9]{2})?$".matches(amount) { return Err(cloud.CloudError.Invalid(f"not an amount in dollars, such as 5 or 0.50: {amount}")) }
  if !rx"^[1-9][0-9]{0,4}$".matches(hours) { return Err(cloud.CloudError.Invalid(f"not a number of hours, such as 24: {hours}")) }
  let parts = amount.split(".")
  let cents = if parts.len() == 2 { parts[1].parse_int() ?? 0 } else { 0 }
  Ok(cloud.Limit(nanos: (parts[0].parse_int() ?? 0) * DOLLAR + cents * CENT, hours: hours.parse_int() ?? 0))
}

## An estimate as text. Refused if something has no price, or if it is above the limit.
export pure checked(found: Estimate, most: cloud.Limit?) -> Result[Str, cloud.CloudError] {
  if !found.unknown.is_empty() { return Err(cloud.CloudError.Refused(found.unknown.join("\n"))) }
  if found.lines.is_empty() { return Ok("nothing declared costs anything by itself") }
  let monthly = [f"all that is declared costs at most {dollars(total(found, MONTH))} for each month of {MONTH} hours, at list prices"]
    + [f"  {dollars(line.nanos * MONTH)} {line.name}: {line.cost}" for line in found.lines]
  let notes = [f"  {note.text} ({note.page}, {note.read})" for note in NOTES]
  if most == null { return Ok((monthly + notes).join("\n")) }
  let due = total(found, most.hours)
  let trial = f"that is {dollars(due)} for {most.hours} hours, and the limit is {dollars(most.nanos)}"
  if due > most.nanos { Err(cloud.CloudError.Refused((monthly + [trial]).join("\n"))) } else { Ok((monthly + notes + [trial]).join("\n")) }
}
