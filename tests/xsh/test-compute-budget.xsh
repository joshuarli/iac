use cloud_budget
use cloud_backup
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
  cloud_budget.Policy(provider: name, by_hand: name == cloud_budget.GOOGLE, reserve:, pocket: pocket * DOLLAR, late: DAY, month: 100 * DOLLAR, planned: 90 * DOLLAR, export: "", days: cloud_budget.Days(price: 1, spot: 1, credit: 1), fixed: [], rate: 0)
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
pure refusal(limits: cloud_budget.Rules, before: cloud_budget.Ledger, wanted: cloud_budget.Lease, now: Int = noon()) -> Str {
  match cloud_budget.leased(limits, before, wanted, now) {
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

proc of_this_repository() -> Result[cloud_budget.Rules, Error] {
  let root = fs.cwd()?
  cloud_budget.rules_of(root, json.decode((root / "lib/cloud_compute.json").read_text()?)?.require()?)
}

# Credit that a person has seen, of which no API tells anything.
pure seen(dollars: Int, expires: Int) -> cloud_budget.Credit {
  cloud_budget.Credit(provider: "azure", plan: null, who: "a person", recorded: noon(), nanos: dollars * DOLLAR, expires:, source: "the portal")
}

# A lease at Azure for one hour from another time on.
pure later(name: Str, dollars: Int, since: Int) -> cloud_budget.Lease {
  {...lease(name, dollars, 1, provider: "azure"), since: since, until: since + HOUR}
}

test credit_recorded_by_hand_is_one_amount_until_it_expires {
  let limits = of_this_repository()?
  let expires = cloud_budget.start_of("2027-01") + 24 * DAY
  let january = cloud_budget.start_of("2027-01") + 2 * DAY
  # A hundred dollars are used up in December, and leave eighty of the 180 that may be used, although nothing is planned in January yet.
  let used = {...lease("used", 10, 10, provider: "azure"), released: noon() + 10 * HOUR}
  let before = ledger([seen(200, expires)], leases: [used])
  assert refusal(limits, before, later("next", 80, january), now: january) == ""
  let says = refusal(limits, before, later("next", 81, january), now: january)
  assert "$200.00 of credit were recorded, $20.00 of it stay in reserve, and up to $181.00" in says and "may be planned" not in says
}

test no_lease_ends_after_credit_that_was_recorded_by_hand {
  let limits = of_this_repository()?
  let wanted = lease("one", 1, 2, provider: "azure")
  let end = wanted.until
  assert refusal(limits, ledger([seen(200, end)]), wanted) == ""
  assert "expires before this ends" in refusal(limits, ledger([seen(200, end - 1)]), wanted)
  # Nor may one that runs be given more time than that.
  let running = ledger([seen(200, end)], leases: [wanted])
  assert "expires before this ends" in refusal(limits, running, {...wanted, until: end + 1})
  # Without a day on which it expires it does not count, and without any record nothing does.
  for credits in [[], [seen(200, 0)]] { assert "nobody has recorded how much credit is left" in refusal(limits, ledger(credits), wanted) }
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
  let found = of_this_repository()?
  assert [one.provider for one in found.policies] == [cloud_budget.GOOGLE, "aws", "azure"] and [one.by_hand for one in found.policies] == [true, false, true]
  assert [one.month / DOLLAR for one in found.policies] == [10, 100, 200] and [one.planned / (DOLLAR / 10) for one in found.policies] == [85, 900, 1800]
  for one in found.policies[1..] { assert one.pocket == 0 and one.reserve == 10 }
  assert found.month == 310 * DOLLAR and found.planned == 278 * DOLLAR + DOLLAR / 2
}

test missing_and_corrupt_ledger_cannot_be_replaced_by_credit { |ctx|
  let directory = ctx.temp_root / "budget"
  let told = compute.Credit(provider: "aws", plan: "free", nanos: 100, expires: null, read: 9)
  assert cloud_budget.load(directory) is Err(_)
  assert cloud_budget.confirm_credit(directory, told) is Err(_)
  assert !(directory / "ledger.json").exists()?
  cloud_budget.initialize(directory)?
  cloud_budget.confirm_credit(directory, told)?
  assert cloud_budget.load(directory)?.credits.len() == 1
  assert cloud_budget.initialize(directory) is Err(_)
  (directory / "ledger.json").write("not json")?
  assert cloud_budget.load(directory) is Err(_)
  assert cloud_budget.confirm_credit(directory, told) is Err(_)
  assert cloud_budget.initialize(directory) is Err(_)
}

test restore_preserves_commitments_and_will_not_overwrite { |ctx|
  let directory = ctx.temp_root / "budget"
  let backup = ctx.temp_root / "backup.json"
  let original = ledger([told("free", 100)], [lease("one", 10, 1)])
  backup.write(json.encode(original)?)?
  cloud_budget.restore(directory, backup)?
  assert cloud_budget.load(directory)? == original
  assert cloud_budget.restore(directory, backup) is Err(_)
  (directory / "ledger.json").remove()?
  backup.write("broken")?
  assert cloud_budget.restore(directory, backup) is Err(_)
  assert cloud_budget.load(directory) is Err(_)
}

test invalid_amounts_and_duplicate_commitments_are_refused { |ctx|
  let directory = ctx.temp_root
  let held = lease("one", 10, 1)
  let valid = ledger([told("free", 100)], [held])
  for damaged in [
    {...valid, leases: [{...held, most: -1}]},
    {...valid, leases: [held, held]},
    {...valid, credits: [{...told("free", 100), nanos: -1}]},
    {...valid, credits: [told("free", 100), told("free", 100)]},
    {...valid, reported: [cloud_budget.Reported(provider: "aws", month: "2026-12", read: 1, through: 1, gross: 1, free: 0, credits: 0, charged: -1)]},
  ] {
    (directory / "ledger.json").write(json.encode(damaged)?)?
    assert cloud_budget.load(directory) is Err(_)
    assert cloud_budget.confirm_credit(directory, compute.Credit(provider: "aws", plan: "free", nanos: 100, expires: null, read: 9)) is Err(_)
  }
}

test dangling_ledger_link_is_not_replaced { |ctx|
  let directory = ctx.temp_root / "budget"
  directory.mkdir()?
  let link = directory / "ledger.json"
  fs.symlink(p"absent", link)?
  assert cloud_budget.load(directory) is Err(_)
  assert cloud_budget.initialize(directory) is Err(_)
  assert fs.stat(link)?.kind == "symlink"
}

test encrypted_copy_is_opened_for_review_without_overwriting { |ctx|
  let root = ctx.temp_root
  let directory = root / "budget"
  let program = cloud_backup.rage(fs.cwd()? / "bootstrap/rage.lock")?
  let key = root / "key"
  let public_key = cloud_backup.new_key(program, key)?
  let copy = root / "ledger.age"
  let review = root / "review.json"
  cloud_budget.initialize(directory)?
  let held = ledger([told("free", 100)], [lease("one", 10, 1)])
  cloud_budget.saved(directory, held)?
  cloud_budget.backup(directory, copy, public_key, program)?
  assert "one" not in copy.read_text()?
  assert cloud_budget.backup(directory, copy, public_key, program) is Err(_)
  cloud_budget.open_backup(copy, review, key, program)?
  assert fs.stat(review)?.mode % 512 == 384
  assert cloud_budget.open_backup(copy, review, key, program) is Err(_)
  (directory / "ledger.json").remove()?
  cloud_budget.restore(directory, review)?
  assert cloud_budget.load(directory)? == held
}
