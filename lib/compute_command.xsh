##! The commands of boxes that lease machines: what their words mean, and what they print. docs/compute.md describes them.
##!
##! tools/compute.xsh gives them the real providers and this computer, and the tests pretended ones.

use cloud
use cloud_budget
use cloud_prices
use compute
use compute_costs
use compute_hosts
use compute_life
use compute_offers
use stamp

## A command that boxes/lib/options.xsh has understood: its name, its operands, and its flags with their values.
export type Called = {name: Str, operands: List[Str], flags: Map[Str]}

## What the commands work with. `images` has what machines start from, by `compute_offers.image_key`, and `ssh_keys` who may sign in to them.
export type Setup = {at: compute_life.Place, world: compute_life.World, providers: List[compute.Provider], images: Map[Str], ssh_keys: List[Str]}

const HOUR = 3600
# A worker accepts no end that is further ahead.
const LONGEST = 604800
const CAMPAIGN = rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"
const ARCHITECTURES: Map[Str] = {amd64: "x86_64", x86_64: "x86_64", arm64: "aarch64", aarch64: "aarch64"}
# There is no room in a budget, or nothing is to be had now; the same as boxes says when a host has no memory for a container.
const NO_ROOM = 75
const MISUSE = 2

pure wrong(message: Str) -> cloud.CloudError {
  cloud.CloudError.Invalid(message)
}

pure lasting(flags: Map[Str], name: Str) -> Result[Int, cloud.CloudError] {
  let seconds = compute_offers.seconds(name, flags.get(name) ?? "")?
  if seconds > LONGEST { Err(wrong(f"{name} may be at most 7d")) } else { Ok(seconds) }
}

pure listed(flags: Map[Str], name: Str) -> List[Str] {
  if name in flags { flags[name].split(",") } else { [] }
}

## What the flags of `offers` and `acquire` ask for.
export pure wish_of(flags: Map[Str]) -> Result[compute_offers.Wish, cloud.CloudError] {
  let spot = "--spot" in flags
  if spot == "--on-demand" in flags { return Err(wrong("say either --spot, which is cheaper and can be taken back, or --on-demand; one never becomes the other")) }
  let arch = flags.get("--arch") ?? ""
  if arch not in ARCHITECTURES { return Err(wrong(f"--arch must be amd64 or arm64, not {arch}")) }
  let cpus = compute_offers.vcpus("--cpus", flags.get("--cpus") ?? "")?
  let memory_mib = compute_offers.mebibytes("--ram", flags.get("--ram") ?? "1GiB")?
  let disk = compute_offers.mebibytes("--disk", flags.get("--disk") ?? "100GiB")?
  let seconds = lasting(flags, "--ttl")?
  let most = compute_offers.dollars("--max-cost", flags.get("--max-cost") ?? "")?
  let idle = if "--idle" in flags { lasting(flags, "--idle")? } else { null }
  let campaign = flags.get("--campaign") ?? ""
  if campaign != "" and !CAMPAIGN.matches(campaign) { return Err(wrong(f"--campaign must be a name of letters, digits, dots, underscores and hyphens, not {campaign}")) }
  let ipv4 = flags.get("--ipv4") ?? ""
  let want = compute.Want(
    arch: ARCHITECTURES[arch], vcpus: cpus.least, memory_mib:, disk_gib: (disk + 1023) / 1024, spot:, shared: "--shared" in flags, regions: listed(flags, "--region"), machines: listed(flags, "--machine"),
    most_hourly: most * HOUR / (seconds + compute_offers.GRACE), ipv4: ipv4 != "",
  )
  Ok(compute_offers.Wish(want:, most_vcpus: cpus.most, seconds:, most:, campaign:, ipv4:, idle:))
}

proc chosen(setup: Setup, flags: Map[Str]) -> Result[List[compute.Provider], Error] {
  let name = flags.get("--provider") ?? ""
  let found = [provider for provider in setup.providers if name in ["", provider.name]]
  if setup.providers.is_empty() { return Err(compute_life.LifeError.Refused("no provider is set up here")) }
  if found.is_empty() { Err(wrong(f"there is no provider {name}; see: boxes providers")) } else { Ok(found) }
}

# What every provider offers, best first. One that cannot be asked is left out if another one can.
proc choices(setup: Setup, wish: compute_offers.Wish, flags: Map[Str]) -> Result[List[compute_offers.Choice], Error] {
  let days = {[policy.provider]: policy.days for policy in setup.at.rules.policies}
  var offers: List[compute.Offer] = []
  let asked = chosen(setup, flags)?
  let failures: List[Str] = collect {
    for provider in asked {
      match provider.offers(wish.want) {
        Ok(found) => { offers += found }
        Err(failure) => { yield f"{provider.name}: {failure.message}" }
      }
    }
  }
  if failures.len() == asked.len() { return Err(compute_life.LifeError.Refused(failures.join("\n"))) }
  for problem in failures { eprint f"boxes: {problem}" }
  Ok(compute_offers.ranked(wish, days, setup.images, offers, setup.world.now()?))
}

# What is known of the credit where only a person can say it, so that nobody takes it for the provider's own word.
proc by_hand(setup: Setup, flags: Map[Str]) -> Result[List[Str], Error] {
  let names = [provider.name for provider in chosen(setup, flags)?]
  let ledger = cloud_budget.load(setup.at.ledger)?
  let now = setup.world.now()?
  Ok([
    f"{policy.provider}: {cloud_budget.credited(cloud_budget.costs(policy, ledger, cloud_budget.month_of(now), now).credit, now)}"
    for policy in setup.at.rules.policies
    if policy.by_hand and policy.provider in names
  ])
}

proc show(as_json: Bool, value: Any, text: Str) {
  print (if as_json { json.encode(value, pretty: true)? } else { text })
}

proc acquire(setup: Setup, wish: compute_offers.Wish, flags: Map[Str]) {
  let found = choices(setup, wish, flags)?
  let offers = [choice.offer for choice in found if choice.problems.is_empty()]
  if offers.is_empty() { return Err(compute_life.LifeError.NoRoom(compute_offers.render(found))) }
  let provider = [provider for provider in setup.providers if provider.name == offers[0].provider][0]
  let name = compute_life.acquire(setup.at, setup.world, provider, wish, offers, setup.images, setup.ssh_keys)?
  let host = [host for host in compute_hosts.hosts_of(cloud_budget.load(setup.at.ledger)?) if host.name == name][0]
  if "--json" not in flags { eprint (compute_hosts.render([host], setup.world.now()?)) }
  show("--json" in flags, host, name)
}

type Known = {name: Str, may_be_used: Bool, doubts: List[Str], images: List[Str], credit: cloud_budget.Credit?, committed: Int, planned: Int}

proc providers(setup: Setup) -> Result[List[Known], Error] {
  let ledger = cloud_budget.load(setup.at.ledger)?
  let now = setup.world.now()?
  let found: List[Known] = collect {
    for provider in setup.providers {
      let images = [key for key in setup.images.keys() if key.starts_with(f"{provider.name} ")]
      for policy in setup.at.rules.policies {
        guard policy.provider == provider.name else { continue }
        let costs = cloud_budget.costs(policy, ledger, cloud_budget.month_of(now), now)
        let doubts = costs.doubts + (if images.is_empty() { ["inventory/cloud/compute.toml names no image for it"] } else { [] })
        yield Known(
          name: provider.name,
          may_be_used: doubts.is_empty(),
          doubts:,
          images:,
          credit: costs.credit,
          committed: costs.committed,
          planned: costs.planned,
        )
      }
    }
  }
  Ok(found)
}

pure provider_text(found: Known, now: Int) -> Str {
  [f"{found.name}: at most {cloud_prices.dollars(found.committed)} of the {cloud_prices.dollars(found.planned)} that may be planned this month are committed", cloud_budget.credited(found.credit, now), @if found.images.is_empty() { [] } else { [f"images:    {found.images.join(", ")}"] }, @[f"nothing may be made now: {doubt}" for doubt in found.doubts]].join("\n")
}

# Returns whether nothing went wrong. What goes wrong at one provider keeps nobody from the others.
proc gc(setup: Setup, dry: Bool, as_json: Bool) -> Result[Bool, Error] {
  let all: List[compute_life.Swept] = collect {
    for provider in setup.providers {
      match compute_life.sweep(setup.at, setup.world, provider, dry:) {
        Ok(found) => yield found
        Err(failure) => yield compute_life.Swept(provider: provider.name, notes: [], problems: [failure.message])
      }

      if ! dry {
        if let Err(failure) = compute_life.refresh_credit(setup.at, provider) {
          yield compute_life.Swept(
            provider: provider.name,
            notes: [],
            problems: [f"the credit could not be read: {failure.message}"],
          )
        }
      }
    }
  }
  if as_json { print (json.encode(all, pretty: true)?) } else {
    for swept in all { for note in swept.notes { print f"{swept.provider}: {note}" } }
    for swept in all { for problem in swept.problems { eprint f"boxes: {swept.provider}: {problem}" } }
  }
  Ok(true not in [!swept.problems.is_empty() for swept in all])
}

proc credits(setup: Setup, flags: Map[Str]) {
  for provider in chosen(setup, flags)? { compute_life.refresh_credit(setup.at, provider) }
  let found = providers(setup)?
  let now = setup.world.now()?
  show("--json" in flags, found, [provider_text(item, now) for item in found].join("\n\n"))
}

proc record_credit(setup: Setup, flags: Map[Str]) {
  let provider = chosen(setup, flags)?[0].name
  let nanos = compute_offers.dollars("--amount", flags["--amount"])?
  let day = stamp.parse(f"{flags["--expires"]}T00:00:00Z")
  if day == null { return Err(wrong(f"--expires must be a day such as 2027-01-31, not {flags["--expires"]}")) }
  let credit = cloud_budget.Credit(provider:, plan: null, who: flags["--who"], recorded: setup.world.now()?, nanos:, expires: day, source: flags["--source"])
  cloud_budget.record_credit(setup.at.ledger, credit)
  print (cloud_budget.credited(credit, credit.recorded))
}

proc release(setup: Setup, name: Str, drain: Int) -> Result[Unit, Error] {
  if compute_life.release(setup.at, setup.world, setup.providers, name, drain) { print f"{name} is gone" } else {
    return Err(compute_life.LifeError.Unsure(f"{name} is to end, but is not known to be gone yet; boxes gc goes on with it"))
  }
}

proc perform(setup: Setup, called: Called, wish: compute_offers.Wish?) -> Result[Bool, Error] {
  let flags = called.flags
  let as_json = "--json" in flags
  let now = setup.world.now()?
  match called.name {
    "providers" => {
      let found = providers(setup)?
      show(as_json, found, [provider_text(item, now) for item in found].join("\n\n"))
    }
    "offers" => if wish != null {
      let found = choices(setup, wish, flags)?
      let notes = by_hand(setup, flags)?
      if as_json { for note in notes { eprint $note } }
      show(as_json, found, [compute_offers.render(found), @notes].join("\n"))
    }
    "acquire" => if wish != null { acquire(setup, wish, flags) }
    "hosts" => {
      let found = compute_hosts.hosts_of(cloud_budget.load(setup.at.ledger)?)
      show(as_json, compute_hosts.Hosts(1, found), compute_hosts.render(found, now))
    }
    "renew" => {
      let ends = compute_life.renew(setup.at, setup.world, setup.providers, called.operands[0], lasting(flags, "--ttl")?, if "--max-cost" in flags { compute_offers.dollars("--max-cost", flags["--max-cost"])? } else { null })?
      print f"{called.operands[0]} ends in {(ends - now) / 60} minutes"
    }
    "release" => { release(setup, called.operands[0], if "--drain" in flags { lasting(flags, "--drain")? } else { 0 }) }
    "gc" => { return gc(setup, "--dry-run" in flags, as_json) }
    "costs" => {
      let month = flags.get("--month") ?? cloud_budget.month_of(now)
      if !cloud_budget.is_month(month) { return Err(wrong(f"--month must be a month such as 2026-12, not {month}")) }
      let found = compute_costs.report(setup.at.rules, cloud_budget.load(setup.at.ledger)?, month, now)
      show(as_json, found, compute_costs.render(found))
    }
    "credits" => { credits(setup, flags) }
    "credits record" => { record_credit(setup, flags) }
    else => { return Err(wrong(f"{called.name} is declared but not implemented")) }
  }
  Ok(true)
}

## Carry a command out, and return its exit status.
export proc run_command(setup: Setup, called: Called) -> Result[Int, Error] {
  var outcome: Result[Bool, Error] = Ok(true)
  if called.name in ["offers", "acquire"] {
    match wish_of(called.flags) {
      Ok(wish) => { outcome = perform(setup, called, wish) }
      Err(failure) => { outcome = Err(failure) }
    }
  } else { outcome = perform(setup, called, null) }
  match outcome {
    Ok(whole) => Ok(if whole { 0 } else { 1 })
    Err(failure) => {
      eprint f"boxes: {failure.message}"
      Ok(if failure is compute_life.LifeError.NoRoom { NO_ROOM } else if failure is cloud.CloudError.Invalid { MISUSE } else { 1 })
    }
  }
}
