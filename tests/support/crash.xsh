##! Kill a change of the cloud engine in another process, the way a crash would.

## Let `script`, run as `script -- crash STATE SOURCE STEP`, make the next change of the declaration SOURCE and die at STEP, or, if `step` is
## "midway", be killed at a moment while its request is on its way. Fails if it was not killed, also if it ended on its own with an error.
export proc interrupted(script: Path, state: Path, source: Path, step: Str) -> Result[Unit, Error] {
  let runner = script.parent().parent() / "bootstrap/pinned"
  if step != "midway" {
    let out = run.capture --text sh $runner xsh $script -- crash $state $source $step
    if out.status.ok { fail f"nothing died at {step}: {out.stdout}{out.stderr}" }
    # A shell reports a process that a signal ended as 128 plus its number, and KILL is 9.
    if out.status.shell_code()? != 137 { fail f"the change was to die at {step}, but ended on its own: {out.stdout}{out.stderr}" }
    return Ok()
  }
  let watch = r"""sh "$0" xsh "$1" -- crash "$2" "$3" never & p=$!
while ! grep -q '"request"' "$2/state.json" 2>/dev/null; do kill -0 $p 2>/dev/null || exit 1; sleep 0.01; done
sleep 0.15; kill -KILL $p 2>/dev/null || exit 1; wait $p; exit 0"""
  let out = run.capture --text sh -c $watch $runner $script $state $source
  if !out.status.ok { fail f"the change ended before it could be killed: {out.stdout}{out.stderr}" }
  Ok()
}
