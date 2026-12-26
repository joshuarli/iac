##! The life of a leased machine, as decisions without effects.
##!
##! A lease is reserved before anything is asked for, and says what is asked for before it is asked. So whatever is killed or lost, the ledger
##! names every machine that can exist. What the provider then says decides how it goes on: nothing here takes a machine for gone because it
##! should be. lib/compute_life.xsh carries these decisions out, and tests/models/test-compute-lease-model.xsh goes through every order of them.

use cloud_budget
use compute
use compute_offers

## Why something cannot follow in the life of a lease. That the budget does not allow it is an error of lib/cloud.xsh instead.
export error LeaseError = Refused(message: Str)

## A machine's node in the tailnet.
export type Node = {id: Str, name: Str, address: Str, created: Int, online: Bool}

## What was seen of a provider and the tailnet, beginning at `at`. `nodes` is null if the tailnet could not be read. `doors` has the machines that
## can be reached since, and `idle` for how many seconds a machine has had no work, both by lease.
export type View = {at: Int, provider: Str, machines: List[compute.Machine], leftovers: List[compute.Leftover], nodes: List[Node]?, doors: Map[cloud_budget.Door], idle: Map[Int]}

## A machine that its provider is to end at another time.
export type Longer = {machine: compute.Machine, ends: Int}
## A request that follows from a view.
export enum Deed { End(compute.Machine), Remove(compute.Leftover), Prolong(Longer) }

## What follows from a view: the ledger to write down first, then the requests, and what somebody should know.
export type Review = {ledger: cloud_budget.Ledger, deeds: List[Deed], notes: List[Str]}

## A reservation, and the offers that it covers, in their order.
export type Reservation = {ledger: cloud_budget.Ledger, offers: List[compute.Offer]}

# How long a request can be on its way, and a provider can take to show what it made; as in lib/cloud.xsh.
const ARRIVED = 1200
# How long a machine has to join the tailnet, counted from the request. Its key works for ten minutes.
const JOIN = 900
# After this long without work a machine is worth a word.
const BORED = 1800
# Tailscale removes an ephemeral node 30 to 60 minutes after it was last seen: https://tailscale.com/docs/features/ephemeral-nodes
const FORGOTTEN = 7200
## What a leased machine is called.
export const NAME = rx"^w-[0-9a-hjkmnp-tv-z]{6}$"
const WORKER = "worker"

pure refused(message: Str) -> LeaseError {
  .Refused(message)
}

## The lease of a machine that is not known to be gone.
export type Held = {lease: cloud_budget.Lease, worker: cloud_budget.Worker}

## All of those.
export pure open(ledger: cloud_budget.Ledger) -> List[Held] {
  let found: List[Held] = collect {
    for lease in ledger.leases {
      let worker = lease.worker
      yield Held(lease:, worker:) when worker != null and lease.released == null
    }
  }
  found
}

## One of them by its name.
export pure find(ledger: cloud_budget.Ledger, name: Str) -> Result[Held, Error] {
  let found = [held for held in open(ledger) if held.lease.name == name]
  if found.is_empty() { Err(refused(f"there is no leased machine {name}")) } else { Ok(found[0]) }
}

pure replaced(ledger: cloud_budget.Ledger, lease: cloud_budget.Lease) -> cloud_budget.Ledger {
  {...ledger, leases: [if other.worker != null and other.name == lease.name { lease } else { other } for other in ledger.leases]}
}

pure joined(held: Held) -> cloud_budget.Lease {
  {...held.lease, worker: held.worker}
}

pure released(lease: cloud_budget.Lease, now: Int) -> cloud_budget.Lease {
  {...lease, released: if now > lease.since { now } else { lease.since }}
}

pure ending(lease: cloud_budget.Lease, worker: cloud_budget.Worker, why: Str) -> cloud_budget.Lease {
  {...lease, worker: {...worker, life: cloud_budget.Ending, why: why}}
}

pure lease_for(name: Str, wish: compute_offers.Wish, offer: compute.Offer, now: Int) -> cloud_budget.Lease {
  let ends = now + wish.seconds
  let worker = cloud_budget.Worker(life: cloud_budget.Reserved, offer:, asked: 0, unsure: false, machine: "", ends:, limit: wish.most, idle: wish.idle, drain: null, door: null, why: "")
  cloud_budget.Lease(
    provider: offer.provider, campaign: wish.campaign, worker:, directory: "", project: "", kind: WORKER, location: offer.region, name:, machine: offer.machine, architecture: offer.arch,
    list: offer.machine_hourly + offer.other_hourly, most: compute_offers.hourly(offer), since: now, until: ends + compute_offers.GRACE, ends: true, released: null,
  )
}

## The ledger with a lease that covers the dearest of the offers that the budget allows, and those offers. All are of the first one's provider,
## because a lease counts for one. If the budget allows none, the error is about the first.
export pure reserved(rules: cloud_budget.Rules, ledger: cloud_budget.Ledger, name: Str, wish: compute_offers.Wish, offers: List[compute.Offer], now: Int) -> Result[Reservation, Error] {
  if !NAME.matches(name) or true in [lease.name == name for lease in ledger.leases] { return Err(refused(f"{name} cannot be the name of a new machine")) }
  return Err(refused("nothing that is offered will do")) when offers.is_empty()
  var after = ledger
  var most = -1
  let allowed: List[compute.Offer] = collect {
    for offer in offers {
      guard offer.provider == offers[0].provider else { continue }
      guard let held = cloud_budget.leased(rules, ledger, lease_for(name, wish, offer, now), now) else { continue }
      yield offer
      if compute_offers.hourly(offer) > most {
        most = compute_offers.hourly(offer)
        after = held
      }
    }
  }
  if allowed.is_empty() { after = cloud_budget.leased(rules, ledger, lease_for(name, wish, offers[0], now), now)? }
  Ok(Reservation(after, allowed))
}

## The ledger before an offer is asked for, or asked for again because an answer was lost. Until it is certain that an offer was turned down, no other
## one can be asked for: both could become a machine.
export pure asked(ledger: cloud_budget.Ledger, name: Str, offer: compute.Offer, now: Int) -> Result[cloud_budget.Ledger, Error] {
  let {lease, worker} = find(ledger, name)?
  let again = worker.life == .Asked
  if worker.life not in [cloud_budget.Reserved, cloud_budget.Asked] or now >= worker.ends { return Err(refused(f"{name} was given up meanwhile: {worker.why}")) }
  if again and worker.offer != offer { return Err(refused(f"{name} may be a {worker.offer.machine} already")) }
  if offer.provider != lease.provider or compute_offers.hourly(offer) > lease.most { return Err(refused(f"{name} was not reserved for a {offer.machine}")) }
  Ok(replaced(ledger, {...lease, location: offer.region, machine: offer.machine, architecture: offer.arch, worker: {...worker, life: cloud_budget.Asked, offer: offer, asked: now, unsure: again}}))
}

## The ledger after the provider has said that there is no machine. If an earlier answer was lost, that request may still arrive, so nothing else is
## asked for, and the lease stays until nothing can be on its way any more.
export pure turned_down(ledger: cloud_budget.Ledger, name: Str) -> Result[cloud_budget.Ledger, Error] {
  let {lease, worker} = find(ledger, name)?
  return Ok(ledger) when worker.life != .Asked
  if worker.unsure { return Ok(replaced(ledger, ending(lease, worker, "it was turned down after an answer was lost"))) }
  Ok(replaced(ledger, {...lease, worker: {...worker, life: cloud_budget.Reserved, asked: 0}}))
}

## The ledger after nothing more will be asked for. A lease for which nothing can be on its way ends at once.
export pure given_up(ledger: cloud_budget.Ledger, name: Str, why: Str, now: Int) -> Result[cloud_budget.Ledger, Error] {
  let {lease, worker} = find(ledger, name)?
  let after = if worker.life == .Ending { lease } else { ending(lease, worker, why) }
  Ok(replaced(ledger, if worker.life == .Reserved { released(after, now) } else { after }))
}

# A machine was found for what was asked for. From then on it counts at its own price instead of the dearest one's.
pure running(held: Held, machine: compute.Machine) -> Held {
  let {lease, worker} = held
  Held(lease: {...lease, most: compute_offers.hourly(worker.offer), list: worker.offer.machine_hourly + worker.offer.other_hourly}, worker: {...worker, life: cloud_budget.Running, machine: machine.id})
}

## The ledger after the provider has answered with a machine.
export pure made(ledger: cloud_budget.Ledger, name: Str, machine: compute.Machine) -> Result[cloud_budget.Ledger, Error] {
  let {lease, worker} = find(ledger, name)?
  Ok(if worker.life == .Asked { replaced(ledger, joined(running(Held(lease:, worker:), machine))) } else { ledger })
}

## The ledger before a machine is ended, at once or when it has done its work, but at the latest at `drain`.
export pure let_go(ledger: cloud_budget.Ledger, name: Str, why: Str, drain: Int?) -> Result[cloud_budget.Ledger, Error] {
  let {lease, worker} = find(ledger, name)?
  return Ok(ledger) when worker.life == .Ending
  if drain == null or worker.life not in [cloud_budget.Joined, cloud_budget.Draining] { return Ok(replaced(ledger, ending(lease, worker, why))) }
  Ok(replaced(ledger, {...lease, worker: {...worker, life: cloud_budget.Draining, drain: drain, why: why}}))
}

## The ledger before a machine is given more time. `limit` is the most that all of the lease may cost, or null for what was said before.
export pure renewed(rules: cloud_budget.Rules, ledger: cloud_budget.Ledger, name: Str, ends: Int, limit: Int?, now: Int) -> Result[cloud_budget.Ledger, Error] {
  let {lease, worker} = find(ledger, name)?
  let most = limit ?? worker.limit
  let over = ends + compute_offers.GRACE
  let cost = cloud_budget.cost(lease.most, lease.since, over, lease.since, over)
  if worker.life not in [cloud_budget.Running, cloud_budget.Joined] { return Err(refused(f"{name} is {worker.life}, so it gets no more time")) }
  return Err(refused(f"{name} has more time than that already")) when ends <= worker.ends
  if cost > most { return Err(refused(f"{name} could then cost {compute_offers.fine(cost)}, and at most {compute_offers.fine(most)} were allowed; allow more with --max-cost")) }
  cloud_budget.leased(rules, ledger, {...lease, until: over, worker: {...worker, ends: ends, limit: most}}, now)
}

type Step = {lease: cloud_budget.Lease, deeds: List[Deed], notes: List[Str]}

# Why a machine is to end, or an empty text.
pure reason(lease: cloud_budget.Lease, worker: cloud_budget.Worker, mine: List[compute.Machine], live: List[compute.Machine], absent: Bool, view: View, now: Int) -> Str {
  let idle = view.idle.get(lease.name) ?? -1
  let {idle: limit, drain, ..} = worker
  if worker.life == .Reserved { return if now - lease.since >= ARRIVED { "nothing was asked for" } else { "" } }
  if live.is_empty() {
    guard absent else { return "" }
    if mine.is_empty() { return if worker.life == .Asked { "it was never made" } else { f"{lease.provider} does not have it any more" } }
    return if mine[0].why == "" { f"{lease.provider} ended it" } else { mine[0].why }
  }
  if live[0].stage in [compute.Ending, compute.Off] { return if live[0].why == "" { f"it is {live[0].stage}" } else { live[0].why } }
  return "its time is over" when now >= worker.ends
  if worker.life == .Running and view.nodes != null and now - worker.asked >= JOIN { return "it did not join the tailnet in time" }
  return worker.why when drain != null and (idle > 0 or now >= drain)
  return f"it had no work for {idle / 60} minutes" when limit != null and idle >= limit
  ""
}

# How a lease goes on after a view. What is not in the view is gone only if nothing that was asked for can still be on its way, or if the provider
# itself lists it as gone.
pure stepped(before: Held, view: View, now: Int) -> Step {
  let name = before.lease.name
  let mine = [machine for machine in view.machines if machine.lease == name]
  let live = [machine for machine in mine if machine.stage != .Gone]
  let left = [leftover for leftover in view.leftovers if leftover.lease == name]
  var {lease, worker} = before
  let absent = live.is_empty() and (!mine.is_empty() or view.at - worker.asked >= ARRIVED)
  var notes = []
  if worker.life == .Asked and !live.is_empty() {
    let found = running(before, live[0])
    lease = found.lease
    worker = found.worker
    notes += [f"{lease.name}: found, although nobody was told that it was made"]
  }
  if worker.life != .Ending {
    let why = reason(lease, worker, mine, live, absent, view, now)
    if why != "" {
      worker = {...worker, life: cloud_budget.Ending, why: why}
      notes += [f"{name}: ends, because {why}"]
    }
  }
  if worker.life == .Ending {
    lease = {...lease, worker: worker}
    if !live.is_empty() { return Step(lease:, deeds: [End(machine) for machine in live], notes:) }
    if !absent { return Step(lease:, deeds: [], notes: [@notes, f"{name}: may still appear, so it goes on counting"]) }
    if !left.is_empty() { return Step(lease:, deeds: [Remove(leftover) for leftover in left], notes:) }
    return Step(lease: released(lease, now), deeds: [], notes: [@notes, f"{name}: gone"])
  }
  if worker.life == .Running and !live.is_empty() {
    if let Ok(door) = view.doors.get(name) {
      worker = {...worker, life: cloud_budget.Joined, door: door}
      notes += [f"{name}: joined the tailnet at {door.address}"]
    }
  }
  let idle = view.idle.get(name) ?? 0
  if idle >= BORED { notes += [f"{name}: has had no work for {idle / 60} minutes"] }
  # The provider was asked for one machine, so another one of the same name is nobody's.
  var deeds = [End(machine) for machine in live if machine.id != worker.machine]
  for machine in live { if machine.id == worker.machine and machine.until != worker.ends { deeds += [Prolong(Longer(machine:, ends: worker.ends))] } }
  Step(lease: {...lease, worker: worker}, deeds:, notes:)
}

# What costs money and belongs to no machine, such as the snapshot that machines start from, counts for as long as the provider lists it.
pure counted(ledger: cloud_budget.Ledger, view: View, now: Int) -> cloud_budget.Ledger {
  let kept = [leftover for leftover in view.leftovers if leftover.lease == "" and leftover.hourly > 0]
  var leases: List[cloud_budget.Lease] = []
  var known = []
  for lease in ledger.leases {
    let counts = lease.provider == view.provider and lease.provider != cloud_budget.GOOGLE and lease.worker == null and lease.released == null
    let there = [leftover for leftover in kept if leftover.id == lease.name]
    if counts { known += [lease.name] }
    leases += [if !counts { lease } else if there.is_empty() { released(lease, now) } else { {...lease, list: there[0].hourly, most: there[0].hourly} }]
  }
  for leftover in kept {
    continue when leftover.id in known
    leases += [cloud_budget.Lease(provider: view.provider, campaign: "", worker: null, directory: "", project: "", kind: leftover.kind, location: leftover.region, name: leftover.id, machine: "", architecture: "",
      list: leftover.hourly, most: leftover.hourly, since: leftover.since, until: now, ends: false, released: null)]
  }
  {...ledger, leases: leases}
}

## What follows from what was seen. The ledger must have been read after the view was begun: then every machine in the view that the ledger does not
## name is nobody's, because a lease is written down before its machine is asked for.
export pure reviewed(ledger: cloud_budget.Ledger, view: View, now: Int) -> Review {
  var after = counted(ledger, view, now)
  var deeds: List[Deed] = []
  var notes = []
  for held in open(ledger) {
    guard held.lease.provider == view.provider else { continue }
    let step = stepped(held, view, now)
    after = replaced(after, step.lease)
    deeds += step.deeds
    notes += step.notes
  }
  let known = [held.lease.name for held in open(ledger)]
  for machine in view.machines {
    continue when machine.lease in known or machine.stage in [compute.Gone, compute.Ending]
    deeds += [End(machine)]
    notes += [f"{machine.id}: the ledger has no open lease for it, so it ends"]
  }
  deeds += [Remove(leftover) for leftover in view.leftovers if leftover.lease != "" and leftover.lease not in known]
  for node in view.nodes ?? [] {
    if NAME.matches(node.name) and node.name not in known and now - node.created >= FORGOTTEN and !node.online { notes += [f"{node.name}: still a node of the tailnet; it is ephemeral, so Tailscale removes it"] }
  }
  Review(ledger: after, deeds:, notes:)
}
