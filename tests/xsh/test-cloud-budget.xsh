use cloud
use cloud_budget
use cloud_prices
use fake_google
use stamp

const DAY = 86400
const HOUR = 3600
const DOLLAR = 1000000000
const LEDGER = "IAC_TEST_LEDGER"
const NOW = "IAC_TEST_NOW"
const STOP = "IAC_FAKE_STOP"
const TABLE = "a-project.billing.gcp_billing_export_v1_0123AB_456789_CDEF01"

# The day on which the newest price was read, at noon.
pure noon() -> Int {
  cloud_budget.start_of("2026-12") + 25 * DAY + 12 * HOUR
}

pure empty() -> cloud_budget.Ledger {
  cloud_budget.Ledger(leases: [], credits: [], reported: [])
}

# Ten dollars a month, 8.50 to plan, and something fixed for half a cent an hour.
pure rules() -> cloud_budget.Policy {
  cloud_budget.Policy(provider: cloud_budget.GOOGLE, by_hand: true, reserve: 0, pocket: 0, late: 0, month: 10 * DOLLAR, planned: 8 * DOLLAR + DOLLAR / 2, export: "", days: cloud_budget.Days(price: 60, spot: 7, credit: 35), fixed: [], rate: 5000000)
}

pure credit(at: Int) -> cloud_budget.Credit {
  cloud_budget.Credit(provider: cloud_budget.GOOGLE, plan: null, who: "a person", recorded: at, nanos: 100 * DOLLAR, expires: at + 300 * DAY, source: "the console")
}

pure ready() -> cloud_budget.Ledger {
  {...empty(), credits: [credit(noon())]}
}

pure machine(name: Str = "iac-trial-vm", most: Int = DOLLAR / 4, lasts: Int = 9 * HOUR) -> cloud_budget.Item {
  cloud_budget.Item(kind: "instance", location: "zones/z-1", name:, machine: "n4a-standard-8", list: DOLLAR / 10, most:, lasts:, why: cloud.Adds, problems: [])
}

pure disk() -> cloud_budget.Item {
  {...machine(name: "iac-trial-disk", most: 3000000, lasts: 0), machine: "", kind: "disk", list: 3000000}
}

pure asked(ledger: cloud_budget.Ledger, items: List[cloud_budget.Item], hours: Int? = null, now: Int = noon()) -> Result[cloud_budget.Ledger, cloud.CloudError] {
  cloud_budget.admitted(rules(), ledger, "/state", "trial-project", items, hours, now)
}

pure problem(result: Result[cloud_budget.Ledger, cloud.CloudError]) -> Str {
  match result {
    Ok(_) => "admitted"
    Err(failure) => failure.message
  }
}

pure message(result: Result[Unit, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

proc schema() -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc fixture(name: Str) -> Result[cloud.Declaration, Error] {
  cloud.declared(schema()?, (fs.cwd()? / "tests/fixtures/cloud" / name).read_text()?)
}

test months_begin_and_end_where_the_calendar_says { |_ctx|
  for case in [["2026-12", "2027-01"], ["2028-02", "2028-03"], ["2027-02", "2027-03"], ["2096-02", "2096-03"], ["2099-12", "2100-01"], ["2100-02", "2100-03"]] {
    assert cloud_budget.month_after(case[0]) == case[1]
    for month in case { assert cloud_budget.start_of(month) == stamp.parse(f"{month}-01T00:00:00Z") }
    assert cloud_budget.month_of(cloud_budget.start_of(case[1]) - 1) == case[0] and cloud_budget.month_of(cloud_budget.start_of(case[1])) == case[1]
  }
  assert cloud_budget.is_month("2026-12") and !cloud_budget.is_month("2026-13") and !cloud_budget.is_month("2026-1")
}

test what_exists_all_the_time_is_subtracted_first { |_ctx|
  # 744 hours at half a cent are 3.72 dollars, whatever day it is.
  assert cloud_budget.committed(rules(), empty(), "2026-12", noon()) == 3720000000
  # Nine hours at two dollars for four are 4.50, and leave 28 cents. A lease that would fit without the fixed part does not.
  assert asked(ready(), [machine(most: DOLLAR / 2)]) is Ok(_)
  assert "2026-12 could then cost $9.12" in problem(asked(ready(), [machine(most: DOLLAR * 3 / 5)]))
}

test a_lease_counts_at_the_most_it_can_cost_and_a_released_one_at_the_price_that_was_read { |_ctx|
  let now = noon()
  let held = asked(ready(), [machine(), disk()], hours: 9)?
  let from_disk = (cloud_budget.start_of("2027-01") - now) / HOUR * 3000000
  assert cloud_budget.committed(rules(), held, "2026-12", now) == 3720000000 + 9 * DOLLAR / 4 + from_disk
  # The estimate is by the price that was read, and lets the disk go when that was planned.
  assert cloud_budget.estimated(rules(), held, "2026-12", now) == 3720000000 + 9 * DOLLAR / 10 + 9 * 3000000
  let gone = cloud_budget.released(cloud_budget.released(held, held.leases[0], now + 2 * HOUR), held.leases[1], now + 2 * HOUR)
  assert cloud_budget.committed(rules(), gone, "2026-12", now + 2 * HOUR) == 3720000000 + 2 * DOLLAR / 10 + 2 * 3000000
}

# Google was to delete it, and nothing shows that it did.
test an_instance_that_should_be_gone_counts_until_it_is_seen_to_be { |_ctx|
  let now = noon()
  let held = asked(ready(), [machine()])?
  let end = cloud_budget.start_of("2027-01")
  let late = now + 9 * HOUR + 1
  assert cloud_budget.committed(rules(), held, "2026-12", late) == 3720000000 + (end - now) / HOUR * (DOLLAR / 4)
  assert problem(asked(held, [machine(name: "iac-trial-other", most: 1)], now: late)) != "admitted"
}

test a_new_month_does_not_clear_what_is_still_open { |_ctx|
  let now = noon()
  let held = asked(ready(), [disk()], hours: 9)?
  let later = cloud_budget.start_of("2027-01") + DAY
  assert cloud_budget.committed(rules(), held, "2027-01", later) == 744 * (5000000 + 3000000)
  assert cloud_budget.costs(rules(), held, "2027-01", later).leases == held.leases
  # What ends in the next month is admitted by that month too.
  let last = cloud_budget.start_of("2027-01") - HOUR
  let ledger = {...ready(), credits: [credit(last)]}
  let twice = problem(asked(ledger, [machine(most: 9 * DOLLAR / 10)], now: last))
  assert "2027-01 could then cost" in twice and "2026-12 could then cost" not in twice, twice
}

pure report(charged: Int, through: Int) -> cloud_budget.Reported {
  cloud_budget.Reported(provider: cloud_budget.GOOGLE, month: "2026-12", read: noon(), through:, gross: charged, free: 0, credits: 0, charged:)
}

test a_report_only_reduces_what_is_left_and_nothing_counts_twice { |_ctx|
  let now = noon()
  let held = asked(ready(), [machine(), disk()], hours: 9)?
  let before = cloud_budget.committed(rules(), held, "2026-12", now)
  # As much as was expected until now, or less: it is the same money.
  for charged in [0, DOLLAR, 3 * DOLLAR] {
    let after = cloud_budget.with_report(held, report(charged, now))
    assert cloud_budget.committed(rules(), after, "2026-12", now) == before, f"{charged}"
  }
  let more = cloud_budget.with_report(held, report(5 * DOLLAR, now))
  let risen = cloud_budget.committed(rules(), more, "2026-12", now)
  assert risen > before
  # A later report with less does not give anything back.
  let less = cloud_budget.with_report(more, report(DOLLAR, now - DAY))
  assert cloud_budget.committed(rules(), less, "2026-12", now) == risen and less.reported.len() == 1
  assert cloud_budget.committed(rules(), less, "2027-01", now) == cloud_budget.committed(rules(), held, "2027-01", now)
}

test nothing_is_admitted_without_a_recent_record_of_enough_credit { |_ctx|
  let now = noon()
  for case in [
    {credits: [], says: "nobody has recorded"},
    {credits: [credit(now - 36 * DAY)], says: "recorded 36 days ago"},
    {credits: [credit(now + DAY)], says: "in the future"},
    {credits: [{...credit(now), expires: now + 8 * HOUR}], says: "expires before this ends"},
    {credits: [{...credit(now), nanos: DOLLAR}], says: "$1.00 of credit were recorded, and up to $2.30 can be needed"},
    # Only the last record counts.
    {credits: [credit(now), {...credit(now), nanos: 1}], says: "$0.01 of credit"},
  ] {
    let said = problem(asked({...empty(), credits: case.credits.require(List[cloud_budget.Credit])?}, [machine()]))
    assert case.says in said, said
  }
  assert asked({...empty(), credits: [credit(now - 35 * DAY)]}, [machine()]) is Ok(_)
}

test nothing_is_admitted_without_an_end { |_ctx|
  assert "disk iac-trial-disk has no end" in problem(asked(ready(), [machine(), disk()]))
  assert "instance iac-trial-vm has no end" in problem(asked(ready(), [machine(lasts: 0)]))
  assert asked(ready(), [machine(), disk()], hours: 9) is Ok(_)
}

test a_second_lease_counts_the_first { |_ctx|
  let held = asked(ready(), [machine(most: 3 * DOLLAR / 10)])?
  let other = {...machine(name: "iac-trial-other", most: 3 * DOLLAR / 10)}
  assert "of that are committed already" in problem(asked(held, [other]))
  # Making the same one again is one lease still, and sending its request again asks for nothing.
  assert asked(held, [machine(most: 3 * DOLLAR / 10)])?.leases.len() == 1
  assert asked({...held, credits: []}, [{...machine(most: 3 * DOLLAR / 10), why: cloud.Resumes}], now: noon() + HOUR)? == {...held, credits: []}
  # One that nobody admitted is not sent because it says that it was.
  assert asked(empty(), [{...machine(), why: cloud.Resumes}]) is Err(_)
}

proc priced(item: cloud.Resource, prices: List[cloud_prices.Price], now: Int) -> Result[cloud_budget.Item, Error] {
  Ok(cloud_budget.itemized(schema()?, rules().days, "default-512823", cloud.Billable(resource: item, why: cloud.Adds), now, prices:))
}

test a_price_that_is_missing_old_or_not_the_only_one_is_refused { |_ctx|
  let wanted = fixture("arm-worker.toml")?
  let vm = [item for item in wanted.resources if item.kind == cloud.Instance][0]
  let volume = [item for item in wanted.resources if item.kind == cloud.Disk][0]
  let all = cloud_prices.PRICES
  let good = priced(vm, all, noon())?
  # What a Spot instance may cost at most is what one that is not Spot costs.
  assert good.problems.is_empty() and good.list == 110448000 and good.most == 308000000 and good.lasts == 9 * HOUR
  assert priced(volume, all, noon())?.problems.is_empty() and priced(volume, all, noon())?.lasts == 0
  assert "was read on 2026-12-26, 8 days ago, and may be at most 7 days old" in priced(vm, all, noon() + 8 * DAY)?.problems.join("")
  assert priced(volume, all, noon() + 8 * DAY)?.problems.is_empty() and "at most 60 days old" in priced(volume, all, noon() + 61 * DAY)?.problems.join("")
  for wrong in [
    [price for price in all if price.what != "n4a-standard-8 Spot"], [price for price in all if price.what != "n4a-standard-8"],
    all + [price for price in all if price.what == "n4a-standard-8 Spot"],
  ] { assert "is not known here, or there is more than one" in priced(vm, wrong, noon())?.problems.join("") }
  assert "is not known here" in problem(asked(ready(), [priced(vm, [], noon())?]))
}

test the_rules_of_this_repository_leave_room_for_one_worker { |ctx|
  let root = fs.cwd()?
  let policy = cloud_budget.policy_of(root, schema()?)?
  assert policy.month == 10 * DOLLAR and policy.planned == 8 * DOLLAR + DOLLAR / 2 and policy.export == ""
  # The free allowance covers the instance of boxes and its disk, and not its address.
  assert policy.rate == 5000000, f"{policy.rate}"
  let dir = test.temp_dir(ctx)?
  let ledger = dir / "ledger"
  cloud_budget.initialize(ledger)?
  let wanted = fixture("arm-worker.toml")?
  let due = [cloud.Billable(resource: item, why: cloud.Adds) for item in wanted.resources]
  assert "nobody has recorded" in message(cloud_budget.reserve(root, ledger, dir / "one", wanted.project, due, 9, noon()))
  cloud_budget.record_credit(ledger, credit(noon()))?
  cloud_budget.reserve(root, ledger, dir / "one", wanted.project, due, 9, noon())?
  # The firewall rule costs nothing.
  assert [lease.kind for lease in cloud_budget.load(ledger)?.leases] == ["image", "disk", "instance"]
  assert [lease.architecture for lease in cloud_budget.load(ledger)?.leases] == ["", "", "aarch64"]
  assert "2026-12 could then cost" in message(cloud_budget.reserve(root, ledger, dir / "two", wanted.project, due, 9, noon())) and cloud_budget.load(ledger)?.leases.len() == 3
}

test what_is_fixed_can_always_be_started_again { |ctx|
  let root = fs.cwd()?
  let boxes = cloud.declared(schema()?, (root / "inventory/cloud/boxes.toml").read_text()?)?
  let dir = test.temp_dir(ctx)?
  let vm = [item for item in boxes.resources if item.kind == cloud.Instance][0]
  cloud_budget.initialize(dir / "ledger")?
  for why in [cloud.Starts, cloud.Resumes] { cloud_budget.reserve(root, dir / "ledger", dir / "state", boxes.project, [cloud.Billable(resource: vm, why:)], null, noon() + 900 * DAY)? }
  # Making it anew is not free of the rules, and a larger one is not what is fixed.
  assert "nobody has recorded" in message(cloud_budget.reserve(root, dir / "ledger", dir / "state", boxes.project, [cloud.Billable(resource: vm, why: cloud.Adds)], null, noon()))
  let larger = {...vm, fields: vm.fields.set("machineType", cloud.text(vm.fields.get("machineType")?).replace("e2-micro", with: "e2-standard-2"))}
  assert "has no end" in message(cloud_budget.reserve(root, dir / "ledger", dir / "state", boxes.project, [cloud.Billable(resource: larger, why: cloud.Starts)], null, noon()))
}

test two_processes_at_once_cannot_exceed_the_budget { |ctx|
  let dir = test.temp_dir(ctx)?
  let root = fs.cwd()?
  let runner = root / "bootstrap/pinned"
  let tool = root / "tests/support/reserve.xsh"
  let wanted = root / "tests/fixtures/cloud/arm-worker.toml"
  for round in range(4) {
    let ledger = dir / f"{round}"
    cloud_budget.initialize(ledger)?
    cloud_budget.record_credit(ledger, credit(noon()))?
    let line = "for each in 1 2 3 4; do sh \"$1\" xsh \"$2\" -- \"$3\" \"$4\" \"$4/state$each\" \"$5\" 9 2>/dev/null && echo admitted & done; wait"
    let out = run.capture --text sh -c $line sh $runner $tool $wanted $ledger (f"{noon()}") ?
    assert out.stdout == "admitted\n", out.stdout + out.stderr
    assert cloud_budget.load(ledger)?.leases.len() == 3
  }
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

proc stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if (env.get(STOP) ?? "") == step { fail "killed" }
  Ok()
}

proc admit(directory: Path, project: Str, items: List[cloud.Billable], hours: Int?) [env, fs, process, time, error] -> Result[Unit, Error] {
  cloud_budget.reserve(fs.cwd()?, Path(env.get(LEDGER)?), directory, project, items, hours, env.get(NOW)?.parse_int()?)
}

pure world() -> cloud.World {
  cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after: stop, admit:)
}

const DISK = """
project = "trial-project"
[[resources]]
kind = "disk"
location = "zones/us-west1-b"
name = "iac-trial-disk"
protected = false
costs = ["10 GB pd-standard"]
[resources.fields]
type = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/diskTypes/pd-standard"
sizeGb = "10"
"""

type Trial = {google: Path, ledger: Path, state: Path}

proc trial(dir: Path) -> Result[Trial, Error] {
  let at = Trial(google: dir / "google", ledger: dir / "ledger", state: dir / "state")
  at.google.mkdir(parents: true)?
  cloud_budget.initialize(at.ledger)?
  Ok(at)
}

proc apply(at: Trial, body: Str, stop_at: Str = "", hours: Int = 24) -> Result[Unit, Error] {
  let wanted = cloud.declared(schema()?, body)?
  env ({IAC_FAKE_GOOGLE: at.google, IAC_FAKE_STOP: stop_at, IAC_TEST_LEDGER: at.ledger, IAC_TEST_NOW: noon()}) {
    let state = cloud.load(at.state, wanted.project)?
    let plan = cloud.plan(schema()?, wanted, state, cloud.observe(world(), wanted, state)?)?
    cloud.apply(world(), schema()?, wanted, at.state, {...plan, limit: cloud.Limit(nanos: DOLLAR, hours:)})?
  }
}

proc settled(at: Trial) -> Result[Unit, Error] {
  env ({IAC_FAKE_GOOGLE: at.google, IAC_TEST_LEDGER: at.ledger, IAC_TEST_NOW: noon()}) { let _ = cloud.settle(world(), schema()?, at.state, "trial-project")? }?
  Ok()
}

proc writes(at: Trial) -> Result[Int, Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.writes()? }
}

proc looked(at: Trial, now: Int) -> Result[List[Str], Error] {
  env ({IAC_FAKE_GOOGLE: at.google}) { [cloud_budget.reconcile(fake_google.call, at.ledger, lease, now)? for lease in cloud_budget.load(at.ledger)?.leases if lease.released == null] }
}

test nothing_is_sent_or_written_down_that_the_budget_does_not_allow { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  assert "nobody has recorded" in message(apply(at, DISK))
  assert writes(at)? == 0 and cloud.load(at.state, "trial-project")?.intent == null
  cloud_budget.record_credit(at.ledger, credit(noon()))?
  apply(at, DISK)?
  assert writes(at)? == 1 and [lease.name for lease in cloud_budget.load(at.ledger)?.leases] == ["iac-trial-disk"]
}

test a_lease_is_there_before_its_request_and_outlives_a_crash { |ctx|
  for step in cloud.STEPS {
    let at = trial(test.temp_dir(ctx)? / step)?
    cloud_budget.record_credit(at.ledger, credit(noon()))?
    assert apply(at, DISK, stop_at: step) is Err(_)
    let before = cloud_budget.load(at.ledger)?.leases
    assert before.len() == 1 and before[0].released == null, step
    # While nobody knows what became of the request, the lease stays.
    if step != "recorded" {
      assert "settle it first" in looked(at, noon() + DAY)?.join("")
      settled(at)?
    }
    assert "still there" in looked(at, noon())?.join("") and cloud_budget.load(at.ledger)?.leases == before
    apply(at, "project = \"trial-project\"\nresources = []\n")?
    # The engine deleted it, and the lease ends once Google is asked.
    assert cloud_budget.load(at.ledger)?.leases == before
    assert looked(at, noon() + HOUR)? == ["disk iac-trial-disk: gone"]
    assert cloud_budget.load(at.ledger)?.leases[0].released == noon() + HOUR
  }
}

# Killed after the lease was written and before anything else was.
test a_lease_whose_request_was_never_sent_ends { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  cloud_budget.record_credit(at.ledger, credit(noon()))?
  let wanted = cloud.declared(schema()?, DISK)?
  cloud_budget.reserve(fs.cwd()?, at.ledger, at.state, wanted.project, [cloud.Billable(resource: item, why: cloud.Adds) for item in wanted.resources], 24, noon())?
  # The directory with the engine's state is lost, so a request may be on its way that nobody knows of.
  assert "may still be on its way" in looked(at, noon() + 1199)?.join("")
  assert looked(at, noon() + 1200)? == ["disk iac-trial-disk: gone"]
}

# Settling sends a request again, and that too only if it was admitted.
test settling_does_not_send_what_was_never_admitted { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  cloud_budget.record_credit(at.ledger, credit(noon()))?
  assert apply(at, DISK, stop_at: "intended") is Err(_)
  (at.ledger / "ledger.json").remove()?
  assert "budget ledger is missing" in message(settled(at)) and writes(at)? == 0
}

test an_archive_counts_until_it_is_removed { |ctx|
  let ledger = test.temp_dir(ctx)? / "ledger"
  cloud_budget.initialize(ledger)?
  let wanted = fixture("arm-worker.toml")?
  assert "nobody has recorded" in message(cloud_budget.admit_archive(schema()?, fs.cwd()?, ledger, wanted, noon()))
  cloud_budget.record_credit(ledger, credit(noon()))?
  for _ in range(2) { cloud_budget.admit_archive(schema()?, fs.cwd()?, ledger, wanted, noon())? }
  let held = cloud_budget.load(ledger)?.leases
  assert held.len() == 1 and held[0].kind == "archive" and held[0].list > 0
  assert "ends with cloud.xsh remove" in cloud_budget.reconcile(fake_google.call, ledger, held[0], noon())?
  cloud_budget.release_archive(ledger, wanted, noon() + HOUR)?
  assert cloud_budget.load(ledger)?.leases[0].released == noon() + HOUR
}

const WORKER = """
project = "trial-project"
[[resources]]
kind = "disk"
location = "zones/us-west1-b"
name = "iac-trial-arm"
protected = false
costs = ["30 GB hyperdisk-balanced"]
[resources.fields]
type = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/diskTypes/hyperdisk-balanced"
sizeGb = "30"
provisionedIops = "3000"
provisionedThroughput = "140"

[[resources]]
kind = "instance"
location = "zones/us-west1-b"
name = "iac-trial-arm"
costs = ["n4a-standard-8 Spot"]
[resources.fields]
machineType = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/machineTypes/n4a-standard-8"
disks = [{source = "@disk/iac-trial-arm", boot = true, autoDelete = true}]
scheduling = {maxRunDuration = {seconds = "28800"}, instanceTerminationAction = "DELETE", automaticRestart = false, onHostMaintenance = "TERMINATE", provisioningModel = "SPOT"}
"""
const NONE = "project = \"trial-project\"\nresources = []\n"
const ARM_VM = "projects/trial-project/zones/us-west1-b/instances/iac-trial-arm"

# Apply a declaration until nothing is left to do, and die at a step of every change.
proc driven(at: Trial, body: Str, step: Str) -> Result[Unit, Error] {
  for _ in range(10) {
    let before = writes(at)?
    match apply(at, body, stop_at: step) {
      Ok(_) => return Ok()
      Err(failure) => { if failure.message != "killed" { return Err(failure) } }
    }
    if let Err(failure) = settled(at) {
      # Google has deleted it by itself, so it never lists the deletion that was written down, and that is given up once it can no longer arrive.
      if "it is gone, but Google does not list this change yet" not in failure.message { return Err(failure) }
      (at.google / "clock").write(f"{HOUR * 1000}")?
      env ({IAC_FAKE_GOOGLE: at.google}) { let _ = cloud.abandon(world(), at.state, "trial-project")? }?
      return apply(at, body)
    }
    assert writes(at)? <= before + 1
  }
  fail "it never ended"
}

# Google deletes it on time or for a preemption, leaves its disk behind, or stops it only.
test a_worker_leaves_nothing_that_costs_money_however_it_ends { |ctx|
  for step in cloud.STEPS {
    for ending in ["deleted", "deleted without its disk", "stopped", "still running"] {
      let at = trial(test.temp_dir(ctx)? / f"{step}-{ending}")?
      cloud_budget.record_credit(at.ledger, credit(noon()))?
      driven(at, WORKER, step)?
      assert cloud_budget.load(at.ledger)?.leases.len() == 2
      env ({IAC_FAKE_GOOGLE: at.google}) {
        let now = fake_google.known()?
        let gone: Map[Map[Any]] = {}
        let resources = match ending {
          "deleted" => gone
          "deleted without its disk" => now.resources.remove(ARM_VM)
          "stopped" => now.resources.set(ARM_VM, now.resources.get(ARM_VM)?.set("status", "TERMINATED"))
          else => now.resources
        }
        fake_google.know({...now, resources: resources})?
      }?
      let seen = looked(at, noon() + 10 * HOUR)?
      assert seen.len() == 2 and seen.join("; ").split(": gone").len() - 1 == (if ending == "deleted" { 2 } else if ending == "deleted without its disk" { 1 } else { 0 }), seen.join("; ")
      if ending == "stopped" { assert "still there, TERMINATED, although it was to be gone" in seen.join("; "), seen.join("; ") }
      if ending in ["stopped", "still running"] { driven(at, WORKER.replace("autoDelete = true", with: "autoDelete = false"), step)? }
      driven(at, NONE, step)?
      let _ = looked(at, noon() + 10 * HOUR)?
      assert env ({IAC_FAKE_GOOGLE: at.google}) { fake_google.known()?.resources.is_empty() }?
      assert true not in [lease.released == null for lease in cloud_budget.load(at.ledger)?.leases], f"{step}, {ending}"
    }
  }
}

pure row(values: List[Str?]) -> Map[Any] {
  {jobComplete: true, rows: [{f: [{v: value} for value in values]}]}
}

pure reply(body: Map[Any], status: Int = 200) -> cloud.Response {
  cloud.Response(status:, body:, at: 0)
}

test the_billing_export_is_read_for_one_month { |_ctx|
  let asked = cloud_budget.question(TABLE, "2026-12")?
  assert asked.url == "https://bigquery.googleapis.com/bigquery/v2/projects/a-project/queries"
  let text = cloud.text(asked.body.get("query") ?? null)
  assert f"FROM `{TABLE}` WHERE invoice.month = @month" in text and "\"202612\"" in json.encode(asked.body)?
  for wrong in ["a-project.billing.other", f"{TABLE}` --", "", f"a-project.billing.gcp_billing_export_resource_v1_01"] { assert cloud_budget.question(wrong, "2026-12") is Err(_) }
  assert cloud_budget.question(TABLE, "202612") is Err(_)
  let through = noon() - DAY
  let found = cloud_budget.answered("2026-12", reply(row(["7500000000", "-3000000000", "-4000000000", f"{through}", "USD"])), noon())?
  assert found == cloud_budget.Reported(provider: cloud_budget.GOOGLE, month: "2026-12", read: noon(), through:, gross: 7500000000, free: 3000000000, credits: 4000000000, charged: 4500000000)
  assert cloud_budget.answered("2026-12", reply(row(["0", "0", "0", null, ""])), noon())? == null
}

test an_answer_that_is_not_whole_is_not_taken_for_a_report { |_ctx|
  let good = row(["1", "0", "0", "1798000000", "USD"])
  assert cloud_budget.answered("2026-12", reply(good), noon()) is Ok(_)
  for case in [
    {reply: reply(good, status: 403), says: "reading the billing export"},
    {reply: reply(good.set("jobComplete", false)), says: "one whole row"},
    {reply: reply(good.remove("rows")), says: "one whole row"},
    {reply: reply(row(["1", "0", "0", "1798000000"])), says: "one whole row"},
    {reply: reply(row(["1.5", "0", "0", "1798000000", "USD"])), says: "one whole row"},
    {reply: reply(row(["1", "0", "0", "1798000000", "EUR"])), says: "in EUR"},
    {reply: reply(row(["1", "0", "0", "1798000000", "USD,EUR"])), says: "in USD,EUR"},
  ] {
    match cloud_budget.answered("2026-12", case.reply, noon()) {
      Ok(_) => { assert false, case.says }
      Err(failure) => { assert case.says in failure.message, failure.message }
    }
  }
}

test the_three_amounts_stay_apart { |_ctx|
  let held = asked(ready(), [machine()])?
  let report = cloud_budget.Reported(provider: cloud_budget.GOOGLE, month: "2026-12", read: noon(), through: noon() - 3 * HOUR, gross: 3 * DOLLAR, free: DOLLAR, credits: 2 * DOLLAR, charged: 2 * DOLLAR)
  let text = cloud_budget.render(cloud_budget.costs(rules(), cloud_budget.with_report(held, report), "2026-12", noon() + HOUR), noon() + HOUR)
  for part in [
    "estimate:  $4.62 at the prices that were read, $3.72 of it", "committed: at most $5.97 of the $8.50", "  instance iac-trial-vm (n4a-standard-8, aarch64): $2.40 a day, at most $6.00; Google ends it within 8 more hours",
    "reported:  $3.00, less $1.00 free and $2.00 credits, is $0.00; read 60 minutes ago, with usage until 4 hours ago",
    "credit:    $100.00, recorded by hand by a person on 2026-12-26, 60 minutes ago (the console); expires in 299 days",
  ] { assert part in text, text }
  assert "reported:  nothing" in cloud_budget.render(cloud_budget.costs(rules(), empty(), "2026-12", noon()), noon())
}

type Said = {ok: Bool, out: Str, err: Str}

# What tools/cloud.xsh says, with HOME elsewhere and no access to Google.
proc told(home: Path, words: List[Str]) -> Result[Said, Error] {
  let cache = env.get_or("XDG_CACHE_HOME", f"{env.get("HOME")?}/.cache")?
  let runner = fs.cwd()? / "bootstrap/pinned"
  let tool = fs.cwd()? / "tools/cloud.xsh"
  let out = env ({HOME: home, XDG_CACHE_HOME: cache, GOOGLE_OAUTH_ACCESS_TOKEN: "none"}) { run.capture --text sh $runner xsh $tool -- @words }?
  Ok(Said(ok: out.status.ok, out: out.stdout, err: out.stderr))
}

# These commands ask Google nothing, so no token is given. What is recorded is kept under HOME.
test the_commands_about_money_work_without_google { |ctx|
  let home = test.temp_dir(ctx)?
  assert !told(home, ["budget", "status"])?.ok
  assert !told(home, ["budget", "initialize"])?.ok
  assert told(home, ["budget", "initialize", "--confirmed-no-prior-commitments"])?.ok
  assert !told(home, ["budget", "initialize", "--confirmed-no-prior-commitments"])?.ok
  assert "nobody has recorded how much credit is left" in told(home, ["budget", "status"])?.out
  let day = cloud_budget.month_after(cloud_budget.month_after(cloud_budget.month_of(stamp.now_seconds())))
  let kept = told(home, ["budget", "credit", "a person", "250.00", f"{day}-01", "the console"])?
  assert kept.ok, kept.err
  let status = told(home, ["budget", "status"])?.out
  assert "$250.00, recorded by hand by a person on 20" in status and ", 0 minutes ago (the console)" in status
  assert "estimate:" in told(home, ["costs"])?.out and told(home, ["costs", "--month", "2027-02"])?.out.starts_with("2027-02")
  let found = json.decode(told(home, ["costs", "--json", "--month", "2027-02"])?.out)?.require(cloud_budget.Costs)?
  assert found.month == "2027-02" and found.committed == found.fixed and found.reported == null
  assert told(home, ["costs", "reconcile"])?.out == "nothing is open\n"
  assert !told(home, ["budget", "credit", "a person", "250.00", "2020-01-01", "the console"])?.ok
  for wrong in [["costs", "--month", "2027-13"], ["costs", "all"], ["budget"], ["budget", "credit", "a person"]] { assert told(home, wrong)?.err.starts_with("usage:") }
  assert fs.stat(home / ".local/state/iac/cloud/budget")?.mode % 512 == 448
}
