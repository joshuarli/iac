use cloud_budget
use compute_costs
use compute_hosts
use compute_lease
use fake_provider

const NOW = 1766750400
const HOUR = 3600
const DOLLAR = 1000000000

pure lease(name: Str, campaign: Str, since: Int, released: Int?, life: cloud_budget.Life = cloud_budget.Joined) -> cloud_budget.Lease {
  let ends = NOW + 2 * HOUR
  let worker = cloud_budget.Worker(
    life:, offer: fake_provider.offer("m", 16, 1000, NOW - 7200), asked: since, unsure: false, machine: "i-1", ends:, limit: 100 * DOLLAR, idle: null, drain: null,
    door: if life == .Joined { cloud_budget.Door(node: "n", address: "100.64.0.9", host_key: fake_provider.HOST_KEY) } else { null }, why: "",
  )
  cloud_budget.Lease(provider: "aws", campaign:, worker:, directory: "", project: "", kind: "worker", location: "r", name:, machine: "m", architecture: "x86_64", list: DOLLAR, most: 3 * DOLLAR, since:, until: ends, ends: true, released:)
}

pure ledger() -> cloud_budget.Ledger {
  let disk = {...lease("vol", "", NOW - 10 * HOUR, null), worker: null, kind: "volume", list: DOLLAR / 10, ends: false}
  cloud_budget.Ledger(
    leases: [lease("w-000001", "manganese", NOW - HOUR, null), lease("w-000002", "manganese", NOW - 5 * HOUR, NOW - 2 * HOUR), lease("w-000003", "other", NOW, null, life: cloud_budget.Running), disk],
    credits: [cloud_budget.Credit(provider: "aws", plan: "free", who: "aws", recorded: NOW - 3 * HOUR, nanos: 90 * DOLLAR, expires: NOW + 100 * 86400, source: "its API")],
    reported: [cloud_budget.Reported(provider: "aws", month: "2025-12", read: NOW - 4 * HOUR, through: NOW - 30 * HOUR, gross: 7 * DOLLAR, free: 0, credits: 7 * DOLLAR, charged: 7 * DOLLAR)],
  )
}

test costs_are_added_up_for_each_machine_and_campaign { |ctx|
  fake_provider.put(ctx.temp_root, fake_provider.working(NOW, []))
  let rules = env ({[fake_provider.VARIABLE]: ctx.temp_root.display()}) { fake_provider.setup()?.at.rules }?
  let found = compute_costs.report(rules, ledger(), "2025-12", NOW)
  # One hour, three hours, none, and ten of the disk.
  assert found.spent == 5 * DOLLAR and found.hourly == 2 * DOLLAR + DOLLAR / 10
  # What runs goes on until it ends, and the disk until the month does.
  assert [share.forecast / DOLLAR for share in found.providers[0].machines[..3]] == [3, 3, 2] and found.providers[0].machines[3].spent == DOLLAR and found.forecast > 9 * DOLLAR
  assert [share.spent for share in found.campaigns if share.name == "manganese"] == [4 * DOLLAR] and [share.forecast for share in found.campaigns if share.name == "manganese"] == [6 * DOLLAR]
  let text = compute_costs.render(found)
  for part in ["campaign manganese: $4.00 so far, 80%", "no campaign: $1.00 so far, 20%", "confirmed by aws 3 hours ago, on the plan free", "read 4 hours ago, with usage until 30 hours ago", "the oldest was read 2 hours ago"] { assert part in text, f"{part}: {text}" }
}

test only_what_can_be_used_is_listed_for_other_programs {
  let all = compute_hosts.hosts_of(ledger())
  assert [host.name for host in all] == ["w-000001", "w-000003"] and [host.name for host in compute_hosts.usable(ledger()).hosts] == ["w-000001"]
  assert compute_hosts.known_hosts(ledger()) == f"w-000001 {fake_provider.HOST_KEY}\n"
  assert "w-000003" not in compute_hosts.ssh_config(ledger(), p"/hosts", p"/identity") and "ends in 120 minutes" in compute_hosts.render(all, NOW)
  assert compute_lease.find(ledger(), "w-000002") is Err(_)
}
