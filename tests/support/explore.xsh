##! Visits every state that a model can reach, nearest first, until something is wrong.
##!
##! A model is `look(setting, state)`: what is wrong with the state, and every event that can happen next. `setting` is what stays the same
##! during one search, such as a rule that is left out to see whether the model misses it. States are told apart by their JSON, so a state must
##! hold all that matters and nothing that grows without end. What a search shows is true of the model only. It says something about a program
##! as far as the model calls the program's own code.

## One thing that can happen, and the state it leads to.
export type Event = {name: Str, then: Any}

## What a model says about one state. `problem` is "" if nothing is wrong; `over` says that nothing is left to do in it.
export type Look = {problem: Str, over: Bool, next: List[Event]}

## A model. Both arguments come back as they were given, for `require` to turn into the model's own types.
export type Model = proc(setting: Any, state: Any) [error] -> Result[Look, Error]

## What a search found. `complete`: every state that can be reached was seen and none is wrong. Otherwise `path` is a shortest order of events
## that leads to `problem`, or `problem` is "" and the search stopped at its limit, which shows nothing about the states that are left.
export type Search = {complete: Bool, states: Int, over: Int, problem: Str, path: List[Str]}

## Search from `starts`, and stop once `limit` states are known.
export proc explore(starts: List[Any], look: Model, setting: Any, limit: Int = 1000000) [error] -> Result[Search, Error] {
  var paths: Map[List[Str]] = {}
  for start in starts { paths[json.encode(start)?] = [] }
  var frontier = starts
  var over = 0
  while !frontier.is_empty() {
    var reached: List[Any] = []
    for now in frontier {
      let path = paths.get(json.encode(now)?)?
      let seen = look(setting, now)?
      if seen.problem != "" { return Ok(Search(complete: false, states: paths.len(), over:, problem: seen.problem, path:)) }
      if seen.over { over += 1 }
      for event in seen.next {
        let id = json.encode(event.then)?
        if id in paths { continue }
        if paths.len() >= limit { return Ok(Search(complete: false, states: paths.len(), over:, problem: "", path: [])) }
        paths[id] = path + [event.name]
        reached += [event.then]
      }
    }
    frontier = reached
  }
  Ok(Search(complete: true, states: paths.len(), over:, problem: "", path: []))
}

## What a search found, in words.
export pure told(found: Search) -> Str {
  if found.complete { return f"nothing is wrong in any of {found.states} states" }
  if found.problem == "" { return f"stopped after {found.states} states; the rest were not looked at" }
  f"{found.problem}: {found.path.join(", ")}"
}
