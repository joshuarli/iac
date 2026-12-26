use cloud_budget
use compute
use compute_lease
use compute_offers
use explore

# Commands that get machines, let them go and sweep, all at once, killed anywhere, within a budget for one dear machine, as every order of events that
# can happen to that. All decisions are the program's own. The provider here does what lib/compute.xsh asks of one: the same order twice makes one
# machine, and what was asked for has arrived and is shown within twenty minutes. That is one step of the clock.
#
# A command that is killed is one that does nothing any more, which every order of events contains already. A machine can go at any time, taken back
# or because a sweep asked for it, so a request to end it needs no event of its own: what matters is that in the end somebody asks.

const STEP = 1200
const LAST = 4
const DOLLAR = 1000000000
const PROVIDER = "aws"
# What the machines cost for an hour: the first offer is the cheaper one.
const RATES = [1, 2]

# What a command that gets a machine is about to do: "reserve", "ask", "send", "wait", "again" after an answer was lost, and "over".
type Getter = {name: Str, doing: Str, offer: Int, again: Bool}
type Box = {lease: Str, offer: Int, shown: Bool}
type Launch = {lease: Str, offer: Int}
# A sweep that has looked and not judged yet has a view.
type State = {clock: Int, commands: List[Getter], sweeps: List[compute_lease.View?], boxes: List[Box], disks: List[Str], launches: List[Launch], ledger: cloud_budget.Ledger, let_go: Bool}
# `at_once`: a sweep judges what it sees at once, and never what it saw a while ago.
type Setting = {flaw: Str, let_go: Bool, at_once: Bool}

pure start() -> Int {
  cloud_budget.start_of("2026-12") + 25 * 86400
}

pure clock(now: State) -> Int {
  start() + now.clock * STEP
}

pure offer(index: Int) -> compute.Offer {
  compute.Offer(provider: PROVIDER, region: "r", zone: "r-a", machine: f"m{index}", arch: "amd64", vcpus: 2, cores: 2, processor: "", shared: false, memory_mib: 1024, local_disk_gib: 0,
    spot: true, machine_hourly: RATES[index] * DOLLAR, most_hourly: RATES[index] * DOLLAR, other_hourly: 0, read: start(), rejected: [])
}

# Two steps long.
pure wish() -> compute_offers.Wish {
  let want = compute.Want(arch: "amd64", vcpus: 2, memory_mib: 1, disk_gib: 1, spot: true, shared: false, regions: [], machines: [], most_hourly: 0, ipv4: false)
  compute_offers.Wish(want:, most_vcpus: 2, seconds: 2 * STEP, most: 100 * DOLLAR, campaign: "a", ipv4: "", idle: null)
}

pure rules() -> cloud_budget.Rules {
  let most = compute_offers.most_for(2 * DOLLAR, 2 * STEP)
  let policy = cloud_budget.Policy(provider: PROVIDER, by_hand: false, reserve: 0, pocket: 0, late: 0, month: most, planned: most, export: "", days: cloud_budget.Days(price: 9, spot: 9, credit: 9), fixed: [], rate: 0)
  cloud_budget.Rules(month: most, planned: most, policies: [policy])
}

pure with_command(now: State, command: Getter) -> State {
  {...now, commands: [if other.name == command.name { command } else { other } for other in now.commands]}
}

pure event(name: Str, then: State) -> explore.Event {
  explore.Event(name:, then:)
}

pure reserved(now: State, name: Str, flaw: Str) -> cloud_budget.Ledger? {
  let seen = if flaw == "each looks before the other has written" { {...now.ledger, leases: []} } else { now.ledger }
  if let Ok(found) = compute_lease.reserved(rules(), seen, name, wish(), [offer(0), offer(1)], clock(now)) {
    {...now.ledger, leases: now.ledger.leases + [lease for lease in found.ledger.leases if lease.name == name]}
  } else {
    null
  }
}

# What a command does next.
pure command_events(now: State, command: Getter, flaw: Str) -> List[explore.Event] {
  return [] when command.doing == "over"
  let name = command.name
  let over = with_command(now, {...command, doing: "over"})
  var found: List[explore.Event] = []
  match command.doing {
    # Later ones would only need a longer clock, and which of two that are alike comes first makes no difference.
    "reserve" => {
      let ledger = if now.clock > 1 or [other for other in now.commands if other.name < name and other.doing == "reserve"] != [] { null } else { reserved(now, name, flaw) }
      if ledger != null { found += [event(f"{name}: reserves", {...with_command(now, {...command, doing: "ask"}), ledger: ledger})] }
    }
    "ask" => {
      if command.offer == RATES.len() {
        if let Ok(ledger) = compute_lease.given_up(now.ledger, name, "nothing was free", clock(now)) { found += [event(f"{name}: gives up", {...over, ledger: ledger})] }
      } else if let Ok(ledger) = compute_lease.asked(now.ledger, name, offer(command.offer), clock(now)) {
        found += [event(f"{name}: writes down that it asks for {command.offer}", {...with_command(now, {...command, doing: "send"}), ledger: ledger})]
      }
    }
    "send" => { found += [event(f"{name}: sends", {...with_command(now, {...command, doing: "wait"}), launches: now.launches + [Launch(name, command.offer)]})] }
    "wait" => { found += [event(f"{name}: hears nothing", with_command(now, if command.again { {...command, doing: "over"} } else { {...command, doing: "ask", again: true} }))] }
    else => {}
  }
  found
}

pure without(launches: List[Launch], one: Launch) -> List[Launch] {
  let index = [index for index in range(launches.len()) if launches[index] == one][0]
  launches[..index] + launches[index + 1..]
}

# A request arrives, or is lost. Its answer arrives with it if the command still waits for that one.
pure launch_events(now: State, launch: Launch, flaw: Str) -> List[explore.Event] {
  let name = launch.lease
  let after = {...now, launches: without(now.launches, launch)}
  let command = [command for command in now.commands if command.name == name][0]
  let waits = command.doing == "wait" and command.offer == launch.offer
  let there = [box for box in now.boxes if box.lease == name and box.offer == launch.offer]
  let made = if there.is_empty() { {...after, boxes: after.boxes + [Box(name, launch.offer, false)]} } else { after }
  let machine = compute.Machine(provider: PROVIDER, region: "r", id: f"{name} {launch.offer}", lease: name, stage: compute.Starting, why: "", address: "", until: null, offer: "", spot: true, launched: 0)
  var found = [event(f"{name}: the request for {launch.offer} is lost", after), event(f"{name}: a machine is made of {launch.offer}, and nobody hears it", made)]
  if waits { if let Ok(ledger) = compute_lease.made(now.ledger, name, machine) { found += [event(f"{name}: a machine is made of {launch.offer}", {...with_command(made, {...command, doing: "over"}), ledger: ledger})] } }
  if waits and there.is_empty() {
    let careless = flaw == "another offer is tried after a lost answer"
    if let Ok(ledger) = compute_lease.turned_down(if careless { sure(now.ledger) } else { now.ledger }, name) {
      let next = if command.again and !careless { {...command, doing: "over"} } else { {...command, doing: "ask", offer: command.offer + 1, again: false} }
      found += [event(f"{name}: {launch.offer} is full", {...with_command(after, next), ledger: ledger})]
    }
  }
  found
}

# As if no answer had ever been lost.
pure sure(ledger: cloud_budget.Ledger) -> cloud_budget.Ledger {
  var leases: List[cloud_budget.Lease] = []
  for lease in ledger.leases {
    let worker = lease.worker
    leases += [if worker == null { lease } else { {...lease, worker: {...worker, unsure: false}} }]
  }
  {...ledger, leases: leases}
}

pure view(now: State, flaw: Str) -> compute_lease.View {
  let machines = [compute.Machine(provider: PROVIDER, region: "r", id: f"{box.lease} {box.offer}", lease: box.lease, stage: compute.Running, why: "", address: "", until: start() + 2 * STEP, offer: "", spot: true, launched: 0) for box in now.boxes if box.shown]
  let leftovers = [compute.Leftover(provider: PROVIDER, region: "r", kind: "disk", id: lease, lease:, hourly: 1, since: start()) for lease in now.disks]
  compute_lease.View(at: clock(now) + (if flaw == "what is not shown is taken for gone" { 100 * STEP } else { 0 }), provider: PROVIDER, machines:, leftovers:, nodes: null, doors: {}, idle: {})
}

pure judged(now: State, seen: compute_lease.View, flaw: Str) -> compute_lease.Review {
  let found = compute_lease.reviewed(now.ledger, seen, clock(now))
  var ledger = found.ledger
  if flaw == "a lease ends by the clock" { for lease in found.ledger.leases { if clock(now) >= lease.until { ledger = cloud_budget.released(ledger, lease, clock(now)) } } }
  {...found, ledger: ledger}
}

pure with_sweep(now: State, index: Int, seen: compute_lease.View?) -> State {
  {...now, sweeps: [if other == index { seen } else { now.sweeps[other] } for other in range(now.sweeps.len())]}
}

# A sweep looks, and judges what it saw at any time after that.
pure sweep_events(now: State, index: Int, setting: Setting) -> List[explore.Event] {
  let flaw = setting.flaw
  if setting.at_once { return [event("a sweep", {...now, ledger: judged(now, view(now, flaw), flaw).ledger})] }
  let seen = now.sweeps[index]
  let looks = event(f"sweep {index} looks", with_sweep(now, index, view(now, flaw)))
  return [looks] when seen == null
  [looks, event(f"sweep {index} judges", {...with_sweep(now, index, null), ledger: judged(now, seen, flaw).ledger})]
}

pure box_events(now: State, box: Box) -> List[explore.Event] {
  let id = f"{box.lease} {box.offer}"
  let gone = {...now, boxes: [other for other in now.boxes if other != box]}
  # Its disk stays or not.
  var found = [event(f"{id}: goes", gone), event(f"{id}: goes, and its disk stays", {...gone, disks: [@[disk for disk in now.disks if disk != box.lease], box.lease]})]
  if !box.shown { found += [event(f"{id}: is shown", {...now, boxes: [if other == box { {...other, shown: true} } else { other } for other in now.boxes]})] }
  found
}

pure events_of(now: State, setting: Setting) -> List[explore.Event] {
  var found: List[explore.Event] = []
  for command in now.commands { found += command_events(now, command, setting.flaw) }
  for launch in now.launches { found += launch_events(now, launch, setting.flaw) }
  for box in now.boxes { found += box_events(now, box) }
  for index in range(now.sweeps.len()) { found += sweep_events(now, index, setting) }
  for id in now.disks { found += [event(f"{id}: its disk goes", {...now, disks: [disk for disk in now.disks if disk != id]})] }
  if setting.let_go and !now.let_go {
    if let Ok(ledger) = compute_lease.let_go(now.ledger, now.commands[0].name, "it was released", null) { found += [event("it is released", {...now, let_go: true, ledger: ledger})] }
  }
  let settled = now.launches.is_empty() and true not in [!box.shown for box in now.boxes] and true not in [command.doing == "send" for command in now.commands]
  if settled and now.clock < LAST { found += [event("twenty minutes pass", {...now, clock: now.clock + 1})] }
  found
}

pure is_open(now: State, lease: Str) -> Bool {
  true in [held.lease.name == lease for held in compute_lease.open(now.ledger)]
}

# What must never be. `limit` is what all machines may cost for an hour.
pure wrong(now: State, limit: Int) -> Str {
  var rate = 0
  for command in now.commands {
    let mine = [box.offer for box in now.boxes if box.lease == command.name]
    return "one lease has two machines" when mine.len() > 1
    # A request on its way counts like its machine, and once with it.
    let coming = [launch.offer for launch in now.launches if launch.lease == command.name and launch.offer not in mine]
    if !(mine + coming).is_empty() and !is_open(now, command.name) { return "nobody knows of a machine" }
    for index in range(RATES.len()) { if index in mine + coming { rate += RATES[index] } }
  }
  return "more is spent than the budget allows" when rate > limit
  if now.clock < LAST or !now.launches.is_empty() or true in [!box.shown for box in now.boxes] { return "" }
  # Every time is over. One more sweep has to go on with whatever is left.
  let last = judged(now, view(now, ""), "")
  return "" when last.ledger != now.ledger or ! last.deeds.is_empty()
  if !now.boxes.is_empty() or !now.disks.is_empty() { return "something is left that costs money" }
  if compute_lease.open(now.ledger).is_empty() { "" } else { "a lease is left of nothing" }
}

proc look(setting: Any, state: Any) -> Result[explore.Look, Error] {
  let now = state.require(State)?
  let next = events_of(now, setting.require()?)
  let over = now.clock == LAST and compute_lease.open(now.ledger).is_empty() and !now.ledger.leases.is_empty()
  Ok(explore.Look(problem: wrong(now, RATES[-1]), over:, next:))
}

proc search(commands: Int, sweeps: Int, let_go = false, at_once = false, flaw = "") -> Result[explore.Search, Error] {
  let credit = cloud_budget.Credit(provider: PROVIDER, plan: "free", who: PROVIDER, recorded: start(), nanos: 1000 * DOLLAR, expires: start() + 300 * 86400, source: "its API")
  let first = State(clock: 0, commands: [Getter(name: f"w-00000{index}", doing: "reserve", offer: 0, again: false) for index in range(commands)], sweeps: [null for _ in range(sweeps)],
    boxes: [], disks: [], launches: [], ledger: cloud_budget.Ledger(leases: [], credits: [credit], reported: []), let_go: false)
  explore.explore([first], look, Setting(flaw:, let_go:, at_once:))
}

pure whole(found: explore.Search) -> Bool {
  found.complete and found.over > 0
}

# Every request can be lost, arrive late or be answered, and everything can stop anywhere, also a sweep between what it sees and what it decides.
test one_command_is_released_and_swept_in_every_order {
  let found = search(1, 1, let_go: true)?
  assert whole(found), explore.told(found)
}

test two_sweeps_at_once_do_no_harm {
  let found = search(1, 2)?
  assert whole(found), explore.told(found)
}

# The budget has room for the dearer machine once.
test two_commands_at_once_stay_within_the_budget {
  let found = search(2, 1, at_once: true)?
  assert whole(found), explore.told(found)
}

# Without one of the rules the same search finds what goes wrong.
test every_rule_is_needed {
  let cases = [
    {flaw: "each looks before the other has written", commands: 2, sweeps: 0, problem: "more is spent than the budget allows"},
    {flaw: "another offer is tried after a lost answer", commands: 1, sweeps: 0, problem: "more is spent than the budget allows"},
    {flaw: "what is not shown is taken for gone", commands: 1, sweeps: 1, problem: "nobody knows of a machine"},
    {flaw: "a lease ends by the clock", commands: 1, sweeps: 1, problem: "nobody knows of a machine"},
  ]
  for one in cases {
    let found = search(one.commands, one.sweeps, flaw: one.flaw)?
    assert found.problem == one.problem, f"{one.flaw}: {explore.told(found)}"
  }
}
