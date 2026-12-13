##! Applying a plan: only an empty plan on a current identity is accepted, and it leaves a no-change receipt.

use files
use identity
use inventory
use lock
use plan
use pyjson

## The version of the receipt document.
export const SCHEMA = 2
const NANOSECONDS = 1000000000

## Why a plan was not applied.
export error ApplyError = Refused(message: Str) | Stale(message: Str) | NonEmpty(message: Str) | Locked(message: Str) | Failed(message: Str)

## What applying a plan left behind.
export type Receipt = {
  scope: Str,
  revision: Str,
  plan_digest: Str,
  identity_digest: Str,
  observations: List[identity.Observation],
  resources: List[Str],
  outcome: Str,
  applied_at: Str,
}

## The receipt as the JSON document it is written as.
export pure to_json(receipt: Receipt) -> Map[Any] {
  {
    schema: SCHEMA,
    scope: receipt.scope,
    revision: receipt.revision,
    plan_digest: receipt.plan_digest,
    identity_digest: receipt.identity_digest,
    observations: receipt.observations,
    resources: receipt.resources,
    outcome: receipt.outcome,
    applied_at: receipt.applied_at,
  }
}

pure micros(nanoseconds: Int) -> Str {
  let value = nanoseconds / 1000 % 1000000
  var digits = f"{value}"
  while digits.byte_len() < 6 {
    digits = "0" + digits
  }
  digits
}

# The instant formatted with a format that has no fractional seconds, and its microseconds appended before the suffix.
proc fractional(nanoseconds: Int, format: Str, separator: Str) [time, error] -> Result[Str, Error] {
  Ok(time.format(nanoseconds, format, utc: true)? + separator + micros(nanoseconds) + "Z")
}

# The refusals that depend on the plan and the inventory alone.
pure refusal(plan: plan.Plan, loaded: inventory.Inventory) -> Result[Unit, ApplyError] {
  guard let scope = loaded.scopes.get(plan.scope) else {
    return Err(ApplyError.Refused(f"{plan.scope}: unknown scope"))
  }
  if !scope.production_apply {
    return Err(ApplyError.Refused(f"{plan.scope}: scope does not allow production apply"))
  }
  let expected = [item.id for item in loaded.resources.values() if item.scope == plan.scope]
  for name in expected {
    if name not in plan.resources {
      return Err(ApplyError.Refused(f"{plan.scope}: plan resources do not match the ledger"))
    }
  }
  for name in plan.resources {
    if name not in expected {
      return Err(ApplyError.Refused(f"{plan.scope}: plan resources do not match the ledger"))
    }
  }
  Ok()
}

# The receipt of an empty, current plan, written under the state directory.
proc settled(applied: plan.Plan, inputs: identity.Inputs, state: Path) [env, fs, process, time, error] -> Result[Receipt, ApplyError] {
  if plan.stale(applied, inputs) {
    return Err(ApplyError.Stale(f"{applied.scope}: plan identity no longer matches the current inputs"))
  }
  if !applied.changes.is_empty() {
    return Err(
      ApplyError.NonEmpty(f"{applied.scope}: plan has {applied.changes.len()} change(s); production apply refuses a non-empty plan"),
    )
  }
  let moment = inputs.now
  guard let applied_at = fractional(moment, "%Y-%m-%dT%H:%M:%S", ".") else { |failure|
    return Err(ApplyError.Failed(failure.message))
  }
  guard let stamp = fractional(moment, "%Y%m%dT%H%M%S", "") else { |failure|
    return Err(ApplyError.Failed(failure.message))
  }
  guard let plan_digest = plan.digest(applied) else { |failure|
    return Err(ApplyError.Failed(failure.message))
  }
  guard let identity_digest = identity.digest(applied.identity) else { |failure|
    return Err(ApplyError.Failed(failure.message))
  }
  let receipt = Receipt(
    scope: applied.scope,
    revision: applied.identity.revision,
    plan_digest:,
    identity_digest:,
    observations: applied.identity.observations,
    resources: applied.resources,
    outcome: "no-change",
    applied_at:,
  )
  guard let body = pyjson.pretty(to_json(receipt)) else { |failure|
    return Err(ApplyError.Failed(failure.message))
  }
  guard let _ = files.write_atomic(fp"{state}/receipts", f"{stamp}-{applied.scope}.json", body + "\n") else { |failure|
    return Err(ApplyError.Failed(failure.message))
  }
  Ok(receipt)
}

## Apply a plan: refuse it unless it is empty and its identity is current, holding the scope's lock throughout.
export proc apply(applied: plan.Plan, inputs: identity.Inputs, state: Path) [env, fs, process, time, error] -> Result[Receipt, ApplyError] {
  refusal(applied, inputs.loaded)?
  let held = match lock.acquire(state, applied.scope) {
    Ok(found) => found
    Err(lock.LockError.Held {message, ..}) => {
      return Err(ApplyError.Locked(message))
    }
    Err(failure) => {
      return Err(ApplyError.Failed(failure.message), cause: failure)
    }
  }
  let outcome = settled(applied, inputs, state)
  match lock.release(held) {
    Ok(_) => outcome
    Err(failure) => match outcome {
      Ok(_) => Err(ApplyError.Failed(failure.message), cause: failure)
      Err(_) => outcome
    }
  }
}
