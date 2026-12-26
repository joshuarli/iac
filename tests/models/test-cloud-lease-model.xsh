use cloud
use cloud_budget
use explore

# Two workers that are each to be made, to end and to be cleaned up, as every order of events that can happen to that, within a budget for one.
# What is admitted and what ends a lease are the engine's own. How a single request is settled is the subject of test-cloud-model.xsh, so here Google
# does the same request once, and nothing is given up while a request may still arrive.

const HOUR = 3600
const DISK = "disk"
const VM = "instance"

# stage: "new", then "disk" and "instance" while the request for each is written down, "made", "ending" while what is left is deleted, and "ended".
# coming: the requests on their way. did: what Google has made. vm: "", "running" or "stopped".
type Worker = {stage: Str, coming: List[Str], did: List[Str], disk: Bool, vm: Str}
type State = {workers: List[Worker], ledger: cloud_budget.Ledger, late: Bool}

pure start() -> Int {
  cloud_budget.start_of("2026-12") + 25 * 24 * HOUR
}

# Nothing tells later times apart than before and after a worker was to be gone.
pure clock(now: State) -> Int {
  if now.late { start() + 10 * HOUR } else { start() }
}

pure rules() -> cloud_budget.Policy {
  cloud_budget.Policy(provider: cloud_budget.GOOGLE, by_hand: true, reserve: 0, pocket: 0, late: 0, month: 10000000000, planned: 8500000000, export: "", days: cloud_budget.Days(price: 60, spot: 7, credit: 35), fixed: [], rate: 5000000)
}

pure items() -> List[cloud_budget.Item] {
  let vm = cloud_budget.Item(kind: VM, location: "zones/z-1", name: "iac-trial-arm", machine: "n4a-standard-8", list: 110448000, most: 308000000, lasts: 9 * HOUR, why: cloud.Adds, problems: [])
  [{...vm, kind: DISK, machine: "", list: 3287670, most: 3287670, lasts: 0}, vm]
}

pure is_leased(now: State, index: Int, kind: Str) -> Bool {
  true in [lease.kind == kind and lease.directory == f"{index}" and lease.released == null for lease in now.ledger.leases]
}

pure exists(worker: Worker, kind: Str) -> Bool {
  if kind == DISK { worker.disk } else { worker.vm != "" }
}

pure with_worker(now: State, index: Int, worker: Worker) -> State {
  {...now, workers: [if other == index { worker } else { now.workers[other] } for other in range(now.workers.len())]}
}

pure without(words: List[Str], word: Str) -> List[Str] {
  [other for other in words if other != word]
}

# What a request does when it arrives. Deleting what is gone does nothing.
pure arrived(worker: Worker, request: Str) -> Worker {
  let after = {...worker, coming: without(worker.coming, request)}
  match request {
    "disk" => if DISK in worker.did { after } else { {...after, did: worker.did + [DISK], disk: true} }
    "instance" => if VM in worker.did or !worker.disk { after } else { {...after, did: worker.did + [VM], vm: "running"} }
    "delete instance" => {...after, vm: ""}
    else => if worker.vm == "" { {...after, disk: false} } else { after }
  }
}

pure requested(now: State, index: Int, flaw: Str) -> Result[cloud_budget.Ledger, cloud.CloudError] {
  if flaw != "each looks before the other has written" { return cloud_budget.admitted(rules(), now.ledger, f"{index}", "trial-project", items(), 9, clock(now)) }
  let alone = cloud_budget.admitted(rules(), {...now.ledger, leases: []}, f"{index}", "trial-project", items(), 9, clock(now))?
  Ok({...now.ledger, leases: now.ledger.leases + alone.leases})
}

pure events_of(now: State, index: Int, flaw: Str) -> List[explore.Event] {
  let worker = now.workers[index]
  var found: List[explore.Event] = []
  for request in worker.coming {
    found += [explore.Event(name: f"{index}: arrives: {request}", then: with_worker(now, index, arrived(worker, request)))]
    found += [explore.Event(name: f"{index}: is lost: {request}", then: with_worker(now, index, {...worker, coming: without(worker.coming, request)}))]
  }
  if worker.vm == "running" {
    # The end of its time and a preemption are the same if Google deletes it, and its disk goes with it.
    found += [explore.Event(name: f"{index}: Google deletes it", then: with_worker(now, index, {...worker, vm: "", disk: false}))]
    found += [explore.Event(name: f"{index}: it is stopped", then: with_worker(now, index, {...worker, vm: "stopped"}))]
  }
  if worker.stage == "new" { if let Ok(ledger) = requested(now, index, flaw) { found += [explore.Event(name: f"{index}: is admitted", then: {...with_worker(now, index, {...worker, stage: DISK}), ledger: ledger})] } }
  if worker.stage in [DISK, VM] {
    if worker.stage in worker.did { found += [explore.Event(name: f"{index}: is recorded: {worker.stage}", then: with_worker(now, index, {...worker, stage: if worker.stage == DISK { VM } else { "made" }}))] } else if worker.stage not in worker.coming {
      found += [explore.Event(name: f"{index}: is sent: {worker.stage}", then: with_worker(now, index, {...worker, coming: worker.coming + [worker.stage]}))]
      found += [explore.Event(name: f"{index}: is given up: {worker.stage}", then: with_worker(now, index, {...worker, stage: "ending"}))]
    }
  }
  if worker.stage == "made" { found += [explore.Event(name: f"{index}: is no longer declared", then: with_worker(now, index, {...worker, stage: "ending"}))] }
  if worker.stage == "ending" {
    let next = if worker.vm != "" { "delete instance" } else if worker.disk { "delete disk" } else { "" }
    if next == "" { if worker.coming.is_empty() { found += [explore.Event(name: f"{index}: nothing is left", then: with_worker(now, index, {...worker, stage: "ended"}))] } } else if next not in worker.coming {
      found += [explore.Event(name: f"{index}: is sent: {next}", then: with_worker(now, index, {...worker, coming: worker.coming + [next]}))]
    }
  }
  let is_open = worker.stage in [DISK, VM]
  for lease in now.ledger.leases {
    if lease.directory != f"{index}" or lease.released != null { continue }
    let gone = !exists(worker, lease.kind) or (flaw == "a stopped one is taken for gone" and worker.vm == "stopped")
    let asked = gone and (!is_open or flaw == "asked while a change is open")
    let over = flaw == "ended by the clock" and now.late
    if asked or over { found += [explore.Event(name: f"{index}: the lease of the {lease.kind} ends", then: {...now, ledger: cloud_budget.released(now.ledger, lease, clock(now))})] }
  }
  found
}

pure wrong(now: State, next: List[explore.Event]) -> Str {
  for index in range(now.workers.len()) {
    let worker = now.workers[index]
    for kind in [DISK, VM] { if (exists(worker, kind) or kind in worker.coming) and !is_leased(now, index, kind) { return f"nothing counts the {kind}" } }
  }
  if true not in [worker.vm == "" and VM not in worker.coming for worker in now.workers] { return "both cost money, and the budget is for one" }
  if !next.is_empty() { return "" }
  if true in [worker.disk or worker.vm != "" for worker in now.workers] { return "something is left that costs money" }
  if true in [lease.released == null for lease in now.ledger.leases] { "a lease is left of nothing" } else { "" }
}

proc look(setting: Any, state: Any) [error] -> Result[explore.Look, Error] {
  let flaw = setting.require(Str)?
  let now = state.require(State)?
  let next = [event for index in range(now.workers.len()) for event in events_of(now, index, flaw)]
  let later = if now.late { [] } else { [explore.Event(name: "hours pass", then: {...now, late: true})] }
  Ok(explore.Look(problem: wrong(now, next), over: next.is_empty(), next: next + later))
}

proc search(flaw: Str) [error] -> Result[explore.Search, Error] {
  let worker = Worker(stage: "new", coming: [], did: [], disk: false, vm: "")
  let credit = cloud_budget.Credit(provider: cloud_budget.GOOGLE, plan: null, who: "a person", recorded: start(), nanos: 100000000000, expires: start() + 300 * 24 * HOUR, source: "the console")
  explore.explore([State(workers: [worker, worker], ledger: cloud_budget.Ledger(leases: [], credits: [credit], reported: []), late: false)], look, flaw)
}

test every_worker_ends_without_anything_that_costs_money { |_ctx|
  let found = search("")?
  assert found.complete and found.states > 1000 and found.over > 0, explore.told(found)
}

# The model is worth something only if it finds what each rule is there for.
test each_rule_of_a_lease_is_needed { |_ctx|
  for case in [
    {flaw: "each looks before the other has written", says: "both cost money, and the budget is for one"},
    {flaw: "asked while a change is open", says: "nothing counts the"},
    {flaw: "a stopped one is taken for gone", says: "nothing counts the"},
    {flaw: "ended by the clock", says: "nothing counts the"},
  ] {
    let found = search(case.flaw)?
    assert found.problem.starts_with(case.says), f"{case.flaw}: {explore.told(found)}"
  }
}
