use explore

# Two jugs of three and five litres and a tap: a search that has a known answer.

type Jugs = {small: Int, large: Int}

pure poured(now: Jugs) -> List[explore.Event] {
  let into_large = if now.small < 5 - now.large { now.small } else { 5 - now.large }
  let into_small = if now.large < 3 - now.small { now.large } else { 3 - now.small }
  [
    explore.Event(name: "fill small", then: Jugs(small: 3, large: now.large)),
    explore.Event(name: "fill large", then: Jugs(small: now.small, large: 5)),
    explore.Event(name: "empty small", then: Jugs(small: 0, large: now.large)),
    explore.Event(name: "empty large", then: Jugs(small: now.small, large: 0)),
    explore.Event(name: "small to large", then: Jugs(small: now.small - into_large, large: now.large + into_large)),
    explore.Event(name: "large to small", then: Jugs(small: now.small + into_small, large: now.large - into_small)),
  ]
}

# setting: how many litres the large jug must never hold.
proc look(setting: Any, state: Any) [error] -> Result[explore.Look, Error] {
  let now = state.require(Jugs)?
  let problem = if now.large == setting.require(Int)? { f"the large jug holds {now.large}" } else { "" }
  Ok(explore.Look(problem:, over: now.small == 0 and now.large == 0, next: poured(now)))
}

const EMPTY = {small: 0, large: 0}

test what_can_happen_is_found_by_a_shortest_way { |_ctx|
  let found = explore.explore([EMPTY], look, 4)?
  assert found.problem == "the large jug holds 4" and !found.complete
  assert found.path == ["fill large", "large to small", "empty small", "large to small", "fill large", "large to small"], explore.told(found)
}

test a_search_that_saw_every_state_says_so { |_ctx|
  let found = explore.explore([EMPTY], look, 6)?
  assert found.complete and found.states == 16 and found.over == 1 and found.path.is_empty(), explore.told(found)
  assert explore.told(found) == "nothing is wrong in any of 16 states"
}

test a_search_that_stopped_early_does_not_pass_for_a_complete_one { |_ctx|
  let found = explore.explore([EMPTY], look, 6, limit: 15)?
  assert !found.complete and found.problem == "" and found.states == 15
  assert explore.told(found) == "stopped after 15 states; the rest were not looked at"
  assert explore.explore([EMPTY], look, 6, limit: 16)?.complete
}

test a_start_can_be_wrong_and_the_nearest_problem_wins { |_ctx|
  assert explore.explore([Jugs(small: 0, large: 4)], look, 4)?.path.is_empty()
  let either = explore.explore([EMPTY, Jugs(small: 3, large: 1)], look, 4)?
  assert either.path == ["small to large"], explore.told(either)
}

test a_model_that_breaks_its_own_types_is_an_error { |_ctx|
  assert explore.explore([{small: "none"}], look, 4) is Err(_)
}
