use cloud
use fake_google

# The changes that give an instance another boot disk, as every order of events that can happen to them: each can be interrupted anywhere, and what
# was sent for one can arrive during a later one. What to do next, what is looked at before it is sent and what is written down are the engine's own,
# and what a request does is decided by the pretended Google. Time passes in steps of four minutes.

const PROJECT = "trial-project"
const PLACE = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/"
const STEP_MS = 240000
# How long a request can be on its way, and how long Google remembers the ID of one, in those steps. Google promises neither.
const ON_ITS_WAY = 2
const REMEMBERED = 5
# No rule tells later ages apart.
const OLD = 6

# The requests for one change. coming: the ages of those on their way. seen: how long ago Google did it, or -1.
type Ticket = {step: cloud.Step, coming: List[Int], seen: Int, open: Bool}
# at: what the process is doing; "idle" if none is running. told: the age of what Google last told it. intent: the age of the change that is written
# down, or -1. again: whether it was interrupted. kept: what is recorded of the instance. goal: the disk that is declared. ran: whether the instance ran at first. deeds: what others may
# still do, which is to change the declaration or to change the disk by hand. follow_all: whether requests are followed that can no longer do anything.
type State = {at: Str, told: Int, intent: Int, again: Bool, kept: cloud.Recorded, machine: Map[Any], tickets: List[Ticket], goal: Str, ran: Bool, deeds: Int, follow_all: Bool, harm: Str}
type Event = {name: Str, then: State}
# What the engine would do now.
type Next = {refused: Bool, steps: List[cloud.Step]}

pure older(age: Int) -> Int {
  if age < 0 or age >= OLD { age } else { age + 1 }
}

pure fields_with(disk: Str, tied: Bool) -> Map[Any] {
  {disks: [{source: PLACE + disk, boot: true, autoDelete: tied}]}
}

pure disk(name: Str) -> cloud.Resource {
  let fields: Map[Any] = {sizeGb: "10", type: "x/pd-standard"}
  cloud.Resource(kind: cloud.Disk, location: "zones/z-1", name:, protected: false, detach: "", archive: null, costs: ["10 GB pd-standard"], fields:)
}

pure planned(schema: Map[Any], now: State) -> Next {
  let disks = [disk("old"), disk("new")]
  let machine = cloud.Resource(kind: cloud.Instance, location: "zones/z-1", name: "iac-trial-vm", protected: false, detach: "", archive: null, costs: [""], fields: fields_with(now.goal, false))
  var live: Map[Map[Any]] = {"instance/iac-trial-vm": now.machine}
  var resources = [now.kept]
  for item in disks {
    let found: Map[Any] = {...item.fields, id: item.name}
    live[f"disk/{item.name}"] = found
    resources += [cloud.Recorded(kind: item.kind, location: item.location, name: item.name, id: item.name, protected: false, restart: false, fields: item.fields, settled: item.fields)]
  }
  let state = cloud.State(project: PROJECT, resources:, intent: null, abandoned: [])
  match cloud.plan(schema, cloud.Declaration(project: PROJECT, resources: disks + [machine], upload: null), state, cloud.Live(resources: live, unseen: [])) {
    Ok(plan) => Next(refused: false, steps: plan.steps)
    Err(_) => Next(refused: true, steps: [])
  }
}

# The engine without one of its rules.
pure flawed(next: Next, flaw: Str) -> Next {
  if flaw == "not untied first" { return {...next, steps: [step for step in next.steps if step.verb != "setDiskAutoDelete"]} }
  if flaw == "started only after attaching" and [step.verb for step in next.steps] == ["start"] { return {...next, steps: []} }
  next
}

pure source_of(machine: Map[Any]) -> Str {
  for item in cloud.items_of(machine.get("disks") ?? null) { return cloud.text(cloud.object(item).get("source") ?? null).split("/")[-1] }
  ""
}

pure is_tied(machine: Map[Any]) -> Bool {
  true in [cloud.object(item).get("autoDelete") == Ok(true) for item in cloud.items_of(machine.get("disks") ?? null)]
}

pure without(ages: List[Int], index: Int) -> List[Int] {
  [ages[other] for other in range(ages.len()) if other != index]
}

# Whether Google will still know the ID of a request when the last copy of it arrives, so that none of them can do anything.
pure inert(ticket: Ticket) -> Bool {
  ticket.seen >= 0 and true not in [ticket.seen + ON_ITS_WAY - age > REMEMBERED for age in ticket.coming]
}

# Only what can still be asked about or do something matters. `follow_all` keeps the rest too.
pure kept_tickets(tickets: List[Ticket], follow_all: Bool) -> List[Ticket] {
  [ticket for ticket in tickets if ticket.open or (!ticket.coming.is_empty() and (follow_all or !inert(ticket)))]
}

pure with_ticket(now: State, index: Int, ticket: Ticket) -> State {
  {...now, tickets: kept_tickets([if other == index { ticket } else { now.tickets[other] } for other in range(now.tickets.len())], now.follow_all)}
}

pure closed(now: State) -> State {
  {...now, at: "idle", told: 0, intent: -1, again: false, tickets: kept_tickets([{...ticket, open: false} for ticket in now.tickets], now.follow_all)}
}

# Google forgets the ID of a request and the operation that it started at the same time.
pure known(ticket: Ticket) -> Bool {
  ticket.seen >= 0 and ticket.seen <= REMEMBERED
}

pure arrived(now: State, index: Int, copy: Int, flaw: Str) -> State {
  let ticket = {...now.tickets[index], coming: without(now.tickets[index].coming, copy)}
  let after = with_ticket(now, index, ticket)
  if known(ticket) and flaw != "a new ID each time" { return after }
  let step = ticket.step
  let device = cloud.text(step.body.get("deviceName") ?? null)
  if step.verb == "setDiskAutoDelete" {
    let disks = [cloud.object(item).remove("autoDelete") for item in cloud.items_of(now.machine.get("disks") ?? null)]
    return {...with_ticket(now, index, {...ticket, seen: 0}), machine: now.machine.set("disks", disks)}
  }
  let result = fake_google.moved(now.machine, step.verb, device, step.body, [], "")
  if result.problem != "" { return after }
  let wrong = step.verb == "detachDisk" and step.changes[0].from != PLACE + source_of(now.machine)
  let harm = if wrong { "another disk was taken off" } else if step.verb == "detachDisk" and is_tied(now.machine) { "a disk was taken off that could have been deleted" } else { "" }
  {...with_ticket(now, index, {...ticket, seen: 0}), machine: result.instance, harm: harm}
}

pure state_of(now: State) -> cloud.State {
  cloud.State(project: PROJECT, resources: [now.kept], intent: null, abandoned: [])
}

pure instance_in(state: cloud.State) -> cloud.Recorded {
  state.resources[0]
}

# Everything that can happen next. `next` is what the engine plans.
pure events(schema: Map[Any], now: State, next: Next, flaw: Str) -> List[Event] {
  var found = [Event(name: "minutes pass", then: {
    ...now, told: older(now.told), intent: older(now.intent),
    tickets: kept_tickets([{...ticket, seen: older(ticket.seen), coming: [age + 1 for age in ticket.coming if age < ON_ITS_WAY]} for ticket in now.tickets], now.follow_all),
  })]
  for index in range(now.tickets.len()) {
    let ticket = now.tickets[index]
    for copy in range(ticket.coming.len()) {
      found += [Event(name: f"arrives: {ticket.step.verb}", then: arrived(now, index, copy, flaw))]
      found += [Event(name: f"is lost: {ticket.step.verb}", then: with_ticket(now, index, {...ticket, coming: without(ticket.coming, copy)}))]
    }
  }
  if now.at != "idle" { found += [Event(name: "the process is killed", then: if now.intent < 0 { closed(now) } else { {...now, at: "idle", told: 0, again: true} })] }
  let quiet = true not in [!ticket.coming.is_empty() for ticket in now.tickets]
  if now.deeds > 0 and now.at == "idle" {
    if now.intent < 0 { found += [Event(name: "the other disk is declared", then: {...now, deeds: now.deeds - 1, goal: if now.goal == "new" { "old" } else { "new" }})] }
    # While a request is on its way, nothing can keep it from meeting what someone else has just done.
    if quiet and now.machine.get("status") == Ok("TERMINATED") {
      found += [Event(name: "someone attaches the new disk by hand", then: {...now, deeds: now.deeds - 1, machine: now.machine.set("disks", [{source: PLACE + "new", boot: true, deviceName: "persistent-disk-0"}])})]
    }
  }
  if now.at == "idle" and now.intent < 0 and !next.steps.is_empty() {
    found += [Event(name: f"Google is asked for the time: {next.steps[0].verb}", then: {...now, at: "told", told: 0, tickets: now.tickets + [Ticket(step: next.steps[0], coming: [], seen: -1, open: true)]})]
  }
  let mine = [index for index in range(now.tickets.len()) if now.tickets[index].open]
  if mine.is_empty() { return found }
  let index = mine[0]
  let ticket = now.tickets[index]
  if now.at == "told" {
    let written = instance_in(cloud.written_down(state_of(now), cloud.Intent(request: "", at: 0, step: ticket.step)))
    found += [Event(name: "it is written down", then: {...now, at: "ready", intent: now.told, kept: if flaw == "that it ran is written down later" { now.kept } else { written }})]
  }
  if now.at == "ready" and ticket.coming.len() < 2 and !cloud.outdated(0, now.told * STEP_MS) {
    let changed = if flaw == "not compared before sending" { [] } else { cloud.changed_since(ticket.step, now.machine) }
    let blocked = if flaw in ["not compared before sending", "not untied first"] { [] } else { cloud.blocking(ticket.step, now.machine) }
    if (changed + blocked).is_empty() {
      found += [Event(name: f"it is sent: {ticket.step.verb}", then: with_ticket({...now, at: "sent", told: 0}, index, {...ticket, coming: ticket.coming + [0]}))]
    } else { found += [Event(name: "it is not sent", then: if now.again { {...now, at: "idle", told: 0} } else { closed(now) })] }
  }
  if now.at == "sent" and ticket.seen >= 0 { found += [Event(name: "Google answers", then: {...now, at: "done", told: 0})] }
  if now.at == "done" {
    let recorded = instance_in(cloud.done(schema, state_of(now), ticket.step, now.machine))
    let noted = if flaw == "that it ran is written down later" and ticket.step.verb == "stop" { {...recorded, restart: true} } else { recorded }
    found += [Event(name: "it is recorded", then: {...closed(now), kept: noted})]
  }
  if now.at == "idle" and now.intent >= 0 {
    if known(ticket) { return found + [Event(name: "settle finds it done", then: {...now, at: "done", told: 0})] }
    let standing = f"{cloud.standing(0, now.intent * STEP_MS)}"
    if standing == "repeatable" { found += [Event(name: "settle finds nothing", then: {...now, at: "ready", told: 0})] }
    if standing == "over" or (standing == "waiting" and flaw == "abandoned early") or flaw == "planned over an open change" {
      found += [Event(name: "it is given up", then: closed(now))]
    }
  }
  found
}

# When nothing is open or on its way and the engine has nothing to do, the instance must have the disk that is declared, and run if it ran before.
pure wrong(now: State, next: Next) -> Str {
  if now.harm != "" { return now.harm }
  if now.at != "idle" or now.intent >= 0 or !now.tickets.is_empty() { return "" }
  if next.refused { return "the engine refuses to go on" }
  if !next.steps.is_empty() { return "" }
  let runs = now.machine.get("status") == Ok("RUNNING")
  if now.ran and !runs { return "the instance was left off" }
  if runs and !now.ran { return "the instance was started" }
  if source_of(now.machine) != now.goal { "the instance was left with another disk" } else { "" }
}

type Search = {states: Int, ended: Int, problem: Str, path: List[Str]}

# Visit every state that can be reached, nearest first, until something is wrong.
proc search(flaw: Str, ran: Bool, deeds: Int) [fs, error] -> Result[Search, Error] {
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let fields = fields_with("old", true)
  let kept = cloud.Recorded(kind: cloud.Instance, location: "zones/z-1", name: "iac-trial-vm", id: "1", protected: false, restart: false, fields:, settled: fields)
  let machine: Map[Any] = {id: "1", status: if ran { "RUNNING" } else { "TERMINATED" }, disks: [{source: PLACE + "old", boot: true, autoDelete: true, deviceName: "persistent-disk-0"}]}
  let start = State(at: "idle", told: 0, intent: -1, again: false, kept:, machine:, tickets: [], goal: "new", ran:, deeds:, follow_all: flaw == "a new ID each time", harm: "")
  var paths: Map[List[Str]] = {}
  # What is planned follows from the records, the instance and the declaration.
  var plans: Map[Next] = {}
  paths[json.encode(start)?] = []
  var frontier = [start]
  var ended = 0
  while !frontier.is_empty() {
    var reached: List[State] = []
    for now in frontier {
      let path = paths.get(json.encode(now)?)?
      var next = Next(refused: false, steps: [])
      if now.at == "idle" and now.intent < 0 {
        let about = f"{now.goal} {json.encode(now.kept)?} {json.encode(now.machine)?}"
        if about not in plans { plans[about] = flawed(planned(schema, now), flaw) }
        next = plans.get(about)?
      }
      let problem = wrong(now, next)
      if problem != "" { return Ok(Search(states: paths.len(), ended:, problem:, path:)) }
      if now.at == "idle" and now.intent < 0 and now.tickets.is_empty() and next.steps.is_empty() { ended += 1 }
      for event in events(schema, now, next, flaw) {
        let key = json.encode(event.then)?
        if key in paths { continue }
        paths[key] = path + [event.name]
        reached += [event.then]
      }
    }
    frontier = reached
  }
  Ok(Search(states: paths.len(), ended:, problem: "", path: []))
}

test no_order_of_events_leaves_an_instance_off_or_takes_off_another_disk { |_ctx|
  for ran in [true, false] {
    let found = search("", ran, 1)?
    assert found.problem == "", f"{found.problem}: {found.path.join(", ")}"
    assert found.states > 10000 and found.ended > 0
  }
}

type Case = {flaw: Str, problem: Str}

proc finds(cases: List[Case], ran: Bool) [fs, error] -> Result[Unit, Error] {
  for case in cases {
    let found = search(case.flaw, ran, 1)?
    assert found.problem == case.problem, f"{case.flaw}: {found.problem}: {found.path.join(", ")}"
  }
  Ok()
}

# The model is worth something only if it finds what each rule of the engine is there for.
test each_rule_of_a_swap_is_needed { |_ctx|
  finds([
    {flaw: "that it ran is written down later", problem: "the instance was left off"},
    {flaw: "started only after attaching", problem: "the instance was left off"},
    {flaw: "not untied first", problem: "a disk was taken off that could have been deleted"},
    {flaw: "not compared before sending", problem: "another disk was taken off"},
    {flaw: "a new ID each time", problem: "the instance was left off"},
    {flaw: "abandoned early", problem: "the instance was left off"},
    {flaw: "planned over an open change", problem: "the instance was left off"},
  ], true)?
}

# A copy that comes late stops an instance that runs again, as above, and one that is off loses its new disk.
test a_late_request_would_take_off_the_new_disk { |_ctx|
  finds([
    {flaw: "a new ID each time", problem: "another disk was taken off"},
    {flaw: "abandoned early", problem: "another disk was taken off"},
    {flaw: "planned over an open change", problem: "another disk was taken off"},
  ], false)?
}
