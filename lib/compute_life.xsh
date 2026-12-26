##! Gets leased machines, keeps them and ends them, at any provider.
##!
##! What is decided is in lib/compute_lease.xsh. Here the ledger is written down before each request, under a lock that is never held while anybody is
##! asked anything. Every command can be killed at any point: `sweep` finds what is left, and is what a cron line runs.

use cloud
use cloud_budget
use compute
use compute_hosts
use compute_lease
use compute_offers
use files

## Why a command could not do what it was asked. After `NoRoom` the same can work later, because a budget or a provider was full. After `Unsure`
## nobody knows yet whether there is a machine; the ledger counts it until `sweep` has found out.
export error LifeError = NoRoom(message: Str) | Unsure(message: Str) | Refused(message: Str)

## Where the ledger is, where the files for other programs go, the rules of the budget, and with which key machines are reached.
export type Place = {ledger: Path, hosts: Path, rules: cloud_budget.Rules, identity: Path}

## The time in seconds since 1970.
export type Now = proc() [env, fs, time, error] -> Result[Int, Error]
## Wait.
export type Pause = proc(seconds: Int) [env, fs, time, error] -> Result[Unit, Error]
## Called after each step.
export type After = proc(step: Str) [env, fs, io, process, error] -> Result[Unit, Error]
## Fail if no key could be made for a new machine.
export type Ready = proc() [env, fs, net, process, time, error] -> Result[Unit, Error]
## Make the key with which one machine joins the tailnet.
export type Key = proc(lease: Str) [env, fs, net, process, time, error] -> Result[Str, Error]
## The leased machines that are in the tailnet.
export type Nodes = proc() [env, fs, process, time, error] -> Result[List[compute_lease.Node], Error]
## The key of the SSH server at a node, once this machine is let in there.
export type Greet = proc(name: Str, address: Str) [env, fs, process, time, error] -> Result[Str, Error]
## For how many seconds a machine has had no work, and zero while it has some.
export type Idle = proc(name: Str) [env, fs, process, time, error] -> Result[Int, Error]
## Tell a machine that it ends at another time than it was told when it started.
export type Extend = proc(name: Str, ends: Int) [env, fs, process, time, error] -> Result[Unit, Error]

## What this program needs from this computer and the tailnet.
export type World = {now: Now, pause: Pause, after: After, ready: Ready, key: Key, nodes: Nodes, greet: Greet, idle: Idle, extend: Extend}

## What a machine is given when it starts.
export type Boot = {schema: Int, lease: Str, ends: Int, campaign: Str, tailnet_key: Str, exit_node: Str?, ssh_keys: List[Str]}

const EXIT_NODE = "threadripper"
const ATTEMPTS = 3
const SOON = 60
# How long a command waits for a machine to join or to be gone, before it leaves the rest to a sweep.
const PATIENCE = 1200
const LETTERS = "0123456789abcdefghjkmnpqrstvwxyz"

# Write down the ledger, whose lock is held, and then the files that follow from it. They are written again with the next change if this is killed.
proc kept(at: Place, after: cloud_budget.Ledger) {
  if after != cloud_budget.load(at.ledger)? { cloud_budget.saved(at.ledger, after) }
  let texts: Map[Str] = {
    "hosts.json": json.encode(compute_hosts.usable(after), pretty: true)? + "\n",
    known_hosts: compute_hosts.known_hosts(after),
    ssh_config: compute_hosts.ssh_config(after, at.hosts, at.identity),
  }
  for {key: name, value: text} in texts {
    if (at.hosts / name).read_text() != Ok(text) { let _ = files.write_atomic(at.hosts, name, text)? }
  }
}

# Each of these is one change of the ledger under its lock. compute_lease says what may follow what.
proc reserve(at: Place, name: Str, wish: compute_offers.Wish, offers: List[compute.Offer], now: Int) -> Result[List[compute.Offer], Error] {
  let _held = cloud_budget.locked(at.ledger)?
  let found = compute_lease.reserved(at.rules, cloud_budget.load(at.ledger)?, name, wish, offers, now)?
  kept(at, found.ledger)
  Ok(found.offers)
}

proc ask(at: Place, name: Str, offer: compute.Offer, now: Int) {
  let _held = cloud_budget.locked(at.ledger)?
  kept(at, compute_lease.asked(cloud_budget.load(at.ledger)?, name, offer, now)?)
}

proc turn_down(at: Place, name: Str) {
  let _held = cloud_budget.locked(at.ledger)?
  kept(at, compute_lease.turned_down(cloud_budget.load(at.ledger)?, name)?)
}

proc give_up(at: Place, name: Str, why: Str, now: Int) {
  let _held = cloud_budget.locked(at.ledger)?
  kept(at, compute_lease.given_up(cloud_budget.load(at.ledger)?, name, why, now)?)
}

proc make(at: Place, name: Str, machine: compute.Machine) {
  let _held = cloud_budget.locked(at.ledger)?
  kept(at, compute_lease.made(cloud_budget.load(at.ledger)?, name, machine)?)
}

proc let_go(at: Place, name: Str, why: Str, drain: Int?) {
  let _held = cloud_budget.locked(at.ledger)?
  kept(at, compute_lease.let_go(cloud_budget.load(at.ledger)?, name, why, drain)?)
}

proc extend(at: Place, name: Str, ends: Int, limit: Int?, now: Int) {
  let _held = cloud_budget.locked(at.ledger)?
  kept(at, compute_lease.renewed(at.rules, cloud_budget.load(at.ledger)?, name, ends, limit, now)?)
}

proc review(at: Place, view: compute_lease.View, now: Int) -> Result[compute_lease.Review, Error] {
  let _held = cloud_budget.locked(at.ledger)?
  let found = compute_lease.reviewed(cloud_budget.load(at.ledger)?, view, now)
  kept(at, found.ledger)
  Ok(found)
}

proc new_name() -> Result[Str, Error] {
  let data = random.secure_bytes(6)?
  var name = "w-"
  for index in range(6) { name += LETTERS.byte_slice((data.byte_at(index) ?? 0) % 32, length: 1) }
  Ok(name)
}

type Seen = {view: compute_lease.View, problems: List[Str]}

# What was seen of a provider. Only the machine named `only` is asked anything itself, or every one if that is empty.
proc viewed(at: Place, world: World, provider: compute.Provider, only: Str) -> Result[Seen, Error] {
  let began = world.now()?
  var problems = []
  let machines = provider.machines()?
  let leftovers = provider.leftovers()?
  var nodes: List[compute_lease.Node]? = null
  match world.nodes() {
    Ok(found) => { nodes = found }
    Err(failure) => { problems += [f"the tailnet could not be read: {failure.message}"] }
  }
  var doors: Map[cloud_budget.Door] = {}
  var idle: Map[Int] = {}
  for {lease, worker} in compute_lease.open(cloud_budget.load(at.ledger)?) {
    continue when lease.provider != provider.name or only not in ["", lease.name]
    if worker.life in [cloud_budget.Asked, cloud_budget.Running] {
      # The names are random, so a node that already had this one before the lease is somebody else's.
      let mine = [node for node in nodes ?? [] if node.name == lease.name and node.created >= lease.since and node.online]
      continue when mine.len() != 1
      if let Ok(shown) = world.greet(lease.name, mine[0].address) { doors[lease.name] = cloud_budget.Door(node: mine[0].id, address: mine[0].address, host_key: shown) }
    }
    if worker.life in [cloud_budget.Joined, cloud_budget.Draining] {
      match world.idle(lease.name) {
        Ok(seconds) => { idle[lease.name] = seconds }
        Err(failure) => { problems += [f"{lease.name} does not say whether it has work: {failure.message}"] }
      }
    }
  }
  Ok(Seen(view: compute_lease.View(at: began, provider: provider.name, machines:, leftovers:, nodes:, doors:, idle:), problems:))
}

proc carried_out(provider: compute.Provider, deed: compute_lease.Deed) -> Result[Str, Error] {
  match deed {
    compute_lease.End(machine) => {
      provider.end(machine)
      Ok(f"ended {machine.id}")
    }
    compute_lease.Remove(leftover) => {
      provider.remove(leftover)
      Ok(f"removed {leftover.kind} {leftover.id}")
    }
    compute_lease.Prolong(longer) => {
      provider.prolong(longer.machine, longer.ends)
      Ok(f"{longer.machine.id} was told to end at another time")
    }
  }
}

pure planned(deed: compute_lease.Deed) -> Str {
  match deed {
    compute_lease.End(machine) => f"would end {machine.id}"
    compute_lease.Remove(leftover) => f"would remove {leftover.kind} {leftover.id}"
    compute_lease.Prolong(longer) => f"would tell {longer.machine.id} to end at another time"
  }
}

## What a sweep did or found, and what it could not do. One that has problems is to be repeated.
export type Swept = {provider: Str, notes: List[Str], problems: List[Str]}

## Compare the ledger with what a provider has, and do what follows. Several can run at once, and each can be killed. `dry` changes nothing.
export proc sweep(at: Place, world: World, provider: compute.Provider, dry = false, only = "") -> Result[Swept, Error] {
  let seen = viewed(at, world, provider, only)?
  let view = seen.view
  var problems = seen.problems
  let now = world.now()?
  if dry {
    let found = compute_lease.reviewed(cloud_budget.load(at.ledger)?, view, now)
    return Ok(Swept(provider: provider.name, notes: found.notes + [planned(deed) for deed in found.deeds], problems:))
  }
  let found = review(at, view, now)?
  world.after("reviewed")
  var notes = found.notes
  for deed in found.deeds {
    match carried_out(provider, deed) {
      Ok(note) => { notes += [note] }
      Err(failure) => { problems += [failure.message] }
    }
    world.after("carried out")
  }
  Ok(Swept(provider: provider.name, notes:, problems:))
}

## Ask a provider about its credit and plan, and write that down. Where only a person can say it, what was recorded stays.
export proc refresh_credit(at: Place, provider: compute.Provider) -> Result[Unit, Error] {
  return when true in [policy.by_hand for policy in at.rules.policies if policy.provider == provider.name]
  cloud_budget.confirm_credit(at.ledger, provider.credits()?)
}

## What a machine reads when it starts.
export pure boot(name: Str, ends: Int, wish: compute_offers.Wish, key: Str, ssh_keys: List[Str]) -> Boot {
  Boot(schema: 1, lease: name, ends:, campaign: wish.campaign, tailnet_key: key, exit_node: if wish.ipv4 == "" { EXIT_NODE } else { null }, ssh_keys:)
}

# Ask for one of the offers after the other until there is a machine. The same order can be repeated: it makes one machine.
proc launched(at: Place, world: World, provider: compute.Provider, name: Str, offers: List[compute.Offer], order: compute.Order, images: Map[Str]) {
  var full = []
  for offer in offers {
    for attempt in range(ATTEMPTS) {
      let now = world.now()?
      ask(at, name, offer, now)
      world.after("asked")
      # If this computer slept meanwhile, the lease can be taken for one that never got a machine.
      continue when world.now()? - now > SOON
      match provider.launch({...order, offer: offer, image: images[compute_offers.image_key(offer)]}) {
        Ok(machine) => {
          world.after("launched")
          make(at, name, machine)
          return world.after("made")
        }
        Err(compute.LaunchError.Full {message, ..}) | Err(compute.LaunchError.Dear {message, ..}) => {
          full += [f"{offer.machine} in {offer.zone}: {message}"]
          turn_down(at, name)
          world.after("turned down")
          if attempt > 0 { return Err(LifeError.NoRoom(f"{full.join("\n")}\nAn answer was lost before that, so nothing else was asked for")) }
          break
        }
        Err(compute.LaunchError.Refused {message, ..}) => {
          turn_down(at, name)
          give_up(at, name, "it was refused", world.now()?)
          return Err(LifeError.Refused(f"{provider.name} refused a {offer.machine}: {message}"))
        }
        Err(failure) => {
          if attempt == ATTEMPTS - 1 { return Err(LifeError.Unsure(f"{name}: nobody knows yet whether there is a machine: {failure.message}. boxes gc finds out, and boxes hosts shows it")) }
          world.pause(5)
        }
      }
    }
  }
  give_up(at, name, "nothing was free", world.now()?)
  Err(LifeError.NoRoom(f"none of the offers was to be had:\n{full.join("\n")}"))
}

# Wait until a machine can be used, and do for it meanwhile what a sweep does.
proc joined(at: Place, world: World, provider: compute.Provider, name: Str) {
  let started = world.now()?
  while world.now()? - started < PATIENCE {
    world.pause(10)
    # The provider can be out of reach for a moment.
    let _ = sweep(at, world, provider, only: name)
    for lease in cloud_budget.load(at.ledger)?.leases {
      let worker = lease.worker
      continue when worker == null or lease.name != name
      if lease.released != null or worker.life == .Ending { return Err(LifeError.Refused(f"{name} ends before it could be used: {worker.why}")) }
      return when worker.life == .Joined
    }
  }
  Err(LifeError.Unsure(f"{name} is not in the tailnet yet; boxes gc goes on with it, and ends it if it never is"))
}

## Get a machine from the first offer that is to be had, and wait until it can be used. Returns its name. What is missing for that is found out
## before anything is reserved.
export proc acquire(at: Place, world: World, provider: compute.Provider, wish: compute_offers.Wish, offers: List[compute.Offer], images: Map[Str], ssh_keys: List[Str]) -> Result[Str, Error] {
  world.ready()
  refresh_credit(at, provider)
  let name = new_name()?
  let now = world.now()?
  let covered = match reserve(at, name, wish, offers, now) {
    Ok(found) => found
    Err(cloud.CloudError.Refused {message, ..}) => { return Err(LifeError.NoRoom(message)) }
    Err(failure) => { return Err(failure) }
  }
  world.after("reserved")
  let key = world.key(name) ?? { |failure|
    give_up(at, name, "there was no key for the tailnet", world.now()?)
    return Err(failure)
  }
  let ends = now + wish.seconds
  let start = json.encode(boot(name, ends, wish, key, ssh_keys))?
  let order = compute.Order(lease: name, offer: covered[0], image: "", disk_gib: wish.want.disk_gib, ipv4: wish.want.ipv4, until: ends, campaign: wish.campaign, boot: bytes.from_text(start))
  launched(at, world, provider, name, covered, order, images)
  joined(at, world, provider, name)
  Ok(name)
}

proc provider_of(at: Place, providers: List[compute.Provider], name: Str) -> Result[compute.Provider, Error] {
  let {lease, ..} = compute_lease.find(cloud_budget.load(at.ledger)?, name)?
  let found = [provider for provider in providers if provider.name == lease.provider]
  if found.is_empty() { Err(LifeError.Refused(f"{lease.provider}, which has {name}, is not known here")) } else { Ok(found[0]) }
}

## Give a machine time until `ends`. The ledger comes first, then the provider, and the machine last. If this is interrupted, a sweep tells the
## provider, and the machine ends at its earlier time unless this is repeated.
export proc renew(at: Place, world: World, providers: List[compute.Provider], name: Str, seconds: Int, limit: Int?) -> Result[Int, Error] {
  let provider = provider_of(at, providers, name)?
  refresh_credit(at, provider)
  let now = world.now()?
  let ends = now + seconds
  match extend(at, name, ends, limit, now) {
    Err(cloud.CloudError.Refused {message, ..}) => { return Err(LifeError.NoRoom(message)) }
    changed => changed?
  }
  world.after("renewed")
  let machines = [machine for machine in provider.machines()? if machine.lease == name and machine.stage != .Gone]
  if machines.is_empty() { return Err(LifeError.Refused(f"{provider.name} does not have {name} any more")) }
  provider.prolong(machines[0], ends)
  world.after("prolonged")
  if let Err(failure) = world.extend(name, ends) { return Err(LifeError.Unsure(f"{provider.name} ends {name} later now, but {name} itself could not be told and may end at its earlier time; repeat this command: {failure.message}")) }
  Ok(ends)
}

type EmergencyResources = {index: Int, machines: List[compute.Machine], leftovers: List[compute.Leftover]}

## End a machine, or let it finish its work for at most `drain` seconds. Returns whether it is known to be gone; if not, a sweep goes on with it.
export proc release(at: Place, world: World, providers: List[compute.Provider], name: Str, drain: Int) -> Result[Bool, Error] {
  if cloud_budget.load(at.ledger) is Err(_) {
    if drain > 0 { return Err(LifeError.Refused("the ledger is unavailable; release without --drain to end the machine immediately")) }
    if !compute_lease.NAME.matches(name) { return Err(LifeError.Refused(f"invalid lease name: {name}")) }
    let found: List[EmergencyResources] = collect {
      for index in range(providers.len()) {
        let provider = providers[index]
        let machines = [machine for machine in provider.machines()? if machine.lease == name and machine.stage != .Gone]
        let leftovers = [item for item in provider.leftovers()? if item.lease == name]
        if !machines.is_empty() or !leftovers.is_empty() { yield EmergencyResources(index:, machines:, leftovers:) }
      }
    }
    if found.len() > 1 or (!found.is_empty() and found[0].machines.len() > 1) { return Err(LifeError.Refused(f"{name}: provider records are ambiguous; inspect them before ending anything")) }
    if !found.is_empty() {
      let resources = found[0]
      let provider = providers[resources.index]
      for machine in resources.machines { provider.end(machine) }
      if resources.machines.is_empty() { for item in resources.leftovers { provider.remove(item) } }
    }
    return Err(LifeError.Unsure(f"{name}: provider records were checked and eligible matches were sent end or removal requests; the ledger is unavailable, so absence cannot be proved. Repeat release and reconcile provider records"))
  }
  let provider = provider_of(at, providers, name)?
  let started = world.now()?
  let_go(at, name, "it was released", if drain > 0 { started + drain } else { null })
  world.after("let go")
  while world.now()? - started < drain + PATIENCE {
    let swept = sweep(at, world, provider, only: name)
    return Ok(true) when compute_lease.find(cloud_budget.load(at.ledger)?, name) is Err(_)
    let _ = swept?
    world.pause(10)
  }
  Ok(false)
}
