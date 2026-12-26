use cloud
use cloud_google
use cloud_story
use crash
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
const WORKER = "scheduling = {maxRunDuration = {seconds = \"28800\"}, instanceTerminationAction = \"DELETE\", automaticRestart = false}"

# A bigger instance than the drill's, that Google deletes with its disk after eight hours.
pure ending() -> Str {
  DISK + MACHINE.replace("e2-micro", with: "e2-standard-2").replace("autoDelete = false", with: "autoDelete = true").replace("tags =", with: f"{WORKER}\ntags =")
}

test a_bigger_instance_is_made_only_if_google_ends_it { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let after = ", at most 86400"
  for wrong in [
    {body: ending().replace(WORKER, with: ""), says: after},
    {body: ending().replace("maxRunDuration = {seconds = \"28800\"}, ", with: ""), says: after},
    {body: ending().replace("28800", with: "86401"), says: after}, {body: ending().replace("28800", with: "0"), says: after}, {body: ending().replace("28800", with: "8h"), says: after},
    {body: ending().replace("\"DELETE\"", with: "\"STOP\""), says: "declare scheduling.instanceTerminationAction = \"DELETE\""},
    {body: ending().replace("instanceTerminationAction = \"DELETE\", ", with: ""), says: "declare scheduling.instanceTerminationAction = \"DELETE\""},
    {body: ending().replace("automaticRestart = false", with: "automaticRestart = true"), says: "a restart would begin its time anew"},
    {body: ending().replace(", automaticRestart = false", with: ""), says: "a restart would begin its time anew"},
    {body: ending().replace("autoDelete = true", with: "autoDelete = false"), says: "its disk iac-trial-disk with it; declare autoDelete = true"},
    {body: ending().replace("protected = false", with: "protected = true"), says: "its disk iac-trial-disk with it; declare that with protected = false"},
    {body: ending().replace("tags =", with: "deletionProtection = true\ntags ="), says: "so it cannot be protected"},
    # Half of an end is none, however small the machine is.
    {body: ending().replace("e2-standard-2", with: "e2-micro").replace("\"DELETE\"", with: "\"STOP\""), says: "declare scheduling.instanceTerminationAction = \"DELETE\""},
  ] { assert wrong.says in problem(planned(at, wrong.body)), problem(planned(at, wrong.body)) }
  # One that is there cannot be replaced by one without an end either.
  make(at, DISK + MACHINE)?
  assert after in problem(planned(at, DISK + MACHINE.replace("e2-micro", with: "e2-standard-2")))
}

test an_instance_with_an_end_can_be_ended_earlier { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, ending())?
  assert summary(planned(at, ending())?).is_empty() and "set autoDelete to false first" in problem(planned(at, ""))
  let untied = ending().replace("autoDelete = true", with: "autoDelete = false")
  assert [step.verb for step in planned(at, untied)?.steps] == ["setDiskAutoDelete"]
  make(at, untied)?
  assert summary(planned(at, "")?) == ["delete instance", "delete disk"]
  make(at, "")?
  assert known(at)?.resources.is_empty() and cloud.load(at.state, PROJECT)?.resources.is_empty()
}

test what_google_ended_by_itself_is_only_forgotten { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, ending())?
  let now = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, resources: {}})? }?
  let before = writes(at)?
  make(at, "")?
  assert writes(at)? == before and cloud.load(at.state, PROJECT)?.resources.is_empty()
}

test the_trial_worker_ends_by_itself_and_reaches_no_network_outside { |_ctx|
  let wanted = cloud.declared(schema()?, (fs.cwd()? / "tests/fixtures/cloud/trial-worker.toml").read_text()?)?
  let none: List[cloud.Recorded] = []
  let state = cloud.State(project: wanted.project, resources: none, intent: null, abandoned: [])
  let plan = cloud.plan(schema()?, wanted, state, cloud.Live(resources: {}, unseen: []))?
  assert doings(plan) == ["create iac-trial-worker", "create iac-trial-worker-ssh", "create iac-trial-worker", "create iac-trial-worker"], doings(plan).join(", ")
  let machine = [item.fields for item in wanted.resources if item.kind == cloud.Instance][0]
  for wire in machine.get("networkInterfaces")?.require(List[Map[Any]])? { assert "accessConfigs" not in wire and "ipv6AccessConfigs" not in wire }
  assert "serviceAccounts" not in machine
}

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
# Two kinds that cost money, and whose fields change by methods of their own.
const DISK = """
[[resources]]
kind = "disk"
location = "zones/z-1"
name = "iac-trial-disk"
protected = false
costs = ["10 GB pd-standard"]
[resources.fields]
type = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/diskTypes/pd-standard"
sizeGb = "10"
labels = {use = "web"}

"""
const MACHINE = """
[[resources]]
kind = "instance"
location = "zones/z-1"
name = "iac-trial-vm"
costs = ["e2-micro"]
[resources.fields]
machineType = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/machineTypes/e2-micro"
disks = [{source = "@disk/iac-trial-disk", boot = true, autoDelete = false}]
labels = {use = "web"}
tags = {items = ["web"]}
metadata = {items = [{key = "a", value = "1"}]}

"""
const SUBNET = """
[[resources]]
kind = "subnetwork"
location = "regions/r"
name = "iac-trial-subnet"
[resources.fields]
network = "@network/iac-trial-net"
ipCidrRange = "10.0.0.0/24"
stackType = "IPV4_ONLY"

"""
const MACHINE_AT = "projects/trial-project/zones/z-1/instances/iac-trial-vm"
const DISK_AT = "projects/trial-project/zones/z-1/disks/iac-trial-disk"
const LINKED_DISK = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/iac-trial-disk"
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
  cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after: stop, admit: fake_google.admit)
}

proc schema() -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc trial(dir: Path) -> Result[Trial, Error] {
  let google = dir / "google"
  google.mkdir()?
  let at = Trial(schema: schema()?, google:, state: dir / "state")
  has_archives(at, [ours(ONE), ours(TWO)])?
  Ok(at)
}

proc declared(at: Trial, body: Str) -> Result[cloud.Declaration, Error] {
  cloud.declared(at.schema, f"project = \"{PROJECT}\"\n" + (if body == "" { "resources = []\n" } else { body }))
}

proc planned(at: Trial, body: Str) -> Result[cloud.Plan, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) {
    let wanted = declared(at, body)?
    let state = cloud.load(at.state, PROJECT)?
    cloud.plan(at.schema, wanted, state, cloud.observe(world(), wanted, state)?)?
  }
}

proc applied(at: Trial, body: Str, plan: cloud.Plan, stop_at: Str = "") -> Result[Unit, Error] {
  env ({IAC_FAKE_GOOGLE: at.google, IAC_FAKE_STOP: stop_at}) { cloud.apply(world(), at.schema, declared(at, body)?, at.state, plan)? }
}

proc settled(at: Trial) -> Result[Bool, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.settle(world(), at.schema, at.state, PROJECT)? != null }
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
  assert known(at)?.resources.is_empty() and cloud.load(at.state, PROJECT)? == cloud.State(project: PROJECT, resources: [], intent: null, abandoned: [])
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

test the_limit_of_a_plan_is_kept_with_it { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let limit = cloud.Limit(nanos: 5, hours: 1)
  let digest = cloud.save_plan(at.state, {...planned(at, NETWORK)?, limit: limit})?
  let saved = cloud.saved_plan(at.state, digest)?
  assert saved.limit == limit
  applied(at, NETWORK, saved)?
  assert planned(at, NETWORK)?.steps.is_empty()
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

pure failed(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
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
    assert forged != kept and "changes only what is named iac-trial-" in (match settled(at) {
      Ok(_) => "accepted"
      Err(failure) => failure.message
    })
    assert writes(at)? == before
  }
}

# Let minutes pass by Google's clock, which is the only one that counts.
proc later(at: Trial, minutes: Int) -> Result[Unit, Error] {
  let now = env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.clock()? }?
  (at.google / "clock").write(f"{now + minutes * 60000}")
}

proc give_up(at: Trial) -> Result[Unit, Error] {
  later(at, 21)?
  let _ = abandoned(at)?
  Ok()
}

test an_old_change_is_finished_only_if_google_knows_it { |ctx|
  for case in [{step: "intended", known: false}, {step: "sent", known: true}] {
    let at = trial(test.temp_dir(ctx)? / case.step)?
    for wanted in [NETWORK, NETWORK.replace("REGIONAL", with: "GLOBAL"), ""] {
      let plan = planned(at, wanted)?
      let before = writes(at)?
      assert applied(at, wanted, plan, stop_at: case.step) is Err(_)
      later(at, 11)?
      # What Google still knows has to be settled, however old it is.
      if case.known { assert abandoned(at) is Err(_) }
      match settled(at) {
        Ok(done) => { assert case.known and done and planned(at, wanted)?.steps.is_empty() }
        Err(failure) => {
          assert !case.known and "too old to send again safely" in failure.message
          assert "settle it first" in problem(planned(at, wanted)) and settled(at) is Err(_)
          # What was sent again just before may still be on its way.
          assert "may still be on its way" in failed(abandoned(at))
          later(at, 10)?
          let given_up = abandoned(at)?
          assert json.encode(given_up.intent.step)? == json.encode(plan.steps[0])? and given_up.found == plan.steps[0].id
          let state = cloud.load(at.state, PROJECT)?
          assert state.intent == null and json.encode(state.abandoned[-1])? == json.encode(given_up)? and planned(at, wanted)? == plan
          make(at, wanted)?
        }
      }
      assert writes(at)? == before + 1
    }
    assert cloud.load(at.state, PROJECT)?.abandoned.len() == (if case.known { 0 } else { 3 })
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
  later(at, 21)?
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
  # It is not sent again, but what was sent before the interruption may still arrive, and would overwrite a newer change.
  assert "someone changed allowed since this was planned" in failed(settled(at)) and abandoned(at) is Err(_)
  assert "settle it first" in problem(planned(at, wanted))
  give_up(at)?
  assert writes(at)? == before and summary(planned(at, wanted)?) == ["update firewall"]
  assert [given_up.intent.step.name for given_up in cloud.load(at.state, PROJECT)?.abandoned] == ["iac-trial-ssh"]
}

test a_change_done_before_google_lists_it_is_settled_once_listed { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let wanted = DISK + MACHINE.replace("labels", with: "deletionProtection = true\nlabels")
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
  # The request was on its way when the engine died. Google does it, but lists it only a moment later.
  let request = cloud.load(at.state, PROJECT)?.intent?.request ?? ""
  let url = f"https://compute.googleapis.com/compute/v1/{MACHINE_AT}/setDeletionProtection?requestId={request}&deletionProtection=true"
  assert env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.call("POST", url, null)? }?.status == 200
  let listed = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...listed, operations: listed.operations[..listed.operations.len() - 1]})? }?
  let before = writes(at)?
  let soon = settled(at)
  let unfinished = match soon {
    Ok(_) => false
    Err(failure) => failure is cloud.CloudError.Unfinished
  }
  assert unfinished and "does not list this change yet" in failed(soon), failed(soon)
  assert writes(at)? == before and cloud.load(at.state, PROJECT)?.intent != null
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know(listed)? }?
  assert settled(at)? and cloud.load(at.state, PROJECT)?.intent == null and planned(at, wanted)?.steps.is_empty()
  # If Google never lists it, someone else did the same, and the change is given up as any other that nobody knows about.
  let off = DISK + MACHINE.replace("labels", with: "deletionProtection = false\nlabels")
  assert applied(at, off, planned(at, off)?, stop_at: "intended") is Err(_)
  meddle(at, MACHINE_AT, {deletionProtection: false})?
  later(at, 11)?
  assert "abandon the change" in failed(settled(at)) and cloud.load(at.state, PROJECT)?.intent != null
  give_up(at)?
  assert planned(at, off)?.steps.is_empty()
}

test a_change_is_not_sent_when_its_age_is_unknown { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let plan = planned(at, NETWORK)?
  (at.google / "clock").write("0")?
  assert "did not say what time it is" in message(applied(at, NETWORK, plan)) and cloud.load(at.state, PROJECT)?.intent == null
  (at.google / "clock").write("5000")?
  # The machine sleeps between hearing from Google and sending, the first time and when it is sent again.
  (at.google / "nap").write("61000")?
  assert "slept or stalled" in message(applied(at, NETWORK, plan)) and "slept or stalled" in failed(settled(at))
  (at.google / "nap").write("0")?
  for clock in ["0", "4000"] {
    (at.google / "clock").write(clock)?
    assert settled(at) is Err(_) and abandoned(at) is Err(_)
  }
  assert writes(at)? == 0
  (at.google / "clock").write("5000")?
  assert settled(at)? and writes(at)? == 1 and planned(at, NETWORK)?.steps.is_empty()
}

pure records(state: cloud.State) -> Result[List[Str], Error] {
  Ok([json.encode(item)? for item in state.resources] |> sort())
}

test a_lost_state_is_rebuilt_by_adopting { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  # The disk is protected again because nothing says that it is not.
  let all = NETWORK + FIREWALL + DISK.replace("protected = false\n", with: "")
  make(at, all)?
  let before = cloud.load(at.state, PROJECT)?
  let count = writes(at)?
  (at.state / "state.json").remove()?
  assert "exists, but was not made here" in problem(planned(at, all))
  let _ = adopted(at, all)?
  let found = cloud.load(at.state, PROJECT)?
  assert records(found)? == records(before)? and [item.name for item in found.resources if item.protected] == ["iac-trial-disk"]
  assert planned(at, all)?.steps.is_empty() and writes(at)? == count
}

test googles_dates_are_read { |ctx|
  assert cloud_google.date("Sun, 20 Dec 2026 09:32:28 GMT") == 1797759148000
  for wrong in ["", "20 Dec 2026 09:32:28 GMT", "Sun, 20 Dez 2026 09:32:28 GMT", "Sun, 20 Dec 2026 25:32:28 GMT", "Sun, 20 Dec 2026 09:32:28 CET"] {
    assert cloud_google.date(wrong) == 0
  }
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

proc adopted(at: Trial, body: Str) -> Result[cloud.Adopted, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.adopt(world(), at.schema, declared(at, body)?, at.state)? }
}

pure adoption_problem(result: Result[cloud.Adopted, Error]) -> Str {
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
  assert text.lines()[0] == "adopted disk box" and "  not declared: disks[0].deviceName = \"root\"" in text.lines() and "  not declared: labels.owner = \"them\"" in text.lines(), text
  assert "sizeGb" not in text and "boot" not in text and "labels.use" not in text, text
  assert cloud.render(planned(at, VM)?) == "nothing to change"
  assert cloud.render_adopted(adopted(at, VM)?) == "nothing to adopt" and writes(at)? == 0
}

test others_disks_are_compared_whatever_their_order { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  machine(at)?
  let disk = VM.split("[[resources]]")[1]
  let both = VM.replace("boot = true}", with: "boot = true}, {source = \"@disk/data\"}") + f"[[resources]]{disk.replace("\"box\"", with: "\"data\"")}"
  meddle(at, BOX.replace("instances/box", with: "disks/data"), {id: "52", name: "data", sizeGb: "30"})?
  let boot: Map[Any] = {source: "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/box", boot: true, deviceName: "root"}
  let data: Map[Any] = {source: boot.get("source")?.require(Str)?.replace("disks/box", with: "disks/data"), deviceName: "data"}
  meddle(at, BOX, {disks: [data, boot]})?
  let _ = adopted(at, both)?
  for listed in [[data, boot], [boot, data]] {
    meddle(at, BOX, {disks: listed})?
    assert cloud.render(planned(at, both)?) == "nothing to change", cloud.render(planned(at, both)?)
  }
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
  assert cloud.declared(at.schema, (fs.cwd()? / "inventory/cloud/boxes.toml").read_text()?)?.resources.len() == 6
  for wrong in [
    {body: NETWORK.replace("iac-trial-net", with: "a/b"), says: "network/a/b: not a name that Google accepts"},
    {body: NETWORK.replace("kind = \"network\"", with: "kind = \"instance\""), says: "instance/iac-trial-net.location: must start with zones/\ninstance/iac-trial-net.autoCreateSubnetworks: Google has no such field\ninstance/iac-trial-net.routingConfig: Google has no such field"},
    {body: VM.replace("\"web\"", with: "1"), says: "instance/box.labels.use: must be string, not integer"},
    {body: NETWORK.replace("false", with: "\"no\""), says: "network/iac-trial-net.autoCreateSubnetworks: must be boolean, not string"},
    {body: NETWORK.replace("routingMode", with: "mode"), says: "network/iac-trial-net.routingConfig.mode: Google has no such field"},
    {body: NETWORK.replace("autoCreateSubnetworks = false", with: "id = \"1\""), says: "network/iac-trial-net.id: only Google sets this"},
    {body: NETWORK + FIREWALL.replace("[\"22\"]", with: "[22]"), says: "firewall/iac-trial-ssh.allowed[0].ports[0]: must be string, not integer"},
    {body: DISK + MACHINE.replace("https://www.googleapis.com/compute/v1/projects/trial-project/", with: ""), says: "instance/iac-trial-vm.machineType: must be a complete link to one thing, starting with https://www.googleapis.com/compute/v1/projects/"},
    {body: DISK.replace("sizeGb", with: "sourceImage = \"https://www.googleapis.com/compute/v1/projects/x/global/images/family/y\"\nsizeGb"), says: "disk/iac-trial-disk.sourceImage: must be a complete link to one thing, starting with https://www.googleapis.com/compute/v1/projects/"},
    {body: FIREWALL.replace("@network/iac-trial-net", with: "global/networks/iac-trial-net"), says: "firewall/iac-trial-ssh.network: must be a complete link to one thing, starting with https://www.googleapis.com/compute/v1/projects/"},
    {body: DISK + MACHINE.replace("tags =", with: "networkInterfaces = [{network = \"global/networks/default\"}]\ntags ="), says: "instance/iac-trial-vm.networkInterfaces[0].network: must be a complete link to one thing, starting with https://www.googleapis.com/compute/v1/projects/"},
    {body: DISK + MACHINE.replace("tags =", with: "serviceAccounts = [{email = \"default\"}]\ntags ="), says: "instance/iac-trial-vm.serviceAccounts[0].email: must be the address of an account"},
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

# Everything about the machine that can change in place, changed.
pure altered() -> Str {
  DISK.replace("\"web\"", with: "\"db\"") + MACHINE.replace("labels = {use = \"web\"}", with: "labels = {use = \"db\"}\ndeletionProtection = true").replace("[\"web\"]", with: "[\"db\"]").replace("\"1\"", with: "\"2\"").replace("autoDelete = false", with: "autoDelete = true")
}

pure protected(body: Str) -> Str {
  body.replace("protected = false\n", with: "").replace("costs =", with: "protected = true\ncosts =")
}

test what_google_can_change_in_place_is_not_replaced { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let before = known(at)?.resources.get(MACHINE_AT)?
  meddle(at, MACHINE_AT, {labels: {use: "web", owner: "them"}})?
  let plan = planned(at, altered())?
  assert [f"{step.action} {step.kind} {step.verb}" for step in plan.steps] == [
    "update disk setLabels", "update instance setDeletionProtection", "update instance setDiskAutoDelete", "update instance setLabels", "update instance setMetadata", "update instance setTags",
  ]
  applied(at, altered(), plan)?
  let after = known(at)?.resources.get(MACHINE_AT)?
  assert planned(at, altered())?.steps.is_empty() and after.get("id")? == before.get("id")?
  # A label that nobody declared stays.
  assert json.encode(after.get("labels")?)? == json.encode({use: "db", owner: "them"})?
  assert json.encode(after.get("tags")?)? == json.encode({items: ["db"]})? and after.get("deletionProtection")? == true
  assert cloud.object(after.get("disks")?.require(List[Any])?[0]).get("autoDelete")? == true
  # And back: what is false is left out by Google.
  make(at, DISK + MACHINE.replace("labels", with: "deletionProtection = false\nlabels"))?
  assert planned(at, DISK + MACHINE.replace("labels", with: "deletionProtection = false\nlabels"))?.steps.is_empty()
}

test an_instance_is_replaced_and_its_disk_stays { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let before = known(at)?.resources
  let bigger = DISK + MACHINE.replace("e2-micro", with: "e2-small")
  let plan = planned(at, bigger)?
  assert summary(plan) == ["delete instance", "create instance"]
  let shown = cloud.render(plan)
  assert "delete instance iac-trial-vm, to make it anew, because these cannot change in place\n  machineType:" in shown and "Google may charge for: e2-small" in shown, shown
  applied(at, bigger, plan)?
  let after = known(at)?.resources
  assert planned(at, bigger)?.steps.is_empty() and after.get(MACHINE_AT)?.get("id")? != before.get(MACHINE_AT)?.get("id")?
  assert json.encode(after.remove(MACHINE_AT))? == json.encode(before.remove(MACHINE_AT))?
  assert "disk iac-trial-disk: sizeGb cannot change without replacing it, which is done only for instances and images; declare one with another name" in problem(planned(at, bigger.replace("\"10\"", with: "\"20\"").replace("10 GB", with: "20 GB")))
}

test a_replacement_interrupted_anywhere_is_finished_without_acting_twice { |ctx|
  let small = DISK + MACHINE
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    var sent = 0
    for wanted in [small, altered().replace("deletionProtection = true\n", with: ""), small, small.replace("e2-micro", with: "e2-small"), ""] {
      while true {
        let plan = planned(at, wanted)?
        if plan.steps.is_empty() { break }
        assert applied(at, wanted, plan, stop_at: step) is Err(_)
        assert settled(at)? == (step != "recorded") and !settled(at)?
        sent += 1
        assert writes(at)? == sent, f"{step}: {writes(at)?} requests for {sent} changes"
      }
    }
    # Two made; a label of the disk and four things of the machine changed, and back; the machine replaced; both deleted.
    assert sent == 16 and known(at)?.resources.is_empty() and known(at)?.operations.len() == 16, f"{sent}"
  }
}

test what_is_not_yet_changed_is_not_recorded_as_declared { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  assert applied(at, altered(), planned(at, altered())?, stop_at: "recorded") is Err(_)
  assert applied(at, altered(), planned(at, altered())?, stop_at: "recorded") is Err(_)
  let fields = [item.fields for item in cloud.load(at.state, PROJECT)?.resources if item.name == "iac-trial-vm"][0]
  assert fields.get("deletionProtection")? == true and json.encode(fields.get("labels")?)? == json.encode({use: "web"})?
}

test no_plan_deletes_or_replaces_what_is_protected { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let kept = protected(DISK + MACHINE)
  make(at, kept)?
  let before = writes(at)?
  let bigger = (DISK + MACHINE).replace("e2-micro", with: "e2-small")
  assert "machineType cannot change without replacing it, and it is protected" in problem(planned(at, protected(bigger)))
  assert "machineType cannot change without replacing it, and it is protected; first apply a plan that only lifts that" in problem(planned(at, bigger))
  # Taking it out of the declaration does not lift the protection.
  assert problem(planned(at, "")) == "disk iac-trial-disk is no longer declared, but it is protected; declare it as not protected and apply that first\ninstance iac-trial-vm is no longer declared, but it is protected; declare it as not protected and apply that first"
  # It can still change in place.
  make(at, kept.replace("[\"web\"]", with: "[\"db\"]"))?
  make(at, kept)?
  assert writes(at)? == before + 2 and planned(at, kept)?.protection.is_empty()
  let lifting = planned(at, DISK + MACHINE)?
  assert cloud.render(lifting) == "stop protecting disk iac-trial-disk\nstop protecting instance iac-trial-vm"
  applied(at, DISK + MACHINE, lifting)?
  assert writes(at)? == before + 2 and summary(planned(at, bigger)?) == ["delete instance", "create instance"]
  assert applied(at, "", planned(at, "")?, stop_at: "intended") is Err(_)
  let state = cloud.load(at.state, PROJECT)?
  (at.state / "state.json").write(json.encode({...state, resources: [{...item, protected: true} for item in state.resources]})?)?
  assert "it is protected" in (match settled(at) {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }) and writes(at)? == before + 2
}

test the_live_drill_covers_every_kind_of_change { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let source = (fs.cwd()? / "tests/fixtures/cloud/trial-instance.toml").read_text()?
  let body = source.lines()[1..].join("\n")
  let there = MACHINE_AT.replace("z-1", with: "us-west1-b")
  var done: List[List[Str]] = []
  for chapter in cloud_story.machine_chapters(f"project = \"{PROJECT}\"\n{body}") {
    let wanted = chapter.body.lines()[1..].join("\n")
    let before = known(at)?.resources.get(there) ?? {}
    done += [doings(planned(at, wanted)?)]
    make(at, wanted)?
    # The drill stops at any drift, and the engine's own changes must not look like it.
    assert planned(at, wanted)?.steps.is_empty() and planned(at, wanted)?.drift.is_empty()
    if chapter.keeps {
      let now = known(at)?.resources.get(there)?
      assert now.get("id")? == before.get("id")? and now.get("status")? == "RUNNING"
    }
  }
  assert done == [
    ["create iac-trial-net", "create iac-trial-disk", "create iac-trial-subnet", "create iac-trial-vm"],
    ["setDeletionProtection iac-trial-vm", "setDiskAutoDelete iac-trial-vm"],
    ["setDeletionProtection iac-trial-vm", "setDiskAutoDelete iac-trial-vm"],
    ["create iac-trial-next", "create iac-trial-data"],
    ["stop iac-trial-vm", "detachDisk iac-trial-vm", "attachDisk iac-trial-vm", "attachDisk iac-trial-vm", "updateShieldedInstanceConfig iac-trial-vm", "start iac-trial-vm"],
    ["stop iac-trial-vm", "detachDisk iac-trial-vm", "detachDisk iac-trial-vm", "attachDisk iac-trial-vm", "updateShieldedInstanceConfig iac-trial-vm", "start iac-trial-vm"],
    ["delete iac-trial-vm", "setLabels iac-trial-disk", "setLabels iac-trial-next", "setLabels iac-trial-data", "create iac-trial-vm"],
    ["delete iac-trial-vm", "delete iac-trial-subnet", "delete iac-trial-data", "delete iac-trial-next", "delete iac-trial-disk", "delete iac-trial-net"],
  ]
  assert known(at)?.resources.is_empty()
}

test a_declaration_that_google_already_meets_changes_only_the_records { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let before = writes(at)?
  # Google chose this name itself. Saying so must not replace the instance.
  let named = DISK + MACHINE.replace("boot = true", with: "boot = true, deviceName = \"persistent-disk-0\"")
  let plan = planned(at, named)?
  assert plan.steps.is_empty() and plan.drift.is_empty() and [change.name for change in plan.redeclared] == ["iac-trial-vm"]
  applied(at, named, plan)?
  assert cloud.size(planned(at, named)?) == 0
  # Someone switched it on, and that is accepted by declaring it. The instance can then not go before it is switched off.
  let disk = {source: LINKED_DISK, boot: true, deviceName: "persistent-disk-0", index: 0}
  meddle(at, MACHINE_AT, {disks: [{...disk, autoDelete: true}]})?
  let tied = named.replace("autoDelete = false", with: "autoDelete = true")
  assert cloud.size(planned(at, tied)?) == 1 and planned(at, tied)?.steps.is_empty()
  applied(at, tied, planned(at, tied)?)?
  assert cloud.size(planned(at, tied)?) == 0 and planned(at, tied)?.drift.is_empty()
  assert "Google would delete the disk" in problem(planned(at, DISK))
  # What counts is how it is at Google, not how it was recorded.
  meddle(at, MACHINE_AT, {disks: [disk]})?
  assert summary(planned(at, DISK)?) == ["delete instance"] and writes(at)? == before
}

test nothing_about_the_disk_of_an_instance_changes_unseen { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let tied = DISK + MACHINE.replace("autoDelete = false", with: "autoDelete = true")
  let silent = DISK + MACHINE.replace(", autoDelete = false", with: "")
  make(at, tied)?
  assert problem(planned(at, silent)) == "instance iac-trial-vm: disks[0].autoDelete is no longer declared; declare the value it should have"
  # Google does not tell false from nothing, so this can be left out, and is watched all the same.
  make(at, DISK + MACHINE)?
  applied(at, silent, planned(at, silent)?)?
  meddle(at, MACHINE_AT, {disks: [{source: LINKED_DISK, boot: true, deviceName: "persistent-disk-0", index: 0, autoDelete: true}]})?
  assert [change.path for item in planned(at, silent)?.drift for change in item.changes] == ["disks"]
  meddle(at, MACHINE_AT, {disks: [{source: LINKED_DISK, boot: true, deviceName: "persistent-disk-0", index: 0, mode: "READ_ONLY"}]})?
  for wanted in [silent, DISK + MACHINE, tied] {
    assert [change.path for item in planned(at, wanted)?.drift for change in item.changes] == ["disks"]
  }
}

test a_disk_outlives_the_image_it_was_made_from { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let made = DISK.replace("sizeGb", with: "sourceImage = \"https://www.googleapis.com/compute/v1/projects/trial-project/global/images/one\"\nsizeGb")
  make(at, made)?
  # Google leaves the field out once the image is deleted.
  let now = known(at)?
  let disk = now.resources.get(DISK_AT)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, resources: now.resources.set(DISK_AT, disk.remove("sourceImage"))})? }?
  assert cloud.size(planned(at, made)?) == 0
  assert "sourceImage cannot change without replacing it" in problem(planned(at, made.replace("images/one", with: "images/two")))
  assert planned(at, DISK)?.steps.is_empty()
  applied(at, DISK, planned(at, DISK)?)?
  assert cloud.size(planned(at, DISK)?) == 0
}

test a_subnetwork_gets_ipv6_once { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + SUBNET)?
  let both = NETWORK + SUBNET.replace("\"IPV4_ONLY\"", with: "\"IPV4_IPV6\"\nipv6AccessType = \"EXTERNAL\"")
  let plan = planned(at, both)?
  assert plan.steps.len() == 1 and (plan.steps[0].body.keys() |> sort()) == ["fingerprint", "ipv6AccessType", "stackType"]
  make(at, both)?
  assert "ipv6AccessType cannot change without replacing it" in problem(planned(at, both.replace("EXTERNAL", with: "INTERNAL")))
}

test adopting_neither_lifts_a_protection_nor_moves_anything { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, protected(DISK))?
  assert "recorded in zones/z-1, not zones/z-2" in adoption_problem(adopted(at, DISK.replace("z-1", with: "z-2")))
  meddle(at, DISK_AT, {id: "someone-elses"})?
  let _ = adopted(at, DISK)?
  let state = cloud.load(at.state, PROJECT)?
  assert state.resources[0].id == "someone-elses" and state.resources[0].protected
  assert "it is protected" in problem(planned(at, "")) and [change.protected for change in planned(at, DISK)?.protection] == [false]
}

test what_others_change_during_an_interruption_is_reported { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK + FIREWALL)?
  let wanted = NETWORK + FIREWALL.replace("\"22\"", with: "\"2222\"")
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "sent") is Err(_)
  meddle(at, RULE, {priority: 7})?
  assert settled(at)?
  let plan = planned(at, wanted)?
  assert cloud.size(plan) == 0 and [change.path for item in plan.drift for change in item.changes] == ["priority"]
}

test a_change_does_not_hide_what_others_did_to_the_same_field { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let all = NETWORK + DISK + MACHINE
  make(at, all)?
  meddle(at, NET, {routingConfig: {routingMode: "REGIONAL", bgpBestPathSelectionMode: "STANDARD"}})?
  meddle(at, DISK_AT, {labels: {use: "web", owner: "them"}})?
  meddle(at, MACHINE_AT, {disks: [{source: LINKED_DISK, boot: true, deviceName: "persistent-disk-0", index: 0, mode: "READ_ONLY"}]})?
  let wanted = NETWORK.replace("REGIONAL", with: "GLOBAL") + DISK.replace("\"web\"", with: "\"db\"") + MACHINE.replace("autoDelete = false", with: "autoDelete = true")
  make(at, wanted)?
  let plan = planned(at, wanted)?
  assert cloud.size(plan) == 0 and ([change.path for item in plan.drift for change in item.changes] |> sort()) == ["disks", "labels.owner", "routingConfig.bgpBestPathSelectionMode"]
}

test what_was_done_and_then_replaced_leaves_a_trace { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  assert applied(at, NETWORK, planned(at, NETWORK)?, stop_at: "sent") is Err(_)
  meddle(at, NET, {id: "someone-elses"})?
  assert "someone has removed or replaced it since" in failed(settled(at))
  let state = cloud.load(at.state, PROJECT)?
  assert state.intent == null and state.resources.is_empty() and [given_up.found for given_up in state.abandoned] == ["someone-elses"]
}

test recording_a_change_needs_what_making_it_needs { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let wired = DISK + MACHINE.replace("tags =", with: "networkInterfaces = [{stackType = \"IPV4_ONLY\"}]\ntags =")
  make(at, wired)?
  meddle(at, MACHINE_AT, {networkInterfaces: [{stackType: "IPV4_ONLY", accessConfigs: [{type: "ONE_TO_ONE_NAT"}]}]})?
  let open = wired.replace("stackType = \"IPV4_ONLY\"", with: "stackType = \"IPV4_ONLY\", accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]")
  assert "declare why, as external_ipv4" in problem(planned(at, open))
  let explained = open.replace("costs = [\"e2-micro\"]", with: "costs = [\"e2-micro\"]\nexternal_ipv4 = \"a test\"")
  assert "Google may charge for" in problem(planned(at, explained))
  assert cloud.size(planned(at, explained.replace("costs = [\"e2-micro\"]", with: "costs = [\"e2-micro\", \"external IPv4 address\"]"))?) == 1
  # Making a lost disk again lifts its protection only if the plan says so.
  make(at, wired.replace("protected = false\n", with: ""))?
  let now = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, resources: now.resources.remove(DISK_AT).remove(MACHINE_AT)})? }?
  assert [change.protected for change in planned(at, wired)?.protection] == [false]
}

test a_late_deletion_cannot_meet_a_new_instance { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let bigger = DISK + MACHINE.replace("e2-micro", with: "e2-small")
  assert applied(at, bigger, planned(at, bigger)?, stop_at: "intended") is Err(_)
  # Someone else makes another one of that name. Nothing can be planned for it while the deletion may still arrive.
  meddle(at, MACHINE_AT, {id: "someone-elses"})?
  assert "someone replaced it" in failed(settled(at)) and cloud.load(at.state, PROJECT)?.intent != null
  assert adopted(at, bigger) is Err(_) and "settle it first" in problem(planned(at, bigger))
  give_up(at)?
  assert "adopt it to accept that" in problem(planned(at, bigger))
  # The same holds if it is merely gone.
  let gone = trial(test.temp_dir(ctx)? / "gone")?
  (at.google / "known.json").copy(to: gone.google / "known.json")?
  let _ = adopted(gone, DISK + MACHINE)?
  assert applied(gone, DISK, planned(gone, DISK)?, stop_at: "intended") is Err(_)
  let now = known(gone)?
  env ({IAC_FAKE_GOOGLE: gone.google}) { fake_google.know({...now, resources: now.resources.remove(MACHINE_AT)})? }?
  # Google may not list a deletion it has just done, so settle waits that out before it tells to give the change up.
  let soon = settled(gone)
  let unfinished = match soon {
    Ok(_) => false
    Err(failure) => failure is cloud.CloudError.Unfinished
  }
  assert unfinished and "it is gone" in failed(soon) and cloud.load(gone.state, PROJECT)?.intent != null
  later(gone, 11)?
  assert "abandon the change" in failed(settled(gone)) and cloud.load(gone.state, PROJECT)?.intent != null
}

test an_instance_gives_up_its_disk_before_another_gets_it { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let named = DISK + MACHINE.replace("boot = true", with: "boot = true, deviceName = \"data.1\"")
  make(at, named)?
  make(at, named.replace("autoDelete = false", with: "autoDelete = true"))?
  make(at, named)?
  let renamed = named.replace("iac-trial-vm", with: "iac-trial-other")
  assert summary(planned(at, renamed)?) == ["delete instance", "create instance"]
  make(at, renamed)?
  # Two of them can swap their disks, because both have given theirs up before either gets another.
  let two = DISK.replace("iac-trial-disk", with: "iac-trial-next") + MACHINE.replace("iac-trial-disk", with: "iac-trial-next")
  make(at, renamed + two)?
  let swapped = (renamed + two).replace("@disk/iac-trial-disk", with: "@disk/x").replace("@disk/iac-trial-next", with: "@disk/iac-trial-disk").replace("@disk/x", with: "@disk/iac-trial-next")
  assert doings(planned(at, swapped)?) == [
    "stop iac-trial-other", "detachDisk iac-trial-other", "stop iac-trial-vm", "detachDisk iac-trial-vm", "attachDisk iac-trial-other", "start iac-trial-other", "attachDisk iac-trial-vm", "start iac-trial-vm",
  ]
  make(at, swapped)?
  assert cloud.size(planned(at, swapped)?) == 0
  # The same if both are replaced for another reason.
  let grown = (renamed + two).replace("e2-micro", with: "e2-small")
  assert summary(planned(at, grown)?) == ["delete instance", "delete instance", "create instance", "create instance"]
  make(at, grown)?
  assert cloud.size(planned(at, grown)?) == 0
}

# The steps of a plan by what they do, and to what.
pure doings(plan: cloud.Plan) -> List[Str] {
  [f"{if step.verb == "" { f"{step.action}" } else { step.verb }} {step.name}" for step in plan.steps]
}

pure kept_for_now(plan: cloud.Plan) -> List[Str] {
  [kept.disk.name for kept in plan.later]
}

const NEXT_AT = "projects/trial-project/zones/z-1/disks/iac-trial-next"
const LINKED_NEXT = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/iac-trial-next"
const SWAP_STEPS = ["stop iac-trial-vm", "detachDisk iac-trial-vm", "attachDisk iac-trial-vm", "start iac-trial-vm"]

pure disks() -> Str {
  DISK + DISK.replace("iac-trial-disk", with: "iac-trial-next")
}

# A machine with an external address that nobody has reserved, and two disks, one of which it has.
pure wired() -> Str {
  disks() + MACHINE.replace("tags =", with: "networkInterfaces = [{stackType = \"IPV4_ONLY\", accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]}]\ntags =").replace("costs = [\"e2-micro\"]", with: "costs = [\"e2-micro\", \"external IPv4 address\"]\nexternal_ipv4 = \"a test\"")
}

pure from_next(body: Str) -> Str {
  body.replace("@disk/iac-trial-disk", with: "@disk/iac-trial-next")
}

proc machine_now(at: Trial) -> Result[Map[Any], Error] {
  known(at)?.resources.get(MACHINE_AT)
}

pure booted_from(machine: Map[Any]) -> Str {
  [cloud.text(cloud.object(disk).get("source") ?? null).split("/")[-1] for disk in cloud.items_of(machine.get("disks") ?? null) if cloud.object(disk).get("boot") == Ok(true)].join(",")
}

test an_instance_gets_another_boot_disk_and_goes_back { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let before = known(at)?.resources
  for case in [{wanted: from_next(wired()), disk: "iac-trial-next"}, {wanted: wired(), disk: "iac-trial-disk"}] {
    let plan = planned(at, case.wanted)?
    assert doings(plan) == SWAP_STEPS and plan.halfway.is_empty()
    applied(at, case.wanted, plan)?
    let now = machine_now(at)?
    assert booted_from(now) == case.disk and now.get("status")? == "RUNNING" and now.get("id")? == before.get(MACHINE_AT)?.get("id")?
    # Its new address is what we brought about, not what someone changed.
    assert json.encode(now.get("networkInterfaces")?)? != json.encode(before.get(MACHINE_AT)?.get("networkInterfaces")?)?
    assert cloud.render(planned(at, case.wanted)?) == "nothing to change"
  }
  assert json.encode(known(at)?.resources.remove(MACHINE_AT))? == json.encode(before.remove(MACHINE_AT))?
  let shown = cloud.render(planned(at, from_next(wired()))?)
  assert "stop instance iac-trial-vm\n  Google may charge for: e2-micro, external IPv4 address\n  status: \"RUNNING\" -> \"TERMINATED\"\n  networkInterfaces[0].accessConfigs[0].natIP: \"192.0.2." in shown, shown
  assert f"detach the boot disk of instance iac-trial-vm" in shown and f"  boot disk: \"{LINKED_DISK}\" -> nothing" in shown and f"  boot disk: nothing -> \"{LINKED_NEXT}\"" in shown, shown
}

# The machine with an external IPv6 address too, whether Google lists its entry or leaves it out.
pure six(body: Str) -> Str {
  body.replace("networkInterfaces = [{stackType = \"IPV4_ONLY\"", with: "networkInterfaces = [{stackType = \"IPV4_IPV6\", ipv6AccessConfigs = [{networkTier = \"PREMIUM\", type = \"DIRECT_IPV6\"}]")
}

proc without_ipv6_entry(at: Trial) -> Result[Unit, Error] {
  let wire = cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0])
  meddle(at, MACHINE_AT, {networkInterfaces: [wire.remove("ipv6AccessConfigs")]})
}

test an_external_address_that_is_lost_is_named_and_does_not_block_the_way { |ctx|
  for back in [false, true] {
    let at = trial(test.temp_dir(ctx)? / f"{back}")?
    let start = kept(six(wired()))
    make(at, start)?
    let address = cloud.items_of(cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0]).get("ipv6AccessConfigs")?)[0]
    let wanted = naming(kept(six(from_next(wired()))), "iac-trial-disk")
    let text = cloud.render(planned(at, wanted)?)
    assert f"  networkInterfaces[0].ipv6AccessConfigs[0].externalIpv6: {json.encode(cloud.object(address).get("externalIpv6")?)?} -> nothing" in text.lines() and "Unless someone has reserved these addresses" in text, text
    assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_)
    without_ipv6_entry(at)?
    assert planned(at, wanted)?.drift.is_empty() and planned(at, start)?.drift.is_empty()
    assert doings(planned(at, wanted)?) == SWAP_STEPS[1..] and doings(planned(at, start)?) == ["start iac-trial-vm"]
    # One step later nothing is different, because the record of the address is kept too.
    if !back { assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_) }
    let goal = if back { start } else { wanted }
    make(at, goal)?
    # Now it runs, and the entry is still missing. That is said, and is no reason to replace it.
    let left = planned(at, goal)?
    assert left.steps.is_empty() and "not declared, but changed: instance iac-trial-vm\n  networkInterfaces[0].ipv6AccessConfigs: [" in cloud.render(left) and "] -> nothing" in cloud.render(left), cloud.render(left)
  }
}

# The protected machine, before it is declared with an external IPv4 address and after.
pure closed() -> Str {
  kept(wired().replace(", accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]", with: "").replace(", \"external IPv4 address\"]\nexternal_ipv4 = \"a test\"", with: "]"))
}

# The machine without the external IPv4 address that it was declared with.
pure shut(body: Str) -> Str {
  body.replace("accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]", with: "accessConfigs = []").replace(", \"external IPv4 address\"]\nexternal_ipv4 = \"a test\"", with: "]")
}

pure opened() -> Str {
  kept(wired())
}

const OPENING = ["addAccessConfig iac-trial-vm"]

# The external IPv4 address that the machine has at Google, or an empty text.
proc outside(at: Trial) -> Result[Str, Error] {
  let entries = cloud.items_of(cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0]).get("accessConfigs") ?? null)
  assert entries.len() <= 1
  Ok(if entries.is_empty() { "" } else { cloud.text(cloud.object(entries[0]).get("natIP") ?? null) })
}

proc without_ipv4_entry(at: Trial) -> Result[Unit, Error] {
  let wire = cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0])
  meddle(at, MACHINE_AT, {networkInterfaces: [wire.remove("accessConfigs")]})
}

test a_protected_instance_that_runs_gets_an_external_address { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, closed())?
  let before = machine_now(at)?
  let sent = writes(at)?
  assert "Google may charge for [\"e2-micro\",\"external IPv4 address\"], and its declaration allows [\"e2-micro\"] as costs" in problem(planned(at, opened().replace(", \"external IPv4 address\"", with: "")))
  let plan = planned(at, opened())?
  assert cloud.render(plan) == "add an external IPv4 address to instance iac-trial-vm\n  Google may charge for: e2-micro, external IPv4 address\n  external IPv4 address of nic0: nothing -> \"ONE_TO_ONE_NAT\"", cloud.render(plan)
  applied(at, opened(), plan)?
  # Nothing but the address is different, so it was neither stopped nor replaced.
  let after = machine_now(at)?
  let wire = cloud.object(cloud.items_of(after.get("networkInterfaces")?)[0])
  assert outside(at)?.starts_with("192.0.2.") and writes(at)? == sent + 1 and after.get("status")? == "RUNNING"
  assert json.encode(after.set("networkInterfaces", [wire.remove("accessConfigs")]))? == json.encode(before)?
  assert cloud.render(planned(at, opened())?) == "nothing to change"
  # Leaving it out does not take it away, it is not changed, and nothing else about the interface can change with it.
  assert "networkInterfaces[0].accessConfigs is no longer declared; declare the value it should have" in problem(planned(at, closed()))
  let fixed = "networkInterfaces cannot change without replacing it, and it is protected"
  for entry in ["accessConfigs = [{type = \"ONE_TO_ONE_NAT\", networkTier = \"STANDARD\"}]", "accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}, {type = \"ONE_TO_ONE_NAT\"}]"] {
    let costs = if entry.split("{").len() == 3 { ", \"external IPv4 address\", \"external IPv4 address\"" } else { ", \"external IPv4 address\"" }
    let body = opened().replace("accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]", with: entry).replace(", \"external IPv4 address\"", with: costs)
    assert fixed in problem(planned(at, body)), f"{entry}: {problem(planned(at, body))}"
  }
  let other = trial(test.temp_dir(ctx)? / "other")?
  make(other, closed())?
  assert fixed in problem(planned(other, opened().replace("IPV4_ONLY", with: "IPV4_IPV6")))
  assert "natIP: whether this costs something is not known here" in problem(planned(other, opened().replace("\"ONE_TO_ONE_NAT\"", with: "\"ONE_TO_ONE_NAT\", natIP = \"192.0.2.1\"")))
  assert writes(at)? == sent + 1 and outside(other)? == ""
}

test an_external_address_is_added_once_wherever_that_is_interrupted { |ctx|
  for step in cloud.STEPS + ["request", "answer"] {
    let at = trial(test.temp_dir(ctx)? / step)?
    make(at, closed())?
    let sent = writes(at)?
    let plan = planned(at, opened())?
    if step not in cloud.STEPS { (at.google / "fault").write(step)? }
    assert applied(at, opened(), plan, stop_at: step) is Err(_)
    assert settled(at)? == (step != "recorded") and !settled(at)?
    # Only a request that was lost on its way is sent twice.
    assert writes(at)? == sent + (if step == "request" { 2 } else { 1 }) and outside(at)? != "", step
    assert cloud.render(planned(at, opened())?) == "nothing to change"
  }
  # Google does it, and does not list it yet when it is settled.
  let at = trial(test.temp_dir(ctx)? / "unlisted")?
  make(at, closed())?
  let sent = writes(at)?
  assert applied(at, opened(), planned(at, opened())?, stop_at: "sent") is Err(_)
  let listed = known(at)?
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...listed, operations: []})? }?
  assert "does not list this change yet" in failed(settled(at)) and writes(at)? == sent + 1
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know(listed)? }?
  assert settled(at)? and cloud.render(planned(at, opened())?) == "nothing to change"
}

test an_external_address_that_google_refuses_is_not_recorded { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, closed())?
  let plan = planned(at, opened())?
  let before = cloud.load(at.state, PROJECT)?
  for case in [{fault: "refusal", says: "Required permission is missing"}, {fault: "operation", says: "QUOTA_EXCEEDED"}] {
    (at.google / "fault").write(case.fault)?
    assert case.says in message(applied(at, opened(), plan)) and outside(at)? == ""
    assert cloud.load(at.state, PROJECT)? == before and planned(at, opened())? == plan
  }
  # Someone else is faster. Nothing is sent, and what they did only has to be recorded.
  let sent = writes(at)?
  let wire = cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0])
  meddle(at, MACHINE_AT, {networkInterfaces: [wire.set("accessConfigs", [{type: "ONE_TO_ONE_NAT", natIP: "192.0.2.200"}])]})?
  assert "plan again" in message(applied(at, opened(), plan))
  make(at, opened())?
  assert writes(at)? == sent and outside(at)? == "192.0.2.200" and cloud.render(planned(at, opened())?) == "nothing to change"
}

test an_external_address_is_added_after_everything_that_stops_an_instance { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, closed())?
  let moved = naming(from_next(opened()), "iac-trial-disk")
  assert doings(planned(at, moved)?) == SWAP_STEPS + OPENING
  make(at, moved)?
  assert outside(at)? != "" and cloud.render(planned(at, moved)?) == "nothing to change"
  # The same for a change that stops an instance without a new disk.
  let loose = trial(test.temp_dir(ctx)? / "loose")?
  make(loose, secured(closed().replace("protected = true\ncosts = [\"e2-micro\"", with: "costs = [\"e2-micro\""), true))?
  let relaxed = secured(wired(), false)
  assert doings(planned(loose, relaxed)?) == ["stop iac-trial-vm", "updateShieldedInstanceConfig iac-trial-vm", "start iac-trial-vm"] + OPENING
  make(loose, relaxed)?
  assert outside(loose)? != "" and cloud.render(planned(loose, relaxed)?) == "nothing to change"
}

test an_external_address_that_someone_took_away_is_added_again_or_given_up { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, opened())?
  without_ipv4_entry(at)?
  assert doings(planned(at, opened())?) == OPENING
  # While the instance is off, Google may list no address, and that is no reason to do anything.
  meddle(at, MACHINE_AT, {status: "TERMINATED"})?
  assert cloud.size(planned(at, opened())?) == 0
  meddle(at, MACHINE_AT, {status: "RUNNING"})?
  make(at, opened())?
  assert outside(at)? != "" and cloud.render(planned(at, opened())?) == "nothing to change"
  # Declaring that there is none is only recorded, once someone has taken it away.
  without_ipv4_entry(at)?
  let sent = writes(at)?
  let none = shut(opened())
  assert planned(at, none)?.steps.is_empty() and planned(at, none)?.redeclared.len() == 1
  make(at, none)?
  assert writes(at)? == sent and cloud.render(planned(at, none)?) == "nothing to change"
  # One that never had an address gets none while it is off.
  meddle(at, MACHINE_AT, {status: "TERMINATED"})?
  assert "instance iac-trial-vm: it is TERMINATED, and gets an external IPv4 address only while it runs; plan again when it is RUNNING" in problem(planned(at, opened()))
}

const CLOSING = ["deleteAccessConfig iac-trial-vm"]

# The machine with an external address of each kind.
pure both_ways() -> Str {
  kept(six(wired()))
}

test an_external_ipv4_address_is_taken_away_and_nothing_else { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, both_ways())?
  let before = machine_now(at)?
  let address = outside(at)?
  let sent = writes(at)?
  let wanted = shut(both_ways())
  let plan = planned(at, wanted)?
  assert cloud.render(plan) == f"take the external IPv4 address away from instance iac-trial-vm\n  Google may charge for: e2-micro\n  external IPv4 address of nic0: \"ONE_TO_ONE_NAT\" -> nothing\n  networkInterfaces[0].accessConfigs[0].natIP: \"{address}\" -> nothing\n  Nobody has reserved this address, so it goes back to Google and cannot be had again\n  The external IPv6 address 2001:db8::{address.split(".")[-1]} stays", cloud.render(plan)
  applied(at, wanted, plan)?
  let wire = cloud.object(cloud.items_of(before.get("networkInterfaces")?)[0])
  assert "ipv6AccessConfigs" in wire and json.encode(machine_now(at)?)? == json.encode(before.set("networkInterfaces", [wire.remove("accessConfigs")]))?
  assert writes(at)? == sent + 1 and cloud.render(planned(at, wanted)?) == "nothing to change"
  # One that comes back is taken away again, and it can be declared again.
  meddle(at, MACHINE_AT, {networkInterfaces: [wire]})?
  assert doings(planned(at, wanted)?) == CLOSING
  make(at, wanted)?
  make(at, both_ways())?
  assert outside(at)? != ""
}

test an_external_address_is_taken_away_once_wherever_that_is_interrupted { |ctx|
  for step in cloud.STEPS + ["request", "answer"] {
    let at = trial(test.temp_dir(ctx)? / step)?
    make(at, both_ways())?
    let sent = writes(at)?
    let wanted = shut(both_ways())
    let plan = planned(at, wanted)?
    if step not in cloud.STEPS { (at.google / "fault").write(step)? }
    assert applied(at, wanted, plan, stop_at: step) is Err(_)
    assert settled(at)? == (step != "recorded") and !settled(at)?
    assert writes(at)? == sent + (if step == "request" { 2 } else { 1 }) and outside(at)? == "", step
    assert cloud.render(planned(at, wanted)?) == "nothing to change"
  }
  let at = trial(test.temp_dir(ctx)? / "refused")?
  make(at, both_ways())?
  let before = cloud.load(at.state, PROJECT)?
  for case in [{fault: "refusal", says: "Required permission is missing"}, {fault: "operation", says: "QUOTA_EXCEEDED"}] {
    let plan = planned(at, shut(both_ways()))?
    (at.google / "fault").write(case.fault)?
    assert case.says in message(applied(at, shut(both_ways()), plan)) and outside(at)? != "" and cloud.load(at.state, PROJECT)? == before
  }
}

test an_interrupted_removal_takes_away_only_the_address_that_was_planned { |ctx|
  let entry = {name: "External NAT", type: "ONE_TO_ONE_NAT", natIP: "192.0.2.200"}
  for case in [
    {list: "accessConfigs", entries: [entry], says: "someone changed networkInterfaces[0].accessConfigs[0].natIP since this was planned"},
    {list: "ipv6AccessConfigs", entries: [], says: "it no longer has the external IPv6 address 2001:db8::"},
    {list: "ipv6AccessConfigs", entries: [{...entry, natIP: ""}], says: "the name \"External NAT\" does not mean its external IPv4 address alone"},
  ] {
    let at = trial(test.temp_dir(ctx)? / f"{case.list}-{case.entries.len()}")?
    make(at, both_ways())?
    let wanted = shut(both_ways())
    assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
    let sent = writes(at)?
    let wire = cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0])
    meddle(at, MACHINE_AT, {networkInterfaces: [wire.set(case.list, case.entries)]})?
    let said = failed(settled(at))
    assert case.says in said and writes(at)? == sent and outside(at)? != "", said
  }
}

test an_instance_keeps_an_external_address_unless_it_is_said_why_not { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, opened())?
  let wanted = shut(opened())
  assert "without its external IPv4 address it has no external address at all" in problem(planned(at, wanted)), problem(planned(at, wanted))
  let reasoned = wanted.replace("costs = [\"e2-micro\"]", with: "costs = [\"e2-micro\"]\ninternal_only = \"it is reached from the inside\"")
  assert "No external address is left: it is reached from the inside" in cloud.render(planned(at, reasoned)?)
  # An address that someone has reserved goes on costing money.
  let reserved: Map[Str] = {[outside(at)?]: "my-address"}
  (at.google / "reserved").write(json.encode(reserved)?)?
  assert "This address is reserved as my-address, so Google goes on charging for it" in cloud.render(planned(at, reasoned)?)
  # While it is off, Google does not say which address it would be.
  let wire = cloud.object(cloud.items_of(machine_now(at)?.get("networkInterfaces")?)[0])
  meddle(at, MACHINE_AT, {status: "TERMINATED"})?
  assert "it is TERMINATED, and loses its external IPv4 address only while it runs" in problem(planned(at, reasoned))
  meddle(at, MACHINE_AT, {status: "RUNNING", networkInterfaces: [wire.set("ipv6AccessConfigs", [{name: "External NAT", externalIpv6: "2001:db8::9"}])]})?
  assert "does not mean its external IPv4 address alone" in problem(planned(at, reasoned))
}

test an_external_address_is_taken_away_before_anything_stops_the_instance { |ctx|
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    make(at, both_ways())?
    let wanted = naming(from_next(shut(both_ways())), "iac-trial-disk").replace("use = \"web\"", with: "use = \"db\"")
    var runs = 0
    while cloud.size(planned(at, wanted)?) > 0 {
      let plan = planned(at, wanted)?
      let _ = applied(at, wanted, plan, stop_at: step)
      let _ = settled(at)?
      runs += 1
      assert runs < 20
    }
    let now = machine_now(at)?
    assert outside(at)? == "" and booted_from(now) == "iac-trial-next" and now.get("status")? == "RUNNING"
  }
  let at = trial(test.temp_dir(ctx)? / "whole")?
  make(at, both_ways())?
  let wanted = naming(from_next(shut(both_ways())), "iac-trial-disk")
  assert doings(planned(at, wanted)?) == CLOSING + SWAP_STEPS
  make(at, wanted)?
  assert outside(at)? == "" and cloud.render(planned(at, wanted)?) == "nothing to change"
}

test an_external_ipv4_address_is_declared_with_a_reason { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let reason = "external_ipv4 = \"a test\""
  for wrong in [
    {body: opened().replace(reason, with: ""), says: "it has an external IPv4 address, which costs money; declare why"},
    {body: opened().replace(reason, with: "external_ipv4 = \" \""), says: "it has an external IPv4 address, which costs money; declare why"},
    {body: closed().replace("costs = [\"e2-micro\"]", with: f"costs = [\"e2-micro\"]\n{reason}"), says: "gives a reason for an external IPv4 address, but none is declared"},
    {body: opened().replace(reason, with: f"{reason}\ninternal_only = \"why\""), says: "gives a reason to have no external address, but one is declared"},
    {body: DISK.replace("costs =", with: f"{reason}\ncosts ="), says: "only an instance has external_ipv4"},
  ] { assert wrong.says in problem(planned(at, wrong.body)), problem(planned(at, wrong.body)) }
}

test a_swap_interrupted_anywhere_is_finished_and_the_instance_runs { |ctx|
  for step in cloud.STEPS + ["request", "answer"] {
    let at = trial(test.temp_dir(ctx)? / step)?
    make(at, wired().replace("autoDelete = false", with: "autoDelete = true"))?
    let id = machine_now(at)?.get("id")?
    var sent = writes(at)?
    for wanted in [from_next(wired()), wired()] {
      while true {
        let plan = planned(at, wanted)?
        if plan.steps.is_empty() { break }
        if step in cloud.STEPS { assert applied(at, wanted, plan, stop_at: step) is Err(_) } else {
          (at.google / "fault").write(step)?
          assert applied(at, wanted, plan) is Err(_)
          if step == "request" { sent += 1 }
        }
        assert settled(at)? == (step != "recorded") and !settled(at)?
        sent += 1
        assert writes(at)? == sent, f"{step}: {writes(at)?} requests for {sent} changes"
        let left = planned(at, wanted)?
        assert left.drift.is_empty() and left.steps.len() == plan.steps.len() - 1, cloud.render(left)
      }
      let now = machine_now(at)?
      assert now.get("status")? == "RUNNING" and now.get("id")? == id and booted_from(now) == (if wanted == wired() { "iac-trial-disk" } else { "iac-trial-next" })
    }
    assert DISK_AT in known(at)?.resources and NEXT_AT in known(at)?.resources
    assert true not in [item.restart != null for item in cloud.load(at.state, PROJECT)?.resources]
  }
}

test auto_delete_is_off_before_a_boot_disk_is_taken_off { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired().replace("autoDelete = false", with: "autoDelete = true"))?
  let wanted = from_next(wired())
  assert doings(planned(at, wanted)?) == ["setDiskAutoDelete iac-trial-vm"] + SWAP_STEPS
  assert "instance iac-trial-vm: its new boot disk must be declared with autoDelete = false" in problem(planned(at, wanted.replace("autoDelete = false", with: "autoDelete = true")))
  # Someone ties it again after the instance was stopped.
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_)
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_)
  let plan = planned(at, wanted)?
  assert doings(plan) == SWAP_STEPS[1..]
  assert applied(at, wanted, plan, stop_at: "intended") is Err(_)
  let tied = {source: LINKED_DISK, boot: true, deviceName: "persistent-disk-0", index: 0, autoDelete: true}
  meddle(at, MACHINE_AT, {disks: [tied]})?
  let before = writes(at)?
  assert "Google would delete the disk iac-trial-disk with it" in failed(settled(at)) and writes(at)? == before
  give_up(at)?
  assert doings(planned(at, wanted)?) == ["setDiskAutoDelete iac-trial-vm"] + SWAP_STEPS[1..]
  make(at, wanted)?
  assert booted_from(machine_now(at)?) == "iac-trial-next" and machine_now(at)?.get("status")? == "RUNNING"
}

test an_instance_that_was_off_stays_off { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  for status in ["TERMINATED", "STOPPED"] {
    meddle(at, MACHINE_AT, {status: status})?
    let wanted = if status == "STOPPED" { wired() } else { from_next(wired()) }
    assert doings(planned(at, wanted)?) == ["detachDisk iac-trial-vm", "attachDisk iac-trial-vm"]
    make(at, wanted)?
    assert machine_now(at)?.get("status")? == status and planned(at, wanted)?.steps.is_empty()
  }
  # Nothing is begun while it is neither on nor off.
  meddle(at, MACHINE_AT, {status: "SUSPENDED"})?
  assert "instance iac-trial-vm: it is SUSPENDED; plan again when it is RUNNING or TERMINATED" in problem(planned(at, from_next(wired())))
}

pure naming(body: Str, disk: Str) -> Str {
  body.replace("protected = true", with: f"protected = true\ndetach = \"@disk/{disk}\"")
}

test a_protected_instance_gives_up_only_the_disk_that_is_named { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let kept = disks() + protected(MACHINE)
  make(at, kept)?
  let wanted = from_next(kept)
  let refusal = "instance iac-trial-vm: it is protected; declare detach = \"@disk/iac-trial-disk\" for it to allow that it is stopped and that disk taken off"
  # Neither the wrong disk nor lifting the protection in the same plan is enough.
  for body in [wanted, naming(wanted, "iac-trial-next"), wanted.replace("protected = true\n", with: "")] { assert refusal in problem(planned(at, body)), problem(planned(at, body)) }
  let allowed = naming(wanted, "iac-trial-disk")
  # It stays allowed between the steps.
  for left in [4, 3, 2, 1] {
    let plan = planned(at, allowed)?
    assert plan.steps.len() == left and applied(at, allowed, plan, stop_at: "recorded") is Err(_)
  }
  assert cloud.size(planned(at, allowed)?) == 0 and cloud.load(at.state, PROJECT)?.resources[-1].protected
  # What was allowed once does not allow the way back.
  assert "declare detach = \"@disk/iac-trial-next\"" in problem(planned(at, naming(kept, "iac-trial-disk")))
  make(at, naming(kept, "iac-trial-next"))?
  assert booted_from(machine_now(at)?) == "iac-trial-disk"
  assert "instance/iac-trial-vm.detach: must be a disk of an instance" in failed(declared(at, naming(kept, "iac-trial-next").replace("\"@disk/iac-trial-next\"\n", with: "\"iac-trial-next\"\n")))
  assert "@disk/gone is not declared" in failed(declared(at, naming(kept, "gone")))
}

test adopting_does_not_lose_a_start_that_is_owed { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let wanted = from_next(wired())
  for _step in [1, 2] { assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_) }
  assert cloud.render_adopted(adopted(at, wanted)?) == "nothing to adopt" and doings(planned(at, wanted)?) == SWAP_STEPS[2..]
  # Someone makes another instance under its name. Only adopting leads on from there, so it is not refused, but says what is dropped.
  let owed = (at.state / "state.json").read_text()?
  let said = "instance iac-trial-vm is off and stays so; the one that it replaces was stopped here and still to be started again"
  for status in ["RUNNING", "TERMINATED"] {
    (at.state / "state.json").write(owed)?
    meddle(at, MACHINE_AT, {id: "77", status: status, disks: [{source: LINKED_NEXT, boot: true, deviceName: "persistent-disk-0", index: 0}]})?
    assert "someone replaced it; adopt it to accept that" in problem(planned(at, wanted))
    let told = said in cloud.render_adopted(adopted(at, wanted)?)
    assert told == (status == "TERMINATED"), status
    assert planned(at, wanted)?.steps.is_empty() and machine_now(at)?.get("status")? == status
  }
}

test a_swap_that_cannot_finish_says_how_the_instance_is { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let wanted = from_next(wired())
  for _step in [1, 2] { assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_) }
  let state = "instance iac-trial-vm is TERMINATED, without a boot disk; it ran when it was to be stopped here, and was not started here since"
  let left = planned(at, wanted)?
  assert cloud.render(left).lines()[0] == state and doings(left) == SWAP_STEPS[2..]
  # It is said too if something else keeps it from going on.
  assert state in problem(planned(at, wanted.replace("costs = [\"e2-micro\", \"external IPv4 address\"]", with: ""))).lines()
  # Another instance takes the disk, before the next plan or after it.
  meddle(at, BOX, {id: "51", disks: [{source: LINKED_NEXT, boot: true}]})?
  let taken = problem(planned(at, wanted)).lines()
  assert state in taken and "instance iac-trial-vm: its disk iac-trial-next is in use by instance box" in taken
  meddle(at, BOX, {id: "51", disks: []})?
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
  meddle(at, BOX, {id: "51", disks: [{source: LINKED_NEXT, boot: true}]})?
  assert "attach a boot disk to instance iac-trial-vm: HTTP 400" in failed(settled(at))
  give_up(at)?
  # Going back is the same with the old disk.
  assert doings(planned(at, wired())?) == SWAP_STEPS[2..]
  (at.google / "fault").write("operation")?
  assert "QUOTA_EXCEEDED" in message(applied(at, wired(), planned(at, wired())?))
  assert applied(at, wired(), planned(at, wired())?, stop_at: "recorded") is Err(_)
  let off = planned(at, wired())?
  assert off.halfway == ["instance iac-trial-vm is TERMINATED, with the boot disk iac-trial-disk; it ran when it was to be stopped here, and was not started here since"] and doings(off) == ["start iac-trial-vm"]
  # It runs again before anything else is changed, and the rest is not lost.
  let edited = wired().replace("labels = {use = \"web\"}\nnetworkInterfaces", with: "labels = {use = \"db\"}\nnetworkInterfaces")
  assert doings(planned(at, edited)?) == ["start iac-trial-vm", "setLabels iac-trial-vm"]
  make(at, edited)?
  assert cloud.size(planned(at, edited)?) == 0 and machine_now(at)?.get("status")? == "RUNNING"
}

test a_stop_that_was_given_up_is_still_made_good { |ctx|
  for happened in [true, false] {
    let at = trial(test.temp_dir(ctx)? / f"{happened}")?
    make(at, wired())?
    let wanted = from_next(wired())
    assert applied(at, wanted, planned(at, wanted)?, stop_at: if happened { "sent" } else { "intended" }) is Err(_)
    # Google has forgotten the change by the time that someone looks.
    let now = known(at)?
    env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.know({...now, operations: []})? }?
    give_up(at)?
    if happened {
      let plan = planned(at, wired())?
      assert doings(plan) == ["start iac-trial-vm"] and "That stop was given up, so someone else may have stopped it: check that before starting it" in plan.halfway.join(""), cloud.render(plan)
    } else {
      # It never stopped, so nothing is left to make good.
      assert cloud.render(planned(at, wired())?) == "nothing to change"
    }
    make(at, wired())?
    assert cloud.size(planned(at, wired())?) == 0 and machine_now(at)?.get("status")? == "RUNNING"
    if happened {
      # It has been started since, so the next stop is known to be our own.
      assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_)
      let halfway = planned(at, wanted)?.halfway.join("")
      assert "it ran when it was to be stopped here" in halfway and "given up" not in halfway, halfway
      make(at, wired())?
    }
    meddle(at, MACHINE_AT, {status: "TERMINATED"})?
    assert cloud.size(planned(at, wired())?) == 0
  }
}

proc left_off(at: Trial) -> Result[List[Str], Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.left_off(world(), at.state, PROJECT)? }
}

# Someone switches the machine off or on.
proc switched(at: Trial, verb: Str) -> Result[Unit, Error] {
  let now = known(at)?
  let url = f"https://compute.googleapis.com/compute/v1/{MACHINE_AT}/{verb}?requestId=by-hand-{now.next}"
  let reply = env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.call("POST", url, null)? }?
  assert reply.status == 200
  Ok()
}

# Someone does that between the moment when it is written down that the machine is to be stopped and the last look at it.
proc switch_off(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if step != "intended" { return Ok() }
  let now = fake_google.known()?
  fake_google.know({...now, resources: now.resources.set(MACHINE_AT, now.resources.get(MACHINE_AT)?.set("status", "TERMINATED"))})
}

proc applied_and_switched_off(at: Trial, body: Str, plan: cloud.Plan) -> Result[Unit, Error] {
  let world = cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after: switch_off, admit: fake_google.admit)
  env ({IAC_FAKE_GOOGLE: at.google}) { cloud.apply(world, at.schema, declared(at, body)?, at.state, plan)? }
}

test whoever_switches_an_instance_off_during_a_swap_is_respected { |ctx|
  let wanted = from_next(wired())
  for case in ["before the stop is sent", "after Google refused the stop", "after the stop failed"] {
    let at = trial(test.temp_dir(ctx)? / case.split(" ")[-1])?
    make(at, wired())?
    let plan = planned(at, wanted)?
    if case == "before the stop is sent" {
      assert "someone changed status since this was planned" in message(applied_and_switched_off(at, wanted, plan))
    } else {
      (at.google / "fault").write(if case == "after the stop failed" { "operation" } else { "refusal" })?
      assert applied(at, wanted, plan) is Err(_)
      assert left_off(at)?.is_empty()
      switched(at, "stop")?
    }
    # Their machine stays off, whichever disk it then has, and nothing says that it was stopped here.
    assert left_off(at)?.is_empty() and planned(at, wanted)?.halfway.is_empty() and cloud.size(planned(at, wired())?) == 0, case
    assert doings(planned(at, wanted)?) == ["detachDisk iac-trial-vm", "attachDisk iac-trial-vm"]
    make(at, wanted)?
    assert machine_now(at)?.get("status")? == "TERMINATED" and cloud.size(planned(at, wanted)?) == 0
  }
}

test whoever_switches_an_instance_on_during_a_swap_is_respected { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let wanted = from_next(wired())
  for _step in [1, 2, 3] { assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_) }
  let start = planned(at, wanted)?
  assert doings(start) == ["start iac-trial-vm"]
  # They start it and stop it again. It is off because they want that, not because it was stopped here.
  switched(at, "start")?
  assert left_off(at)?.is_empty()
  switched(at, "stop")?
  assert "something changed" in message(applied(at, wanted, start)) and left_off(at)?.is_empty()
  let plan = planned(at, wanted)?
  assert plan.steps.is_empty() and cloud.render(plan) == "only record, because Google has it: instance iac-trial-vm\n  to be started again: true -> false", cloud.render(plan)
  make(at, wanted)?
  assert cloud.render(planned(at, wanted)?) == "nothing to change" and machine_now(at)?.get("status")? == "TERMINATED"
}

test settling_says_what_it_did_and_how_that_leaves_the_instance { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let wanted = from_next(wired())
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
  assert left_off(at)?.is_empty()
  let step = env ({IAC_FAKE_GOOGLE: at.google}) { cloud.settle(world(), at.schema, at.state, PROJECT)? }?
  assert step != null and cloud.named(step) == "stop instance iac-trial-vm"
  let off = "instance iac-trial-vm is TERMINATED, with the boot disk iac-trial-disk; it ran when it was to be stopped here, and was not started here since"
  let back = "plan and apply to go on, or first declare the former boot disk again to go back"
  assert left_off(at)? == [off, back.replace("plan", with: "Plan")], left_off(at)?.join("\n")
  # The same after an apply that fails, also while a change is open.
  (at.google / "fault").write("request")?
  assert applied(at, wanted, planned(at, wanted)?) is Err(_)
  assert left_off(at)? == [off, f"Settle the interrupted change, then {back}"], left_off(at)?.join("\n")
  assert settled(at)? and left_off(at)?[0] == off.replace("with the boot disk iac-trial-disk", with: "without a boot disk")
  make(at, wanted)?
  assert left_off(at)?.is_empty() and !settled(at)?
}

test a_late_step_of_a_swap_changes_nothing { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let wanted = from_next(wired())
  let calls = "https://compute.googleapis.com/compute/v1/"
  var sent: List[Str] = []
  for step in planned(at, wanted)?.steps {
    assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
    let intent = cloud.load(at.state, PROJECT)?.intent
    let device = if step.verb == "detachDisk" { "&deviceName=persistent-disk-0" } else { "" }
    sent += [f"{calls}{MACHINE_AT}/{step.verb}?requestId={intent?.request ?? ""}{device}"]
    assert settled(at)?
  }
  let before = machine_now(at)?
  # Every request once more, as if a copy had been under way all the time. The new disk has the device name of the old one.
  for url in sent {
    let disk: Map[Any] = {source: LINKED_NEXT, boot: true, autoDelete: false}
    let body = if "/attachDisk" in url { disk } else { null }
    let reply = env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.call("POST", url, body)? }?
    assert reply.status == 200
  }
  assert json.encode(machine_now(at)?)? == json.encode(before)? and cloud.size(planned(at, wanted)?) == 0
}

test what_someone_else_did_to_the_disks_meanwhile_is_not_undone { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let wanted = from_next(wired())
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_)
  # They finish it by hand while the detaching is interrupted. Their disk has the same device name.
  assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
  meddle(at, MACHINE_AT, {disks: [{source: LINKED_NEXT, boot: true, deviceName: "persistent-disk-0", index: 0}]})?
  let before = writes(at)?
  assert "someone changed boot disk since this was planned" in failed(settled(at)) and writes(at)? == before
  give_up(at)?
  assert doings(planned(at, wanted)?) == ["start iac-trial-vm"]
  make(at, wanted)?
  assert cloud.render(planned(at, wanted)?) == "nothing to change"
}

test a_new_disk_is_made_before_anything_stops_and_the_old_one_is_kept { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let next = DISK.replace("iac-trial-disk", with: "iac-trial-next")
  let wanted = from_next(MACHINE)
  assert doings(planned(at, DISK + next + wanted)?) == ["create iac-trial-next"] + SWAP_STEPS
  let kept = "not deleted yet, because an instance may have to go back to it; plan again afterwards: disk iac-trial-disk"
  let first = planned(at, next + wanted)?
  assert doings(first) == ["create iac-trial-next"] + SWAP_STEPS and kept in cloud.render(first).lines()
  assert applied(at, DISK + next + wanted, planned(at, DISK + next + wanted)?, stop_at: "recorded") is Err(_)
  # It is kept after every step, also after the new one is attached.
  for done in range(4) {
    let plan = planned(at, next + wanted)?
    assert doings(plan) == SWAP_STEPS[done..] and kept_for_now(plan) == ["iac-trial-disk"]
    assert applied(at, next + wanted, plan, stop_at: "recorded") is Err(_)
  }
  # Once the instance runs with the new one, the old one is like any other disk.
  assert doings(planned(at, next + wanted)?) == ["delete iac-trial-disk"]
  assert "its new boot disk must be a declared disk in zones/z-1" in problem(planned(at, next + DISK.replace("z-1", with: "z-2") + MACHINE))
}

test no_old_disk_is_deleted_while_an_instance_is_off { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  meddle(at, MACHINE_AT, {status: "TERMINATED"})?
  let wanted = DISK.replace("iac-trial-disk", with: "iac-trial-next") + from_next(MACHINE)
  make(at, wanted)?
  # Everything is done, but nobody has seen it start from its new disk.
  let plan = planned(at, wanted)?
  let why = "not deleted yet, because instance iac-trial-vm is TERMINATED, and may have to go back to it; plan again when it is RUNNING: disk iac-trial-disk"
  assert plan.steps.is_empty() and cloud.render(plan) == f"{why}\nnothing to change", cloud.render(plan)
  for status in ["PROVISIONING", "STAGING", "STOPPING"] {
    meddle(at, MACHINE_AT, {status: status})?
    assert planned(at, wanted)?.steps.is_empty() and kept_for_now(planned(at, wanted)?) == ["iac-trial-disk"]
  }
  meddle(at, MACHINE_AT, {status: "RUNNING"})?
  assert doings(planned(at, wanted)?) == ["delete iac-trial-disk"] and planned(at, wanted)?.later.is_empty()
}

test a_start_that_is_owed_is_not_forgotten_while_an_instance_is_in_between { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let wanted = DISK.replace("iac-trial-disk", with: "iac-trial-next") + from_next(MACHINE)
  for _step in range(4) { assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_) }
  assert doings(planned(at, wanted)?) == ["start iac-trial-vm"]
  # Google already has what the second declaration says in addition, so that only the records would change.
  meddle(at, MACHINE_AT, {labels: {use: "web", owner: "me"}})?
  let more = wanted.replace("labels = {use = \"web\"}\ntags", with: "labels = {use = \"web\", owner = \"me\"}\ntags")
  for status in ["PROVISIONING", "STAGING", "STOPPING"] {
    meddle(at, MACHINE_AT, {status: status})?
    for body in [wanted, more] { assert f"instance iac-trial-vm: it is {status}; plan again when it is RUNNING or TERMINATED" in problem(planned(at, body)), problem(planned(at, body)) }
  }
  # The start by hand fails, and the machine is still to be started.
  meddle(at, MACHINE_AT, {status: "TERMINATED"})?
  assert doings(planned(at, more)?) == ["start iac-trial-vm"] and !left_off(at)?.is_empty()
  make(at, more)?
  assert machine_now(at)?.get("status")? == "RUNNING"
}

test an_undeclared_instance_that_is_off_is_still_named { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, kept(wired()))?
  let wanted = naming(kept(from_next(wired())), "iac-trial-disk")
  for _step in [1, 2] { assert applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_) }
  let says = problem(planned(at, disks()))
  assert "instance iac-trial-vm is no longer declared, but it is protected" in says
  assert "instance iac-trial-vm is TERMINATED, without a boot disk; it ran when it was to be stopped here, and was not started here since" in says.lines(), says
}

test an_instance_is_not_deleted_for_one_that_cannot_be_made { |ctx|
  let bigger = MACHINE.replace("e2-micro", with: "e2-small")
  let boot = "{source = \"@disk/iac-trial-disk\", boot = true, autoDelete = false}"
  let next = DISK.replace("iac-trial-disk", with: "iac-trial-next")
  for case in [
    {name: "zone", body: next.replace("z-1", with: "z-2") + from_next(bigger), says: "its disk iac-trial-next must be a declared disk in zones/z-1"},
    {name: "none", body: next + bigger.replace("boot = true, ", with: ""), says: "it must be declared with one boot disk, not 0"},
    {name: "two", body: next + bigger.replace(boot, with: f"{boot}, {from_next(boot)}"), says: "it must be declared with one boot disk, not 2"},
    {name: "names", body: next + bigger.replace(boot, with: f"{boot.replace("boot", with: "deviceName = \"a\", boot")}, {"{"}source = \"@disk/iac-trial-next\", deviceName = \"a\"{"}"}"), says: "its disk iac-trial-next cannot have the device name \"a\", which another of its disks has"},
  ] {
    let at = trial(test.temp_dir(ctx)? / case.name)?
    let body = DISK + case.body
    assert case.says in problem(planned(at, body)), problem(planned(at, body))
    make(at, DISK + MACHINE)?
    assert case.says in problem(planned(at, body)), problem(planned(at, body))
  }
  # The pretended Google knows these rules by itself.
  let at = trial(test.temp_dir(ctx)? / "google")?
  make(at, DISK + next.replace("z-1", with: "z-2"))?
  let place = "https://compute.googleapis.com/compute/v1/projects/trial-project/zones/z-1/instances?requestId=by-hand"
  let here: Map[Any] = {source: LINKED_DISK, boot: true}
  let disks: List[List[Map[Any]]] = [[here.set("source", LINKED_NEXT.replace("z-1", with: "z-2"))], [here.set("source", LINKED_NEXT)], [here.remove("boot")], []]
  for attached in disks {
    let machine: Map[Any] = {name: "iac-trial-vm", disks: attached}
    let reply = env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.call("POST", place, machine)? }?
    assert reply.status in [400, 404]
  }
}

test a_new_boot_disk_that_google_would_refuse_is_found_before_the_stop { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let featured = "sizeGb = \"10\"\nguestOsFeatures = [{type = \"GVNIC\"}, {type = \"UEFI_COMPATIBLE\"}]"
  let old = DISK.replace("sizeGb = \"10\"", with: featured)
  let data = DISK.replace("iac-trial-disk", with: "iac-trial-data")
  let machine = filled(MACHINE, more: ", deviceName = \"data\"")
  make(at, old + data + machine)?
  meddle(at, DISK_AT, {architecture: "X86_64"})?
  let next = old.replace("iac-trial-disk", with: "iac-trial-next")
  let wanted = old + data + from_next(machine)
  let image = IMAGE.replace("UEFI_COMPATIBLE", with: "GVNIC")
  let made = DISK.replace("iac-trial-disk", with: "iac-trial-next").replace("sizeGb =", with: "sourceImage = \"@image/iac-trial-image\"\nsizeGb =")
  for case in [
    {body: wanted.replace("boot = true", with: "boot = true, deviceName = \"data\"") + next, says: "which another of its disks has"},
    {body: wanted + next.replace(", {type = \"UEFI_COMPATIBLE\"}", with: ""), says: "its new boot disk is not UEFI_COMPATIBLE, unlike its present one"},
    # A disk that is still to be made gets this from its image.
    {body: wanted + image + made, says: "its new boot disk is not UEFI_COMPATIBLE, unlike its present one"},
    {body: wanted + IMAGE.replace("X86_64", with: "ARM64") + made, says: "its new boot disk is for ARM64, and its present one for X86_64"},
  ] { assert case.says in problem(planned(at, case.body)), problem(planned(at, case.body)) }
  # What one of them does not say is not judged, and what is the same is right.
  for body in [wanted + next, wanted + IMAGE + made, wanted + DISK.replace("iac-trial-disk", with: "iac-trial-next")] { assert "stop iac-trial-vm" in doings(planned(at, body)?) }
  # The same after the old disk was taken off, when only the records say which it was.
  let right = wanted + next
  make(at, next + old + data + machine)?
  for _step in [1, 2] { assert applied(at, right, planned(at, right)?, stop_at: "recorded") is Err(_) }
  meddle(at, NEXT_AT, {architecture: "ARM64"})?
  assert "its new boot disk is for ARM64, and its present one for X86_64" in problem(planned(at, right)), problem(planned(at, right))
}

test only_a_data_disk_that_everyone_just_reads_is_shared { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, three())?
  let reading = ", mode = \"READ_ONLY\""
  let data = filled(three(), more: reading)
  meddle(at, BOX, {id: "51", disks: [{source: DATA_LINK, mode: "READ_ONLY"}, {source: LINKED_NEXT, boot: true, mode: "READ_ONLY"}]})?
  assert doings(planned(at, data)?) == ["attachDisk iac-trial-vm"]
  assert "its disk iac-trial-data is in use by instance box" in problem(planned(at, filled(three())))
  assert "its disk iac-trial-next is in use by instance box" in problem(planned(at, from_next(three()).replace("boot = true", with: "boot = true, mode = \"READ_ONLY\"")))
  # One that another instance is declared to write to is not shared.
  let second = filled(MACHINE, more: reading).replace("iac-trial-vm", with: "iac-trial-two").replace("@disk/iac-trial-disk", with: "@disk/iac-trial-more") + DISK.replace("iac-trial-disk", with: "iac-trial-more")
  assert "attachDisk iac-trial-vm" in doings(planned(at, data + second)?)
  assert "its disk iac-trial-data is declared for instance iac-trial-two too" in problem(planned(at, data + second.replace(reading, with: "")))
}

test a_replaced_instance_keeps_its_old_disk_until_it_runs { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  let wanted = DISK.replace("iac-trial-disk", with: "iac-trial-next") + from_next(MACHINE).replace("e2-micro", with: "e2-small")
  let steps = ["delete iac-trial-vm", "create iac-trial-next", "create iac-trial-vm"]
  for done in range(3) {
    let plan = planned(at, wanted)?
    assert doings(plan) == steps[done..] and kept_for_now(plan) == ["iac-trial-disk"], cloud.render(plan)
    assert applied(at, wanted, plan, stop_at: "recorded") is Err(_)
  }
  assert doings(planned(at, wanted)?) == ["delete iac-trial-disk"]
  # An instance that is deleted for good has nothing to go back to.
  make(at, wanted)?
  assert doings(planned(at, "")?) == ["delete iac-trial-vm", "delete iac-trial-next"]
}

test the_other_disks_stay_where_they_are { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let third = DISK.replace("iac-trial-disk", with: "iac-trial-data")
  let body = disks() + third + MACHINE.replace("autoDelete = false}]", with: "autoDelete = false}, {source = \"@disk/iac-trial-data\"}]")
  make(at, body)?
  for wanted in [from_next(body), body] {
    while !planned(at, wanted)?.steps.is_empty() {
      assert planned(at, wanted)?.drift.is_empty() and applied(at, wanted, planned(at, wanted)?, stop_at: "recorded") is Err(_)
    }
    assert cloud.size(planned(at, wanted)?) == 0 and machine_now(at)?.get("status")? == "RUNNING" and cloud.items_of(machine_now(at)?.get("disks") ?? null).len() == 2
  }
  # If anything else about a disk that stays is to change, the instance is replaced as before.
  assert summary(planned(at, from_next(body).replace("data\"}", with: "data\", deviceName = \"other\"}"))?) == ["delete instance", "create instance"]
}

# A machine with a second disk, which it does not start from.
pure filled(body: Str, more: Str = "") -> Str {
  body.replace("autoDelete = false}]", with: f"autoDelete = false}}, {"{"}source = \"@disk/iac-trial-data\"{more}{"}"}]")
}

const DATA_LINK = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/iac-trial-data"

pure three() -> Str {
  wired() + DISK.replace("iac-trial-disk", with: "iac-trial-data")
}

pure kept(body: Str) -> Str {
  body.replace("costs = [\"e2-micro\"", with: "protected = true\ncosts = [\"e2-micro\"")
}

test a_data_disk_is_attached_to_a_protected_instance_that_runs { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, kept(three()))?
  let before = machine_now(at)?
  let wanted = kept(filled(three()))
  let plan = planned(at, wanted)?
  assert doings(plan) == ["attachDisk iac-trial-vm"] and "attach the disk iac-trial-data to instance iac-trial-vm" in cloud.render(plan), cloud.render(plan)
  make(at, wanted)?
  let now = machine_now(at)?
  assert cloud.items_of(now.get("disks") ?? null).len() == 2 and booted_from(now) == "iac-trial-disk" and now.get("id")? == before.get("id")? and now.get("status")? == "RUNNING"
  assert json.encode(now.get("networkInterfaces")?)? == json.encode(before.get("networkInterfaces")?)? and cloud.render(planned(at, wanted)?) == "nothing to change"
  # Taking it off again is not done without being asked for by name.
  let refusal = "instance iac-trial-vm: it is protected; declare detach = \"@disk/iac-trial-data\" for it to allow that that disk is taken off"
  for body in [kept(three()), naming(kept(three()), "iac-trial-disk")] { assert problem(planned(at, body)) == refusal, problem(planned(at, body)) }
  let off = naming(kept(three()), "iac-trial-data")
  assert doings(planned(at, off)?) == ["detachDisk iac-trial-vm"] and "detach the disk iac-trial-data of instance iac-trial-vm" in cloud.render(planned(at, off)?)
  make(at, off)?
  assert cloud.items_of(machine_now(at)?.get("disks") ?? null).len() == 1 and machine_now(at)?.get("status")? == "RUNNING" and cloud.size(planned(at, off)?) == 0
  # What someone else attached, and nobody declared, is not taken off.
  meddle(at, MACHINE_AT, {disks: cloud.items_of(machine_now(at)?.get("disks") ?? null) + [{source: DATA_LINK.replace("data", with: "theirs"), index: 1, deviceName: "theirs"}]})?
  assert "disks cannot change without replacing it, and it is protected" in problem(planned(at, kept(three())))
}

const SECURE = "shieldedInstanceConfig = {enableSecureBoot = true, enableVtpm = true, enableIntegrityMonitoring = true}"

# The same machine with Secure Boot, or without it.
pure secured(body: Str, on: Bool) -> Str {
  body.replace("networkInterfaces = [{stack", with: f"{if on { SECURE } else { SECURE.replace("enableSecureBoot = true", with: "enableSecureBoot = false") }}\nnetworkInterfaces = [{"{"}stack")
}

test a_protected_instance_moves_to_another_system_in_one_plan { |ctx|
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    let start = secured(kept(three()), true)
    make(at, start)?
    let id = machine_now(at)?.get("id")?
    let wanted = naming(secured(filled(from_next(kept(three()))), false), "iac-trial-disk")
    let plan = planned(at, wanted)?
    assert doings(plan) == [
      "stop iac-trial-vm", "detachDisk iac-trial-vm", "attachDisk iac-trial-vm", "attachDisk iac-trial-vm", "updateShieldedInstanceConfig iac-trial-vm", "start iac-trial-vm",
    ], doings(plan).join(", ")
    var left = 6
    while left > 0 {
      assert applied(at, wanted, planned(at, wanted)?, stop_at: step) is Err(_)
      let _ = settled(at)?
      left -= 1
      let next = planned(at, wanted)?
      assert next.steps.len() == left and next.drift.is_empty(), cloud.render(next)
    }
    let now = machine_now(at)?
    assert booted_from(now) == "iac-trial-next" and cloud.items_of(now.get("disks") ?? null).len() == 2 and now.get("status")? == "RUNNING" and now.get("id")? == id
    assert "enableSecureBoot" not in cloud.object(now.get("shieldedInstanceConfig")?) and cloud.size(planned(at, wanted)?) == 0
    # And back, which has to name both disks, one after the other.
    let back = secured(kept(filled(three())), true)
    make(at, naming(back, "iac-trial-next"))?
    assert booted_from(machine_now(at)?) == "iac-trial-disk" and cloud.object(machine_now(at)?.get("shieldedInstanceConfig")?).get("enableSecureBoot")? == true
    make(at, naming(start, "iac-trial-data"))?
    assert cloud.size(planned(at, start)?) == 0 and machine_now(at)?.get("status")? == "RUNNING"
  }
}

test secure_boot_changes_only_while_an_instance_is_stopped { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, secured(wired(), true))?
  let wanted = secured(wired(), false)
  assert doings(planned(at, wanted)?) == ["stop iac-trial-vm", "updateShieldedInstanceConfig iac-trial-vm", "start iac-trial-vm"]
  make(at, wanted)?
  assert cloud.size(planned(at, wanted)?) == 0 and machine_now(at)?.get("status")? == "RUNNING"
  # A protected one is not stopped for this alone.
  make(at, kept(wanted))?
  let back = kept(secured(wired(), true))
  assert problem(planned(at, back)) == "instance iac-trial-vm: it is protected, and shieldedInstanceConfig can change only while it is stopped; change that together with its boot disk, or stop it first"
  meddle(at, MACHINE_AT, {status: "TERMINATED"})?
  assert doings(planned(at, back)?) == ["updateShieldedInstanceConfig iac-trial-vm"]
  make(at, back)?
  assert cloud.size(planned(at, back)?) == 0 and machine_now(at)?.get("status")? == "TERMINATED"
}

# The disks of an instance, with the device names of the first two exchanged.
pure exchanged(machine: Map[Any]) -> List[Any] {
  let disks = [cloud.object(disk) for disk in cloud.items_of(machine.get("disks") ?? null)]
  [disks[0].set("deviceName", disks[1].get("deviceName") ?? null), disks[1].set("deviceName", disks[0].get("deviceName") ?? null)]
}

test only_the_disk_that_was_planned_is_taken_off { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let tied = filled(three(), more: ", autoDelete = true")
  make(at, tied)?
  for wanted in [filled(three(), more: ", autoDelete = false"), three()] {
    assert applied(at, wanted, planned(at, wanted)?, stop_at: "intended") is Err(_)
    # Someone takes both off and attaches them in the other order.
    meddle(at, MACHINE_AT, {disks: exchanged(machine_now(at)?)})?
    let before = writes(at)?
    let why = failed(settled(at))
    assert "is no longer iac-trial-data; plan again" in why and writes(at)? == before, why
    give_up(at)?
    make(at, wanted)?
    assert cloud.size(planned(at, wanted)?) == 0 and booted_from(machine_now(at)?) == "iac-trial-disk"
  }
}

test what_would_keep_a_swap_from_finishing_is_found_before_it_begins { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, wired())?
  let second = MACHINE.replace("iac-trial-vm", with: "iac-trial-two").replace("iac-trial-disk", with: "iac-trial-next")
  let both = from_next(wired()) + second
  let says = problem(planned(at, both))
  assert "instance iac-trial-vm: its disk iac-trial-next is declared for instance iac-trial-two too" in says and "instance iac-trial-two: its disk iac-trial-next is declared for instance iac-trial-vm too" in says, says
  # One that is not known here has it.
  meddle(at, BOX, {id: "51", disks: [{source: LINKED_NEXT, boot: true}]})?
  for body in [from_next(wired()), wired() + second] { assert "its disk iac-trial-next is in use by instance box" in problem(planned(at, body)), problem(planned(at, body)) }
  meddle(at, BOX, {id: "51", disks: []})?
  # A device name that this engine would not put into an address.
  let disk = cloud.object(cloud.items_of(machine_now(at)?.get("disks") ?? null)[0]).set("deviceName", "boot disk:1")
  meddle(at, MACHINE_AT, {disks: [disk]})?
  let refused = "instance iac-trial-vm: its disk iac-trial-disk has the device name \"boot disk:1\", which cannot be asked for here"
  assert problem(planned(at, from_next(wired()))) == refused, problem(planned(at, from_next(wired())))
  assert machine_now(at)?.get("status")? == "RUNNING"
}

test the_order_of_an_instances_disks_is_not_a_change { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let disks = DISK + DISK.replace("iac-trial-disk", with: "iac-trial-next")
  let parts = ["{source = \"@disk/iac-trial-disk\", boot = true, autoDelete = false}", "{source = \"@disk/iac-trial-next\"}"]
  let both = disks + MACHINE.replace(parts[0], with: parts.join(", "))
  make(at, both)?
  assert cloud.size(planned(at, disks + MACHINE.replace(parts[0], with: f"{parts[1]}, {parts[0]}"))?) == 0
  # Nor is it reported if Google lists them the other way round.
  let listed = cloud.items_of(machine_now(at)?.get("disks") ?? null)
  meddle(at, MACHINE_AT, {disks: [listed[1], listed[0]]})?
  assert cloud.render(planned(at, both)?) == "nothing to change", cloud.render(planned(at, both)?)
}

pure length(method: Str, body: Map[Any]?) -> List[Str] {
  [header.value for header in cloud_google.headers(method, "t", body) if header.name == "Content-Length"]
}

test an_empty_request_says_that_it_is_empty { |_ctx|
  let body: Map[Any] = {a: 1}
  assert length("POST", null) == ["0"] and length("POST", body).is_empty() and length("GET", null).is_empty()
}

test a_state_from_before_protection_can_be_read { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK)?
  let old = json.encode(cloud.load(at.state, PROJECT)?)?
  (at.state / "state.json").write(old.replace("\"protected\":false,", with: ""))?
  assert "protected" not in (at.state / "state.json").read_text()? and planned(at, NETWORK)?.steps.is_empty()
}

test a_state_with_changes_that_an_earlier_engine_began_can_be_read { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, NETWORK)?
  assert applied(at, NETWORK + FIREWALL, planned(at, NETWORK + FIREWALL)?, stop_at: "intended") is Err(_)
  let stopped = cloud.load(at.state, PROJECT)?
  let whole = json.encode({...stopped, abandoned: [{intent: stopped.intent, at: 0, found: ""}]})?
  let old = whole.replace("\"needs\":null,", with: "").replace("\"restart\":null,", with: "")
  assert "needs" not in old and "restart" not in old
  (at.state / "state.json").write(old)?
  assert json.encode(cloud.load(at.state, PROJECT)?)? == whole
  assert settled(at)? and planned(at, NETWORK + FIREWALL)?.steps.is_empty()
}

test a_disk_is_not_deleted_with_its_instance { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let tied = DISK + MACHINE.replace("autoDelete = false", with: "autoDelete = true")
  make(at, tied)?
  let warning = "Google would delete the disk iac-trial-disk with it; set autoDelete to false first"
  assert warning in problem(planned(at, tied.replace("e2-micro", with: "e2-small"))) and warning in problem(planned(at, DISK)) and warning in problem(planned(at, ""))
  make(at, DISK + MACHINE)?
  # Someone ties it again after the deletion was planned.
  let plan = planned(at, DISK)?
  let disk: Map[Any] = {source: f"https://www.googleapis.com/compute/v1/projects/trial-project/zones/z-1/disks/iac-trial-disk", boot: true, index: 0, deviceName: "persistent-disk-0", autoDelete: true}
  meddle(at, MACHINE_AT, {disks: [disk]})?
  let before = writes(at)?
  assert warning in message(applied(at, DISK, plan)) and writes(at)? == before and cloud.load(at.state, PROJECT)?.intent == null
  meddle(at, MACHINE_AT, {disks: [disk.remove("autoDelete")], deletionProtection: true})?
  assert "its deletionProtection is on" in message(applied(at, DISK, plan)) and writes(at)? == before
}

test google_refuses_what_was_changed_by_someone_else_meanwhile { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let all = DISK + MACHINE + NETWORK + SUBNET
  make(at, all)?
  # Nothing that the plan would change has changed, so only the fingerprint can tell.
  for case in [
    {wanted: all.replace("labels = {use = \"web\"}\ntags", with: "labels = {use = \"db\"}\ntags"), target: MACHINE_AT, fields: "{\"labels\":{\"use\":\"web\",\"owner\":\"them\"}}"},
    {wanted: all.replace("IPV4_ONLY", with: "IPV4_IPV6"), target: "projects/trial-project/regions/r/subnetworks/iac-trial-subnet", fields: "{\"privateIpGoogleAccess\":true}"},
  ] {
    let plan = planned(at, case.wanted)?
    assert plan.steps.len() == 1 and applied(at, case.wanted, plan, stop_at: "intended") is Err(_)
    meddle(at, case.target, json.decode(case.fields)?.require(Map[Any])?)?
    let before = known(at)?
    assert "someone changed it since this was planned" in failed(settled(at))
    assert json.encode(known(at)?)? == json.encode(before)?
    give_up(at)?
    make(at, case.wanted)?
    assert planned(at, case.wanted)?.steps.is_empty()
    make(at, all)?
  }
}

test nothing_that_costs_money_is_planned_unless_declared { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let both = DISK + MACHINE
  let boot = "disks = [{source = \"@disk/iac-trial-disk\", boot = true, autoDelete = false}]"
  for wrong in [
    {body: both.replace("costs = [\"e2-micro\"]", with: ""), says: "instance iac-trial-vm: Google may charge for [\"e2-micro\"], and its declaration allows [] as costs"},
    {body: both.replace("machineTypes/e2-micro", with: "machineTypes/c4-highmem-288"), says: "instance iac-trial-vm: Google may charge for [\"c4-highmem-288\"], and its declaration allows [\"e2-micro\"] as costs"},
    {body: both.replace("labels = {use = \"web\"}\ntags", with: "networkInterfaces = [{accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]}]\ntags").replace("costs = [\"e2-micro\"]", with: "costs = [\"e2-micro\"]\nexternal_ipv4 = \"a test\""), says: "Google may charge for [\"e2-micro\",\"external IPv4 address\"]"},
    {body: both.replace("labels = {use = \"web\"}\ntags", with: "networkInterfaces = [{accessConfigs = [{type = \"ONE_TO_ONE_NAT\", natIP = \"192.0.2.1\"}]}]\ntags").replace("costs = [\"e2-micro\"]", with: "costs = [\"e2-micro\"]\nexternal_ipv4 = \"a test\""), says: "instance iac-trial-vm: networkInterfaces.accessConfigs.natIP: whether this costs something is not known here"},
    {body: both.replace("labels = {use = \"web\"}\ntags", with: "networkInterfaces = [{ipv6AccessConfigs = [{networkTier = \"PREMIUM\", externalIpv6 = \"2001:db8::\"}]}]\ntags"), says: "instance iac-trial-vm: networkInterfaces.ipv6AccessConfigs.externalIpv6: whether this costs something is not known here"},
    {body: both.replace("labels = {use = \"web\"}\ntags", with: "guestAccelerators = [{acceleratorCount = 1}]\ntags"), says: "instance iac-trial-vm: guestAccelerators: whether this costs something is not known here"},
    {body: both.replace(boot, with: "disks = [{boot = true, initializeParams = {diskSizeGb = \"999\"}}]"), says: "instance iac-trial-vm: disks[0]: declare the disk as a resource and link to it"},
    {body: both.replace("boot = true", with: "boot = true, forceAttach = true"), says: "instance iac-trial-vm: disks.forceAttach: whether this costs something is not known here"},
    {body: both.replace("tags =", with: "scheduling = {terminationTime = \"2027-01-01T00:00:00Z\"}\ntags ="), says: "instance iac-trial-vm: scheduling.terminationTime: whether this costs something is not known here"},
    {body: both.replace("sizeGb = \"10\"", with: ""), says: "disk iac-trial-disk: type and sizeGb must be declared, because they decide the cost"},
    {body: both.replace("sizeGb = \"10\"", with: "sizeGb = \"10\"\nsourceImage = \"https://www.googleapis.com/compute/v1/projects/windows-cloud/global/images/windows-2022\""), says: "Google may charge for [\"10 GB pd-standard\",\"image of windows-cloud\"]"},
    {body: NETWORK + FIREWALL.replace("sourceRanges", with: "logConfig = {enable = true}\nsourceRanges"), says: "firewall iac-trial-ssh: Google may charge for [\"firewall logs\"]"},
    {body: NETWORK + SUBNET.replace("stackType", with: "enableFlowLogs = true\nstackType"), says: "subnetwork iac-trial-subnet: enableFlowLogs: whether this costs something is not known here"},
    # What it is declared as does not matter: nobody knows what Google takes it for.
    {body: NETWORK + SUBNET.replace("stackType", with: "enableFlowLogs = false\nstackType"), says: "subnetwork iac-trial-subnet: enableFlowLogs: whether this costs something is not known here"},
    {body: both.replace("tags =", with: "guestAccelerators = []\ntags ="), says: "instance iac-trial-vm: guestAccelerators: whether this costs something is not known here"},
    {body: both.replace("tags =", with: "minCpuPlatform = \"\"\ntags ="), says: "instance iac-trial-vm: minCpuPlatform: whether this costs something is not known here"},
    # Google sets these anew with each change, so a plan would never be empty.
    {body: both.replace("items = [\"web\"]", with: "items = [\"web\"], fingerprint = \"x\""), says: "instance iac-trial-vm: tags.fingerprint: whether this costs something is not known here"},
    {body: both.replace("metadata = {", with: "metadata = {fingerprint = \"x\", "), says: "instance iac-trial-vm: metadata.fingerprint: whether this costs something is not known here"},
    {body: both.replace("boot = true", with: "boot = true, forceAttach = false"), says: "instance iac-trial-vm: disks.forceAttach: whether this costs something is not known here"},
  ] { assert wrong.says in problem(planned(at, wrong.body)), problem(planned(at, wrong.body)) }
  assert writes(at)? == 0 and "Google may charge for: e2-micro" in cloud.render(planned(at, both)?)
  # A change can add a cost as well.
  make(at, NETWORK + FIREWALL)?
  assert "firewall logs" in problem(planned(at, NETWORK + FIREWALL.replace("sourceRanges", with: "logConfig = {enable = true}\nsourceRanges")))
}

const ACCOUNT = """
[[resources]]
kind = "service-account"
location = "global"
name = "trial-robot"
[resources.fields]
displayName = "Robot"

"""
const ACCOUNT_AT = "trial-robot@trial-project.iam.gserviceaccount.com"

# A service account made by other means.
proc robot(at: Trial, name: Str, id: Str = "77") -> Result[Unit, Error] {
  let found: Map[Any] = {name: f"projects/{PROJECT}/serviceAccounts/{ACCOUNT_AT}", projectId: PROJECT, uniqueId: id, email: ACCOUNT_AT, displayName: name, etag: "MDEwMjE5MjA=", oauth2ClientId: "77"}
  let accounts: Map[Map[Any]] = {[ACCOUNT_AT]: found}
  (at.google / "accounts").write(json.encode(accounts)?)
}

test a_service_account_is_adopted_and_compared_but_never_changed { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let both = NETWORK + ACCOUNT
  make(at, NETWORK)?
  let never = "service accounts are only compared, never made, changed or deleted here"
  assert problem(planned(at, both)) == f"service-account trial-robot does not exist; {never}"
  robot(at, "Someone")?
  assert adoption_problem(adopted(at, both)) == "service-account trial-robot: displayName is \"Someone\", not \"Robot\""
  robot(at, "Robot")?
  assert "was not made here; adopt it first" in problem(planned(at, both))
  assert cloud.render_adopted(adopted(at, both)?) == "adopted service-account trial-robot"
  assert cloud.render(planned(at, both)?) == "nothing to change"
  robot(at, "Someone")?
  assert problem(planned(at, both)) == f"service-account trial-robot: displayName is \"Someone\", not \"Robot\"; {never}"
  assert problem(planned(at, NETWORK)) == f"service-account trial-robot is no longer declared; {never}"
  robot(at, "Robot", id: "78")?
  assert "someone replaced it" in problem(planned(at, both))
  # Not even one whose name would allow that, and not if the state says so.
  assert "never made" in problem(planned(at, both.replace("trial-robot", with: "iac-trial-robot")))
  let alone = trial(test.temp_dir(ctx)? / "alone")?
  make(alone, NETWORK)?
  assert applied(alone, "", planned(alone, "")?, stop_at: "intended") is Err(_)
  (alone.state / "state.json").write(json.encode(cloud.load(alone.state, PROJECT)?)?.replace("\"network\"", with: "\"service-account\""))?
  assert never in failed(settled(alone)) and writes(alone)? == 1
}

test an_account_that_cannot_be_read_is_not_taken_for_missing { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let both = NETWORK + ACCOUNT
  robot(at, "Robot")?
  (at.google / "access").write("ACCESS_TOKEN_SCOPE_INSUFFICIENT")?
  let unseen = "not looked at, because this access does not cover it: service-account trial-robot"
  assert unseen in cloud.render(planned(at, both)?).lines() and summary(planned(at, both)?) == ["create network"]
  make(at, both)?
  assert cloud.render(planned(at, both)?) == f"{unseen}\nnothing to change"
  assert cloud.render_adopted(adopted(at, both)?) == f"nothing to adopt\n{unseen}" and cloud.load(at.state, PROJECT)?.resources.len() == 1
  # The same once it is recorded, also when it is no longer declared.
  (at.google / "access").remove()?
  let _ = adopted(at, both)?
  (at.google / "access").write("ACCESS_TOKEN_SCOPE_INSUFFICIENT")?
  assert cloud.render(planned(at, both)?) == f"{unseen}\nnothing to change" and "no longer declared" in problem(planned(at, NETWORK))
  # A refusal for any other reason is one.
  (at.google / "access").write("IAM_PERMISSION_DENIED")?
  assert problem(planned(at, both)) == "reading service-account trial-robot: HTTP 403 The caller may not do this."
}

proc without_token(method: Str, url: Str) -> Result[cloud.Response, Error] {
  env ({GOOGLE_OAUTH_ACCESS_TOKEN: ""}) { cloud_google.call(method, url, null)? }
}

proc refused_address(method: Str, url: Str) -> Str {
  match without_token(method, url) {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test nothing_else_is_asked_of_google { |_ctx|
  let account = "https://iam.googleapis.com/v1/projects/p/serviceAccounts/a@p.iam.gserviceaccount.com"
  let archive = f"https://storage.googleapis.com/storage/v1/b/iac-trial-box/o/{ONE}.tar.gz"
  for right in [["GET", account], ["GET", archive], ["DELETE", "https://compute.googleapis.com/compute/v1/projects/p/global/networks/n"]] {
    assert refused_address(right[0], right[1]) == "GOOGLE_OAUTH_ACCESS_TOKEN is not set"
  }
  for wrong in [["DELETE", account], ["DELETE", archive], ["GET", archive.replace("iac-trial-", with: "")], ["GET", account + "/keys"], ["GET", "https://iam.googleapis.com/v1/projects/p/roles"], ["GET", "https://compute.googleapis.com.example.com/compute/v1/projects/p"], ["GET", "https://storage.googleapis.com/storage/v1/b/x"]] {
    assert "not a request that is needed here" in refused_address(wrong[0], wrong[1]), wrong[1]
  }
}

const ONE = "1111111111111111111111111111111111111111111111111111111111111111"
const TWO = "2222222222222222222222222222222222222222222222222222222222222222"
const IMAGE = """
[[resources]]
kind = "image"
location = "global"
name = "iac-trial-image"
protected = false
archive = {bytes = 1000, md5 = "AAAAAAAAAAAAAAAAAAAAAA=="}
costs = ["image storage in us-west1"]
[resources.fields]
rawDisk = {source = "https://storage.googleapis.com/iac-trial-box/1111111111111111111111111111111111111111111111111111111111111111.tar.gz"}
storageLocations = ["us-west1"]
architecture = "X86_64"
guestOsFeatures = [{type = "UEFI_COMPATIBLE"}]

"""
const IMAGE_AT = "projects/trial-project/global/images/iac-trial-image"

test an_image_is_not_compared_with_what_google_does_not_say { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, IMAGE)?
  # Google may say nothing of the archive, or that it does not say.
  for reported in ["{\"containerType\": \"TAR\", \"source\": \"\"}", "null", "{\"containerType\": \"TAR\"}"] {
    meddle(at, IMAGE_AT, {rawDisk: json.decode(reported)?})?
    assert cloud.render(planned(at, IMAGE)?) == "nothing to change", reported
  }
  (at.state / "state.json").remove()?
  let found = cloud.render_adopted(adopted(at, IMAGE)?)
  assert "  not reported, so taken from the declaration: rawDisk.source" in found.lines(), found
  assert cloud.render(planned(at, IMAGE)?) == "nothing to change"
  # What Google does say of the archive must be as declared.
  (at.state / "state.json").remove()?
  meddle(at, IMAGE_AT, {rawDisk: {source: "https://storage.googleapis.com/iac-trial-box/other.tar.gz"}})?
  assert "rawDisk.source is \"https://storage.googleapis.com/iac-trial-box/other.tar.gz\", not" in adoption_problem(adopted(at, IMAGE))
  meddle(at, IMAGE_AT, {rawDisk: null})?
  let _ = adopted(at, IMAGE)?
  meddle(at, IMAGE_AT, {description: "theirs"})?
  assert [change.path for item in planned(at, IMAGE)?.drift for change in item.changes] == ["description"]
}

test an_image_outlives_its_archive_when_its_labels_change { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let plain = IMAGE.replace("protected = false\n", with: "")
  make(at, plain)?
  let id = known(at)?.resources.get(IMAGE_AT)?.get("id")?
  (at.google / "archives").write("{}")?
  let edited = plain.replace("architecture =", with: "labels = {use = \"web\"}\ndescription = \"a box\"\nfamily = \"box\"\narchitecture =")
  for wanted in [edited, edited.replace("\"web\"", with: "\"db\"").replace("a box", with: "the box").replace("\"box\"", with: "\"boxes\"")] {
    let plan = planned(at, wanted)?
    assert ([f"{step.action} {step.kind} {step.verb}" for step in plan.steps] |> sort) == ["update image ", "update image ", "update image setLabels"]
    applied(at, wanted, plan)?
    assert cloud.render(planned(at, wanted)?) == "nothing to change" and known(at)?.resources.get(IMAGE_AT)?.get("id")? == id
  }
  # Without a word about it, an image is protected like a disk.
  let before = writes(at)?
  assert "rawDisk.source cannot change without replacing it, and it is protected" in problem(planned(at, plain.replace(ONE, with: TWO)))
  assert "it is protected" in problem(planned(at, "")) and writes(at)? == before
}

proc labels_of(at: Trial) -> Result[Str, Error] {
  json.encode(known(at)?.resources.get(IMAGE_AT)?.get("labels") ?? null)
}

test labels_of_an_image_are_settled_without_a_request_id { |ctx|
  let labelled = IMAGE.replace("architecture =", with: "labels = {use = \"web\"}\narchitecture =")
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    make(at, IMAGE)?
    assert applied(at, labelled, planned(at, labelled)?, stop_at: step) is Err(_)
    assert settled(at)? == (step != "recorded") and writes(at)? == 2
    assert cloud.render(planned(at, labelled)?) == "nothing to change" and labels_of(at)? == r"""{"use":"web"}"""
  }
  for case in [{fault: "request", late: false}, {fault: "request", late: true}, {fault: "answer", late: false}, {fault: "answer", late: true}] {
    let at = trial(test.temp_dir(ctx)? / f"{case.fault}-{case.late}")?
    make(at, IMAGE)?
    let plan = planned(at, labelled)?
    (at.google / "fault").write(case.fault)?
    assert applied(at, labelled, plan) is Err(_)
    if case.late { later(at, 21)? }
    if case.fault == "request" and case.late {
      # Nobody knows whether it still comes, so it is only given up.
      assert settled(at) is Err(_) and writes(at)? == 2
      let _ = abandoned(at)?
      make(at, labelled)?
    } else {
      # What was made is not given up, however old it is.
      assert abandoned(at) is Err(_)
      assert settled(at)? and writes(at)? == (if case.fault == "request" { 3 } else { 2 })
    }
    assert cloud.render(planned(at, labelled)?) == "nothing to change"
    # The same request once more, as if it had been under way all the time.
    let again = env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.call("POST", f"https://compute.googleapis.com/compute/v1/{IMAGE_AT}/setLabels", plan.steps[0].body)? }?
    assert again.status == 412
  }
  # Someone else's labels are neither replaced nor taken for ours.
  let at = trial(test.temp_dir(ctx)? / "theirs")?
  make(at, IMAGE)?
  assert applied(at, labelled, planned(at, labelled)?, stop_at: "intended") is Err(_)
  meddle(at, IMAGE_AT, {labels: {use: "theirs"}})?
  assert settled(at) is Err(_) and writes(at)? == 1 and labels_of(at)? == r"""{"use":"theirs"}"""
}

test an_image_is_made_anew_when_its_declaration_changes { |ctx|
  let disk = DISK.replace("sizeGb =", with: "sourceImage = \"@image/iac-trial-image\"\nsizeGb =")
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    var sent = 0
    for wanted in [
      IMAGE + disk, IMAGE.replace(ONE, with: TWO) + disk, IMAGE.replace(ONE, with: TWO).replace("X86_64", with: "ARM64") + disk,
      IMAGE.replace(ONE, with: TWO).replace("UEFI_COMPATIBLE", with: "GVNIC") + disk, "",
    ] {
      while true {
        let plan = planned(at, wanted)?
        if plan.steps.is_empty() { break }
        assert "update image" not in summary(plan)
        let makes = "create image" in summary(plan)
        let warned = f"  only if this archive is in Cloud Storage by then: {archive_at(if wanted == IMAGE + disk { ONE } else { TWO })}, 1000 bytes" in cloud.render(plan)
        assert warned == makes
        assert applied(at, wanted, plan, stop_at: step) is Err(_) and settled(at)? == (step != "recorded")
        sent += 1
        assert writes(at)? == sent
      }
    }
    # The image is made, replaced three times and deleted. The disk is made and deleted once.
    assert sent == 10 and known(at)?.resources.is_empty()
  }
}

# What Cloud Storage says of the archive that IMAGE declares.
type Stored = {digest: Str, size: Str, md5Hash: Str}

pure ours(digest: Str) -> Stored {
  Stored(digest:, size: "1000", md5Hash: "AAAAAAAAAAAAAAAAAAAAAA==")
}

pure archive_at(digest: Str) -> Str {
  f"https://storage.googleapis.com/iac-trial-box/{digest}.tar.gz"
}

proc has_archives(at: Trial, stored: List[Stored]) -> Result[Unit, Error] {
  var archives: Map[Stored] = {}
  for item in stored { archives[archive_at(item.digest)] = item }
  let _ = (at.google / "archives").write(json.encode(archives)?)?
  Ok()
}

test an_image_is_not_deleted_for_an_archive_that_is_not_there { |ctx|
  let wanted = IMAGE.replace(ONE, with: TWO)
  for case in [
    {name: "missing", stored: ours(ONE), says: "is not in Cloud Storage; upload it again"}, {name: "longer", stored: {...ours(TWO), size: "1001"}, says: "size is \"1001\", not \"1000\""},
    {name: "other", stored: {...ours(TWO), md5Hash: "BAAAAAAAAAAAAAAAAAAAAA=="}, says: "md5Hash is \"BAAAAAAAAAAAAAAAAAAAAA==\", not"}, {name: "silent", stored: {...ours(TWO), size: ""}, says: "size is \"\", not \"1000\""},
  ] {
    let at = trial(test.temp_dir(ctx)? / case.name)?
    make(at, IMAGE)?
    let before = known(at)?
    has_archives(at, [case.stored])?
    # One that is made for the first time costs what its archive says, so that is compared too.
    let another = IMAGE + wanted.replace("iac-trial-image", with: "iac-trial-other")
    assert case.says in message(applied(at, another, planned(at, another)?)), message(applied(at, another, planned(at, another)?))
    assert case.says in message(applied(at, wanted, planned(at, wanted)?)), message(applied(at, wanted, planned(at, wanted)?))
    assert writes(at)? == 1 and known(at)? == before and !settled(at)?
    # Once it is there, the same declaration goes through.
    has_archives(at, [ours(TWO)])?
    make(at, wanted)?
    assert cloud.render(planned(at, wanted)?) == "nothing to change"
  }
  # An interrupted deletion is not sent again either, and stays open, because the first request may still come.
  let at = trial(test.temp_dir(ctx)? / "again")?
  make(at, IMAGE)?
  has_archives(at, [ours(TWO)])?
  let plan = planned(at, wanted)?
  (at.google / "fault").write("request")?
  assert applied(at, wanted, plan) is Err(_) and writes(at)? == 2
  has_archives(at, [])?
  assert "is not in Cloud Storage" in failed(settled(at)) and writes(at)? == 2 and IMAGE_AT in known(at)?.resources
  has_archives(at, [ours(TWO)])?
  assert settled(at)? and writes(at)? == 3 and IMAGE_AT not in known(at)?.resources
  # Without knowing what must be there, it is not even planned.
  let undeclared = trial(test.temp_dir(ctx)? / "undeclared")?
  make(undeclared, IMAGE)?
  let silent_plan = planned(undeclared, wanted.replace("archive = {bytes = 1000, md5 = \"AAAAAAAAAAAAAAAAAAAAAA==\"}\n", with: ""))
  assert "declare the new one with another name" in problem(silent_plan), problem(silent_plan)
}

# A new archive gets an image of another name, so nothing is taken away before the new image is in use.
test a_new_version_of_an_image_leaves_the_old_one_until_nobody_declares_it { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let first = IMAGE.replace("iac-trial-image", with: "iac-trial-image-1").replace("protected = false\n", with: "")
  let second = first.replace("iac-trial-image-1", with: "iac-trial-image-2").replace(ONE, with: TWO)
  let disk = DISK.replace("sizeGb =", with: "sourceImage = \"@image/iac-trial-image-1\"\nsizeGb =")
  let next = disk.replace("iac-trial-disk", with: "iac-trial-next").replace("image-1", with: "image-2")
  has_archives(at, [ours(ONE)])?
  make(at, first + disk + MACHINE)?
  let before = machine_now(at)?
  # Its archive is missing, so the new image cannot be made. What there was goes on.
  let wanted = first + second + disk + next + from_next(MACHINE)
  assert doings(planned(at, wanted)?) == ["create iac-trial-image-2", "create iac-trial-next"] + SWAP_STEPS
  assert applied(at, wanted, planned(at, wanted)?) is Err(_) and machine_now(at)? == before
  has_archives(at, [ours(TWO)])?
  make(at, wanted)?
  assert booted_from(machine_now(at)?) == "iac-trial-next" and machine_now(at)?.get("status")? == "RUNNING"
  # The old image goes only when that is declared twice: that it is no longer protected, and that it is not needed.
  let left = second + next + from_next(MACHINE)
  assert "image iac-trial-image-1 is no longer declared, but it is protected" in problem(planned(at, left))
  make(at, first.replace("costs =", with: "protected = false\ncosts =") + disk + left)?
  assert doings(planned(at, left)?) == ["delete iac-trial-disk", "delete iac-trial-image-1"]
  make(at, left)?
  assert machine_now(at)?.get("status")? == "RUNNING" and [target for target in known(at)?.resources.keys() if "/images/" in target] == [f"{IMAGE_AT}-2"]
}

test an_image_needs_an_archive_a_place_and_its_costs { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  for wrong in [
    {body: IMAGE.replace("costs = [\"image storage in us-west1\"]", with: ""), says: "image iac-trial-image: Google may charge for [\"image storage in us-west1\"], and its declaration allows [] as costs"},
    {body: IMAGE.replace("storageLocations = [\"us-west1\"]", with: ""), says: "storageLocations must name one place, because that decides the cost"},
    {body: IMAGE.replace("architecture = \"X86_64\"", with: "licenses = [\"x\"]"), says: "image iac-trial-image: licenses: whether this costs something is not known here"},
    {body: IMAGE.replace("https://storage.googleapis.com/", with: "gs://"), says: "image/iac-trial-image.rawDisk.source: must be the address of an archive, starting with https://storage.googleapis.com/"},
    {body: IMAGE.replace("bytes = 1000", with: "bytes = 0"), says: "image/iac-trial-image.archive: must be the size and the MD5 that"},
    {body: IMAGE.replace("md5 = \"AA", with: "md5 = \""), says: "image/iac-trial-image.archive: must be the size and the MD5 that"},
    {body: IMAGE.replace(ONE, with: "one"), says: "image/iac-trial-image.archive: must be the size and the MD5 that"},
    {body: DISK.replace("costs =", with: "archive = {bytes = 1, md5 = \"AAAAAAAAAAAAAAAAAAAAAA==\"}\ncosts ="), says: "disk/iac-trial-disk.archive: must be"},
    {body: IMAGE.replace("iac-trial-image", with: "box"), says: "image box does not exist; this experiment changes only"},
  ] { assert wrong.says in problem(planned(at, wrong.body)), problem(planned(at, wrong.body)) }
  assert writes(at)? == 0
  make(at, protected(IMAGE))?
  assert "rawDisk.source cannot change without replacing it, and it is protected" in problem(planned(at, protected(IMAGE).replace(ONE, with: TWO)))
}


proc crashed(at: Trial, body: Str, step: Str) -> Result[Bool, Error] {
  let source = at.google.parent() / "here.toml"
  source.write(f"project = \"{PROJECT}\"\n{body}")?
  env ({IAC_FAKE_GOOGLE: at.google}) { crash.interrupted(fs.cwd()? / "tools/cloud_drill.xsh", at.state, source, step)? }
}

# The drill kills each change in another process. One that ended there on its own, because Google refused it or did not answer, was not killed.
test a_change_that_ends_on_its_own_is_not_taken_for_one_that_died { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK)?
  assert crashed(at, DISK.replace("use = \"web\"", with: "use = \"db\""), "recorded")?
  assert !settled(at)? and cloud.size(planned(at, DISK.replace("use = \"web\"", with: "use = \"db\""))?) == 0
  (at.google / "fault").write("operation")?
  match crashed(at, DISK.replace("use = \"web\"", with: "use = \"mail\""), "recorded") {
    Ok(_) => { assert false, "a change that failed was taken for one that died" }
    Err(failure) => { assert "ended on its own" in failure.message and "QUOTA_EXCEEDED" in failure.message, failure.message }
  }
}

# A read that cannot reach Google sends nothing. The drill asks again instead of taking the change for one that ended on its own,
# which stopped its first run on Threadripper when a GET timed out.
test a_read_that_cannot_reach_google_is_asked_again { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK)?
  (at.google / "fault").write("read")?
  assert crashed(at, DISK.replace("use = \"web\"", with: "use = \"db\""), "recorded")?
  assert !(at.google / "fault").exists()?
  assert !settled(at)? and cloud.size(planned(at, DISK.replace("use = \"web\"", with: "use = \"db\""))?) == 0
}

# A change whose answer is lost, or that Google has not finished when the engine stops waiting, is left for settle. The drill settles it
# instead of stopping, as it did when Google took more than five minutes to delete an instance.
test a_change_left_for_settle_is_told_apart_from_a_failure { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK)?
  (at.google / "fault").write("answer")?
  assert !crashed(at, DISK.replace("use = \"web\"", with: "use = \"db\""), "recorded")?
  assert settled(at)? and cloud.size(planned(at, DISK.replace("use = \"web\"", with: "use = \"db\""))?) == 0
}

# Google answers a deletion of an instance while it is still stopping it, and finishes later.
test an_instance_that_google_is_still_deleting_is_settled { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  make(at, DISK + MACHINE)?
  assert applied(at, DISK, planned(at, DISK)?, stop_at: "sent") is Err(_)
  assert known(at)?.resources.get(MACHINE_AT)?.get("status")? == "STOPPING"
  assert settled(at)? and MACHINE_AT not in known(at)?.resources and cloud.size(planned(at, DISK)?) == 0
}
