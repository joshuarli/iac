use cloud
use fake_google

const PROJECT = "trial-project"
const NETWORK = """
[[resources]]
kind = "network"
location = "global"
name = "iac-trial-net"
[resources.fields]
autoCreateSubnetworks = false
routingConfig = {routingMode = "REGIONAL"}

"""
const FIREWALL = """
[[resources]]
kind = "firewall"
location = "global"
name = "iac-trial-ssh"
[resources.fields]
network = "@network/iac-trial-net"
sourceRanges = ["192.0.2.0/24", "198.51.100.0/24"]
allowed = [{IPProtocol = "tcp", ports = ["22"]}]

"""
# Google adds details to both of these, also inside the list of disks.
const VM = """
[[resources]]
kind = "disk"
location = "zones/z-1"
name = "box"
[resources.fields]
sizeGb = "30"

[[resources]]
kind = "instance"
location = "zones/z-1"
name = "box"
[resources.fields]
labels = {use = "web"}
disks = [{source = "@disk/box", boot = true}]

"""
const BOX = "projects/trial-project/zones/z-1/instances/box"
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
  env ({IAC_FAKE_GOOGLE: at.google}) {
    let wanted = declared(at, body)?
    cloud.plan(at.schema, wanted, cloud.load(at.state, PROJECT)?, cloud.observe(world(), wanted)?)?
  }
}

proc applied(at: Trial, body: Str, plan: cloud.Plan, stop_at: Str = "") -> Result[Unit, Error] {
  env ({IAC_FAKE_GOOGLE: at.google, IAC_FAKE_STOP: stop_at}) { cloud.apply(world(), at.schema, declared(at, body)?, at.state, plan)? }
}

proc settled(at: Trial) -> Result[Bool, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.settle(world(), at.schema, at.state, PROJECT)? }
}

proc abandoned(at: Trial) -> Result[cloud.Abandoned, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.abandon(world(), at.state, PROJECT)? }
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
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, resources: now.resources.set(target, {...now.resources.get(target) ?? {}, ...fields})})? }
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

test a_plan_is_found_by_its_digest_only { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let plan = planned(at, NETWORK + FIREWALL)?
  let digest = cloud.save_plan(at.state, plan)?
  let other = cloud.save_plan(at.state, planned(at, NETWORK)?)?
  assert digest != other and json.encode(cloud.saved_plan(at.state, digest)?)? == json.encode(plan)?
  let source = at.state / f"plan-{digest}.json"
  source.write(source.read_text()?.replace("192.0.2.0/24", with: "0.0.0.0/0"))?
  for case in [{digest: digest, says: "is not what was planned"}, {digest: hash.sha256(b"").hex(), says: "run plan first"}, {digest: "../state", says: "not the digest of a plan"}] {
    match cloud.saved_plan(at.state, case.digest) {
      Ok(_) => test.fail(f"accepted {case.digest}")
      Err(failure) => { assert case.says in failure.message }
    }
  }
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
  assert applied(at, "", planned(at, "")?, stop_at: "intended") is Err(_)
  let kept = json.encode(cloud.load(at.state, PROJECT)?)?
  for forged in [
    kept.replace("iac-trial-net", with: "boxes-vpc"),
    kept.replace("iac-trial-net", with: "iac-trial-x/../boxes-vpc"),
    kept.replace("\"global\"", with: "\"global/networks/boxes-vpc/..\""),
    kept.replace("\"network\"", with: "\"instance\""),
  ] {
    (at.state / "state.json").write(forged)?
    assert forged != kept and "changes only iac-trial- networks" in (match settled(at) {
      Ok(_) => "accepted"
      Err(failure) => failure.message
    })
    assert writes(at)? == before
  }
}

# Make the interrupted change look as if it was sent in 1970.
proc age(at: Trial) -> Result[Unit, Error] {
  let state = cloud.load(at.state, PROJECT)?
  let intent = state.intent
  if intent == null { test.fail("nothing was interrupted") } else { (at.state / "state.json").write(json.encode({...state, intent: {...intent, at: 0}})?)? }
  Ok()
}

test an_old_change_is_finished_only_if_google_knows_it { |ctx|
  for case in [{step: "intended", known: false}, {step: "sent", known: true}] {
    let at = trial(test.temp_dir(ctx)? / case.step)?
    for wanted in [NETWORK, NETWORK.replace("REGIONAL", with: "GLOBAL"), ""] {
      let plan = planned(at, wanted)?
      let before = writes(at)?
      assert applied(at, wanted, plan, stop_at: case.step) is Err(_)
      age(at)?
      # What Google still knows has to be settled, however old it is.
      if case.known { assert abandoned(at) is Err(_) }
      match settled(at) {
        Ok(done) => { assert case.known and done and planned(at, wanted)?.steps.is_empty() }
        Err(failure) => {
          assert !case.known and "too old to send again safely" in failure.message
          assert "settle it first" in problem(planned(at, wanted)) and settled(at) is Err(_)
          let given_up = abandoned(at)?
          assert json.encode(given_up.intent.step)? == json.encode(plan.steps[0])? and given_up.found == plan.steps[0].id
          let kept = json.decode((at.state / f"abandoned-{given_up.intent.request}.json").read_text()?)?.require(cloud.Abandoned)?
          assert json.encode(kept)? == json.encode(given_up)? and planned(at, wanted)? == plan
          make(at, wanted)?
        }
      }
      assert writes(at)? == before + 1
    }
  }
}

test a_replacement_is_accepted_only_by_adopting_it { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK)?
  # Someone deletes it, and making it again is interrupted and given up although Google did it.
  let now = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, resources: {}})? }?
  assert applied(at, NETWORK, planned(at, NETWORK)?, stop_at: "sent") is Err(_)
  let made = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...made, operations: []})? }?
  assert abandoned(at) is Err(_)
  age(at)?
  assert settled(at) is Err(_) and abandoned(at)?.found != ""
  assert abandoned(at) is Err(_)
  assert "someone replaced it; adopt it to accept that" in problem(planned(at, NETWORK))
  let _ = adopted(at, NETWORK)?
  assert planned(at, NETWORK)?.steps.is_empty() and cloud.load(at.state, PROJECT)?.resources.len() == 1
}

test a_replaced_resource_is_forgotten_and_not_deleted { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK)?
  let plan = planned(at, "")?
  meddle(at, NET, {id: "someone-elses"})?
  let before = writes(at)?
  assert "someone replaced it" in message(applied(at, "", plan))
  assert writes(at)? == before and cloud.load(at.state, PROJECT)?.resources.is_empty() and planned(at, "")?.steps.is_empty()
}

test someone_elses_newer_change_is_not_overwritten { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + FIREWALL)?
  let wanted = NETWORK + FIREWALL.replace("\"22\"", with: "\"2222\"")
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
  let before = writes(at)?
  meddle(at, RULE, {allowed: [{IPProtocol: "tcp", ports: ["9999"]}]})?
  match settled(at) {
    Ok(_) => test.fail("accepted")
    Err(failure) => { assert "someone changed allowed since this was planned" in failure.message }
  }
  assert writes(at)? == before and summary(planned(at, wanted)?) == ["update firewall"]
}

test a_resource_cannot_move { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  machine(at)?
  let _ = adopted(at, VM)?
  assert "disk box is recorded in zones/z-1, not zones/z-2, and cannot move" in problem(planned(at, VM.replace("z-1", with: "z-2")))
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

# A virtual machine made by other means.
proc machine(at: Trial) -> Result[Unit, Error] {
  let disk = "projects/trial-project/zones/z-1/disks/box"
  let attached: Map[Any] = {source: f"https://www.googleapis.com/compute/v1/{disk}", boot: true, index: 0, deviceName: "root"}
  meddle(at, disk, {id: "50", name: "box", sizeGb: "30", status: "READY"})?
  meddle(at, BOX, {id: "51", name: "box", status: "RUNNING", labels: {use: "web", owner: "them"}, disks: [attached]})
}

proc adopted(at: Trial, body: Str) -> Result[List[cloud.Drift], Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.adopt(world(), at.schema, declared(at, body)?, at.state)? }
}

pure adoption_problem(result: Result[List[cloud.Drift], Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test what_others_made_is_adopted_by_reading_only { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  machine(at)?
  assert "box exists, but was not made here; adopt it first" in problem(planned(at, VM))
  let text = cloud.render_adopted(adopted(at, VM)?)
  assert text == """adopted disk box
adopted instance box
  not declared: disks[0].deviceName = "root"
  not declared: labels.owner = "them\"""", text
  assert cloud.render(planned(at, VM)?) == "nothing to change"
  assert cloud.render_adopted(adopted(at, VM)?) == "nothing to adopt" and writes(at)? == 0
}

test a_detail_that_google_added_to_a_list_is_watched { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  machine(at)?
  let _ = adopted(at, VM)?
  let disk: Map[Any] = {source: "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/box", boot: true}
  # The detail is changed, and then every detail is gone.
  let found: List[Map[Any]] = [{...disk, index: 0, deviceName: "other"}, disk]
  for attached in found {
    meddle(at, BOX, {disks: [attached]})?
    let plan = planned(at, VM)?
    assert plan.steps.is_empty() and [change.path for item in plan.drift for change in item.changes] == ["disks"]
  }
  meddle(at, BOX, {disks: [disk.set("boot", false)]})?
  assert "instance box: disks is" in problem(planned(at, VM))
}

test what_differs_or_is_missing_is_not_adopted { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  machine(at)?
  assert adoption_problem(adopted(at, VM.replace("\"30\"", with: "\"40\""))) == "disk box: sizeGb is \"30\", not \"40\""
  assert adoption_problem(adopted(at, VM + NETWORK)) == "network iac-trial-net does not exist"
  assert cloud.load(at.state, PROJECT)?.resources.is_empty()
}

test what_was_adopted_is_never_changed { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  machine(at)?
  let _ = adopted(at, VM)?
  assert "instance box: labels.use is \"web\", not \"db\"; this experiment changes only" in problem(planned(at, VM.replace("\"web\"", with: "\"db\"")))
  assert "disk box is no longer declared" in problem(planned(at, ""))
  (at.google / "known.json").remove()?
  assert "instance box does not exist; this experiment changes only" in problem(planned(at, VM))
  assert writes(at)? == 0
}

test leaving_a_detail_out_of_a_list_is_a_change { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + FIREWALL)?
  # A rule without ports opens all of them.
  assert summary(planned(at, NETWORK + FIREWALL.replace(", ports = [\"22\"]", with: ""))?) == ["update firewall"]
}

test a_declaration_is_checked_without_google { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  assert cloud.declared(at.schema, (fs.cwd()? / "inventory/cloud/boxes.toml").read_text()?)?.resources.len() == 5
  for wrong in [
    {body: NETWORK.replace("iac-trial-net", with: "a/b"), says: "network/a/b: not a name that Google accepts"},
    {body: NETWORK.replace("kind = \"network\"", with: "kind = \"instance\""), says: "instance/iac-trial-net.location: must start with zones/\ninstance/iac-trial-net.autoCreateSubnetworks: Google has no such field\ninstance/iac-trial-net.routingConfig: Google has no such field"},
    {body: VM.replace("\"web\"", with: "1"), says: "instance/box.labels.use: must be string, not integer"},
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
