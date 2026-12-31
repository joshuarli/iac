##! A pretended provider of machines, with a pretended clock, tailnet and machines, for lib/compute_life.xsh and lib/compute_command.xsh.
##!
##! All of it is one file in the directory that VARIABLE names, so that several processes can use it at once and each can be killed. It keeps to what
##! lib/compute.xsh asks of a provider: the same order twice makes one machine, a machine ends at its time by itself, and one that is gone is listed
##! as such for an hour. It can also be told to go wrong, which is what the fields of State behind `full` are for.

use cloud_budget
use compute
use compute_command
use compute_lease
use compute_life

## The variable that names the directory.
export const VARIABLE = "IAC_FAKE_COMPUTE"
## The variable that names the step at which this process is killed.
export const STOP = "IAC_FAKE_STOP"
## The provider's name, which has rules in inventory/cloud/budget.toml.
export const NAME = "aws"
## The key of every pretended machine's SSH server.
export const HOST_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPretendedHostKeyPretendedHostKeyPretendedHo"
## What every key for the tailnet begins with.
export const KEY = "tskey-auth-pretended"

const HOUR = 3600
# How long a machine takes to join the tailnet.
const JOINS = 60

## A machine. It is listed from `shown` on, and `gone` is when it ended. `hourly` is what it costs, `boot` what it was given, and `told` when it was
## told itself that it ends.
export type Box = {machine: compute.Machine, shown: Int, gone: Int?, hourly: Int, boot: compute_life.Boot, told: Int}

## Everything there is. `idle` is for how many seconds each machine has had no work. The rest goes wrong: `full`, `dear` and `refused` are types of
## machines that cannot be had, `lost` is how many of the next requests for a machine get no answer although they are carried out, `unsent` how many do
## not arrive, `slow` after how many seconds a new machine is listed, `down` whether the provider can be reached, `alone` whether machines never join,
## `stays` whether a machine leaves its disk behind, `keyless` whether no key can be made, `by_hand` whether it cannot
## tell its credit, and `firm` whether it cannot move the end of a machine.
export type State = {
  now: Int, plan: Str, nanos: Int, expires: Int?, offers: List[compute.Offer], boxes: List[Box], disks: List[compute.Leftover], idle: Map[Int],
  full: List[Str], dear: List[Str], refused: List[Str], lost: Int, unsent: Int, slow: Int, down: Bool, alone: Bool, stays: Bool, keyless: Bool, by_hand: Bool,
  firm: Bool,
}

## An offer of a machine with as many cores as vCPUs, at a price in thousandths of a dollar.
export pure offer(machine: Str, vcpus: Int, thousandths: Int, now: Int, spot: Bool = true, arch: Str = "x86_64") -> compute.Offer {
  compute.Offer(
    provider: NAME, region: "us-east-2", zone: "us-east-2a", machine:, arch:, vcpus:, cores: vcpus, processor: "", shared: false, memory_mib: vcpus * 2048, local_disk_gib: 0,
    spot:, machine_hourly: thousandths * 1000000, most_hourly: thousandths * 1000000, other_hourly: 0, read: now, rejected: [],
  )
}

## A provider that works, with a free plan and 100 dollars of credit.
export pure working(now: Int, offers: List[compute.Offer]) -> State {
  State(
    now:, plan: "free", nanos: 100000000000, expires: now + 180 * 86400, offers:, boxes: [], disks: [], idle: {},
    full: [], dear: [], refused: [], lost: 0, unsent: 0, slow: 0, down: false, alone: false, stays: false, keyless: false, by_hand: false, firm: false,
  )
}

proc place() [env, error] -> Result[Path, Error] {
  Ok(fp"{env.get(VARIABLE)?}")
}

proc read(at: Path) [fs, error] -> Result[State, Error] {
  json.decode((at / "state.json").read_text()?)?.require()
}

## Write everything down.
export proc put(at: Path, all: State) [env, fs, error] -> Result[Unit, Error] {
  let next = at / "state.next"
  next.write(json.encode(all)?)
  next.rename(to: at / "state.json", overwrite: true)
}

pure ended(box: Box, at: Int) -> Box {
  if box.gone == null { {...box, gone: at} } else { box }
}

# What time has done.
pure passed(before: State) -> State {
  var boxes: List[Box] = []
  for box in before.boxes {
    let planned = box.machine.until ?? box.told
    let last = if box.told < planned { box.told } else { planned }
    boxes += [if last <= before.now { ended(box, last) } else { box }]
  }
  {...before, boxes: boxes}
}

## Everything as it is now.
export proc state() [env, fs, error] -> Result[State, Error] {
  Ok(passed(read(place()?)?))
}

## The machines that are there and cost money.
export pure up(found: State) -> List[Box] {
  [box for box in found.boxes if box.gone == null]
}

## Let time pass.
export proc sleep_for(seconds: Int) [env, fs, time, error] -> Result[Unit, Error] {
  let at = place()?
  let _held = fs.lock(at / "lock")?
  let before = read(at)?
  put(at, passed({...before, now: before.now + seconds}))
}

proc now() [env, fs, time, error] -> Result[Int, Error] {
  Ok(read(place()?)?.now)
}

# Ask the kernel to end this process, which allows no cleanup.
proc after(step: Str) [env, fs, io, process, error] {
  if env.get(STOP) == Ok(step) { process.kill(process.current_pid()?, "KILL") }
}

proc reached(at: Path) [fs, error] -> Result[State, Error] {
  let found = passed(read(at)?)
  if found.down { fail "the pretended provider cannot be reached" }
  Ok(found)
}

proc offers(want: compute.Want) [env, fs, net, time, error] -> Result[List[compute.Offer], Error] {
  let _ = want
  Ok(reached(place()?)?.offers)
}

proc credits() [env, fs, net, time, error] -> Result[compute.Credit, Error] {
  let found = reached(place()?)?
  if found.by_hand { fail "no API tells the credit" }
  Ok(compute.Credit(provider: NAME, plan: found.plan, nanos: found.nanos, expires: found.expires, read: found.now))
}

# Write down what a request did, and answer, or lose the answer.
proc answered(at: Path, found: State, machine: compute.Machine) [env, fs, error] -> Result[compute.Machine, Error] {
  put(at, {...found, lost: if found.lost > 0 { found.lost - 1 } else { 0 }})
  if found.lost > 0 { fail "the answer was lost" }
  Ok(machine)
}

proc launch(order: compute.Order) [env, fs, net, time, error] -> Result[compute.Machine, Error] {
  let at = place()?
  let _held = fs.lock(at / "lock")?
  let found = reached(at)?
  let kind = order.offer.machine
  if found.unsent > 0 {
    put(at, {...found, unsent: found.unsent - 1})
    fail "the request did not arrive"
  }
  let known = [box.machine for box in found.boxes if box.machine.lease == order.lease and box.gone == null]
  return answered(at, found, known[0]) unless known.is_empty()
  return Err(compute.LaunchError.Full(f"no {kind} is free")) when kind in found.full
  return Err(compute.LaunchError.Dear(f"{kind} costs more now")) when kind in found.dear
  if kind in found.refused { return Err(compute.LaunchError.Refused(f"a service control policy denies {kind}")) }
  let boot = json.decode(order.boot as Str)?.require(compute_life.Boot)?
  let machine = compute.Machine(
    provider: NAME, region: order.offer.region, id: f"i-{found.boxes.len()}", lease: order.lease, stage: compute.Running, why: "", address: "", until: order.until, offer: kind, spot: order.offer.spot, launched: found.now,
  )
  let box = Box(machine:, shown: found.now + found.slow, gone: null, hourly: order.offer.machine_hourly, boot:, told: boot.ends)
  answered(at, {...found, boxes: found.boxes + [box]}, machine)
}

proc machines() [env, fs, net, time, error] -> Result[List[compute.Machine], Error] {
  let found = reached(place()?)?
  let listed: List[compute.Machine] = collect {
    for box in found.boxes {
      let gone = box.gone
      continue when found.now < box.shown
      if gone == null {
        yield box.machine
      } else if found.now - gone < HOUR {
        yield {...box.machine, stage: compute.Gone, why: "the provider ended it"}
      }
    }
  }
  Ok(listed)
}

proc prolong(machine: compute.Machine, ends: Int) [env, fs, net, time, error] {
  let at = place()?
  let _held = fs.lock(at / "lock")?
  let found = reached(at)?
  put(at, {...found, boxes: [if box.machine.id == machine.id { {...box, machine.until: ends} } else { box } for box in found.boxes]})
}

proc end(machine: compute.Machine) [env, fs, net, time, error] {
  let at = place()?
  let _held = fs.lock(at / "lock")?
  let found = reached(at)?
  let left = if found.stays { [compute.Leftover(provider: NAME, region: machine.region, kind: "volume", id: f"vol-{machine.id}", lease: machine.lease, hourly: 1000000, since: machine.launched)] } else { [] }
  put(at, {...found, boxes: [if box.machine.id == machine.id { ended(box, found.now) } else { box } for box in found.boxes], disks: found.disks + left})
}

proc leftovers() [env, fs, net, time, error] -> Result[List[compute.Leftover], Error] {
  Ok(reached(place()?)?.disks)
}

proc remove(leftover: compute.Leftover) [env, fs, net, time, error] {
  let at = place()?
  let _held = fs.lock(at / "lock")?
  let found = reached(at)?
  put(at, {...found, disks: [disk for disk in found.disks if disk.id != leftover.id]})
}

## The provider.
export pure provider(firm: Bool = false) -> compute.Provider {
  if firm {
    compute.Provider(name: NAME, offers:, credits:, launch:, machines:, prolong: null, end:, leftovers:, remove:)
  } else {
    compute.Provider(name: NAME, offers:, credits:, launch:, machines:, prolong:, end:, leftovers:, remove:)
  }
}

proc ready() [env, fs, net, process, time, error] {
  if read(place()?)?.keyless { fail "there is no client for keys of the tailnet" }
}

proc key(lease: Str) [env, fs, net, process, time, error] -> Result[Str, Error] {
  Ok(f"{KEY}-{lease}")
}

proc nodes() [env, fs, process, time, error] -> Result[List[compute_lease.Node], Error] {
  let found = passed(read(place()?)?)
  let boxes = if found.alone { [] } else { [box for box in up(found) if found.now - box.machine.launched >= JOINS] }
  Ok([compute_lease.Node(id: f"n-{box.machine.id}", name: box.machine.lease, address: f"100.64.0.{box.machine.id.split("-")[1]}", created: box.machine.launched + JOINS, online: true) for box in boxes])
}

proc greet(name: Str, address: Str) [env, fs, process, time, error] -> Result[Str, Error] {
  let _ = [name, address]
  Ok(HOST_KEY)
}

proc idle(name: Str) [env, fs, process, time, error] -> Result[Int, Error] {
  Ok(read(place()?)?.idle.get(name) ?? 0)
}

proc extend(name: Str, ends: Int) [env, fs, process, time, error] {
  let at = place()?
  let _held = fs.lock(at / "lock")?
  let found = reached(at)?
  put(at, {...found, boxes: [if box.machine.lease == name { {...box, told: ends} } else { box } for box in found.boxes]})
}

# A month may cost 100 dollars. What a test allows it sets as credit, of which a tenth stays in reserve.
pure rules(by_hand: Bool) -> cloud_budget.Rules {
  let days = cloud_budget.Days(price: 1, spot: 1, credit: 1)
  let policy = cloud_budget.Policy(provider: NAME, by_hand:, reserve: 10, pocket: 0, late: 0, month: 100000000000, planned: 100000000000, export: "", days:, fixed: [], rate: 0)
  cloud_budget.Rules(month: 100000000000, planned: 100000000000, policies: [policy])
}

## What the commands work with, all of it in the directory.
export proc setup() [env, fs, error] -> Result[compute_command.Setup, Error] {
  let at = compute_life.Place(ledger: place()? / "ledger", hosts: place()? / "hosts", rules: rules(read(place()?)?.by_hand), identity: place()? / "identity")
  let world = compute_life.World(now:, pause: sleep_for, after:, ready:, key:, nodes:, greet:, idle:, extend:)
  Ok(compute_command.Setup(at:, world:, providers: [provider(firm: read(place()?)?.firm)], images: {"aws x86_64": "worker", "aws aarch64": "worker-arm"}, ssh_keys: ["ssh-ed25519 mine"]))
}
