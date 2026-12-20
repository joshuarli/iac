use cloud
use fake_google

# The changes that give an instance another boot disk, as every order of events that can happen to them: each can be interrupted anywhere, and what
# was sent for one can arrive during a later one. What to do next, what is looked at before it is sent and what is written down are the engine's own,
# and what a request does is decided by the pretended Google. Time passes in steps of four minutes. Google is taken to change lastStartTimestamp only
# when an instance runs, which its documentation does not say.

const PROJECT = "trial-project"
const PLACE = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/iac-trial-"
const STEP_MS = 240000
# How long a request can be on its way, and how long Google remembers the ID of one, in those steps. Google promises neither.
const ON_ITS_WAY = 2
const REMEMBERED = 5
# No rule tells later ages apart.
const OLD = 6

# The requests for one change. coming: the ages of those on their way. seen: how long ago Google did it, or -1.
type Ticket = {step: cloud.Step, coming: List[Int], seen: Int, open: Bool}
# at: what the process is doing; "idle" if none is running. told: the age of what Google last told it, where that matters. intent: the age of the change that is written
# down, or -1. again: whether it was interrupted. kept: what is recorded of the instance. goal: the disk that is declared, the new one without Secure Boot. ought: whether the instance is meant to run, which is "on", "off" or,
# if both are right, "any". deeds: how often others may still change the declaration or the disk. switches: how often they may still start or stop the instance. follow_all: whether requests are followed that can no longer do anything.
# label: whether a label that Google has is declared, "declared", can come to be, "later", or neither, "never".
type State = {at: Str, told: Int, intent: Int, again: Bool, kept: cloud.Recorded, machine: Map[Any], tickets: List[Ticket], goal: Str, label: Str, ought: Str, deeds: Int, switches: Int, follow_all: Bool, harm: Str}
type Event = {name: Str, then: State}
# What the engine would do now. recorded: what it would record of the instance before that. early: whether it would delete the other disk, if that were
# no longer declared, before the instance has run with the one that is.
type Next = {refused: Bool, steps: List[cloud.Step], recorded: cloud.Recorded, early: Bool}

pure older(age: Int) -> Int {
  if age < 0 or age >= OLD { age } else { age + 1 }
}

pure fields_with(disk: Str, tied: Bool) -> Map[Any] {
  {disks: [{source: PLACE + disk, boot: true, autoDelete: tied}], shieldedInstanceConfig: {enableSecureBoot: disk == "old"}}
}

# A field that Google has from the beginning. Declaring it changes only what is recorded.
const LABELS = {use: "trial"}

pure disk(name: Str) -> cloud.Resource {
  let fields: Map[Any] = {sizeGb: "10", type: "x/pd-standard"}
  cloud.Resource(kind: cloud.Disk, location: "zones/z-1", name: f"iac-trial-{name}", protected: false, detach: "", archive: null, costs: ["10 GB pd-standard"], fields:)
}

pure owing(item: cloud.Recorded, restart: Str?) -> cloud.Recorded {
  {...item, restart: restart}
}

pure last_start(fields: Map[Any]) -> Str {
  cloud.text(fields.get("lastStartTimestamp") ?? null)
}

# When the instance was last started matters only as far as it is the same time or another one, so equal states get equal names for them.
pure renamed(now: State) -> State {
  let restart = now.kept.restart
  let others = (if restart == null { [] } else { [restart] }) + [last_start(ticket.step.body) for ticket in now.tickets if "lastStartTimestamp" in ticket.step.body]
  var names: Map[Str] = {[last_start(now.machine)]: "time 0"}
  for time in others { if time not in names { names[time] = f"time {names.len()}" } }
  var tickets: List[Ticket] = []
  for ticket in now.tickets {
    let time = names.get(last_start(ticket.step.body)) ?? ""
    tickets += [if "lastStartTimestamp" in ticket.step.body { Ticket(step: {...ticket.step, body: ticket.step.body.set("lastStartTimestamp", time)}, coming: ticket.coming, seen: ticket.seen, open: ticket.open) } else { ticket }]
  }
  {...now, machine: now.machine.set("lastStartTimestamp", "time 0"), kept: owing(now.kept, if restart == null { null } else { names.get(restart) ?? "" }), tickets: tickets}
}

pure planned(schema: Map[Any], now: State, flaw: Str) -> Next {
  let both = [disk("old"), disk("new")]
  let plain = fields_with(now.goal, false)
  let fields = if now.label == "declared" { plain.set("labels", LABELS) } else { plain }
  let machine = cloud.Resource(kind: cloud.Instance, location: "zones/z-1", name: "iac-trial-vm", protected: false, detach: "", archive: null, costs: [""], fields:)
  var live: Map[Map[Any]] = {"instance/iac-trial-vm": now.machine}
  let unnoticed = flaw == "a start by hand is not noticed" and now.kept.restart != null
  var resources = [if unnoticed { owing(now.kept, last_start(now.machine)) } else { now.kept }]
  for item in both {
    let found: Map[Any] = {...item.fields, id: item.name}
    live[f"disk/{item.name}"] = found
    resources += [cloud.Recorded(kind: item.kind, location: item.location, name: item.name, id: item.name, protected: false, restart: null, fields: item.fields, settled: item.fields)]
  }
  let state = cloud.State(project: PROJECT, resources:, intent: null, abandoned: [])
  let observed = cloud.Live(resources: live, unseen: [])
  let early = match cloud.plan(schema, cloud.Declaration(project: PROJECT, resources: [disk(now.goal), machine], upload: null), state, observed) {
    Ok(plan) => true in [step.action == cloud.Delete and step.kind == cloud.Disk for step in plan.steps] and (!is_on(now.machine) or source_of(now.machine) != now.goal or true in [step.verb in ["stop", "detachDisk", "attachDisk", "updateShieldedInstanceConfig", "start"] for step in plan.steps])
    Err(_) => false
  }
  match cloud.plan(schema, cloud.Declaration(project: PROJECT, resources: both + [machine], upload: null), state, observed) {
    Ok(plan) => Next(refused: false, steps: plan.steps, recorded: instance_in(cloud.only_recorded(state, plan)), early:)
    Err(_) => {
      if flaw != "in between counts as done" or !is_between(now.machine) { return Next(refused: true, steps: [], recorded: now.kept, early:) }
      Next(refused: false, steps: [], recorded: if now.label == "declared" { {...owing(now.kept, null), fields: now.kept.fields.set("labels", LABELS)} } else { now.kept }, early:)
    }
  }
}

# The engine without one of its rules.
pure flawed(next: Next, flaw: Str) -> Next {
  if flaw == "not untied first" { return {...next, steps: [step for step in next.steps if step.verb != "setDiskAutoDelete"]} }
  if flaw == "started only after attaching" and [step.verb for step in next.steps] == ["start"] { return {...next, steps: []} }
  next
}

pure source_of(machine: Map[Any]) -> Str {
  for item in cloud.items_of(machine.get("disks") ?? null) { return cloud.text(cloud.object(item).get("source") ?? null).replace(PLACE, with: "") }
  ""
}

pure is_on(machine: Map[Any]) -> Bool {
  machine.get("status") == Ok("RUNNING")
}

# Whether Google is still starting or stopping the instance for someone.
pure is_between(machine: Map[Any]) -> Bool {
  cloud.text(machine.get("status") ?? null) in ["PROVISIONING", "STAGING", "STOPPING"]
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
  let result = fake_google.moved(now.machine, step.verb, device, step.body, [], "", "new")
  if result.problem != "" { return after }
  let wrong = step.verb == "detachDisk" and step.changes[0].from != PLACE + source_of(now.machine)
  let harm = if wrong { "another disk was taken off" } else if step.verb == "detachDisk" and is_tied(now.machine) { "a disk was taken off that could have been deleted" } else { "" }
  {...with_ticket(now, index, {...ticket, seen: 0}), machine: result.instance, harm: harm}
}

pure state_of(now: State) -> cloud.State {
  cloud.State(project: PROJECT, resources: [now.kept], intent: null, abandoned: [])
}

# The engine's records after a request of which it knows that it did nothing.
pure without_effect(now: State, flaw: Str) -> State {
  let steps = [ticket.step for ticket in now.tickets if ticket.open]
  if steps.is_empty() or flaw == "that it ran is not taken back" { now } else { {...now, kept: instance_in(cloud.without_effect(state_of(now), steps[0]))} }
}

pure unsettled_stop(now: State) -> Bool {
  true in [ticket.open and ticket.step.verb == "stop" and ticket.seen < 0 for ticket in now.tickets]
}

# Someone stops the instance, or asked for a start by which it now runs. Nothing can be promised to them if a request that does one of these is just
# arriving. Nor if the engine no longer knows whether it has sent its own stop, because nobody can tell then who stopped the instance.
pure switched(now: State, on: Bool) -> State {
  let doubt = is_arriving(now) or (!on and now.again and unsettled_stop(now))
  let machine = if on { now.machine.set("status", "RUNNING").set("lastStartTimestamp", "new") } else { now.machine.set("status", "STOPPING") }
  {...now, machine: machine, ought: if doubt { "any" } else if on { "on" } else { "off" }}
}

pure is_arriving(now: State) -> Bool {
  true in [ticket.step.verb in ["start", "stop"] and ticket.seen < 0 and !ticket.coming.is_empty() for ticket in now.tickets]
}

pure with_status(now: State, status: Str) -> State {
  {...now, machine: now.machine.set("status", status)}
}

# What happens to the instance without a request of the engine. A start that fails leaves it as it was before.
pure switches(now: State) -> List[Event] {
  let status = cloud.text(now.machine.get("status") ?? null)
  match status {
    "PROVISIONING" => [Event(name: "it gets a place", then: with_status(now, "STAGING"))]
    "STAGING" => [Event(name: "it runs", then: switched(now, true)), Event(name: "it does not start", then: with_status(now, "TERMINATED"))]
    "STOPPING" => [Event(name: "it has stopped", then: with_status(now, "TERMINATED"))]
    else => {
      if now.switches == 0 or source_of(now.machine) == "" { return [] }
      let fewer = now.switches - 1
      if is_on(now.machine) { return [Event(name: "someone stops it", then: {...switched(now, false), switches: fewer})] }
      [Event(name: "someone starts it", then: {...with_status(now, "PROVISIONING"), switches: fewer, ought: if is_arriving(now) { "any" } else { now.ought }})]
    }
  }
}

pure instance_in(state: cloud.State) -> cloud.Recorded {
  state.resources[0]
}

# Everything that can happen next. `next` is what the engine plans.
pure events(schema: Map[Any], now: State, next: Next, flaw: Str) -> List[Event] {
  var found = [Event(name: "minutes pass", then: {
    ...now, told: if now.at in ["told", "ready"] { older(now.told) } else { 0 }, intent: older(now.intent),
    tickets: kept_tickets([{...ticket, seen: older(ticket.seen), coming: [age + 1 for age in ticket.coming if age < ON_ITS_WAY]} for ticket in now.tickets], now.follow_all),
  })]
  for index in range(now.tickets.len()) {
    let ticket = now.tickets[index]
    for copy in range(ticket.coming.len()) {
      found += [Event(name: f"arrives: {ticket.step.verb}", then: arrived(now, index, copy, flaw))]
      found += [Event(name: f"is lost: {ticket.step.verb}", then: with_ticket(now, index, {...ticket, coming: without(ticket.coming, copy)}))]
    }
  }
  if now.at != "idle" { found += [Event(name: "the process is killed", then: if now.intent < 0 { closed(now) } else {
    # Whether the stop was sent is then not known any more.
    let doubt = now.ought == "off" and unsettled_stop(now)
    {...now, at: "idle", told: 0, again: true, ought: if doubt { "any" } else { now.ought }}
  })] }
  found += switches(now)
  let quiet = true not in [!ticket.coming.is_empty() for ticket in now.tickets]
  if now.deeds > 0 and now.at == "idle" {
    if now.intent < 0 { found += [Event(name: "the other disk is declared", then: {...now, deeds: now.deeds - 1, goal: if now.goal == "new" { "old" } else { "new" }})] }
    # While a request is on its way, nothing can keep it from meeting what someone else has just done.
    if quiet and !is_on(now.machine) and !is_between(now.machine) {
      found += [Event(name: "someone attaches the new disk by hand", then: {...now, deeds: now.deeds - 1, machine: now.machine.set("disks", [{source: PLACE + "new", boot: true, deviceName: "persistent-disk-0"}])})]
    }
  }
  if now.at == "idle" and now.intent < 0 and now.label == "later" { found += [Event(name: "a label is declared that Google has", then: {...now, label: "declared"})] }
  if now.at == "idle" and now.intent < 0 and next.recorded != now.kept { found += [Event(name: "only the records change", then: {...now, kept: next.recorded})] }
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
    } else { found += [Event(name: "it is not sent", then: if now.again { {...now, at: "idle", told: 0} } else { closed(without_effect(now, flaw)) })] }
    if !now.again { found += [Event(name: "Google refuses it", then: closed(without_effect(now, flaw)))] }
  }
  if now.at == "sent" and ticket.seen >= 0 { found += [Event(name: "Google answers", then: {...now, at: "done", told: 0})] }
  if now.at == "done" {
    let recorded = instance_in(cloud.done(schema, state_of(now), ticket.step, now.machine))
    let noted = if flaw == "that it ran is written down later" and ticket.step.verb == "stop" { owing(recorded, last_start(ticket.step.body)) } else { recorded }
    found += [Event(name: "it is recorded", then: {...closed(now), kept: noted})]
  }
  if now.at == "idle" and now.intent >= 0 {
    if known(ticket) { return found + [Event(name: "settle finds it done", then: {...now, at: "done", told: 0})] }
    let standing = f"{cloud.standing(0, now.intent * STEP_MS)}"
    if standing == "repeatable" { found += [Event(name: "settle finds nothing", then: {...now, at: "ready", told: 0})] }
    if standing == "over" or (standing == "waiting" and flaw == "abandoned early") or flaw == "planned over an open change" {
      found += [Event(name: "it is given up", then: closed(if is_on(now.machine) { without_effect(now, flaw) } else { now }))]
    }
  }
  found
}

# When nothing is open or on its way and the engine has nothing to do, the instance must have the disk that is declared, and run if it is meant to.
pure wrong(now: State, next: Next) -> Str {
  if now.harm != "" { return now.harm }
  if next.early { return "a disk would be deleted that the instance may have to go back to" }
  # Until Google is done with it, nothing can be done, and the engine says so.
  if is_between(now.machine) { return "" }
  if now.at != "idle" or now.intent >= 0 or !now.tickets.is_empty() { return "" }
  if next.refused { return "the engine refuses to go on" }
  if !next.steps.is_empty() { return "" }
  let runs = is_on(now.machine)
  if now.ought == "on" and !runs { return "the instance was left off" }
  if now.ought == "off" and runs { return "the instance was started" }
  if source_of(now.machine) != now.goal { return "the instance was left with another disk" }
  let secure = cloud.object(now.machine.get("shieldedInstanceConfig") ?? null).get("enableSecureBoot") == Ok(true)
  if secure != (now.goal == "old") { "Secure Boot was left as it was" } else { "" }
}

type Search = {states: Int, ended: Int, problem: Str, path: List[Str]}

# Visit every state that can be reached, nearest first, until something is wrong.
proc search(flaw: Str, ran: Bool, deeds: Int, switches: Int, label: Str) [fs, error] -> Result[Search, Error] {
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let fields = fields_with("old", true)
  let kept = cloud.Recorded(kind: cloud.Instance, location: "zones/z-1", name: "iac-trial-vm", id: "1", protected: false, restart: null, fields:, settled: fields)
  let machine: Map[Any] = {id: "1", status: if ran { "RUNNING" } else { "TERMINATED" }, disks: [{source: PLACE + "old", boot: true, autoDelete: true, deviceName: "persistent-disk-0"}], shieldedInstanceConfig: {enableSecureBoot: true}, labels: LABELS, lastStartTimestamp: "time 0"}
  let start = State(at: "idle", told: 0, intent: -1, again: false, kept:, machine:, tickets: [], goal: "new", label:, ought: if ran { "on" } else { "off" }, deeds:, switches:, follow_all: flaw == "a new ID each time", harm: "")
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
      var next = Next(refused: false, steps: [], recorded: now.kept, early: false)
      if now.at == "idle" and now.intent < 0 {
        let about = f"{now.goal} {now.label} {json.encode(now.kept)?} {json.encode(now.machine)?}"
        if about not in plans { plans[about] = flawed(planned(schema, now, flaw), flaw) }
        next = plans.get(about)?
      }
      let problem = wrong(now, next)
      if problem != "" { return Ok(Search(states: paths.len(), ended:, problem:, path:)) }
      if now.at == "idle" and now.intent < 0 and now.tickets.is_empty() and next.steps.is_empty() { ended += 1 }
      for event in events(schema, now, next, flaw) {
        let then = renamed(event.then)
        let key = json.encode(then)?
        if key in paths { continue }
        paths[key] = path + [event.name]
        reached += [then]
      }
    }
    frontier = reached
  }
  Ok(Search(states: paths.len(), ended:, problem: "", path: []))
}

proc holds_always(ran: Bool, deeds: Int = 0, switches: Int = 0, label: Str = "never") [fs, error] -> Result[Unit, Error] {
  let found = search("", ran, deeds, switches, label)?
  assert found.problem == "", f"{found.problem}: {found.path.join(", ")}"
  assert found.states > 1000 and found.ended > 0
  Ok()
}

test no_order_of_events_leaves_an_instance_off_or_takes_off_another_disk { |_ctx|
  for ran in [true, false] { holds_always(ran, deeds: 1)? }
}

test who_starts_or_stops_an_instance_that_runs_is_respected { |_ctx|
  holds_always(true, switches: 2)?
}

test who_starts_an_instance_that_is_off_is_respected { |_ctx|
  holds_always(false, switches: 1)?
}

test an_owed_start_outlives_a_change_of_the_records { |_ctx|
  holds_always(true, switches: 1, label: "later")?
}

type Case = {flaw: Str, problem: Str}

proc finds(cases: List[Case], ran: Bool, deeds: Int = 1, switches: Int = 0, label: Str = "never") [fs, error] -> Result[Unit, Error] {
  for case in cases {
    let found = search(case.flaw, ran, deeds, switches, label)?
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

test who_switches_an_instance_is_respected_only_because_of_two_rules { |_ctx|
  finds([
    {flaw: "that it ran is not taken back", problem: "the instance was started"},
    {flaw: "a start by hand is not noticed", problem: "the instance was started"},
  ], true, deeds: 0, switches: 2)?
}

# The start that was owed is forgotten when only the records change while someone else's start is under way, and that one then fails.
test an_owed_start_is_kept_only_because_nothing_is_planned_in_between { |_ctx|
  finds([{flaw: "in between counts as done", problem: "the instance was left off"}], true, deeds: 0, switches: 1, label: "later")?
}

# A copy that comes late stops an instance that runs again, as above, and one that is off loses its new disk.
test a_late_request_would_take_off_the_new_disk { |_ctx|
  finds([
    {flaw: "a new ID each time", problem: "another disk was taken off"},
    {flaw: "abandoned early", problem: "another disk was taken off"},
    {flaw: "planned over an open change", problem: "another disk was taken off"},
  ], false)?
}
