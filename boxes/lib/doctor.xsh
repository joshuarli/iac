##! Read-only checks of what boxes needs on this machine and on a host.

use remote

const SCHEMA = 1
const PROBE_LIMIT = 15s

## One finding. `hint` says how to repair a failed check and is empty otherwise.
export type Check = {name: Str, ok: Bool, detail: Str, hint: Str}

## Every finding, in check order. `ok` is false when any check failed.
export type Report = {schema: Int, ok: Bool, checks: List[Check]}

pure passed(name: Str, detail: Str) -> Check {
  Check(name:, ok: true, detail:, hint: "")
}

pure failed(name: Str, detail: Str, hint: Str) -> Check {
  Check(name:, ok: false, detail:, hint:)
}

proc ssh_check(ssh: Path) [process] -> Check {
  match try run.capture --text --timeout=PROBE_LIMIT $ssh -V {
    Ok(out) if out.status.ok => passed("ssh", (out.stdout + out.stderr).trim())
    else => failed("ssh", f"{ssh} does not run", "make -C boxes setup")
  }
}

proc host_checks(ssh: Path, host: Str, version: Str) -> List[Check] {
  match remote.call(ssh, host, ["--version"]) {
    Ok(answer) if answer.status == 0 and answer.stdout.trim() == version => [passed("host", f"{host} answers"), passed("host-boxes", version)]
    Ok(answer) if answer.status == 0 => [
      passed("host", f"{host} answers"),
      failed("host-boxes", f"{host} has {answer.stdout.trim()}, and this machine has {version}", "in the older checkout: git pull && make -C boxes setup"),
    ]
    Ok(answer) => [passed("host", f"{host} answers"), failed("host-boxes", answer.stderr.trim(), f"on {host}: make -C ~/repos/iac/boxes setup")]
    Err(failure) => [failed("host", failure.message, "check tailscale status and the host's name")]
  }
}

## Run every check. An empty `host` skips the ones that need the network. `version` is what this boxes prints as its own.
export proc examine(ssh: Path, host: Str, version: Str) -> Report {
  var checks = [ssh_check(ssh)]
  if host != "" and checks[0].ok { checks += host_checks(ssh, host, version) }
  Report(schema: SCHEMA, ok: checks |> all { .ok }, checks:)
}

## The report as text, one line per check.
export pure render(report: Report) -> Str {
  [
    if check.ok { f"ok    {check.name}: {check.detail}" } else { f"FAIL  {check.name}: {check.detail} (fix: {check.hint})" }
    for check in report.checks
  ].join("\n")
}
