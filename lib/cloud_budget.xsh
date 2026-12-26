##! Keep what Google Cloud and leased machines can cost in a month within a budget.
##!
##! Three amounts are kept apart. The estimate is what is declared at the prices that were read. What is committed is the most that everything
##! can still cost, until it is known to be gone. What is reported is what a provider says it has charged. A ledger on this machine
##! holds a lease for each thing that costs money. It is written before the request that makes the thing, and
##! ends only when the provider says that the thing does not exist. Amounts are whole billionths of a dollar, and times are seconds since 1970.

use cloud
use cloud_prices
use compute
use files
use stamp

## The provider whose resources lib/cloud.xsh changes.
export const GOOGLE = "google"

## Where a leased machine is in its life. It is gone when its lease is released.
export enum Life: Str { Reserved = "reserved", Asked = "asked", Running = "running", Joined = "joined", Draining = "draining", Ending = "ending" }
## How a machine is reached over the tailnet: its node there, that node's address, and the key that its SSH server showed at that address.
export type Door = {node: Str, address: Str, host_key: Str}
## A leased machine. `offer` is what was asked for last, and before that the dearest that may be. `asked` is when, or zero, and `unsure` that an answer
## to it was lost. `machine` is what the provider calls it, `ends` when it is to end, `limit` the most that its lease may cost, `idle` after how many
## seconds without work it ends, `drain` how long it may finish its work, and `why` why it ends.
export type Worker = {life: Life, offer: compute.Offer, asked: Int, unsure: Bool, machine: Str, ends: Int, limit: Int, idle: Int?, drain: Int?, door: Door?, why: Str}

## Something that costs money, or can. `campaign` is who it is for, if anybody said so, and `worker` is there for a leased machine. `directory` is where the engine keeps its state of it, and empty for an archive in Cloud Storage. `list` is what it
## costs for an hour at the price that was read, and `most` what it can cost. `machine` is an instance's type and `architecture` that of its processor. It was planned until `until`; if `ends`, Google ends it by then.
## `released` is when it was known to be gone.
export type Lease = {provider: Str, campaign: Str, worker: Worker?, directory: Str, project: Str, kind: Str, location: Str, name: Str, machine: Str, architecture: Str, list: Int, most: Int, since: Int, until: Int, ends: Bool, released: Int?}
## The credit that a provider has confirmed, together with the kind of account, or that somebody has seen, for example in Google's console, because no API
## of Google's tells it. Then `plan` is null. `expires` is zero if the provider does not say when.
export type Credit = {provider: Str, plan: Str?, who: Str, recorded: Int, nanos: Int, expires: Int, source: Str}
## What a provider has reported for a month, when it was read, and up to when it had usage then. `charged` is the most that it has ever reported after the
## free allowance and before other credits.
export type Reported = {provider: Str, month: Str, read: Int, through: Int, gross: Int, free: Int, credits: Int, charged: Int}
## Everything that is kept.
export type Ledger = {leases: List[Lease], credits: List[Credit], reported: List[Reported]}

## How many days old something may be.
export type Days = {price: Int, spot: Int, credit: Int}
type Limits = {month: Str, planned: Str}
type Both = {month: Int, planned: Int}
type Other = {month: Str, planned: Str, out_of_pocket: Str, by_hand: Bool, reserve: Int, late: Int, days: Days}
type Written = {month: Str, planned: Str, fixed: List[Str], export: Str, free: Map[Int], days: Days, all: Limits, providers: Map[Other]}
## Something about to cost money. `lasts` is after how many seconds Google ends it, and zero if it does not. `problems` are why its cost is not known well enough.
export type Item = {kind: Str, location: Str, name: Str, machine: Str, list: Int, most: Int, lasts: Int, why: cloud.Billing, problems: List[Str]}
type Place = {project: Str, item: Item}
## The rules for a provider: how much a month may cost and how much of it may be planned, and what exists all the time, with what that costs for an hour.
## `reserve` is the part of the credit in percent that is never planned, `pocket` how much may be paid on top of the credit, and `late` after how many
## seconds the provider takes what was used off the credit. `by_hand` is whether only a person can say how much credit there is, because no API does.
export type Policy = {provider: Str, by_hand: Bool, reserve: Int, pocket: Int, late: Int, month: Int, planned: Int, export: Str, days: Days, fixed: List[Place], rate: Int}
## The rules for each provider, and how much all of them together may cost in a month, and be planned.
export type Rules = {month: Int, planned: Int, policies: List[Policy]}

const DAY = 86400
const HOUR = 3600
# Google's deletion begins up to 30 seconds late, and the time counts only from when the instance runs.
const SLACK = HOUR
# How long a request can be on its way, as in lib/cloud.xsh.
const ARRIVED = 1200
# Cloud Storage deletes an archive some time after a day.
const STORED_HOURS = 48
const ARCHIVE = "archive"
const TABLE = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9][.][A-Za-z0-9_]{1,200}[.]gcp_billing_export_v1_[0-9A-Fa-f_]{1,60}$"
const MONTH = rx"^20[0-9]{2}-(0[1-9]|1[0-2])$"

pure refused(message: Str) -> cloud.CloudError {
  cloud.CloudError.Refused(message)
}

pure number(text: Str) -> Int {
  text.parse_int() ?? 0
}

# The days from 1970 to a day such as 2026-12-26: https://howardhinnant.github.io/date_algorithms.html
pure day_number(date: Str) -> Int {
  let parts = [number(part) for part in date.split("-")]
  let year = if parts[1] <= 2 { parts[0] - 1 } else { parts[0] }
  let of_era = year % 400
  year / 400 * 146097 + of_era * 365 + of_era / 4 - of_era / 100 + (153 * ((parts[1] + 9) % 12) + 2) / 5 + parts[2] - 1 - 719468
}

## Whether a text is a month such as 2026-12.
export pure is_month(text: Str) -> Bool {
  MONTH.matches(text)
}

## When a month begins.
export pure start_of(month: Str) -> Int {
  day_number(f"{month}-01") * DAY
}

## The month after another.
export pure month_after(month: Str) -> Str {
  month_of(start_of(month) + 32 * DAY)
}

pure two_digits(value: Int) -> Str {
  if value < 10 { f"0{value}" } else { f"{value}" }
}

# The day that a time is in, such as 2026-12-26.
pure day_of(seconds: Int) -> Str {
  let days = seconds / DAY + 719468
  let of_era = days % 146097
  let year = (of_era - of_era / 1460 + of_era / 36524 - of_era / 146096) / 365
  let of_year = of_era - (365 * year + year / 4 - year / 100)
  let shifted = (5 * of_year + 2) / 153
  let month = if shifted < 10 { shifted + 3 } else { shifted - 9 }
  let full = days / 146097 * 400 + year + (if month <= 2 { 1 } else { 0 })
  f"{full}-{two_digits(month)}-{two_digits(of_year - (153 * shifted + 2) / 5 + 1)}"
}

## The month that a time is in.
export pure month_of(seconds: Int) -> Str {
  day_of(seconds).byte_slice(0, length: 7)
}

pure larger(one: Int, other: Int) -> Int {
  if one > other { one } else { other }
}

pure smaller(one: Int, other: Int) -> Int {
  if one < other { one } else { other }
}

## What something costs from `begins` to `ends`, as far as that is between two times, rounded up.
export pure cost(rate: Int, begins: Int, ends: Int, from: Int, to: Int) -> Int {
  let seconds = smaller(ends, to) - larger(begins, from)
  if seconds <= 0 { 0 } else { (rate * seconds + HOUR - 1) / HOUR }
}

# The most that a lease costs between two times. One that Google has not ended in time, and anything that Google does not end, is
# taken to go on. How much a Spot instance has cost once it is gone is not known exactly; the price that was read is the best that is known.
pure at_most(lease: Lease, from: Int, to: Int, now: Int) -> Int {
  let released = lease.released
  if released != null { return cost(lease.list, lease.since, released, from, to) }
  cost(lease.most, lease.since, if lease.ends and now <= lease.until { lease.until } else { to }, from, to)
}

pure between(policy: Policy, ledger: Ledger, from: Int, to: Int, now: Int) -> Int {
  var nanos = cost(policy.rate, from, to, from, to)
  for lease in leases_of(policy, ledger) { nanos += at_most(lease, from, to, now) }
  nanos
}

# The leases of a provider.
pure leases_of(policy: Policy, ledger: Ledger) -> List[Lease] {
  [lease for lease in ledger.leases if lease.provider == policy.provider]
}

# What a provider has reported for a month.
pure reported_for(ledger: Ledger, provider: Str, month: Str) -> Reported? {
  for item in ledger.reported { return item when item.provider == provider and item.month == month }
  null
}

## The most that a month can cost by what is known now. Up to where Google has reported, the larger of the report and the ledger counts, so that nothing
## counts twice, and a report never leaves more than there was.
export pure committed(policy: Policy, ledger: Ledger, month: Str, now: Int) -> Int {
  let from = start_of(month)
  let to = start_of(month_after(month))
  let report = reported_for(ledger, policy.provider, month)
  if report == null { return between(policy, ledger, from, to, now) }
  let cut = smaller(larger(report.through, from), to)
  larger(report.charged, between(policy, ledger, from, cut, now)) + between(policy, ledger, cut, to, now)
}

## What a lease costs between two times at the price that was read, if it ends when it was planned to.
export pure forecast(lease: Lease, from: Int, to: Int, now: Int) -> Int {
  cost(lease.list, lease.since, lease.released ?? (if lease.ends { lease.until } else { larger(lease.until, now) }), from, to)
}

## What a month costs at the prices that were read, if everything ends when it was planned to.
export pure estimated(policy: Policy, ledger: Ledger, month: Str, now: Int) -> Int {
  let from = start_of(month)
  let to = start_of(month_after(month))
  var nanos = cost(policy.rate, from, to, from, to)
  for lease in leases_of(policy, ledger) { nanos += forecast(lease, from, to, now) }
  nanos
}

# The architecture of the machine types that have a price here, or an empty text.
pure architecture_of(machine: Str) -> Str {
  match machine.split("-")[0] {
    "n4a" => "aarch64"
    "e2" => "x86_64"
    else => ""
  }
}

# How something is called in a message.
pure called(kind: Str, name: Str) -> Str {
  f"{kind} {name}"
}

pure days_since(then: Int, now: Int) -> Int {
  (now - then) / DAY
}

## How long ago something was.
export pure age(then: Int, now: Int) -> Str {
  let seconds = now - then
  if seconds < 0 { return "in the future" }
  let {amount, unit} = if seconds >= 2 * DAY { {amount: seconds / DAY, unit: "days"} } else if seconds >= 2 * HOUR { {amount: seconds / HOUR, unit: "hours"} } else { {amount: seconds / 60, unit: "minutes"} }
  f"{amount} {unit} ago"
}

# Why prices are too old to rely on.
pure too_old(days: Days, lines: List[cloud_prices.Line], now: Int) -> List[Str] {
  [
    f"the price of {line.what} was read on {line.read}, {days_since(day_number(line.read) * DAY, now)} days ago, and may be at most {if line.spot { days.spot } else { days.price }} days old; read it again, and see lib/cloud_prices.xsh"
    for line in lines
    if days_since(day_number(line.read) * DAY, now) > (if line.spot { days.spot } else { days.price })
  ]
}

pure summed(lines: List[cloud_prices.Line], most: Bool) -> Int {
  var nanos = 0
  for line in lines { nanos += if most { line.most } else { line.nanos } }
  nanos
}

# After how many seconds Google deletes an instance by itself, or zero.
pure lasting(item: cloud.Resource) -> Int {
  let rules = cloud.object(item.fields.get("scheduling") ?? null)
  let seconds = number(cloud.text(cloud.object(rules.get("maxRunDuration") ?? null).get("seconds") ?? null))
  if item.kind == cloud.Instance and seconds > 0 and rules.get("instanceTerminationAction") == Ok("DELETE") and rules.get("automaticRestart") == Ok(false) { seconds + SLACK } else { 0 }
}

## What a resource costs that is about to cost money.
export pure itemized(schema: Map[Any], days: Days, project: Str, due: cloud.Billable, now: Int, prices: List[cloud_prices.Price] = cloud_prices.PRICES) -> Item {
  let item = due.resource
  let found = cloud_prices.estimate(schema, cloud.Declaration(project:, resources: [item], upload: null), prices:)
  Item(
    kind: f"{item.kind}", location: item.location, name: item.name, machine: if item.kind == cloud.Instance { cloud.text(item.fields.get("machineType") ?? null).split("/")[-1] } else { "" }, list: summed(found.lines, false), most: summed(found.lines, true), lasts: lasting(item), why: due.why,
    problems: found.unknown + [f"{called(f"{item.kind}", item.name)}: {problem}" for problem in too_old(days, found.lines, now)],
  )
}

# The last that a provider has said about its account.
pure confirmed(ledger: Ledger, provider: Str) -> Credit? {
  let told = [credit for credit in ledger.credits if credit.provider == provider and credit.plan != null]
  if told.is_empty() { null } else { told[-1] }
}

# An account on the free plan is closed when its credit is used up, so only what the provider itself says counts there.
pure is_free(told: Credit?) -> Bool {
  told != null and (told.plan ?? "").lower() == "free"
}

# The credit that counts: the last one that says when it expires, whoever recorded it, or on a free plan the one that the provider has confirmed.
pure credit_of(ledger: Ledger, provider: Str) -> Credit? {
  let told = confirmed(ledger, provider)
  return told when is_free(told)
  let known = [credit for credit in ledger.credits if credit.provider == provider and credit.expires > 0]
  if known.is_empty() { null } else { known[-1] }
}

pure is_old(policy: Policy, recorded: Int, now: Int) -> Bool {
  now - recorded > policy.days.credit * DAY or now < recorded
}

# Why it is not known well enough what kind of account pays. Who does not tell the credit is not asked for that.
pure unknown_plan(policy: Policy, ledger: Ledger, now: Int) -> List[Str] {
  return [] when policy.by_hand
  let told = confirmed(ledger, policy.provider)
  if told == null { return [f"{policy.provider} has not said what plan and credit its account has; ask with: boxes credits"] }
  let plan = told.plan ?? ""
  if is_old(policy, told.recorded, now) { return [f"{policy.provider} said {age(told.recorded, now)} what plan its account has, and that may be at most {policy.days.credit} days old; ask with: boxes credits"] }
  if plan.lower() not in ["free", "paid"] { [f"{policy.provider} names a plan that is not known here: {plan}"] } else { [] }
}

# What is wrong with the record of the credit.
pure doubts(policy: Policy, ledger: Ledger, final: Int, now: Int) -> List[Str] {
  let again = if policy.provider == GOOGLE { "look at the credit in Google's console, and record it: cloud.xsh budget credit WHO DOLLARS EXPIRES SOURCE" } else if policy.by_hand { "record what the provider's console says is left: boxes credits record" } else { "ask with: boxes credits, or record it with: boxes credits record" }
  let unclear = unknown_plan(policy, ledger, now)
  let last = credit_of(ledger, policy.provider)
  if last == null { return [@unclear, f"nobody has recorded how much credit is left; {again}"] }
  let kept = (last.nanos * policy.reserve + 99) / 100
  let pocket = if is_free(confirmed(ledger, policy.provider)) { 0 } else { policy.pocket }
  let need = between(policy, ledger, last.recorded - policy.late, larger(final, last.recorded), now)
  [
    @unclear,
    @if is_old(policy, last.recorded, now) { [f"the credit was recorded {age(last.recorded, now)}, and that may be at most {policy.days.credit} days old; {again}"] } else { [] },
    @if last.expires < final { [f"the credit that was recorded expires before this ends; {again}"] } else { [] },
    @if last.nanos - kept + pocket < need { [f"{cloud_prices.dollars(last.nanos)} of credit were recorded{if kept == 0 { "" } else { f", {cloud_prices.dollars(kept)} of it stay in reserve" }}, and up to {cloud_prices.dollars(need)} can be needed from then on"] } else { [] },
  ]
}

# In which months a provider could cost more than may be planned, up to the one that `final` is in.
pure over(policy: Policy, before: Ledger, after: Ledger, final: Int, now: Int) -> List[Str] {
  var problems = []
  var month = month_of(now)
  while start_of(month) <= final {
    let sum = committed(policy, after, month, now)
    if sum > policy.planned {
      problems += [f"{month} could then cost {cloud_prices.dollars(sum)}, and at most {cloud_prices.dollars(policy.planned)} of the budget of {cloud_prices.dollars(policy.month)} may be planned; {cloud_prices.dollars(committed(policy, before, month, now))} of that are committed already"]
    }
    month = month_after(month)
  }
  problems
}

# When the last thing that is still open was to be gone.
pure last_end(leases: List[Lease], now: Int) -> Int {
  var final = now
  for lease in leases { if lease.released == null { final = larger(final, lease.until) } }
  final
}

# In which months all providers together could cost more than may be planned.
pure over_all(rules: Rules, ledger: Ledger, now: Int) -> List[Str] {
  let known = [policy.provider for policy in rules.policies]
  var problems = [f"inventory/cloud/budget.toml has no rules for {lease.provider}, which has {called(lease.kind, lease.name)}" for lease in ledger.leases if lease.released == null and lease.provider not in known]
  let final = last_end(ledger.leases, now)
  var month = month_of(now)
  while start_of(month) <= final {
    let sum = committed_by_all(rules, ledger, month, now)
    if sum > rules.planned { problems += [f"all providers together could then cost {cloud_prices.dollars(sum)} in {month}, and at most {cloud_prices.dollars(rules.planned)} of the budget of {cloud_prices.dollars(rules.month)} may be planned"] }
    month = month_after(month)
  }
  problems
}

## The most that a month can cost at all providers together.
export pure committed_by_all(rules: Rules, ledger: Ledger, month: Str, now: Int) -> Int {
  var nanos = 0
  for policy in rules.policies { nanos += committed(policy, ledger, month, now) }
  nanos
}

pure allowed(problems: List[Str], after: Ledger) -> Result[Ledger, cloud.CloudError] {
  if problems.is_empty() { Ok(after) } else { Err(refused(f"the budget does not allow this:\n{problems.join("\n")}")) }
}

## The ledger with the lease of a machine, in place of an earlier one of the same name, or why it may not cost that.
export pure leased(rules: Rules, ledger: Ledger, lease: Lease, now: Int) -> Result[Ledger, cloud.CloudError] {
  let mine = [policy for policy in rules.policies if policy.provider == lease.provider]
  if mine.is_empty() { return Err(refused(f"inventory/cloud/budget.toml has no rules for {lease.provider}")) }
  let after = {...ledger, leases: [@[other for other in ledger.leases if other.worker == null or other.name != lease.name], lease]}
  let final = last_end(leases_of(mine[0], after), now)
  allowed([@doubts(mine[0], after, final, now), @over(mine[0], ledger, after, final, now), @over_all(rules, after, now)], after)
}

pure is_same(lease: Lease, directory: Str, project: Str, item: Item) -> Bool {
  lease.released == null and [lease.directory, lease.project, lease.kind, lease.location, lease.name] == [directory, project, item.kind, item.location, item.name]
}

## The ledger with leases for everything in `items`, or why it may not cost money. What is fixed gets no lease, because it is counted
## all the time, and starting it again is never refused.
export pure admitted(policy: Policy, ledger: Ledger, directory: Str, project: Str, items: List[Item], hours: Int?, now: Int) -> Result[Ledger, cloud.CloudError] {
  var leases = ledger.leases
  var final = 0
  var problems: List[Str] = []
  for item in items {
    let label = called(item.kind, item.name)
    let fixed = true in [place.project == project and [place.item.kind, place.item.location, place.item.name] == [item.kind, item.location, item.name] and place.item.list == item.list for place in policy.fixed]
    let mine = [index for index in range(leases.len()) if is_same(leases[index], directory, project, item)]
    if (fixed and item.why != cloud.Adds) or (item.why == cloud.Resumes and !mine.is_empty() and leases[mine[0]].most >= item.most) { continue }
    problems += item.problems
    let lasts = if item.lasts > 0 { item.lasts } else { (hours ?? 0) * HOUR }
    if fixed {
      final = larger(final, now)
      continue
    }
    if lasts == 0 {
      problems += [f"{label} has no end; plan it with DOLLARS and HOURS"]
      continue
    }
    let new = Lease(provider: GOOGLE, campaign: "", worker: null, directory:, project:, kind: item.kind, location: item.location, name: item.name, machine: item.machine, architecture: architecture_of(item.machine), list: item.list, most: item.most, since: now, until: now + lasts, ends: item.lasts > 0, released: null)
    final = larger(final, new.until)
    if mine.is_empty() { leases += [new] } else {
      let old = leases[mine[0]]
      let both = {...new, list: larger(old.list, new.list), most: larger(old.most, new.most), since: smaller(old.since, now), until: larger(old.until, new.until)}
      leases = [if index == mine[0] { both } else { leases[index] } for index in range(leases.len())]
    }
  }
  if final == 0 and problems.is_empty() { return Ok(ledger) }
  let after = {...ledger, leases: leases}
  allowed(problems + doubts(policy, after, final, now) + over(policy, ledger, after, final, now), after)
}

## The ledger after something was found to be gone.
export pure released(ledger: Ledger, gone: Lease, now: Int) -> Ledger {
  {...ledger, leases: [if lease == gone { {...lease, released: larger(now, lease.since)} } else { lease } for lease in ledger.leases]}
}

# How much a month may cost, and how much of that may be planned.
pure limits(month: Str, planned: Str) -> Result[Both, cloud.CloudError] {
  let most = cloud_prices.limit(month, "1")?.nanos
  let part = cloud_prices.limit(planned, "1")?.nanos
  if part > most { return Err(cloud.CloudError.Invalid("more may be planned than the budget is")) }
  Ok(Both(month: most, planned: part))
}

## The rules for Google in a file of a checkout.
export proc policy_of(root: Path, schema: Map[Any]) -> Result[Policy, Error] {
  Ok(rules_of(root, schema)?.policies[0])
}

## The rules in a file of a checkout, with what the declarations that it names cost all the time, after the free allowance. Those for Google come first.
export proc rules_of(root: Path, schema: Map[Any]) -> Result[Rules, Error] {
  let written = toml.decode((root / "inventory/cloud/budget.toml").read_text()?)?.require(Written)?
  let {month, planned} = limits(written.month, written.planned)?
  if written.export != "" and !TABLE.matches(written.export) { return Err(cloud.CloudError.Invalid(f"not the table of a standard billing export: {written.export}")) }
  var fixed: List[Place] = []
  var lines: List[cloud_prices.Line] = []
  for name in written.fixed {
    let wanted = cloud.declared(schema, (root / name).read_text()?)?
    let found = cloud_prices.estimate(schema, wanted)
    if !found.unknown.is_empty() { return Err(refused(f"{name}: {found.unknown.join("; ")}")) }
    lines += found.lines
    # Only what it is and what it costs is compared.
    fixed += [Place(project: wanted.project, item: itemized(schema, written.days, wanted.project, cloud.Billable(resource: item, why: cloud.Adds), 0)) for item in wanted.resources]
  }
  var rate = summed(lines, true)
  for {key: what, value: amount} in written.free {
    var left = amount
    for line in lines {
      if line.what != what { continue }
      let part = smaller(left, line.amount)
      rate -= line.most / line.amount * part
      left -= part
    }
  }
  var policies = [Policy(provider: GOOGLE, by_hand: true, reserve: 0, pocket: 0, late: 0, month:, planned:, export: written.export, days: written.days, fixed:, rate:)]
  for {key: provider, value: other} in written.providers {
    let own = limits(other.month, other.planned)?
    if other.reserve < 0 or other.reserve > 100 or other.late < 0 { return Err(cloud.CloudError.Invalid(f"{provider}: the reserve is a part of the credit in percent, and what is late a number of hours")) }
    policies += [Policy(provider:, by_hand: other.by_hand, reserve: other.reserve, pocket: cloud_prices.limit(other.out_of_pocket, "1")?.nanos, late: other.late * HOUR, ...own, export: "", days: other.days, fixed: [], rate: 0)]
  }
  let all = limits(written.all.month, written.all.planned)?
  Ok(Rules(...all, policies:))
}

## Where the ledger is: one for everything that this user does, whatever state directory a command is given.
export proc place() -> Result[Path, Error] {
  let home = env.get_or("HOME", "")?
  if !home.starts_with("/") { return Err(cloud.CloudError.Invalid("HOME is not set")) }
  Ok(Path(home) / ".local/state/iac/cloud/budget")
}

## The ledger in a directory. Missing state is not an empty account.
export proc load(directory: Path) -> Result[Ledger, Error] {
  let source = directory / "ledger.json"
  match fs.stat(source) {
    Ok(info) => { if info.kind != "file" { return Err(refused(f"{source}: budget ledger is not a regular file")) } }
    Err(is NotFound) => { return Err(refused(f"{source}: budget ledger is missing; restore and reconcile it before spending")) }
    Err(failure) => { return Err(failure) }
  }
  read(source.read_text()?)
}

## Create the ledger only after the operator has established there are no prior commitments.
export proc initialize(directory: Path) -> Result[Unit, Error] {
  let _held = locked(directory)?
  let empty = Ledger(leases: [], credits: [], reported: [])
  write_new(directory / "ledger.json", bytes.from_text(json.encode(empty, pretty: true)? + "\n"))
}

## Restore a reconciled ledger into a vacant ledger directory.
export proc restore(directory: Path, source: Path) -> Result[Unit, Error] {
  let reconciled = read(source.read_text()?)?
  let _held = locked(directory)?
  write_new(directory / "ledger.json", bytes.from_text(json.encode(reconciled, pretty: true)? + "\n"))
}

proc write_new(target: Path, data: Bytes) -> Result[Unit, Error] {
  let temporary = fs.tempdir_in(target.parent())?
  defer { let _ = temporary.close() }
  let staged = temporary.host_path()? / "data"
  staged.write(data, mode: 0o600)?
  fs.fsync(staged)?
  fs.rename_noreplace(staged, target)?
  fs.fsync(target.parent())?
  Ok()
}

## Encrypt a locked ledger snapshot to a new file.
export proc backup(directory: Path, target: Path, public_key: Str, rage: Path) -> Result[Unit, Error] {
  let _held = locked(directory)?
  let ledger = load(directory)?
  let body = json.encode(ledger, pretty: true)? + "\n"
  let sealed = run.bytes --timeout=60s $rage --encrypt --armor -r $public_key < (bytes.from_text(body))
  write_new(target, sealed)
}

## Decrypt a copy to a new private file for reconciliation before restore.
export proc open_backup(source: Path, target: Path, private_key: Path, rage: Path) -> Result[Unit, Error] {
  let sealed = source.read_bytes()?
  let opened = run.bytes --timeout=60s $rage --decrypt -i $private_key < (sealed)
  let _ = read(opened.utf8()?)?
  write_new(target, opened)
}

# A ledger as it was written. What names no provider is from the time when Google was the only one.
pure read(text: Str) -> Result[Ledger, Error] {
  var raw = json.decode(text)?.require(Map[Any])?
  for name in ["leases", "credits", "reported"] {
    var items: List[Map[Any]] = []
    for item in raw.get(name)?.require(List[Map[Any]])? { items += [if "provider" in item { item } else { item.set("provider", GOOGLE).set("campaign", "") }] }
    raw[name] = items
  }
  let ledger = raw.require(Ledger)?
  for lease in ledger.leases {
    if lease.provider == "" or lease.name == "" or lease.kind == "" or lease.list < 0 or lease.most < 0 or lease.since < 0 or lease.until < lease.since or (lease.released ?? lease.since) < lease.since {
      return Err(refused("the budget ledger has an invalid lease"))
    }
    let worker = lease.worker
    if worker != null and (worker.limit < 0 or worker.asked < 0 or worker.ends < lease.since or worker.offer.machine_hourly < 0 or worker.offer.most_hourly < 0 or worker.offer.other_hourly < 0) { return Err(refused("the budget ledger has an invalid worker")) }
    let matching = [other for other in ledger.leases if other.released == null and other.provider == lease.provider and other.directory == lease.directory and other.project == lease.project and other.kind == lease.kind and other.location == lease.location and other.name == lease.name]
    if lease.released == null and matching.len() != 1 { return Err(refused("the budget ledger has duplicate open leases")) }
    if worker != null and lease.released == null and [other for other in ledger.leases if other.worker != null and other.released == null and other.name == lease.name].len() != 1 { return Err(refused("the budget ledger has duplicate workers")) }
  }
  for credit in ledger.credits {
    if credit.provider == "" or credit.nanos < 0 or credit.recorded < 0 or credit.expires < 0 { return Err(refused("the budget ledger has invalid credit")) }
    if credit.plan != null and [other for other in ledger.credits if other.provider == credit.provider and other.plan != null].len() != 1 { return Err(refused("the budget ledger has duplicate provider credit")) }
  }
  for report in ledger.reported {
    if report.provider == "" or !is_month(report.month) or report.read < 0 or report.through < 0 or report.gross < 0 or report.free < 0 or report.credits < 0 or report.charged < 0 { return Err(refused("the budget ledger has an invalid report")) }
    if [other for other in ledger.reported if other.provider == report.provider and other.month == report.month].len() != 1 { return Err(refused("the budget ledger has duplicate reports")) }
  }
  Ok(ledger)
}

## Write the ledger down. Only who holds its lock may do that.
export proc saved(directory: Path, ledger: Ledger) -> Result[Unit, Error] {
  let _ = files.write_atomic(directory, "ledger.json", json.encode(ledger, pretty: true)? + "\n")?
  Ok()
}

## The lock of the ledger. Whoever changes the ledger waits for others who do: that takes a moment, and nobody asks a provider anything meanwhile.
export proc locked(directory: Path) -> Result[FsLock, Error] {
  files.private_directory(directory)?
  fs.lock(directory / "lock")
}

## Admit something and write it down, for a checkout and a ledger.
export proc reserve(root: Path, ledger: Path, directory: Path, project: Str, due: List[cloud.Billable], hours: Int?, now: Int) -> Result[Unit, Error] {
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let rules = rules_of(root, schema)?
  let items = [itemized(schema, rules.policies[0].days, project, item, now) for item in due]
  hold(rules, ledger, files.resolve(directory)?.display(), project, [item for item in items if item.most > 0 or !item.problems.is_empty()], hours, now)
}

proc hold(rules: Rules, ledger: Path, directory: Str, project: Str, items: List[Item], hours: Int?, now: Int) -> Result[Unit, Error] {
  if items.is_empty() { return Ok() }
  let _held = locked(ledger)?
  let before = load(ledger)?
  let after = admitted(rules.policies[0], before, directory, project, items, hours, now)?
  if after != before { saved(ledger, allowed(over_all(rules, after, now), after)?)? }
  Ok()
}

## What `cloud.World` calls, with the rules of this checkout and the ledger of this user.
export proc admit(directory: Path, project: Str, items: List[cloud.Billable], hours: Int?) [env, fs, process, time, error] -> Result[Unit, Error] {
  reserve(process.script_path()?.resolve()?.parent().parent(), place()?, directory, project, items, hours, stamp.now_seconds())
}

## Admit the archive that a declaration names under `[upload]`.
export proc admit_archive(schema: Map[Any], root: Path, ledger: Path, wanted: cloud.Declaration, now: Int) -> Result[Unit, Error] {
  let rules = rules_of(root, schema)?
  let upload = wanted.upload
  if upload == null { return Ok() }
  let found = cloud_prices.estimate(schema, wanted)
  let lines = [line for line in found.lines if line.name == "upload"]
  if lines.is_empty() { return Err(refused(found.unknown.join("\n"))) }
  let item = Item(kind: ARCHIVE, location: upload.location, name: upload.bucket, machine: "", list: summed(lines, false), most: summed(lines, true), lasts: 0, why: cloud.Adds, problems: too_old(rules.policies[0].days, lines, now))
  hold(rules, ledger, "", wanted.project, [item], STORED_HOURS, now)
}

## Write down that the archive of a declaration is gone, once Cloud Storage has said so.
export proc release_archive(ledger: Path, wanted: cloud.Declaration, now: Int) -> Result[Unit, Error] {
  let upload = wanted.upload
  if upload == null or !(ledger / "ledger.json").exists()? { return Ok() }
  let _held = locked(ledger)?
  var after = load(ledger)?
  for lease in after.leases { if lease.released == null and [lease.kind, lease.project, lease.name] == [ARCHIVE, wanted.project, upload.bucket] { after = released(after, lease, now) } }
  saved(ledger, after)
}

## Record the credit that somebody has seen.
export proc record_credit(ledger: Path, credit: Credit) -> Result[Unit, Error] {
  if credit.nanos <= 0 or credit.expires <= credit.recorded or credit.who.trim() == "" or credit.source.trim() == "" { return Err(cloud.CloudError.Invalid("a credit has somebody who saw it, an amount, a day on which it expires, which is still to come, and a source")) }
  let _held = locked(ledger)?
  let before = load(ledger)?
  saved(ledger, {...before, credits: before.credits + [credit]})
}

## Record what a provider says about its account, in place of what it said before.
export proc confirm_credit(ledger: Path, told: compute.Credit) -> Result[Unit, Error] {
  let _held = locked(ledger)?
  let before = load(ledger)?
  let others = [credit for credit in before.credits if credit.provider != told.provider or credit.plan == null]
  saved(ledger, {...before, credits: others + [Credit(provider: told.provider, plan: told.plan, who: told.provider, recorded: told.read, nanos: told.nanos, expires: told.expires ?? 0, source: "its API")]})
}

## Record what Google has reported for a month.
export proc record_report(ledger: Path, report: Reported) -> Result[Unit, Error] {
  let _held = locked(ledger)?
  let before = load(ledger)?
  saved(ledger, with_report(before, report))
}

## The ledger with a newer report for a month. What was reported once is never taken back.
export pure with_report(ledger: Ledger, report: Reported) -> Ledger {
  let known = reported_for(ledger, report.provider, report.month)
  let both = if known == null { report } else { {...report, charged: larger(known.charged, report.charged), through: larger(known.through, report.through)} }
  {...ledger, reported: [item for item in ledger.reported if item.provider != report.provider or item.month != report.month] + [both]}
}

## Ask Google whether the thing of a lease still exists, and end the lease if not. Returns what was found, in words.
export proc reconcile(call: cloud.Call, ledger: Path, lease: Lease, now: Int) -> Result[Str, Error] {
  let label = called(lease.kind, lease.name)
  if lease.kind == ARCHIVE { return Ok(f"{label}: ends with cloud.xsh remove") }
  let directory = Path(lease.directory)
  # Nothing may be sent for it meanwhile, and nothing that was sent may still be on its way.
  if directory.exists()? {
    let _held = cloud.locked(directory)?
    if cloud.load(directory, lease.project)?.intent != null { return Ok(f"{label}: a change was interrupted; settle it first") }
    return looked(call, ledger, lease, label, now)
  }
  if now - lease.since < ARRIVED { return Ok(f"{label}: a request for it may still be on its way") }
  looked(call, ledger, lease, label, now)
}

proc looked(call: cloud.Call, ledger: Path, lease: Lease, label: Str, now: Int) -> Result[Str, Error] {
  let kinds = [kind for kind in [cloud.Network, cloud.Subnetwork, cloud.Firewall, cloud.Disk, cloud.Instance, cloud.Image] if f"{kind}" == lease.kind]
  if kinds.is_empty() { return Err(cloud.CloudError.Invalid(f"{label}: not a kind of resource")) }
  let reply = call("GET", cloud.address(lease.project, kinds[0], lease.location, lease.name), null)?
  if reply.status == 200 {
    let status = cloud.text(reply.body.get("status") ?? null)
    return Ok(f"{label}: still there{if status == "" { "" } else { f", {status}" }}{if lease.until < now { ", although it was to be gone; delete it" } else { "" }}")
  }
  if reply.status != 404 { return Ok(f"{label}: {cloud.reason(reply)}") }
  let _held = locked(ledger)?
  saved(ledger, released(load(ledger)?, lease, now))?
  Ok(f"{label}: gone")
}

## The question for BigQuery what Google has charged for in a month, by the standard export:
## https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery-tables/standard-usage
export type Question = {url: Str, body: Map[Any]}

# A sum of dollars as whole billionths.
pure billionths(what: Str) -> Str {
  f"CAST(ROUND(IFNULL(SUM({what}), 0) * 1000000000) AS INT64)"
}

# The credits of a row whose type passes a test.
pure credits_of(test: Str) -> Str {
  f"(SELECT IFNULL(SUM(CAST(c.amount AS NUMERIC)), 0) FROM UNNEST(credits) c WHERE c.type {test} 'FREE_TIER')"
}

## That question for a table.
export pure question(table: Str, month: Str) -> Result[Question, cloud.CloudError] {
  if !TABLE.matches(table) or !is_month(month) { return Err(cloud.CloudError.Invalid("not a billing export and a month")) }
  let body: Map[Any] = {
    query: f"SELECT {billionths("CAST(cost AS NUMERIC)")}, {billionths(credits_of("="))}, {billionths(credits_of("!="))}, UNIX_SECONDS(MAX(usage_end_time)), IFNULL(STRING_AGG(DISTINCT currency), '') FROM `{table}` WHERE invoice.month = @month",
    useLegacySql: false, parameterMode: "NAMED", timeoutMs: 25000, maximumBytesBilled: "1073741824",
    queryParameters: [{name: "month", parameterType: {type: "STRING"}, parameterValue: {value: month.replace("-", with: "")}}],
  }
  Ok(Question(url: f"https://bigquery.googleapis.com/bigquery/v2/projects/{table.split(".")[0]}/queries", body:))
}

## What BigQuery answered, or null if the export has nothing for the month yet.
export pure answered(month: Str, reply: cloud.Response, now: Int) -> Result[Reported?, cloud.CloudError] {
  let odd = refused(f"reading the billing export: {if reply.status == 200 { "BigQuery did not answer with one whole row" } else { cloud.reason(reply) }}")
  let rows = cloud.items_of(reply.body.get("rows") ?? null)
  if reply.status != 200 or reply.body.get("jobComplete") != Ok(true) or rows.len() != 1 { return Err(odd) }
  let values = [cloud.object(cell).get("v") ?? null for cell in cloud.items_of(cloud.object(rows[0]).get("f") ?? null)]
  if values.len() != 5 { return Err(odd) }
  if values[3] == null { return Ok(null) }
  let words = [cloud.text(value) for value in values]
  if words[4] != "USD" { return Err(refused(f"the billing export is in {words[4]}, and only US dollars can be compared here")) }
  let numbers = [word.parse_int() for word in words[..4]]
  if true in [value is Err(_) for value in numbers] { return Err(odd) }
  let amounts = [value ?? 0 for value in numbers]
  # Google reports credits as negative costs.
  Ok(Reported(provider: GOOGLE, month:, read: now, through: smaller(amounts[3], now), gross: amounts[0], free: -amounts[1], credits: -amounts[2], charged: amounts[0] + amounts[1]))
}

## The three amounts for a month, and what stands behind them. `left` is what may still be planned, and `doubts` are why nothing may be admitted now.
export type Costs = {month: Str, estimate: Int, fixed: Int, committed: Int, planned: Int, budget: Int, left: Int, leases: List[Lease], reported: Reported?, credit: Credit?, doubts: List[Str]}

## All of it for a month.
export pure costs(policy: Policy, ledger: Ledger, month: Str, now: Int) -> Costs {
  let from = start_of(month)
  let to = start_of(month_after(month))
  let sum = committed(policy, ledger, month, now)
  Costs(
    month:, estimate: estimated(policy, ledger, month, now), fixed: cost(policy.rate, from, to, from, to), committed: sum, planned: policy.planned, budget: policy.month,
    left: larger(policy.planned - sum, 0), leases: [lease for lease in leases_of(policy, ledger) if lease.since < to and (lease.released ?? to) >= from], reported: reported_for(ledger, policy.provider, month),
    credit: credit_of(ledger, policy.provider), doubts: doubts(policy, ledger, now, now),
  )
}

pure below_zero(nanos: Int) -> Str {
  if nanos < 0 { "-" + cloud_prices.dollars(-nanos) } else { cloud_prices.dollars(nanos) }
}

# How a lease stands.
pure standing(lease: Lease, now: Int) -> Str {
  let released = lease.released
  if released != null { return f"gone since {age(released, now)}" }
  if now > lease.until { return "it was to be gone; run costs reconcile" }
  f"{if lease.ends { "Google ends it within" } else { "planned for" }} {(lease.until - now + HOUR - 1) / HOUR} more hours"
}

## The three amounts as text.
export pure render(found: Costs, now: Int) -> Str {
  let report = found.reported
  let leases = [f"  {called(lease.kind, lease.name)}{if lease.machine == "" { "" } else { f" ({lease.machine}, {lease.architecture})" }}: {cloud_prices.dollars(lease.list * 24)} a day, at most {cloud_prices.dollars(lease.most * 24)}; {standing(lease, now)}" for lease in found.leases]
  ([
    f"{found.month}, in UTC",
    f"estimate:  {cloud_prices.dollars(found.estimate)} at the prices that were read, {cloud_prices.dollars(found.fixed)} of it for what exists all the time",
    f"committed: at most {cloud_prices.dollars(found.committed)} of the {cloud_prices.dollars(found.planned)} that may be planned, in a budget of {cloud_prices.dollars(found.budget)}",
  ] + leases + [
    if report == null { "reported:  nothing" } else {
      f"reported:  {below_zero(report.gross)}, less {below_zero(report.free)} free and {below_zero(report.credits)} credits, is {below_zero(report.gross - report.free - report.credits)}; read {age(report.read, now)}, with usage until {age(report.through, now)}"
    },
    credited(found.credit, now),
  ]).join("\n")
}

## The credit that counts, who said so and when, and until when it can be used.
export pure credited(credit: Credit?, now: Int) -> Str {
  if credit == null { return "credit:    nobody has recorded any" }
  let plan = credit.plan
  let who = if plan == null { f"recorded by hand by {credit.who} on {day_of(credit.recorded)}, {age(credit.recorded, now)} ({credit.source})" } else { f"confirmed by {credit.who} {age(credit.recorded, now)}, on the plan {plan}" }
  f"credit:    {cloud_prices.dollars(credit.nanos)}, {who}; {if credit.expires == 0 { "nothing says when it expires" } else if credit.expires <= now { "expired" } else { f"expires in {(credit.expires - now) / DAY} days" }}"
}

## What may still be planned, and why nothing may be.
export pure render_status(found: Costs, now: Int) -> Str {
  let open = [lease for lease in found.leases if lease.released == null].len()
  ([f"{found.month}: {cloud_prices.dollars(found.left)} of {cloud_prices.dollars(found.planned)} may still be planned; {open} leases are open", credited(found.credit, now)]
    + [f"nothing may be made now: {doubt}" for doubt in found.doubts]).join("\n")
}

## The day that a text such as 2027-01-31 means: when it ends, or zero.
export proc end_of_day(text: Str) [time] -> Int {
  let start = stamp.parse(f"{text}T00:00:00Z")
  if start == null { 0 } else { start + DAY }
}
