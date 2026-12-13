##! The `plan` and `apply` commands.

use adapters.scope as dispatch
use apply
use files
use flags
use identity
use inventory
use observe
use options
use plan
use pyjson
use report

## The first violated usage rule of `plan`, or null.
export pure plan_misuse(parsed: options.Args) -> Str? {
  if !parsed.host.is_empty() or parsed.check or parsed.verify or flags.given(parsed.plan) or flags.given(parsed.state) {
    return "only --scope, --obs, --out and --json are valid with plan"
  }
  null
}

## The first violated usage rule of `apply`, or null.
export pure apply_misuse(parsed: options.Args) -> Str? {
  if !parsed.host.is_empty() or parsed.check or parsed.verify or flags.given(parsed.scope) or flags.given(parsed.out) {
    return "only --plan, --obs, --state and --json are valid with apply"
  }
  null
}

## The snapshot directory a command reads or writes, below .work/ of the checkout.
export proc observation_directory(root: Path, value: Str?) [fs, error] -> Result[Path, Error] {
  let requested = if flags.given(value) { fp"{value ?? ""}" } else { fp".work/obs" }
  let absolute = if requested.display().starts_with("/") { requested } else { fp"{root}/{requested}" }
  observe.work_directory(root, absolute)
}

# The directory plans are applied against: --state, else IAC_STATE_DIR, else the user's state directory.
proc state_directory(value: Str?) [env, fs, error] -> Result[Path, Error] {
  if flags.given(value) {
    return files.resolve(fp"{value ?? ""}")
  }
  let configured = env.get("IAC_STATE_DIR") ?? ""
  if configured != "" {
    return files.resolve(fp"{configured}")
  }
  let home = env.get("HOME") ?? ""
  if home == "" {
    fail "cannot determine the home directory for the state directory"
  }
  Ok(fp"{home}/.local/state/iac")
}

## What identities are computed from for one run of a command.
export proc inputs_for(loaded: inventory.Inventory, directory: Path, home: Path, revision: Str) [time] -> identity.Inputs {
  identity.Inputs(
    loaded:,
    observations: directory,
    revision:,
    home:,
    now: time.now() * 1000000,
    max_age: identity.MAX_OBSERVATION_AGE_S,
    render: dispatch.render,
  )
}

## `plan`: write a scope's plan from the current snapshots and say what it would change.
export proc plan_command(loaded: inventory.Inventory, root: Path, home: Path, revision: Str, parsed: options.Args) [env, fs, process, time, error] -> report.Output {
  if !flags.given(parsed.scope) {
    return report.refused(2, ["iac: error: plan needs --scope", "Run 'iac -h' for usage."])
  }
  let scope = parsed.scope ?? ""
  let requested = if flags.given(parsed.out) { fp"{parsed.out ?? ""}" } else { fp".work/plans" }
  let out = if requested.display().starts_with("/") { requested } else { fp"{root}/{requested}" }
  guard let directory = observation_directory(root, parsed.obs) else { |failure|
    return report.refused(1, [failure.message])
  }
  guard let planned = plan.build(inputs_for(loaded, directory, home, revision), scope) else { |failure|
    return report.refused(1, [failure.message])
  }
  guard let written = plan.write(root, out, planned) else { |failure|
    return report.refused(1, [failure.message])
  }
  let code = if plan.empty(planned) { 0 } else { 1 }
  if parsed.json {
    var document = plan.to_json(planned)
    document["path"] = written.display()
    guard let body = pyjson.pretty(document) else { |failure|
      return report.refused(1, [failure.message])
    }
    return report.Output(code:, out: [body], err: [])
  }
  var lines = [f"{planned.scope}: {planned.resources.len()} resources, {planned.changes.len()} changes; wrote {written.display()}"]
  for change in planned.changes {
    lines += [f"  {change.resource}: {change.detail}"]
  }
  report.Output(code:, out: lines, err: [])
}

## `apply`: apply an empty plan and write a no-change receipt.
export proc apply_command(loaded: inventory.Inventory, root: Path, home: Path, revision: Str, parsed: options.Args) [env, fs, process, time, error] -> report.Output {
  if !flags.given(parsed.plan) {
    return report.refused(2, ["iac: error: apply needs --plan", "Run 'iac -h' for usage."])
  }
  guard let applied = plan.load(fp"{parsed.plan ?? ""}") else { |failure|
    return report.refused(1, [failure.message])
  }
  guard let directory = observation_directory(root, parsed.obs) else { |failure|
    return report.refused(1, [failure.message])
  }
  guard let state = state_directory(parsed.state) else { |failure|
    return report.refused(1, [failure.message])
  }
  guard let receipt = apply.apply(applied, inputs_for(loaded, directory, home, revision), state) else { |failure|
    return report.refused(1, [failure.message])
  }
  if parsed.json {
    guard let body = pyjson.pretty(apply.to_json(receipt)) else { |failure|
      return report.refused(1, [failure.message])
    }
    return report.printed([body])
  }
  report.printed([f"{receipt.scope}: no-change; receipt plan {receipt.plan_digest.byte_slice(0, length: 12)} at {receipt.applied_at}"])
}
