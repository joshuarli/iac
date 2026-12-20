use cloud

# One change, from asking Google to the end, as every order of events that can happen to it. What the engine decides by age is
# decided here by the engine's own rules. Times are in minutes. The ages of things are kept, not the time, so that there are
# finitely many states.

# How long a request can be on its way, and how long Google remembers the ID of one. Google promises neither.
const ON_ITS_WAY = 8
const REMEMBERED = 20
const MINUTE = 60000
# No rule tells later ages apart.
const OLD = 22

# step: what the process is doing; "idle" if none is running.
# told: the age of what Google last told it.
# intent, recorded, given_up: what is on disk; the intent as its age, or -1.
# coming: the ages of the requests that are on their way.
# seen: how long ago Google did the change, or -1; runs: how often it did it; late: whether it did so after it was given up, when it must not happen any more.
type State = {step: Str, told: Int, intent: Int, recorded: Bool, given_up: Bool, coming: List[Int], seen: Int, runs: Int, late: Bool}
type Event = {name: Str, then: State}

pure older(age: Int) -> Int {
  if age < 0 or age >= OLD { age } else { age + 1 }
}

pure after_a_minute(now: State) -> State {
  {...now, told: older(now.told), intent: older(now.intent), seen: older(now.seen), coming: [age + 1 for age in now.coming if age < ON_ITS_WAY]}
}

# Google forgets the ID of a request and the operation that it started at the same time.
pure known(now: State, remembered: Int) -> Bool {
  now.seen >= 0 and now.seen <= remembered
}

pure without(ages: List[Int], index: Int) -> List[Int] {
  [ages[other] for other in range(ages.len()) if other != index]
}

pure arrived(now: State, index: Int, remembered: Int) -> State {
  let coming = without(now.coming, index)
  if known(now, remembered) { return {...now, coming: coming} }
  {...now, coming: coming, seen: 0, runs: now.runs + 1, late: now.given_up}
}

# Everything that can happen next. A flaw leaves out one thing that the engine does.
pure events(now: State, flaw: Str, remembered: Int) -> List[Event] {
  var found = [Event(name: "a minute passes", then: after_a_minute(now))]
  for index in range(now.coming.len()) {
    found += [Event(name: "a request arrives", then: arrived(now, index, remembered))]
    found += [Event(name: "a request is lost", then: {...now, coming: without(now.coming, index)})]
  }
  if now.step != "idle" { found += [Event(name: "the process is killed", then: {...now, step: "idle", told: 0})] }
  let standing = f"{cloud.standing(0, now.intent * MINUTE)}"
  let repeatable = standing == "repeatable" or flaw == "timed by a clock that can go back"
  let over = standing == "over" or (flaw == "abandoned early" and standing == "waiting")
  if now.step == "idle" and now.intent < 0 and !now.recorded and !now.given_up and now.runs == 0 and now.coming.is_empty() {
    found += [Event(name: "apply asks for the time", then: {...now, step: "told", told: 0})]
  }
  if now.step == "told" {
    if flaw == "sent before it is written down" { found += [Event(name: "it is sent", then: {...now, step: "sent", coming: now.coming + [0]})] } else { found += [Event(name: "it is written down", then: {...now, step: "ready", intent: now.told})] }
  }
  if now.step == "ready" and now.coming.len() < 2 and (!cloud.outdated(0, now.told * MINUTE) or flaw == "sent after sleeping") {
    found += [Event(name: "it is sent", then: {...now, step: "sent", told: 0, coming: now.coming + [0]})]
  }
  if now.step == "sent" and now.runs > 0 { found += [Event(name: "Google answers", then: {...now, step: "done"})] }
  if now.step == "done" {
    found += [Event(name: "it is recorded", then: {...now, step: "idle", recorded: true, intent: -1})]
    found += [Event(name: "someone has replaced it since", then: {...now, step: "idle", intent: -1, given_up: flaw != "replaced without a trace"})]
  }
  if now.step == "abandoning" { found += [Event(name: "the intent is removed", then: {...now, step: "idle", intent: -1})] }
  if now.step == "idle" and now.intent >= 0 {
    let listed = known(now, remembered)
    if listed { found += [Event(name: "settle finds it done", then: {...now, step: "done"})] }
    if !listed and repeatable {
      found += [Event(name: "settle finds nothing", then: {...now, step: "ready", told: 0})]
      if flaw == "given up when it cannot be sent again" { found += [Event(name: "settle finds someone else's change", then: {...now, intent: -1, given_up: true})] }
    }
    if !listed and over {
      found += [Event(name: "it is abandoned", then: if flaw == "abandoned in two writes" { {...now, step: "abandoning", given_up: true} } else { {...now, intent: -1, given_up: true} })]
    }
  }
  found
}

pure wrong(now: State) -> Str {
  if now.runs > 1 { return "it was done twice" }
  if now.late { return "it was done after it was given up" }
  if now.runs > 0 and now.intent < 0 and !now.recorded and !now.given_up { return "it was done without a trace" }
  if now.intent >= 0 and now.given_up { return "it is both given up and not" }
  ""
}

type Search = {states: Int, problem: Str, path: List[Str]}

# Visit every state that can be reached, nearest first, until something is wrong.
proc search(flaw: Str, remembered: Int) [error] -> Result[Search, Error] {
  let start = State(step: "idle", told: 0, intent: -1, recorded: false, given_up: false, coming: [], seen: -1, runs: 0, late: false)
  var paths: Map[List[Str]] = {}
  paths[json.encode(start)?] = []
  var frontier = [start]
  while !frontier.is_empty() {
    var reached: List[State] = []
    for now in frontier {
      let path = paths.get(json.encode(now)?)?
      for event in events(now, flaw, remembered) {
        let key = json.encode(event.then)?
        if key in paths { continue }
        paths[key] = path + [event.name]
        let problem = wrong(event.then)
        if problem != "" { return Ok(Search(states: paths.len(), problem:, path: path + [event.name])) }
        reached += [event.then]
      }
    }
    frontier = reached
  }
  Ok(Search(states: paths.len(), problem: "", path: []))
}

test no_order_of_events_repeats_or_loses_a_change { |_ctx|
  let found = search("", REMEMBERED)?
  print (f"{found.states}")
  assert found.problem == "" and found.path.is_empty() and found.states > 10000
}

# The model is worth something only if it finds what each rule of the engine is there for.
test each_rule_is_needed { |_ctx|
  for case in [
    {flaw: "timed by a clock that can go back", problem: "it was done after it was given up"},
    {flaw: "sent after sleeping", problem: "it was done after it was given up"},
    {flaw: "abandoned early", problem: "it was done after it was given up"},
    {flaw: "abandoned in two writes", problem: "it is both given up and not"},
    {flaw: "given up when it cannot be sent again", problem: "it was done after it was given up"},
    {flaw: "replaced without a trace", problem: "it was done without a trace"},
    {flaw: "sent before it is written down", problem: "it was done without a trace"},
  ] {
    let found = search(case.flaw, REMEMBERED)?
    assert found.problem == case.problem, f"{case.flaw}: {found.problem}: {found.path.join(", ")}"
  }
}

# What nobody can rule out from here: the ten minutes are a guess at how long Google remembers an ID.
test the_rules_rest_on_how_long_google_remembers { |_ctx|
  assert search("", 5)?.problem == "it was done twice"
}
