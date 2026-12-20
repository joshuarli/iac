##! Acceptance of a scope: its rendered files against the live bytes on their hosts.

use adapters
use adapters.scope as dispatch
use adapters.stuff
use check
use flags
use identity
use inventory
use observe
use options
use plan
use planning
use pyjson
use report
use transport

## Accepting a scope that the inventory does not have.
export error AcceptError = Unknown(message: Str)

## What acceptance found: the plan, the rendered files and every difference from the live hosts.
export type Report = {scope: Str, plan: plan.Plan?, files: List[adapters.RenderedFile], errors: List[Str]}

# The function the batch script defines: a file's mode and owner, then its digest, under the file's path; or the last line saying why not.
# The mode/owner lookup probes once per batch: GNU stat takes -c, BSD stat takes -f.
const CHECK = r"""if stat -c '%a %U %G' /dev/null >/dev/null 2>&1; then
  file_stat() { stat -c '%a %U %G' "$1"; }
else
  file_stat() { stat -f '%Lp %Su %Sg' "$1"; }
fi
check() {
  if out=$(file_stat "$1" 2>&1 && sha256sum "$1" 2>&1); then
    printf '@ok %s\n%s\n' "$1" "$out"
  else
    printf '@bad %s\n%s\n' "$1" "$(printf '%s\n' "$out" | tail -n 1)"
  fi
}
"""

# The script that checks every file of one host in one session.
pure probe(items: List[adapters.RenderedFile]) -> Str {
  CHECK + [f"check {transport.quote(item.path)}" for item in items].join("\n") + "\n"
}

# A snapshot's file mode as stat prints it: without leading zeros.
pure bare_mode(mode: Str) -> Str {
  var rest = mode
  while rest.byte_len() > 1 and rest.starts_with("0") {
    rest = rest.byte_slice(1, length: rest.byte_len() - 1)
  }
  rest
}

# What the snapshot holds for a rendered file, printed as the verifier prints it, or null when the host reported no such file.
pure recorded(item: adapters.RenderedFile, snapshots: Map[observe.Snapshot]) -> Str? {
  guard let seen = snapshots.get(item.host) else {
    return null
  }
  for entry in seen.files {
    if entry.path == item.path {
      return f"{bare_mode(entry.mode)} {entry.owner} {entry.group}\n{entry.sha256}  {entry.path}\n"
    }
  }
  null
}

## What a host printed for a rendered file against what was rendered; every difference, in the order found.
export pure judge(item: adapters.RenderedFile, stdout: Str) -> List[Str] {
  let lines = [line for line in stdout.lines() if line.trim() != ""]
  if lines.len() < 2 {
    return [f"{item.path}: verifier returned no metadata"]
  }
  let fields = lines[0].fields()
  let digest = lines[lines.len() - 1].fields()
  if fields.len() != 3 {
    return [f"{item.path}: verifier returned malformed metadata"]
  }
  var errors: List[Str] = []
  let expected_mode = adapters.octal(item.mode)
  if fields[0] != expected_mode {
    errors += [f"{item.path}: mode {fields[0]}, expected {expected_mode}"]
  }
  if fields[1] != item.owner or fields[2] != item.group {
    errors += [f"{item.path}: owner {fields[1]}:{fields[2]}, expected {item.owner}:{item.group}"]
  }
  let found = if digest.is_empty() { "<missing>" } else { digest[0] }
  if digest.is_empty() or digest[0] != adapters.sha256(item) {
    errors += [f"{item.path}: digest {found}, expected {adapters.sha256(item)}"]
  }
  errors
}

# The verdict on each file of a host, in order, from what its batch script printed; a file the output omits has no metadata.
pure settle(items: List[adapters.RenderedFile], host: Str, stdout: Str) -> List[List[Str]] {
  let lines = stdout.lines()
  var printed: Map[Str] = {}
  var refused: Map[Str] = {}
  var at = 0
  while at < lines.len() {
    let line = lines[at]
    if line.starts_with("@ok ") and at + 2 < lines.len() {
      printed[line.byte_slice(4, length: line.byte_len() - 4)] = lines[at + 1] + "\n" + lines[at + 2] + "\n"
      at += 3
    } else if line.starts_with("@bad ") and at + 1 < lines.len() {
      refused[line.byte_slice(5, length: line.byte_len() - 5)] = lines[at + 1]
      at += 2
    } else {
      at += 1
    }
  }
  var verdicts: List[List[Str]] = []
  for item in items {
    match refused.get(item.path) {
      Ok(reason) => {
        let failure = transport.failed(host, transport.exit_detail(1, reason))
        verdicts += [[f"{item.path}: missing or unreadable ({failure.message})"]]
      }
      Err(_) => {
        verdicts += [judge(item, printed.get(item.path) ?? "")]
      }
    }
  }
  verdicts
}

## Compare each rendered file's mode, owner and digest on its managed host with what was rendered.
## A file the host's snapshot already holds is judged from it; every other file of a host is read in one session.
export proc verify_files(rendered: List[adapters.RenderedFile], hosts: Map[inventory.Host], reach: adapters.Runner, snapshots: Map[observe.Snapshot] = {}) [env, fs, process, time, error] -> List[Str] {
  var verdicts: Map[List[Str]] = {}
  var pending: Map[List[Int]] = {}
  var order: List[Str] = []
  var at = 0
  while at < rendered.len() {
    let item = rendered[at]
    let place = at
    at += 1
    guard let host = hosts.get(item.host) else {
      verdicts[f"{place}"] = [f"{item.path}: unknown host {check.quote(item.host)}"]
      continue
    }
    if !host.managed {
      continue
    }
    let printed = recorded(item, snapshots)
    if printed != null {
      verdicts[f"{place}"] = judge(item, printed ?? "")
      continue
    }
    if item.host not in pending.keys() {
      order += [item.host]
    }
    pending[item.host] = (pending.get(item.host) ?? []) + [place]
  }
  for name in order {
    guard let host = hosts.get(name) else {
      continue
    }
    let places = pending.get(name) ?? []
    let items = [rendered[place] for place in places]
    match reach(hosts, host, probe(items)) {
      Ok(result) => {
        let settled = settle(items, name, result.stdout)
        var next = 0
        while next < places.len() {
          verdicts[f"{places[next]}"] = settled[next]
          next += 1
        }
      }
      Err(error) => {
        for place in places {
          verdicts[f"{place}"] = [f"{rendered[place].path}: missing or unreadable ({error.message})"]
        }
      }
    }
  }
  var errors: List[Str] = []
  var shown = 0
  while shown < rendered.len() {
    errors += verdicts.get(f"{shown}") ?? []
    shown += 1
  }
  errors
}

# The snapshot of each host the rendered files live on, when it can be read and is fresh.
proc held(rendered: List[adapters.RenderedFile], inputs: identity.Inputs) [fs, time, error] -> Map[observe.Snapshot] {
  var snapshots: Map[observe.Snapshot] = {}
  for item in rendered {
    if item.host in snapshots.keys() {
      continue
    }
    guard let seen = observe.read(fp"{inputs.observations}/{item.host}.json") else {
      continue
    }
    if seen.host == item.host and identity.freshness_errors(seen.observed_at, inputs.now, inputs.max_age).is_empty() {
      snapshots[item.host] = seen
    }
  }
  snapshots
}

## Whether acceptance found nothing wrong.
export pure ok(found: Report) -> Bool {
  found.errors.is_empty()
}

# The plan of a report as the JSON object `accept --json` prints, or null when there was none.
pure summary(found: Report) -> Any {
  guard let made = found.plan else {
    return null
  }
  {resources: made.resources, changes: made.changes}
}

## The report as the JSON document `accept --json` prints.
export pure to_json(found: Report) -> Map[Any] {
  {
    ok: ok(found),
    scope: found.scope,
    plan: summary(found),
    files: [{path: item.path, source: item.source, sha256: adapters.sha256(item)} for item in found.files],
    errors: found.errors,
  }
}

# The plan summary lines of a report.
pure plan_lines(found: Report) -> List[Str] {
  guard let made = found.plan else {
    return []
  }
  var lines = [f"{found.scope}: {made.resources.len()} resources, {made.changes.len()} changes"]
  for change in made.changes {
    lines += [f"  {change.resource}: {change.detail}"]
  }
  lines
}

## The report as the text `accept` prints.
export pure render_text(found: Report) -> Str {
  var lines: List[Str] = []
  lines += plan_lines(found)
  for item in found.files {
    lines += ["  " + check.pad(item.path, 40) + " " + adapters.sha256(item).byte_slice(0, length: 12) + " " + item.source]
  }
  lines += [f"{found.scope}: {found.files.len()} files"]
  lines.join("\n")
}

# The changes of an optional plan.
pure changes_of(made: plan.Plan?) -> List[plan.Change] {
  guard let found = made else {
    return []
  }
  found.changes
}

## Check a scope: its plan against the snapshots, its rendered files against the hosts, and what its adapter knows about live state.
export proc verify(loaded: inventory.Inventory, scope: Str, inputs: identity.Inputs, reach: adapters.Runner, live: stuff.Live) [env, fs, process, time, net, error] -> Result[Report, AcceptError] {
  guard let known = loaded.scopes.get(scope) else {
    return Err(AcceptError.Unknown(f"{scope}: unknown scope"))
  }
  var errors: List[Str] = []
  var made: plan.Plan? = null
  let resources = [item for item in loaded.resources.values() if item.scope == scope]
  if !resources.is_empty() or known.kind == "deployment" {
    match plan.build(inputs, scope) {
      Ok(found) => {
        made = found
      }
      Err(failure) => {
        errors += [failure.message]
      }
    }
  }
  var rendered: List[adapters.RenderedFile] = []
  var rendering = false
  match dispatch.render(scope, loaded.root, loaded) {
    Ok(found) => {
      rendered = found
      rendering = true
    }
    Err(failure) => {
      errors += [failure.message]
    }
  }
  for change in changes_of(made) {
    errors += [f"{change.resource}: {change.detail}"]
  }
  errors += verify_files(rendered, loaded.hosts, reach, held(rendered, inputs))
  if rendering and dispatch.verifies(scope) {
    match dispatch.verify(scope, loaded, reach, live) {
      Ok(found) => {
        errors += found
      }
      Err(failure) => {
        errors += [failure.message]
      }
    }
  }
  Ok(Report(scope:, plan: made, files: rendered, errors:))
}

## The first violated usage rule of `accept`, or null.
export pure misuse(parsed: options.Args) -> Str? {
  if !parsed.host.is_empty() or flags.given(parsed.out) or parsed.check or parsed.verify or flags.given(parsed.plan) or flags.given(parsed.state) {
    return "only --scope, --obs and --json are valid with accept"
  }
  null
}

## `accept`: refresh a scope's snapshots from its hosts and verify its live bytes.
export proc command(loaded: inventory.Inventory, root: Path, home: Path, revision: Str, parsed: options.Args) [env, fs, process, time, net, error] -> report.Output {
  if !flags.given(parsed.scope) {
    return report.refused(2, ["iac: error: accept needs --scope", "Run 'iac -h' for usage."])
  }
  let scope = parsed.scope ?? ""
  guard let known = loaded.scopes.get(scope) else {
    return report.refused(2, [f"iac: error: unknown scope {check.quote(scope)}"])
  }
  guard let directory = planning.observation_directory(root, parsed.obs) else { |failure|
    return report.refused(1, [failure.message])
  }
  for name in known.hosts {
    guard let host = loaded.hosts.get(name) else {
      continue
    }
    guard let snapshot = observe.collect(loaded.hosts, host) else { |failure|
      return report.refused(1, [failure.message])
    }
    guard let _ = observe.write(root, directory, snapshot) else { |failure|
      return report.refused(1, [failure.message])
    }
  }
  let inputs = planning.inputs_for(loaded, directory, home, revision)
  guard let found = verify(loaded, scope, inputs, adapters.remote, stuff.reach(loaded.hosts)) else { |failure|
    return report.refused(1, [failure.message])
  }
  let code = if ok(found) { 0 } else { 1 }
  var lines: List[Str] = []
  if parsed.json {
    guard let body = pyjson.pretty(to_json(found)) else { |failure|
      return report.refused(1, [failure.message])
    }
    lines = [body]
  } else {
    lines = [render_text(found)]
  }
  var problems: List[Str] = []
  if !parsed.json {
    problems = [f"iac: {item}" for item in found.errors]
  }
  report.Output(code:, out: lines, err: problems)
}
