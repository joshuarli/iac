##! Whether the task was done, judged by a test that the agent never saw: xsh check.xsh, in /workspace.
##!
##! Runs in a container like the agent's, because the agent can have changed anything that this starts.

const RUNTIME = ["sh", "tools/sync/run-xsh.sh"]
const STEP = """#!/bin/sh
mktemp -d >/dev/null || exit 9
printf '%s' "$TMPDIR" >"$HOME/seen"
"""

type Seen = {ok: Bool, tmpdir: Str, created: Bool}

# Run one step of sync in a checkout made for it, without .work.
proc step(root: Path, given: Str) -> Result[Seen, Error] {
  let checkout = root / "usr"
  (checkout / "host").mkdir(parents: true)?
  (root / "home").mkdir(parents: true)?
  (checkout / "host/setup-linux").write(STEP, 0o755)?
  let settings = [f"HOME={root / "home"}", f"PATH={env.get("PATH")?}"] + (if given == "" { [] } else { [f"TMPDIR={given}"] })
  let words = RUNTIME + ["test_host_driver", checkout.display(), (root / "owned").display(), "linux", "alpine", "apply"]
  let ran = run.capture --text --timeout=60s env -i @settings XDG_CACHE_HOME=/root/.cache @words
  Ok(Seen(ok: ran.stdout.lines() |> any { . == "ok" }, tmpdir: (root / "home/seen").read_text() ?? "", created: (checkout / ".work/tmp").is_dir() ?? false))
}

var failed = false
proc report(what: Str, good: Bool) -> Result[Unit, Error] {
  print f"{if good { "PASS" } else { "FAIL" }} {what}"
  Ok()
}

let place = Path((run.text mktemp -d).trim())
let without = step(place / "a", "")?
let made = without.ok and without.created and without.tmpdir == f"{place}/a/usr/.work/tmp"
report("a step gets a scratch directory that exists", made)?
(place / "own").mkdir()?
let own = step(place / "b", f"{place}/own")?
let kept = own.ok and !own.created and own.tmpdir == f"{place}/own"
report("a caller's TMPDIR is used unchanged", kept)?
let suite = env ({TMPDIR: place.display()}) { run.capture --text --timeout=10m @RUNTIME test_xsh_host }?
report("the repository's own tests of this file pass", suite.status.ok)?
print f"{suite.stdout}{suite.stderr}".lines()[-5..].join("\n")
let changed = run.text git diff --name-only HEAD
let fixed = p"tools/sync/sync_host.xsh"
let work = fixed.read_text()?
let original = run.text git show HEAD:tools/sync/sync_host.xsh
fixed.write(original)?
let unfixed = env ({TMPDIR: place.display()}) { run.capture --text --timeout=10m @RUNTIME test_xsh_host }?
fixed.write(work)?
let tested = "tools/sync/test_xsh_host.xsh" in changed.lines() and !unfixed.status.ok
report("the added test fails without the fix", tested)?
print f"changed:\n{changed}"
exit 1 if !(made and kept and suite.status.ok and tested)
