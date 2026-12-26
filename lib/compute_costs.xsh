##! What machines at every provider cost: so far, now and until the month ends, and for whom.
##!
##! All of it comes from the ledger of lib/cloud_budget.xsh, and no provider is asked. Amounts are whole billionths of a dollar.

use cloud_budget
use cloud_prices

## What one machine, or one campaign, costs: so far in the month, for an hour now, and until it was planned to end or the month does. `name` is empty
## for what belongs to no campaign.
export type Share = {name: Str, spent: Int, hourly: Int, forecast: Int}

## One provider. `spent` is before any credit is taken off, `hourly` what everything costs for an hour now, `costs` the budget with the credit and what
## the provider has reported, and `prices_read` when the oldest price of a leased machine was read, or null if there is none.
export type Provider = {provider: Str, spent: Int, hourly: Int, forecast: Int, prices_read: Int?, machines: List[Share], costs: cloud_budget.Costs}

## Every provider in a month, and all of them together.
export type Report = {schema: Int, month: Str, now: Int, spent: Int, hourly: Int, forecast: Int, committed: Int, planned: Int, budget: Int, providers: List[Provider], campaigns: List[Share]}

pure sum(shares: List[Share], name: Str) -> Share {
  var spent = 0
  var hourly = 0
  var forecast = 0
  for one in shares {
    spent += one.spent
    hourly += one.hourly
    forecast += one.forecast
  }
  Share(name:, spent:, hourly:, forecast:)
}

pure share(lease: cloud_budget.Lease, name: Str, month: Str, now: Int) -> Share {
  let from = cloud_budget.start_of(month)
  let to = cloud_budget.start_of(cloud_budget.month_after(month))
  Share(
    name:, spent: cloud_budget.forecast({...lease, ends: false, until: now}, from, if now < to { now } else { to }, now), hourly: if lease.released == null { lease.list } else { 0 },
    forecast: cloud_budget.forecast(lease, from, to, now),
  )
}

pure provider_costs(policy: cloud_budget.Policy, ledger: cloud_budget.Ledger, month: Str, now: Int) -> Provider {
  let costs = cloud_budget.costs(policy, ledger, month, now)
  let from = cloud_budget.start_of(month)
  let to = cloud_budget.start_of(cloud_budget.month_after(month))
  let machines = [share(lease, lease.name, month, now) for lease in costs.leases]
  let all = sum(machines, "")
  var read = null
  for lease in costs.leases {
    let worker = lease.worker
    if worker != null and lease.released == null and worker.offer.read < (read ?? now + 1) { read = worker.offer.read }
  }
  Provider(
    provider: policy.provider, spent: all.spent + cloud_budget.cost(policy.rate, from, now, from, to), hourly: all.hourly + policy.rate, forecast: costs.estimate, prices_read: read,
    machines:, costs:,
  )
}

## All of it for a month such as 2026-12.
export pure report(rules: cloud_budget.Rules, ledger: cloud_budget.Ledger, month: Str, now: Int) -> Report {
  let providers = [provider_costs(policy, ledger, month, now) for policy in rules.policies]
  var parts: Map[List[Share]] = {}
  for found in providers {
    for lease in found.costs.leases { parts[lease.campaign] = (parts.get(lease.campaign) ?? []) + [share(lease, lease.campaign, month, now)] }
  }
  let all = sum([Share(name: "", spent: found.spent, hourly: found.hourly, forecast: found.forecast) for found in providers], "")
  Report(
    schema: 1, month:, now:, spent: all.spent, hourly: all.hourly, forecast: all.forecast, committed: cloud_budget.committed_by_all(rules, ledger, month, now), planned: rules.planned, budget: rules.month,
    providers:, campaigns: [sum(shares, name) for {key: name, value: shares} in parts],
  )
}

pure amounts(part: Share, all: Int) -> Str {
  let percent = if all == 0 { "" } else { f", {part.spent * 100 / all}%" }
  f"{cloud_prices.dollars(part.spent)} so far{percent}, {cloud_prices.dollars(part.hourly)} an hour now, {cloud_prices.dollars(part.forecast)} by the end of the month"
}

pure provider_lines(found: Provider, now: Int) -> List[Str] {
  let costs = found.costs
  let reported = costs.reported
  let read = found.prices_read
  ["", f"{found.provider}: {amounts(Share(name: "", spent: found.spent, hourly: found.hourly, forecast: found.forecast), 0)}", f"committed: at most {cloud_prices.dollars(costs.committed)} of the {cloud_prices.dollars(costs.planned)} that may be planned, in a budget of {cloud_prices.dollars(costs.budget)}", cloud_budget.credited(costs.credit, now), if reported == null { "reported:  nothing" } else { f"reported:  {cloud_prices.dollars(reported.gross)} before {cloud_prices.dollars(reported.free + reported.credits)} of credits; read {cloud_budget.age(reported.read, now)}, with usage until {cloud_budget.age(reported.through, now)}" }, @if read == null { [] } else { [f"prices:    the oldest was read {cloud_budget.age(read, now)}"] }, @[f"  {machine.name}: {amounts(machine, found.spent)}" for machine in found.machines], @[f"nothing may be made now: {doubt}" for doubt in costs.doubts]]
}

## The report as text.
export pure render(found: Report) -> Str {
  var lines = [
    f"{found.month}, in UTC, before credits: {amounts(Share(name: "", spent: found.spent, hourly: found.hourly, forecast: found.forecast), 0)}",
    f"committed: at most {cloud_prices.dollars(found.committed)} of the {cloud_prices.dollars(found.planned)} that may be planned at all providers together, in a budget of {cloud_prices.dollars(found.budget)}",
  ]
  for campaign in found.campaigns { lines += [f"  {if campaign.name == "" { "no campaign" } else { f"campaign {campaign.name}" }}: {amounts(campaign, found.spent)}"] }
  for provider in found.providers { lines += provider_lines(provider, found.now) }
  lines.join("\n")
}
