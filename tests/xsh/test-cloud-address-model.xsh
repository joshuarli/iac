use cloud
use explore
use fake_google

# Taking an external IPv4 address away from an instance and giving it one, as every order of events that can happen to that: each can be interrupted
# anywhere, others change the address in between, and what was sent for one can arrive during a later one. What to do next, what is looked at before
# it is sent and what is recorded are the engine's own. Time passes in steps of four minutes.

const PROJECT = "trial-project"
const STEP_MS = 240000
# How long a request can be on its way, and how long Google remembers the ID of one, in those steps. Google promises neither.
const ON_ITS_WAY = 2
const REMEMBERED = 5
# No rule tells later ages apart.
const OLD = 6
const SIX = "2001:db8::1"

# The requests for one change. coming: the ages of those on their way. seen: how long ago Google did it, or -1.
type Ticket = {step: cloud.Step, coming: List[Int], seen: Int, open: Bool}
# at: what the process is doing; "idle" if none is running. told: the age of what Google last told it. intent: the age of the change that is written
# down, or -1. again: whether it was interrupted. wanted: whether an address is declared. deeds: how often others may still change that or the address.
type State = {at: Str, told: Int, intent: Int, again: Bool, kept: cloud.Recorded, address: Str, tickets: List[Ticket], wanted: Bool, deeds: Int, harm: Str}

pure older(age: Int) -> Int {
  if age < 0 or age >= OLD { age } else { age + 1 }
}

pure fields_with(address: Bool) -> Map[Any] {
  let entries: List[Any] = if address { [{type: "ONE_TO_ONE_NAT"}] } else { [] }
  {networkInterfaces: [{accessConfigs: entries}]}
}

pure machine_with(address: Str) -> Map[Any] {
  let six = [{name: "External IPv6", externalIpv6: SIX}]
  let wire: Map[Any] = {name: "nic0", ipv6AccessConfigs: six}
  {id: "1", status: "RUNNING", networkInterfaces: [if address == "" { wire } else { wire.set("accessConfigs", [{name: "External NAT", type: "ONE_TO_ONE_NAT", natIP: address}]) }]}
}

pure natted(machine: Map[Any], list: Str, field: Str) -> Str {
  for wire in cloud.items_of(machine.get("networkInterfaces") ?? null) { for entry in cloud.items_of(cloud.object(wire).get(list) ?? null) { return cloud.text(cloud.object(entry).get(field) ?? null) } }
  ""
}

pure state_of(now: State) -> cloud.State {
  cloud.State(project: PROJECT, resources: [now.kept], intent: null, abandoned: [])
}

type Next = {refused: Bool, steps: List[cloud.Step], recorded: cloud.Recorded}

pure planned(schema: Map[Any], now: State) -> Next {
  let costs = [""] + (if now.wanted { ["external IPv4 address"] } else { [] })
  let item = cloud.Resource(
    kind: cloud.Instance, location: "zones/z-1", name: "iac-trial-vm", protected: true, detach: "", archive: null, costs:, external_ipv4: "", internal_only: "",
    fields: fields_with(now.wanted),
  )
  let observed = cloud.Live(resources: {"instance/iac-trial-vm": machine_with(now.address)}, unseen: [])
  match cloud.plan(schema, cloud.Declaration(project: PROJECT, resources: [item], upload: null), state_of(now), observed) {
    Ok(plan) => Next(refused: false, steps: plan.steps, recorded: cloud.only_recorded(state_of(now), plan).resources[0])
    Err(_) => Next(refused: true, steps: [], recorded: now.kept)
  }
}

# An address that nothing here knows yet.
pure another(now: State) -> Str {
  let used = [now.address] + [cloud.text(change.from) for ticket in now.tickets for change in ticket.step.changes]
  [address for address in ["192.0.2.1", "192.0.2.2", "192.0.2.3", "192.0.2.4"] if address not in used][0]
}

pure known(ticket: Ticket) -> Bool {
  ticket.seen >= 0 and ticket.seen <= REMEMBERED
}

pure left_of(tickets: List[Ticket]) -> List[Ticket] {
  [ticket for ticket in tickets if ticket.open or !ticket.coming.is_empty()]
}

pure with_ticket(now: State, index: Int, ticket: Ticket) -> State {
  {...now, tickets: left_of([if other == index { ticket } else { now.tickets[other] } for other in range(now.tickets.len())])}
}

pure closed(now: State) -> State {
  {...now, at: "idle", told: 0, intent: -1, again: false, tickets: left_of([{...ticket, open: false} for ticket in now.tickets])}
}

pure without(ages: List[Int], index: Int) -> List[Int] {
  [ages[other] for other in range(ages.len()) if other != index]
}

pure arrived(now: State, index: Int, copy: Int, flaw: Str) -> State {
  let ticket = {...now.tickets[index], coming: without(now.tickets[index].coming, copy)}
  if known(ticket) and flaw != "a new ID each time" { return with_ticket(now, index, ticket) }
  let step = ticket.step
  if step.verb == "addAccessConfig" { return if now.address != "" { with_ticket(now, index, ticket) } else { {...with_ticket(now, index, {...ticket, seen: 0}), address: another(now)} } }
  let left = fake_google.closed(machine_with(now.address), cloud.text(step.body.get("networkInterface") ?? null), cloud.text(step.body.get("accessConfig") ?? null))
  let harm = if natted(left, "ipv6AccessConfigs", "externalIpv6") != SIX { "the IPv6 address was taken away" } else if now.address not in ["", cloud.text(step.changes[1].from)] { "another address was taken away" } else { "" }
  if now.address == "" { return with_ticket(now, index, ticket) }
  {...with_ticket(now, index, {...ticket, seen: 0}), address: natted(left, "accessConfigs", "natIP"), harm: harm}
}

# Everything that can happen next. `next` is what the engine plans.
pure events(schema: Map[Any], now: State, next: Next, flaw: Str) -> List[explore.Event] {
  var found = [explore.Event(name: "minutes pass", then: {
    ...now, told: if now.at in ["told", "ready"] { older(now.told) } else { 0 }, intent: older(now.intent),
    tickets: left_of([{...ticket, seen: older(ticket.seen), coming: [age + 1 for age in ticket.coming if age < ON_ITS_WAY]} for ticket in now.tickets]),
  })]
  for index in range(now.tickets.len()) {
    let ticket = now.tickets[index]
    for copy in range(ticket.coming.len()) {
      found += [explore.Event(name: f"arrives: {ticket.step.verb}", then: arrived(now, index, copy, flaw))]
      found += [explore.Event(name: f"is lost: {ticket.step.verb}", then: with_ticket(now, index, {...ticket, coming: without(ticket.coming, copy)}))]
    }
  }
  if now.at != "idle" { found += [explore.Event(name: "the process is killed", then: if now.intent < 0 { closed(now) } else { {...now, at: "idle", told: 0, again: true} })] }
  # While a request is on its way, nothing can keep it from meeting what someone else has just done.
  let quiet = true not in [!ticket.coming.is_empty() for ticket in now.tickets]
  if now.deeds > 0 and now.at == "idle" {
    let fewer = {...now, deeds: now.deeds - 1}
    if now.intent < 0 { found += [explore.Event(name: "the declaration changes", then: {...fewer, wanted: !now.wanted})] }
    if quiet { found += [explore.Event(name: "someone gives it another address", then: {...fewer, address: another(now)}), explore.Event(name: "someone takes the address away", then: {...fewer, address: ""})] }
  }
  if now.at == "idle" and now.intent < 0 and next.recorded != now.kept { found += [explore.Event(name: "only the records change", then: {...now, kept: next.recorded})] }
  if now.at == "idle" and now.intent < 0 and !next.steps.is_empty() {
    found += [explore.Event(name: f"Google is asked for the time: {next.steps[0].verb}", then: {...now, at: "told", told: 0, tickets: now.tickets + [Ticket(step: next.steps[0], coming: [], seen: -1, open: true)]})]
  }
  let mine = [index for index in range(now.tickets.len()) if now.tickets[index].open]
  if mine.is_empty() { return found }
  let index = mine[0]
  let ticket = now.tickets[index]
  let machine = machine_with(now.address)
  if now.at == "told" { found += [explore.Event(name: "it is written down", then: {...now, at: "ready", intent: now.told})] }
  if now.at == "ready" and ticket.coming.len() < 2 and !cloud.outdated(0, now.told * STEP_MS) {
    let changed = if flaw == "not compared before sending" { [] } else { cloud.changed_since(ticket.step, machine) + cloud.blocking(ticket.step, machine) }
    if changed.is_empty() {
      found += [explore.Event(name: f"it is sent: {ticket.step.verb}", then: with_ticket({...now, at: "sent", told: 0}, index, {...ticket, coming: ticket.coming + [0]}))]
    } else { found += [explore.Event(name: "it is not sent", then: if now.again { {...now, at: "idle", told: 0} } else { closed(now) })] }
  }
  if now.at == "sent" and ticket.seen >= 0 { found += [explore.Event(name: "Google answers", then: {...now, at: "done", told: 0})] }
  if now.at == "done" { found += [explore.Event(name: "it is recorded", then: {...closed(now), kept: cloud.done(schema, state_of(now), ticket.step, machine).resources[0]})] }
  if now.at == "idle" and now.intent >= 0 {
    if known(ticket) { return found + [explore.Event(name: "settle finds it done", then: {...now, at: "done", told: 0})] }
    let standing = cloud.standing(0, now.intent * STEP_MS)
    if standing == cloud.Repeatable { found += [explore.Event(name: "settle finds nothing", then: {...now, at: "ready", told: 0})] }
    if standing == cloud.Over or (standing == cloud.Waiting and flaw == "abandoned early") or flaw == "planned over an open change" { found += [explore.Event(name: "it is given up", then: closed(now))] }
  }
  found
}

# When nothing is open or on its way and the engine has nothing to do, there is an external IPv4 address exactly if one is declared.
pure wrong(now: State, next: Next) -> Str {
  if now.harm != "" { return now.harm }
  if now.at != "idle" or now.intent >= 0 or !now.tickets.is_empty() { return "" }
  if next.refused { return "the engine refuses to go on" }
  if !next.steps.is_empty() or now.wanted == (now.address != "") { return "" }
  if now.wanted { "it was left without the address" } else { "an address was left that costs money" }
}

type Setting = {schema: Map[Any], flaw: Str}

proc look(setting: Any, state: Any) [error] -> Result[explore.Look, Error] {
  let {schema, flaw} = setting.require(Setting)?
  let now = state.require(State)?
  let resting = now.at == "idle" and now.intent < 0
  let next = if resting { planned(schema, now) } else { Next(refused: false, steps: [], recorded: now.kept) }
  Ok(explore.Look(problem: wrong(now, next), over: resting and now.tickets.is_empty() and next.steps.is_empty(), next: events(schema, now, next, flaw)))
}

proc search(flaw: Str) [fs, error] -> Result[explore.Search, Error] {
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let fields = fields_with(true)
  let kept = cloud.Recorded(kind: cloud.Instance, location: "zones/z-1", name: "iac-trial-vm", id: "1", protected: true, restart: null, fields:, settled: machine_with("192.0.2.1"))
  explore.explore([State(at: "idle", told: 0, intent: -1, again: false, kept:, address: "192.0.2.1", tickets: [], wanted: false, deeds: 2, harm: "")], look, Setting(schema:, flaw:))
}

test no_order_of_events_takes_away_another_address_or_leaves_one { |_ctx|
  let found = search("")?
  assert found.complete and found.states > 1000 and found.over > 0, explore.told(found)
}

# The model is worth something only if it finds what each rule of the engine is there for.
test each_rule_of_taking_an_address_away_is_needed { |_ctx|
  for flaw in ["not compared before sending", "a new ID each time", "abandoned early", "planned over an open change"] {
    let found = search(flaw)?
    assert found.problem == "another address was taken away", f"{flaw}: {explore.told(found)}"
  }
}
