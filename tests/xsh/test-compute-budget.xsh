use cloud_budget
use compute
use fake_provider

# What the ledger allows leased machines, at AWS and at all providers together.

const DAY = 86400
const HOUR = 3600
const DOLLAR = 1000000000

pure noon() -> Int {
  cloud_budget.start_of("2026-12") + 25 * DAY + 12 * HOUR
}

pure policy(name: Str, reserve: Int, pocket: Int) -> cloud_budget.Policy {
  cloud_budget.Policy(provider: name, reserve:, pocket: pocket * DOLLAR, late: DAY, month: 100 * DOLLAR, planned: 90 * DOLLAR, export: "", days: cloud_budget.Days(price: 1, spot: 1, credit: 1), fixed: [], rate: 0)
}

pure rules(pocket: Int = 0) -> cloud_budget.Rules {
  cloud_budget.Rules(month: 110 * DOLLAR, planned: 95 * DOLLAR, policies: [policy(cloud_budget.GOOGLE, 0, 0), policy("aws", 10, pocket)])
}

# A lease for some hours at some dollars.
pure lease(name: Str, dollars: Int, hours: Int, provider: Str = "aws") -> cloud_budget.Lease {
  let offer = {...fake_provider.offer("m", 16, dollars * 1000, noon()), provider: provider}
  let ends = noon() + hours * HOUR
  let worker = cloud_budget.Worker(life: cloud_budget.Reserved, offer:, asked: 0, unsure: false, machine: "", ends:, limit: 1000 * DOLLAR, idle: null, drain: null, door: null, why: "")
  cloud_budget.Lease(provider:, campaign: "a", worker:, directory: "", project: "", kind: "worker", location: "r", name:, machine: "m", architecture: "x86_64", list: dollars * DOLLAR, most: dollars * DOLLAR, since: noon(), until: ends, ends: true, released: null)
}

pure told(plan: Str, dollars: Int, read: Int = noon()) -> cloud_budget.Credit {
  cloud_budget.Credit(provider: "aws", plan:, who: "aws", recorded: read, nanos: dollars * DOLLAR, expires: noon() + 100 * DAY, source: "its API")
}

pure ledger(credits: List[cloud_budget.Credit], leases: List[cloud_budget.Lease] = []) -> cloud_budget.Ledger {
  cloud_budget.Ledger(leases:, credits:, reported: [])
}

# Why something is not allowed, or an empty text.
pure refusal(limits: cloud_budget.Rules, before: cloud_budget.Ledger, wanted: cloud_budget.Lease) -> Str {
  match cloud_budget.leased(limits, before, wanted, noon()) {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

test a_free_plan_keeps_a_reserve_and_never_pays {
  let free = ledger([told("free", 50)])
  assert refusal(rules(), free, lease("one", 45, 1)) == ""
  assert "$5.00 of it stay in reserve" in refusal(rules(), free, lease("one", 46, 1))
  # What may be paid on top does not count there, and does on a paid plan.
  assert refusal(rules(pocket: 20), free, lease("one", 46, 1)) != "" and refusal(rules(pocket: 20), ledger([told("paid", 50)]), lease("one", 46, 1)) == ""
  # Credit that somebody has seen does not count on a free plan either.
  let seen = {...told("free", 80), plan: null, who: "josh"}
  assert refusal(rules(), ledger([told("free", 50), seen]), lease("one", 46, 1)) != ""
  assert refusal(rules(), ledger([told("paid", 50), seen]), lease("one", 46, 1)) == ""
}

test what_is_not_known_allows_nothing {
  let small = lease("one", 1, 1)
  assert "has not said what plan" in refusal(rules(), ledger([]), small)
  assert "has not said what plan" in refusal(rules(), ledger([{...told("free", 50), plan: null}]), small)
  assert "2 days ago" in refusal(rules(), ledger([told("free", 50, read: noon() - 2 * DAY)]), small)
  assert "not known here: closed" in refusal(rules(), ledger([told("closed", 50)]), small)
  assert "expires before this ends" in refusal(rules(), ledger([{...told("free", 50), expires: noon()}]), small)
  assert "no rules for other" in refusal(rules(), ledger([told("free", 50)]), {...small, provider: "other"})
}

test the_limits_hold_for_each_provider_and_for_all {
  let rich = ledger([told("free", 1000)])
  assert refusal(rules(), rich, lease("one", 90, 1)) == "" and "at most $90.00 of the budget" in refusal(rules(), rich, lease("one", 91, 1))
  let also = ledger([told("free", 1000)], leases: [{...lease("other", 10, 1, provider: cloud_budget.GOOGLE), worker: null}])
  assert refusal(rules(), also, lease("one", 85, 1)) == "" and "all providers together" in refusal(rules(), also, lease("one", 86, 1))
  # What still runs after its time goes on counting, up to the end of the month.
  let late = ledger([told("free", 1000)], leases: [{...lease("late", 1, 1), since: noon() - 2 * HOUR, until: noon() - HOUR}])
  assert refusal(rules(), late, lease("one", 1, 1)) != ""
}

test a_ledger_from_before_there_were_leases_of_machines_is_read { |ctx|
  let old = r"""{"leases": [{"directory": "/d", "project": "p", "kind": "disk", "location": "l", "name": "n", "machine": "", "architecture": "", "list": 1, "most": 2, "since": 3, "until": 4, "ends": false, "released": null}],
"credits": [{"who": "josh", "recorded": 1, "nanos": 2, "expires": 3, "source": "console"}], "reported": [{"month": "2026-12", "read": 1, "through": 2, "gross": 3, "free": 0, "credits": 0, "charged": 3}]}"""
  (ctx.temp_root / "ledger.json").write(old)
  let found = cloud_budget.load(ctx.temp_root)?
  assert found.leases[0].provider == cloud_budget.GOOGLE and found.leases[0].worker == null and found.credits[0].provider == cloud_budget.GOOGLE and found.credits[0].plan == null and found.reported[0].provider == cloud_budget.GOOGLE
  cloud_budget.saved(ctx.temp_root, found)
  assert cloud_budget.load(ctx.temp_root)? == found
  # What a provider says takes the place of what it said before, and leaves what others said.
  for amount in [5, 6] { cloud_budget.confirm_credit(ctx.temp_root, compute.Credit(provider: "aws", plan: "free", nanos: amount, expires: null, read: 9)) }
  assert [credit.nanos for credit in cloud_budget.load(ctx.temp_root)?.credits] == [2, 6]
}

test the_rules_of_this_repository_are_read {
  let root = fs.cwd()?
  let found = cloud_budget.rules_of(root, json.decode((root / "lib/cloud_compute.json").read_text()?)?.require()?)?
  assert [one.provider for one in found.policies] == [cloud_budget.GOOGLE, "aws"] and found.policies[1].pocket == 0 and found.policies[1].reserve == 10
}
