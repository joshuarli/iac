use cloud
use fake_google

const PROJECT = "trial-project"
const NETWORK = """
[[resources]]
kind = "network"
name = "iac-trial-net"
[resources.fields]
autoCreateSubnetworks = false
routingConfig = {routingMode = "REGIONAL"}

"""
const FIREWALL = """
[[resources]]
kind = "firewall"
name = "iac-trial-ssh"
[resources.fields]
network = "@network/iac-trial-net"
sourceRanges = ["192.0.2.0/24", "198.51.100.0/24"]
allowed = [{IPProtocol = "tcp", ports = ["22"]}]

"""
const RULE = "projects/trial-project/global/firewalls/iac-trial-ssh"
const NET = "projects/trial-project/global/networks/iac-trial-net"
const STOP = "IAC_FAKE_STOP"

type Trial = {schema: Map[Any], google: Path, state: Path}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

# Nothing after this runs, as when the process is killed: lib/cloud.xsh cleans up nothing on the way out.
proc stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if (env.get(STOP) ?? "") == step { fail "killed" }
  Ok()
}

pure world() -> cloud.World {
  cloud.World(call: fake_google.call, pause:, after: stop)
}

proc schema() -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc trial(dir: Path) -> Result[Trial, Error] {
  let google = dir / "google"
  google.mkdir()?
  Ok(Trial(schema: schema()?, google:, state: dir / "state"))
}

proc declared(at: Trial, body: Str) -> Result[cloud.Declaration, Error] {
  cloud.declared(at.schema, f"project = \"{PROJECT}\"\n" + (if body == "" { "resources = []\n" } else { body }))
}

proc planned(at: Trial, body: Str) -> Result[cloud.Plan, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.plan(world(), at.schema, declared(at, body)?, cloud.load(at.state, PROJECT)?)? }
}

proc applied(at: Trial, body: Str, plan: cloud.Plan, stop_at: Str = "") -> Result[Unit, Error] {
  env ({IAC_FAKE_GOOGLE: at.google, IAC_FAKE_STOP: stop_at}) { cloud.apply(world(), at.schema, declared(at, body)?, at.state, plan)? }
}

proc settled(at: Trial) -> Result[Bool, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.settle(world(), at.schema, at.state, PROJECT)? }
}

proc make(at: Trial, body: Str) -> Result[Unit, Error] {
  applied(at, body, planned(at, body)?)
}

proc known(at: Trial) -> Result[fake_google.Known, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.known()? }
}

proc writes(at: Trial) -> Result[Int, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.writes()? }
}

# Someone else sets fields of a resource.
proc meddle(at: Trial, target: Str, fields: Map[Any]) -> Result[Unit, Error] {
  let now = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, resources: now.resources.set(target, {...now.resources.get(target)?, ...fields})})? }
}

pure summary(plan: cloud.Plan) -> List[Str] {
  [f"{step.action} {step.kind}" for step in plan.steps]
}

pure problem(result: Result[cloud.Plan, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test resources_are_made_changed_and_deleted_in_order { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  # The firewall is declared first, and links to the network.
  let both = FIREWALL + NETWORK
  assert summary(planned(at, both)?) == ["create network", "create firewall"]
  make(at, both)?
  assert cloud.render(planned(at, both)?) == "nothing to change"
  let wider = both.replace("\"22\"", with: "\"22\", \"443\"")
  let plan = planned(at, wider)?
  assert summary(plan) == ["update firewall"] and plan.steps[0].changes.len() == 1 and plan.steps[0].changes[0].path == "allowed"
  assert plan.steps[0].body.keys() == ["allowed"]
  applied(at, wider, plan)?
  assert planned(at, wider)?.steps.is_empty()
  assert summary(planned(at, NETWORK)?) == ["delete firewall"] and summary(planned(at, "")?) == ["delete firewall", "delete network"]
  make(at, "")?
  assert known(at)?.resources.is_empty() and cloud.load(at.state, PROJECT)? == cloud.State(project: PROJECT, resources: [], intent: null)
}

test a_change_interrupted_anywhere_is_settled_without_acting_twice { |ctx|
  let both = NETWORK + FIREWALL
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    var sent = 0
    for wanted in [both, both.replace("REGIONAL", with: "GLOBAL"), both.replace("REGIONAL", with: "GLOBAL").replace("\"22\"", with: "\"2222\""), NETWORK.replace("REGIONAL", with: "GLOBAL"), ""] {
      while true {
        let plan = planned(at, wanted)?
        if plan.steps.is_empty() { break }
        assert applied(at, wanted, plan, stop_at: step) is Err(_)
        # Once a change is recorded, there is nothing left of it to settle.
        assert settled(at)? == (step != "recorded") and !settled(at)?
        sent += 1
        assert writes(at)? == sent, f"{step}: {writes(at)?} requests for {sent} changes"
      }
    }
    assert sent == 6 and known(at)?.resources.is_empty() and known(at)?.operations.len() == 6
  }
}

test a_lost_request_or_answer_is_settled { |ctx|
  for fault in ["request", "answer"] {
    let at = trial(test.temp_dir(ctx)? / fault)?
    for wanted in [NETWORK, NETWORK.replace("REGIONAL", with: "GLOBAL"), ""] {
      let plan = planned(at, wanted)?
      (at.google / "fault").write(fault)?
      assert applied(at, wanted, plan) is Err(_)
      assert problem(planned(at, wanted)) == "an earlier change was interrupted; settle it first"
      assert settled(at)? and planned(at, wanted)?.steps.is_empty()
    }
    assert known(at)?.operations.len() == 3
  }
}

test a_change_that_google_fails_is_reported_and_not_recorded { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let global = NETWORK.replace("REGIONAL", with: "GLOBAL")
  for wanted in [NETWORK, global, ""] {
    let plan = planned(at, wanted)?
    let before = cloud.load(at.state, PROJECT)?
    (at.google / "fault").write("operation")?
    assert "QUOTA_EXCEEDED" in message(applied(at, wanted, plan))
    assert cloud.load(at.state, PROJECT)? == before and planned(at, wanted)? == plan
    make(at, wanted)?
  }
}

test only_the_reviewed_plan_is_applied { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + FIREWALL)?
  let wanted = NETWORK + FIREWALL.replace("\"22\"", with: "\"2222\"")
  let plan = planned(at, wanted)?
  let before = writes(at)?
  meddle(at, RULE, {allowed: [{IPProtocol: "udp"}]})?
  assert "plan again" in message(applied(at, wanted, plan))
  assert writes(at)? == before
  applied(at, wanted, planned(at, wanted)?)?
  assert planned(at, wanted)?.steps.is_empty()
}

pure message(result: Result[Unit, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test what_google_filled_in_is_remembered_and_its_change_reported { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let both = NETWORK + FIREWALL
  make(at, both)?
  meddle(at, RULE, {priority: 7, disabled: true, creationTimestamp: "later"})?
  meddle(at, NET, {routingConfig: {routingMode: "REGIONAL", bgpBestPathSelectionMode: "STANDARD"}})?
  let plan = planned(at, both)?
  assert plan.steps.is_empty()
  assert ([f"{item.kind} {change.path}" for item in plan.drift for change in item.changes] |> sort()) == ["firewall disabled", "firewall priority", "network routingConfig.bgpBestPathSelectionMode"]
  let decided = both.replace("sourceRanges", with: "priority = 1000\nsourceRanges")
  let fix = planned(at, decided)?
  assert fix.steps[0].body.keys() == ["priority"] and fix.drift.len() == 2
}

test what_could_harm_something_is_refused { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + FIREWALL)?
  assert "autoCreateSubnetworks cannot change without replacing it" in problem(planned(at, NETWORK.replace("false", with: "true") + FIREWALL))
  assert "sourceRanges is no longer declared" in problem(planned(at, NETWORK + FIREWALL.replace("sourceRanges = [\"192.0.2.0/24\", \"198.51.100.0/24\"]", with: "")))
  let lonely = trial(test.temp_dir(ctx)? / "lonely")?
  (at.google / "known.json").copy(to: lonely.google / "known.json")?
  assert "iac-trial-net exists, but was not made here" in problem(planned(lonely, NETWORK))
  meddle(at, NET, {id: "1"})?
  assert "someone replaced it" in problem(planned(at, NETWORK + FIREWALL))
  # Even when the replacement is noticed only as the deletion is about to be sent.
  let before = writes(at)?
  meddle(at, RULE, {id: "2"})?
  assert "someone replaced it" in message(applied(at, "", planned(at, "")?)) and writes(at)? == before
}

test nothing_else_is_changed_even_if_the_state_says_so { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK)?
  let before = writes(at)?
  let kept = json.encode(cloud.load(at.state, PROJECT)?)?
  for name in ["boxes-vpc", "iac-trial-x/../boxes-vpc"] {
    (at.state / "state.json").write(kept.replace("iac-trial-net", with: name))?
    assert "changes only iac-trial- resources" in message(applied(at, "", planned(at, "")?))
    assert settled(at) is Err(_) and writes(at)? == before
  }
}

test a_change_is_never_finished_in_another_project { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  assert applied(at, NETWORK, planned(at, NETWORK)?, stop_at: "intended") is Err(_)
  (at.state / "state.json").write(json.encode(cloud.load(at.state, PROJECT)?)?.replace(PROJECT, with: "other-project"))?
  assert settled(at) is Err(_) and problem(planned(at, NETWORK)) == "the state is for project other-project, not trial-project"
  assert writes(at)? == 0
}

test the_order_of_a_list_means_nothing { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + FIREWALL)?
  meddle(at, RULE, {sourceRanges: ["198.51.100.0/24", "192.0.2.0/24"]})?
  let plan = planned(at, NETWORK + FIREWALL)?
  assert plan.steps.is_empty() and plan.drift.is_empty()
}

test a_declaration_is_checked_without_google { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  for wrong in [
    {body: NETWORK.replace("iac-trial-net", with: "boxes-vpc"), says: "network/boxes-vpc: the name must start with iac-trial-"},
    {body: NETWORK.replace("false", with: "\"no\""), says: "network/iac-trial-net.autoCreateSubnetworks: must be boolean, not string"},
    {body: NETWORK.replace("routingMode", with: "mode"), says: "network/iac-trial-net.routingConfig.mode: Google has no such field"},
    {body: NETWORK.replace("autoCreateSubnetworks = false", with: "id = \"1\""), says: "network/iac-trial-net.id: only Google sets this"},
    {body: NETWORK + FIREWALL.replace("[\"22\"]", with: "[22]"), says: "firewall/iac-trial-ssh.allowed[0].ports[0]: must be string, not integer"},
    {body: FIREWALL, says: "@network/iac-trial-net is not declared"},
    {body: NETWORK + NETWORK, says: "network/iac-trial-net is declared twice"},
  ] {
    let found = match declared(at, wrong.body) {
      Ok(_) => "accepted"
      Err(failure) => failure.message
    }
    assert wrong.says == found, found
  }
}
