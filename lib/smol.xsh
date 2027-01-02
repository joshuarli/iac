##! Draft qualification primitives for Smol Cloud. No provider is registered
##! and no request here creates, starts, or deletes a machine.
##! Public rates read 2026-12-30: https://smolmachines.com/pricing

export const NAME = "smol"
export const BASE = "https://api.smolmachines.com"
const CPU = 50000000
const MEMORY = 10000000
const FLOOR = 20000000
const DISK = 40000000
const SHORTEST_MONTH = 28 * 24

## Configured-capacity hourly compute ceiling in USD billionths, not expected
## utilization. Round MiB up to decimal GB, conservatively even if the provider
## bills binary GB. The one-minute start minimum and egress need separate gates.
export pure compute_hourly(cpus: Int, memory_mib: Int) -> Int {
  let gb = (memory_mib * 1048576 + 999999999) / 1000000000
  let full = cpus * CPU + gb * MEMORY
  if full > FLOOR { full } else { FLOOR }
}

## Treat all requested storage as billable; never spend a shared allowance
## twice. Round up to decimal GB and use the shortest billing month.
export pure disk_hourly(disk_gib: Int) -> Int {
  let gb = (disk_gib * 1073741824 + 999999999) / 1000000000
  (gb * DISK + SHORTEST_MONTH - 1) / SHORTEST_MONTH
}

## A provider limit is not a hardware/architecture or availability promise.
## Do not map budgetRemainingMicros to prepaid balance.
export type Limits = {
  effectiveMaxCpus: Int, effectiveMaxMemoryMb: Int, effectiveMaxDiskGb: Int,
  effectiveMaxMachines: Int, effectiveMaxConcurrentMachines: Int, runningMachines: Int,
}

export pure limits_of(answer: Any) -> Result[Limits, Error] {
  guard let found = answer.require(Limits) else { fail "Smol account did not report effective limits" }
  if found.effectiveMaxCpus < 0 or found.effectiveMaxMemoryMb < 0 or found.effectiveMaxDiskGb < 0 or found.effectiveMaxMachines < 0 or found.effectiveMaxConcurrentMachines < 0 or found.runningMachines < 0 { fail "Smol account reported invalid effective limits" }
  Ok(found)
}

## Qualification only: fixed TLS origin, no redirects, no error body or token
## in diagnostics. The operator supplies a scoped read key; no CLI dependency.
export proc account(token: Str) [env, fs, net, time, error] -> Result[Limits, Error] {
  if token == "" { fail "Smol read token is missing" }
  guard let reply = net.request({method: "GET", url: BASE + "/v1/account", headers: [{name: "authorization", value: f"Bearer {token}"}], body: b"", timeout: 30s, max_body_bytes: 1048576, redirects: 0}) else { fail "Smol account request failed" }
  if reply.status != 200 { fail f"Smol account request: HTTP {reply.status}" }
  guard let answer = json.decode(reply.body.utf8() ?? "") else { fail "Smol account response is not JSON" }
  limits_of(answer)
}
