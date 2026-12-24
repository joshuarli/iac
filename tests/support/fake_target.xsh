##! A file-backed fake target for lifecycle tests; its state lives in the JSON file IAC_FAKE_TARGET names, so a nested controller process sees the same target.

use inventory
use lifecycle
use records
use transport

## The variable naming the fake target's state file.
export const VARIABLE = "IAC_FAKE_TARGET"

## The exit status of a controller process the fake target crashed.
export const CRASHED = 70

## The state file of the fake target.
export proc state_path() [env] -> Path {
  fp"{env.get(VARIABLE) ?? ""}"
}

## A fresh target state that ships the given descriptor files.
export pure blank(files: List[Map[Any]]) -> Map[Any] {
  {
    healthy: null,
    descriptor_files: files,
    current: null,
    releases: {},
    release_keys: [],
    configs: {},
    blobs: {},
    restarts: [],
    lock: null,
    owner: null,
    state_files: {},
    groups: [],
    accounts: [],
    secret_files: {},
    probe_output: "ok release\n",
    probe_down: false,
    slow_probes: 0,
    private: [],
    fail_restart: [],
    order: [],
    file_text: {},
    tree_links: {},
    release_links: {},
    release_extractions: [],
    calls: [],
    timeouts: [],
    fail_put: [],
    crash_on: null,
    dead: false,
    reported: null,
    upload_override: null,
    download_override: null,
    blackout: false,
    restored: null,
    emitted: [],
    emitted_at: [],
    emit_mode: "ok",
    now_ms: 0,
    pauses: [],
    inject: [],
    state_refusals: [],
  }
}

## Read the fake target's state.
export proc load() [env, fs, error] -> Result[Map[Any], Error] {
  let decoded = json.decode(state_path().read_text()?)?
  Ok(lifecycle.table_of(decoded) ?? {})
}

## Write the fake target's state.
export proc save(state: Map[Any]) [env, fs, error] -> Result[Unit, Error] {
  state_path().write(json.encode(state)?)?
  Ok()
}

## Bytes as the state file keeps them.
export pure encoded(data: Bytes) -> Str {
  data.base64()
}

## Bytes the state file keeps.
export pure decoded(text: Any) -> Bytes {
  let value = lifecycle.text_of(text) ?? ""
  value.base64_decode() ?? bytes.from_text("")
}

## A text field of the state, or null.
export pure text(state: Map[Any], key: Str) -> Str? {
  lifecycle.field_text(state, key)
}

## A table field of the state.
export pure table(state: Map[Any], key: Str) -> Map[Any] {
  lifecycle.table_of(lifecycle.field(state, key)) ?? {}
}

## A list field of the state as strings.
export pure names(state: Map[Any], key: Str) -> List[Str] {
  lifecycle.strings(lifecycle.field(state, key))
}

## Store a release's files on the target, keeping the order releases were first stored in.
export pure with_release(state: Map[Any], release: Str, entries: List[Any]) -> Map[Any] {
  var out = put(state, "releases", release, entries)
  if release not in names(out, "release_keys") {
    out = appended(out, "release_keys", release)
  }
  out
}

pure or_else(value: Any, fallback: Any) -> Any {
  if value == null { fallback } else { value }
}

proc load_for(host: inventory.Host) [env, fs, error] -> Result[Map[Any], transport.TransportError] {
  match load() {
    Ok(state) => Ok(state)
    Err(error) => Err(transport.failed(host.id, f"fake target state: {error.message}"))
  }
}

proc save_for(host: inventory.Host, state: Map[Any]) [env, fs, error] -> Result[Unit, transport.TransportError] {
  match save(state) {
    Ok(_) => Ok()
    Err(error) => Err(transport.failed(host.id, f"fake target state: {error.message}"))
  }
}

proc write_for(host: inventory.Host, destination: Path, data: Bytes) [fs, error] -> Result[Unit, transport.TransportError] {
  match destination.write(data) {
    Ok(_) => Ok()
    Err(error) => Err(transport.failed(host.id, error.message))
  }
}

pure appended(state: Map[Any], key: Str, value: Any) -> Map[Any] {
  var out = state
  out[key] = lifecycle.items(lifecycle.field(state, key)) + [value]
  out
}

pure put(state: Map[Any], key: Str, name: Str, value: Any) -> Map[Any] {
  var inner = table(state, key)
  inner[name] = value
  var out = state
  out[key] = inner
  out
}

pure dropped(state: Map[Any], key: Str, name: Str) -> Map[Any] {
  var out = state
  out[key] = table(state, key).remove(name)
  out
}

pure after_first(textual: Str, marker: Str) -> Str {
  guard let at = textual.find(marker) else {
    return ""
  }
  textual.byte_slice(at + marker.byte_len(), length: textual.byte_len() - at - marker.byte_len())
}

pure before_first(textual: Str, marker: Str) -> Str {
  guard let at = textual.find(marker) else {
    return textual
  }
  textual.byte_slice(0, length: at)
}

pure first_word(textual: Str) -> Str {
  let found = textual.words()
  if found.is_empty() { "" } else { found[0] }
}

pure unquoted(word: Str) -> Str {
  if word.byte_len() >= 2 and word.starts_with("'") and word.ends_with("'") {
    return word.byte_slice(1, length: word.byte_len() - 2)
  }
  word
}

pure shell_words(textual: Str) -> List[Str] {
  [unquoted(word) for word in textual.words()]
}

pure rstrip(textual: Str) -> Str {
  var out = textual
  while out.ends_with("\n") or out.ends_with(" ") or out.ends_with("\t") {
    out = out.byte_slice(0, length: out.byte_len() - 1)
  }
  out
}

pure without_suffix(textual: Str, suffix: Str) -> Str {
  if textual.ends_with(suffix) { textual.byte_slice(0, length: textual.byte_len() - suffix.byte_len()) } else { textual }
}

pure ok(stdout: Str) -> Result[transport.CommandResult, transport.TransportError] {
  Ok(transport.CommandResult(stdout:, stderr: ""))
}

pure refuse(host: inventory.Host, detail: Str) -> Result[transport.CommandResult, transport.TransportError] {
  Err(transport.failed(host.id, detail))
}

pure octal(mode: Str) -> Str {
  var stripped = mode
  while stripped.byte_len() > 1 and stripped.starts_with("0") {
    stripped = stripped.byte_slice(1, length: stripped.byte_len() - 1)
  }
  stripped
}

pure prepared(state: Map[Any], script: Str) -> Map[Any] {
  var out = state
  var problems: List[Str] = []
  for found in rx"getent group [^ \n;|&)]+".find(script) {
    let name = after_first(found.text, "getent group ")
    if name not in names(out, "groups") {
      if f"addgroup -S {name}" in script {
        out = appended(out, "groups", name)
      } else {
        problems += [f"group {name} is missing"]
      }
    }
  }
  for found in rx"getent passwd [^ \n;|&)]+".find(script) {
    let name = after_first(found.text, "getent passwd ")
    if name not in names(out, "accounts") {
      if "adduser -S" in script {
        out = appended(out, "accounts", name)
      } else {
        problems += [f"account {name} is missing"]
      }
    }
  }
  for found in rx"echo 'secret [^ ]+ is missing; provide it as [^ ]+ [^ ']+'".find(script) {
    let parts = found.text.words()
    let where = parts[2]
    let owner = parts[8]
    let mode = without_suffix(parts[9], "'")
    let held = lifecycle.field_text(table(out, "secret_files"), where)
    if held == null {
      problems += [f"secret {where} is missing"]
    } else if held != f"{owner} {octal(mode)}" {
      problems += [f"secret {where} is {held ?? ""}, not {owner} {mode}"]
    }
  }
  out["prepare_out"] = problems.join("\n")
  out
}

pure state_script(state: Map[Any], script: Str, stdin: Str?) -> Map[Any] {
  var out = state
  out["state_out"] = ""
  if "cat > " in script and stdin != null {
    let where = without_suffix(first_word(after_first(script, "cat > ")), ".new")
    return put(out, "state_files", where, encoded(bytes.from_text(stdin ?? "")))
  }
  if "for f in journal.json" in script {
    let directory = first_word(after_first(script, "cd "))
    var lines: List[Str] = []
    for {key: where, value: kept} in table(out, "state_files") {
      if where.starts_with(directory + "/") {
        let name = where.byte_slice(directory.byte_len() + 1, length: where.byte_len() - directory.byte_len() - 1)
        if name == "journal.json" or name == "activations.json" or (name.starts_with("releases/") and name.ends_with(".json")) {
          lines += [f"{name} {rstrip(decoded(kept).utf8() ?? "")}"]
        }
      }
    }
    out["state_out"] = if lines.is_empty() { "" } else { lines.join("\n") + "\n" }
    return out
  }
  if "sha256sum < " in script and "artifact.json" in script {
    let where = first_word(after_first(script, "sha256sum < "))
    let kept = lifecycle.field(table(out, "state_files"), where)
    out["state_out"] = if kept == null { "missing" } else { lifecycle.sha256_hex(decoded(kept)) + "\n" }
    return out
  }
  if script.starts_with("set -eu\nmv -f ") {
    let words = shell_words(after_first(script, "mv -f "))
    let kept = lifecycle.field(table(out, "state_files"), words[0])
    out = dropped(out, "state_files", words[0])
    return put(out, "state_files", words[1], kept)
  }
  if "cp " in script and "mkdir -p" in script {
    let words = shell_words(before_first(after_first(script, "cp "), " ||"))
    let blob = or_else(lifecycle.field(table(out, "blobs"), words[0]), encoded(bytes.from_text("")))
    return put(out, "state_files", without_suffix(words[1], ".new"), blob)
  }
  if script.starts_with("set -eu\nrm -rf ") {
    for gone in shell_words(after_first(script, "rm -rf ")) {
      for known in table(out, "state_files").keys() {
        if known == gone or known.starts_with(gone + "/") {
          out = dropped(out, "state_files", known)
        }
      }
    }
  }
  out
}

type Cut = {head: Str, tail: Str}

# The text before marker and the text after it, or all the text and nothing when the marker is absent.
pure cut_at(textual: Str, marker: Str) -> Cut {
  guard let at = textual.find(marker) else {
    return Cut(head: textual, tail: "")
  }
  Cut(head: textual.byte_slice(0, length: at), tail: textual.byte_slice(at + marker.byte_len(), length: textual.byte_len() - at - marker.byte_len()))
}

# The text a quoted shell word holds and what follows it; the word starts at the text's first character.
pure cut_quoted(textual: Str) -> Cut {
  var body = ""
  var rest = textual.byte_slice(1, length: textual.byte_len() - 1)
  while true {
    guard let at = rest.find("'") else {
      return Cut(head: body + rest, tail: "")
    }
    body += rest.byte_slice(0, length: at)
    let after_quote = rest.byte_slice(at + 1, length: rest.byte_len() - at - 1)
    if after_quote.starts_with("\"'\"'") {
      body += "'"
      rest = after_quote.byte_slice(4, length: after_quote.byte_len() - 4)
      continue
    }
    return Cut(head: body, tail: after_quote)
  }
  Cut(head: body, tail: "")
}

## Whether a script is a batch the engine runs in one call.
export pure is_batch(script: Str) -> Bool {
  script.starts_with("set -u\nd=$(mktemp -d)")
}

# The parts of a batch script: name, seconds, observes, templated, required and the script each runs.
pure unbatch(script: Str) -> List[Map[Any]] {
  var out: List[Map[Any]] = []
  var rest = cut_at(script, "\n}\n").tail
  while rest.starts_with("part ") {
    let name = cut_at(rest.byte_slice(5, length: rest.byte_len() - 5), " ")
    let seconds = cut_at(name.tail, " ")
    let observes = cut_at(seconds.tail, " ")
    let templated = cut_at(observes.tail, " ")
    let quoted = if templated.tail.starts_with("'") { cut_quoted(templated.tail) } else { cut_at(templated.tail, " ") }
    let stop = cut_at(quoted.tail, "\n")
    let item: Map[Any] = {name: name.head, seconds: seconds.head.parse_int() ?? 0, observes: observes.head == "1", templated: templated.head == "1", required: stop.head.trim() == "|| exit 0", script: quoted.head}
    out += [item]
    rest = stop.tail
  }
  out
}

# One part's frame as the batch script prints it.
pure framed(name: Str, code: Str, out: Str, err: Str) -> Str {
  f"@@iac {name} {code} {out.byte_len()} {err.byte_len()}\n{out}{err}\n"
}

## Run a batch script as its parts would run on a real target: each part through run_one, the framing the script prints, and the stop after a required part fails.
export proc run_batch(runner: lifecycle.Run, hosts: Map[inventory.Host], host: inventory.Host, script: Str) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  var release = ""
  var printed = ""
  for item in unbatch(script) {
    var command = text(item, "script") ?? ""
    if lifecycle.field(item, "templated") == true {
      command = command.replace("{release}", with: release)
    }
    var code = "0"
    var out = ""
    var err = ""
    match runner(hosts, host, command, lifecycle.int_of(lifecycle.field(item, "seconds")), null) {
      Ok(result) => {
        out = result.stdout
      }
      Err(error) => {
        let detail = after_first(error.message, f"{host.id}: ")
        if detail.starts_with("command exited ") {
          let words = detail.words()
          code = without_suffix(words[2], ":")
          err = after_first(detail, ": ")
        } else if detail.starts_with("timed out after ") {
          code = "timeout"
        } else {
          return Err(error)
        }
      }
    }
    printed += framed(text(item, "name") ?? "", code, out, err)
    if lifecycle.field(item, "observes") == true and code == "0" {
      let first = before_first(out, "\n").trim()
      release = if first.starts_with("releases/") { first.byte_slice(9, length: first.byte_len() - 9) } else { "" }
    }
    if lifecycle.field(item, "required") == true and code != "0" {
      return ok(printed)
    }
  }
  ok(printed)
}

## Run a script on the fake target; a batch runs as its parts.
export proc run_script(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if is_batch(script) {
    return run_batch(run_script, hosts, host, script)
  }
  run_one(hosts, host, script, timeout, stdin)
}

## Count one transport call in the file IAC_FAKE_TALLY names, then run the script on the fake target.
export proc counted_run(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  if let Err(error) = count_call() {
    return Err(transport.failed(host.id, error.message))
  }
  run_script(hosts, host, script, timeout, stdin)
}

## Record one transport call in the tally file.
export proc count_call() [env, fs, error] -> Result[Unit, Error] {
  let tally = fp"{env.get("IAC_FAKE_TALLY") ?? ""}"
  tally.write((tally.read_text() ?? "") + "x")?
  Ok()
}

## The transport calls counted so far.
export proc calls_counted() [env, fs] -> Int {
  let tally = fp"{env.get("IAC_FAKE_TALLY") ?? ""}"
  (tally.read_text() ?? "").byte_len()
}

## A link to the fake target that counts its transport calls.
export pure counted_link() -> lifecycle.Link {
  lifecycle.Link(hosts: {}, run: counted_run, upload: upload, download: download, clock: clock, pause: pause, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
}

# Run one script on the fake target.
proc run_one(hosts: Map[inventory.Host], host: inventory.Host, script: Str, timeout: Int, stdin: Str?) [env, fs, process, time, error] -> Result[transport.CommandResult, transport.TransportError] {
  var state = load_for(host)?
  if lifecycle.truthy(lifecycle.field(state, "dead")) {
    return refuse(host, "the controller crashed")
  }
  let crash = text(state, "crash_on")
  if crash != null and (crash ?? "") in script {
    state["dead"] = true
    save_for(host, state)?
    exit CRASHED
  }
  if "getent " in script or "stat -c '%U:%G %a'" in script {
    state = appended(state, "calls", script)
    state = prepared(state, script)
    save_for(host, state)?
    return ok(text(state, "prepare_out") ?? "")
  }
  if "/deploy/state" in script {
    for rule in lifecycle.tables(lifecycle.field(state, "state_refusals")) {
      if (lifecycle.field_text(rule, "needle") ?? "") in script and (lifecycle.field_text(rule, "stdin") ?? "") in (stdin ?? "") {
        return refuse(host, lifecycle.field_text(rule, "detail") ?? "")
      }
    }
    state = state_script(state, script, stdin)
    if !script.starts_with("set -eu\nrm -rf ") {
      save_for(host, state)?
      return ok(text(state, "state_out") ?? "")
    }
  }
  state = appended(state, "calls", script)
  let timing: Map[Any] = {script: script, timeout: timeout}
  state = appended(state, "timeouts", timing)
  let handled = handle(state, host, script)
  save_for(host, handled.state)?
  match handled.failure {
    null => ok(handled.stdout)
    detail => refuse(host, detail ?? "")
  }
}

type Handled = {state: Map[Any], stdout: Str, failure: Str?}

pure answer(state: Map[Any], stdout: Str) -> Handled {
  Handled(state:, stdout:, failure: null)
}

pure failure(state: Map[Any], detail: Str) -> Handled {
  Handled(state:, stdout: "", failure: detail)
}

pure verified(state: Map[Any], script: Str) -> Handled {
  let tree = before_first(after_first(script, "target="), "/\"")
  let manifest = first_word(after_first(script, "done < "))
  var available: Map[Any] = {}
  var links: Map[Any] = {}
  if tree.ends_with("/tree") {
    for entry in lifecycle.tables(lifecycle.field(state, "descriptor_files")) {
      available[lifecycle.field_text(entry, "path") ?? ""] = entry
    }
    links = table(state, "tree_links")
  } else {
    let release = after_first(tree, "/releases/")
    for entry in lifecycle.tables(lifecycle.field(table(state, "releases"), release)) {
      available[lifecycle.field_text(entry, "path") ?? ""] = entry
    }
    links = lifecycle.table_of(lifecycle.field(table(state, "release_links"), release)) ?? {}
  }
  var problems: List[Str] = []
  for line in (decoded(lifecycle.field(table(state, "blobs"), manifest)).utf8() ?? "").lines() {
    if line.starts_with("l ") {
      let rest = after_first(line, "l ")
      let want = before_first(rest, " ")
      let where = after_first(rest, " ")
      if lifecycle.field_text(links, where) != want {
        problems += [f"link {where}"]
      }
      continue
    }
    let parts = line.split(" ")
    let digest = parts[2]
    let where = after_first(after_first(after_first(line, " "), " "), " ")
    let entry = lifecycle.table_of(lifecycle.field(available, where))
    if entry == null {
      problems += [f"absent {where}"]
    } else if lifecycle.field_text(entry ?? {}, "sha256") != digest {
      problems += [f"digest {where}"]
    }
  }
  if !problems.is_empty() {
    return failure(state, "command exited 4: " + problems.join("; "))
  }
  answer(state, "verified\n")
}

pure handle(state: Map[Any], host: inventory.Host, script: Str) -> Handled {
  var target = state
  if lifecycle.truthy(lifecycle.field(target, "blackout")) {
    return failure(target, "injected network loss")
  }
  var rules: List[Any] = []
  var injected: Str? = null
  var matched = false
  for rule in lifecycle.tables(lifecycle.field(target, "inject")) {
    let needle = lifecycle.field_text(rule, "needle") ?? ""
    let during = lifecycle.field_text(rule, "current")
    var kept = rule
    if !matched and needle in script and (during == null or during == text(target, "current")) {
      matched = true
      let skip = lifecycle.int_of(lifecycle.field(rule, "skip"))
      if skip > 0 {
        kept["skip"] = skip - 1
      } else {
        injected = lifecycle.field_text(rule, "detail") ?? "injected failure"
        kept["times"] = lifecycle.int_of(lifecycle.field(rule, "times")) - 1
      }
    }
    if lifecycle.int_of(lifecycle.field(kept, "times")) != 0 {
      rules += [kept]
    }
  }
  target["inject"] = rules
  if injected != null {
    return failure(target, injected ?? "")
  }
  let lock = text(target, "lock")
  if "deploy/lock" in script and "rmdir" in script {
    if lock != null and f"'{lock ?? ""}'" in script {
      target["lock"] = null
    }
    return answer(target, "")
  }
  if "mkdir" in script and "deploy/lock" in script {
    let run_id = before_first(after_first(script, "printf '%s' '"), "'")
    let owner = unquoted(before_first(after_first(script, "lock/run\n  printf '%s' "), " > "))
    if lock != null and lock != run_id {
      return answer(target, "held\n")
    }
    if lock == run_id {
      return answer(target, "resumed\n" + (text(target, "owner") ?? ""))
    }
    target["lock"] = run_id
    target["owner"] = owner
    return answer(target, "locked\n")
  }
  if "deploy/lock/owner" in script and script.starts_with("set -eu\nprintf ") {
    target["owner"] = unquoted(before_first(after_first(script, "printf '%s' "), " > "))
    return answer(target, "")
  }
  let current = text(target, "current")
  if "readlink" in script and "current" in script {
    let link = if current == null { "missing\n" } else { f"releases/{current ?? ""}\n" }
    if "for path in" not in script {
      return answer(target, link)
    }
    var lines = [rstrip(link)]
    for chunk in before_first(after_first(script, "for path in"), ";").words() {
      lines += [f"{lifecycle.field_text(table(target, "configs"), chunk) ?? "missing"} {chunk}"]
    }
    return answer(target, lines.join("\n") + "\n")
  }
  if "releases/order" in script and "grep -v" in script {
    let release = before_first(after_first(script, "grep -v \"^"), "$\"")
    target["order"] = [entry for entry in names(target, "order") if entry != release] + [release]
    return answer(target, "")
  }
  if "releases/order" in script and script.trim().starts_with("set -eu\ncat ") {
    let order = names(target, "order")
    return answer(target, if order.is_empty() { "" } else { order.join("\n") + "\n" })
  }
  if "for path in" in script {
    var lines: List[Str] = []
    for chunk in before_first(after_first(script, "for path in"), ";").words() {
      lines += [f"{lifecycle.field_text(table(target, "configs"), chunk) ?? "missing"} {chunk}"]
    }
    return answer(target, lines.join("\n") + "\n")
  }
  if "while read -r kind a b c" in script {
    return verified(target, script)
  }
  let blobs = table(target, "blobs")
  if "sha256sum <" in script {
    let where = unquoted(first_word(after_first(script, "sha256sum <")))
    let blob = lifecycle.field(blobs, where)
    if blob != null {
      return answer(target, lifecycle.sha256_hex(decoded(blob)) + "\n")
    }
    return answer(target, (lifecycle.field_text(table(target, "configs"), where) ?? "missing") + "\n")
  }
  if "wc -c <" in script {
    let where = first_word(after_first(script, "wc -c <"))
    return answer(target, f"{decoded(lifecycle.field(blobs, where)).len()}\n")
  }
  if "tar -xzf" in script {
    if "/releases/" in script {
      let release = first_word(after_first(script, "/releases/"))
      target = with_release(target, release, lifecycle.items(lifecycle.field(target, "descriptor_files")))
      target = put(target, "release_links", release, table(target, "tree_links"))
      target = appended(target, "release_extractions", release)
    }
    return answer(target, "")
  }
  if "if [ -d " in script and "releases" in script {
    let release = before_first(after_first(script, "releases/"), "]").trim()
    return answer(target, if release in table(target, "releases") { "present\n" } else { "absent\n" })
  }
  if ".new" in script and "mv -f" in script and "chmod" in script {
    let moved = after_first(script, "mv -f ").words()
    let staged = moved[0]
    let where = moved[1]
    if where in names(target, "fail_put") {
      return failure(target, f"command exited 1: cannot write {where}")
    }
    let mode = first_word(after_first(script, "chmod "))
    let blob = decoded(lifecycle.field(blobs, staged))
    target = put(target, "configs", where, lifecycle.sha256_hex(blob))
    target = put(target, "file_text", where, [mode, blob.utf8() ?? ""])
    return answer(target, "")
  }
  if "stat -L -c %a" in script and "if [ -f " in script {
    let where = before_first(after_first(script, "if [ -f "), " ]")
    let kept = lifecycle.items(lifecycle.field(table(target, "file_text"), where))
    if kept.len() == 2 {
      return answer(target, f"{lifecycle.text_of(kept[0]) ?? ""}\n{lifecycle.text_of(kept[1]) ?? ""}")
    }
    return answer(target, "missing")
  }
  if script.starts_with("set -eu\nrm -f ") and "releases/" not in script {
    let where = first_word(after_first(script, "rm -f "))
    target = dropped(target, "configs", where)
    target = dropped(target, "file_text", where)
    return answer(target, "")
  }
  if "then rm -f" in script and "/current; fi" in script {
    target["current"] = null
    return answer(target, "")
  }
  if "ln -s releases/" in script {
    target["current"] = first_word(after_first(script, "ln -s releases/"))
    return answer(target, "")
  }
  if "ls -1" in script and "releases" in script {
    let listed = names(target, "release_keys")
    var reversed: List[Str] = []
    var at = listed.len() - 1
    while at >= 0 {
      reversed += [listed[at]]
      at -= 1
    }
    return answer(target, reversed.join("\n") + "\n")
  }
  if script.starts_with("set -eu\nrm -rf ") and "releases/" in script {
    let release = first_word(after_first(script, "releases/"))
    target = dropped(target, "releases", release)
    target["release_keys"] = [name for name in names(target, "release_keys") if name != release]
    return answer(target, "")
  }
  if script.starts_with("set -eu\nrm -rf ") or script.starts_with("set -eu\nmkdir -p ") {
    return answer(target, "")
  }
  if "rc-update add " in script {
    return answer(appended(target, "restarts", "enable:" + first_word(after_first(script, "rc-update add "))), "")
  }
  if script.starts_with("set -eu\nchmod 600 ") {
    return answer(appended(target, "private", shell_words(after_first(script, "chmod 600 "))[0]), "")
  }
  if script.starts_with("set -eu\nmv -f ") {
    let words = shell_words(after_first(script, "mv -f "))
    if words[0] in names(target, "private") {
      target = appended(target, "private", words[1])
    }
    let blob = lifecycle.field(blobs, words[0])
    target = dropped(target, "blobs", words[0])
    target = put(target, "blobs", words[1], blob)
    return answer(appended(target, "restarts", "moved"), "")
  }
  if script.starts_with("rm -f ") and ".iac-" in script {
    return answer(dropped(target, "blobs", shell_words(script)[2]), "")
  }
  if script.starts_with("umask 077\n") {
    let parts = rstrip(script).split("\n")
    if parts[1] == "export-fails" {
      return failure(target, "command exited 1: disk full")
    }
    target = put(target, "blobs", "/var/lib/synth/auth.db", encoded(bytes.from_text(lifecycle.field_text(target, "export_bytes") ?? "export-bytes")))
    target = appended(target, "private", shell_words(parts[2])[2])
    return answer(target, "backup ok\n")
  }
  if script == "settle-auth" {
    return answer(appended(target, "restarts", "settled"), "")
  }
  if script == "import-auth" {
    target["restored"] = lifecycle.field(blobs, "/var/lib/synth/auth.db")
    return answer(target, "restore ok\n")
  }
  let failing = names(target, "fail_restart")
  if script.starts_with("set -eu\necho 0 >/proc/self/oom_score_adj\nsite-restart ") {
    let service = shell_words(after_first(script, "site-restart "))[0]
    if service in failing {
      return failure(target, f"command exited 1: {service} failed to start")
    }
    target["probe_down"] = false
    return answer(appended(target, "restarts", "site:" + service), "")
  }
  let trimmed = rstrip(script)
  if "rc-service " in script and trimmed.ends_with(" stop") {
    return answer(appended(target, "restarts", "stop:" + first_word(after_first(script, "rc-service "))), "")
  }
  if "rc-service " in script and trimmed.ends_with(" start") {
    target["probe_down"] = false
    return answer(appended(target, "restarts", "start:" + first_word(after_first(script, "rc-service "))), "")
  }
  if "rc-service " in script and "restart" in script {
    let service = first_word(after_first(script, "rc-service "))
    if service in failing {
      return failure(target, f"command exited 1: {service} failed to start")
    }
    target["probe_down"] = false
    return answer(appended(target, "restarts", service), "")
  }
  let down = lifecycle.truthy(lifecycle.field(target, "probe_down"))
  let healthy = text(target, "healthy")
  let unhealthy = healthy != null and current != healthy
  if script.starts_with("probe-release") {
    if down or unhealthy {
      return failure(target, "command exited 1: probe refused")
    }
    let body: Map[Any] = {ok: true, release: or_else(text(target, "reported"), current)}
    return answer(target, (json.encode(body) ?? "") + "\n")
  }
  if script == "probe-service" {
    let slow = lifecycle.int_of(lifecycle.field(target, "slow_probes"))
    if slow > 0 {
      target["slow_probes"] = slow - 1
      return failure(target, "command exited 56: connection reset")
    }
    let output = text(target, "probe_output")
    if output == null or down or unhealthy {
      return failure(target, "command exited 1: probe refused")
    }
    return answer(target, output ?? "")
  }
  failure(target, f"unexpected script: {check_repr(script)}")
}

pure check_repr(script: Str) -> Str {
  let head = if script.count_chars() > 80 { script[..80] } else { script }
  "'" + head.replace("\n", with: "\\n") + "'"
}

## Upload a local file to the fake target.
export proc upload(hosts: Map[inventory.Host], host: inventory.Host, source: Path, destination: Str, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  var state = load_for(host)?
  if lifecycle.truthy(lifecycle.field(state, "dead")) {
    return Err(transport.failed(host.id, "the controller crashed"))
  }
  guard let data = source.read_bytes() else { |error|
    return Err(transport.failed(host.id, error.message))
  }
  if "/deploy/state/" in destination {
    save_for(host, put(state, "state_files", destination, encoded(data)))?
    return Ok()
  }
  state = appended(state, "calls", f"upload {destination}")
  let blob = or_else(lifecycle.field(state, "upload_override"), encoded(data))
  save_for(host, put(state, "blobs", destination, blob))?
  Ok()
}

## Download a file from the fake target.
export proc download(hosts: Map[inventory.Host], host: inventory.Host, source: Str, destination: Path, timeout: Int) [env, fs, process, time, error] -> Result[Unit, transport.TransportError] {
  var state = load_for(host)?
  if lifecycle.truthy(lifecycle.field(state, "dead")) {
    return Err(transport.failed(host.id, "the controller crashed"))
  }
  state = appended(state, "calls", f"download {source}")
  save_for(host, state)?
  let kept = lifecycle.field(table(state, "state_files"), source)
  if kept != null {
    write_for(host, destination, decoded(kept))?
    return Ok()
  }
  let blob = lifecycle.field(table(state, "blobs"), source)
  if blob == null {
    return Err(transport.failed(host.id, "command exited 1: no such file"))
  }
  write_for(host, destination, decoded(or_else(lifecycle.field(state, "download_override"), blob)))?
  Ok()
}

## The fake target's clock in milliseconds.
export proc clock() [env, fs, process, time, error] -> Result[Int, Error] {
  Ok(lifecycle.int_of(lifecycle.field(load()?, "now_ms")))
}

## Advance the fake target's clock.
export proc pause(ms: Int) [env, fs, process, time, error] -> Result[Unit, Error] {
  var state = load()?
  state["now_ms"] = lifecycle.int_of(lifecycle.field(state, "now_ms")) + ms
  save(appended(state, "pauses", ms))?
  Ok()
}

## Record an emitted marker as [id, version, message] and its time in emitted_at; the state's emit_mode makes it deliver (ok), reject (reject, or reject:SUFFIX for markers whose id ends in SUFFIX) or stay pending (down).
export proc emit(service: Str, origin: Str, marker: lifecycle.Marker) [env, fs, net, process, time, error] -> Result[Unit, lifecycle.MarkerError] {
  guard let state = load() else { |error|
    return Err(lifecycle.MarkerError.Undelivered(message: error.message))
  }
  let mode = text(state, "emit_mode") ?? "ok"
  if mode == "reject" or (mode.starts_with("reject:") and marker.id.ends_with(mode.byte_slice(7, length: mode.byte_len() - 7))) {
    return Err(lifecycle.MarkerError.Rejected(message: "Stats refused the marker with 409"))
  }
  if mode == "down" {
    return Err(lifecycle.MarkerError.Undelivered(message: "Stats is unreachable"))
  }
  if let Err(error) = save(appended(appended(state, "emitted", [marker.id, marker.version, marker.message]), "emitted_at", marker.at_ms)) {
    return Err(lifecycle.MarkerError.Undelivered(message: error.message))
  }
  Ok()
}

## A link to the fake target.
export pure link() -> lifecycle.Link {
  lifecycle.Link(hosts: {}, run: run_script, upload: upload, download: download, clock: clock, pause: pause, probe_retry_ms: lifecycle.PROBE_RETRY_MS)
}

## A marker sink that records markers in the fake target's state.
export pure markers() -> lifecycle.Markers {
  lifecycle.Markers(service: "synth", origin: "http://stats.invalid", emit: emit)
}

## The local host the fake target stands for.
export pure host() -> inventory.Host {
  inventory.Host(
    id: "proof",
    lifecycle: "static",
    retiring: false,
    reconcile: [],
    memory_reserved: null,
    cpu_lanes: null,
    disk_free_min: null,
    kind: "external",
    managed: true,
    transport: "local",
    init: "openrc",
    elevate: "none",
    tailnet: null,
    placement: null,
    provisioner_profile: "server",
    provisioner_revision: "dddddddddddddddddddddddddddddddddddddddd",
    ssh: null,
    ssh_config: null,
    ssh_host: null,
    port: null,
    key_reference: null,
    known_hosts_reference: null,
    host_key_alias: null,
    runner: null,
    jump: null,
    container: null,
    cloud: null,
  )
}

## A failure the fake target answers to scripts containing needle while current is the given release (any release when null): after skip matches, times times (forever when negative).
export pure inject(state: Map[Any], needle: Str, detail: Str, current: Str? = null, skip = 0, times = 1) -> Map[Any] {
  let rule: Map[Any] = {needle: needle, detail: detail, current: current, skip: skip, times: times}
  appended(state, "inject", rule)
}

## A digest of 64 b's, the digest of the default fixture file.
export const DIGEST = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

## A release tree file entry.
export pure file_entry(where = "tansu", mode = "0755", digest = DIGEST, size = 8) -> Map[Any] {
  {path: where, mode: mode, sha256: digest, bytes: size}
}

## A release tree symlink entry.
export pure link_entry(where: Str, target: Str) -> Map[Any] {
  {path: where, link: target}
}

## The tree digest of release entries.
export pure tree_digest(entries: List[Map[Any]]) -> Str {
  var files: List[records.DescriptorFile] = []
  for entry in entries {
    let where = lifecycle.field_text(entry, "path") ?? ""
    let target = lifecycle.field_text(entry, "link")
    if target != null {
      let encoded_link = bytes.from_text(target ?? "")
      files += [records.DescriptorFile(path: where, mode: "0777", sha256: lifecycle.sha256_hex(encoded_link), bytes: encoded_link.len(), link: target)]
    } else {
      files += [records.DescriptorFile(path: where, mode: lifecycle.field_text(entry, "mode") ?? "", sha256: lifecycle.field_text(entry, "sha256") ?? "", bytes: lifecycle.int_of(lifecycle.field(entry, "bytes")), link: null)]
    }
  }
  records.tree_sha256(files)
}

## An artifact descriptor and its archive.
export type Fixture = {descriptor: records.Descriptor, bundle: Path}

## Write a release's archive and descriptor under directory and load the descriptor; the archive bytes name the release and its entries.
export proc fixture(directory: Path, release: Str, entries: List[Map[Any]], workload = "tansu", environment = "disposable", kind = "native") [fs, time, error] -> Result[Fixture, Error] {
  directory.mkdir(parents: true)?
  let bundle = fp"{directory}/release.tar.gz"
  let data = bytes.from_text(f"archive {release} {json.encode(entries)?}")
  bundle.write(data)?
  let packed: Map[Any] = {path: "release.tar.gz", sha256: lifecycle.sha256_hex(data), bytes: data.len()}
  let entry: Map[Any] = {executable: "tansu"}
  let values: Map[Any] = {vars: {PORT: "8080"}, secrets: ["DEPOT_TOKEN"]}
  let document: Map[Any] = {
    schema: 2,
    workload: workload,
    environment: environment,
    kind: kind,
    source_revision: release + "aaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    release: release,
    archive: packed,
    tree_sha256: tree_digest(entries),
    files: entries,
    entry: entry,
    values: values,
    built_at: "2026-12-12T00:00:00Z",
  }
  let where = fp"{directory}/descriptor.json"
  where.write(json.encode(document)?)?
  match records.load_descriptor(where) {
    Ok(descriptor) => Ok(Fixture(descriptor:, bundle:))
    Err(error) => Err(error.failure(error.message))
  }
}

## Set one field of the fake target's state.
export proc update(key: Str, value: Any) [env, fs, error] -> Result[Unit, Error] {
  var state = load()?
  state[key] = value
  save(state)
}

## The probe the native fixtures use.
export const PROBE = records.Probe(command: "probe-service", expect: "ok", timeout: 5, release_field: null)

## A probe that reads the running release from its JSON answer.
export const RELEASE_PROBE = records.Probe(command: "probe-release {release}", expect: "\"ok\":true", timeout: 5, release_field: "release")

## A declared restart command with its own timeout.
export const SITE_RESTART = records.Restart(command: "site-restart {service}", timeout: 900)

## The configuration file the native fixtures render.
export pure config(content = "PORT=8080\n") -> records.ConfigFile {
  records.ConfigFile(path: "/etc/synth.env", content:, mode: "0644")
}

## A native deploy plan of the disposable tansu fixture target.
export proc make_plan(release: Str, run_id: Str, descriptor: records.Descriptor, retain = 2, probe: records.Probe? = null, restart: records.Restart? = null, restart_on_release = true) [fs, error] -> Result[lifecycle.Plan, Error] {
  let inv = inventory.load(fs.cwd()?)?
  let target = records.resolve_target("tansu", "disposable", "threadripper", true, inv)?
  Ok(lifecycle.Plan(
    target:,
    descriptor:,
    root: "/opt/synth",
    run: run_id,
    observed: lifecycle.Observed(current: null, configs: []),
    services: ["synth"],
    config: [config()],
    probe: probe ?? PROBE,
    retain:,
    restart:,
    restart_on_release:,
    account: null,
    secrets: [],
  ))
}

## The workload record a plan deploys.
export pure desired_of(plan: lifecycle.Plan) -> records.Desired {
  records.Desired(
    target: plan.target,
    root: plan.root,
    services: plan.services,
    config: plan.config,
    probe: plan.probe,
    retain: plan.retain,
    selected: null,
    marker_service: null,
    backup: null,
    restart: plan.restart,
    restart_on_release: plan.restart_on_release,
    account: plan.account,
    secrets: plan.secrets,
  )
}

## What the fake target runs now, as a plan observes it.
export proc observed(config: List[records.ConfigFile]) [env, fs, error] -> Result[lifecycle.Observed, Error] {
  let state = load()?
  let digests = table(state, "configs")
  let configs = [lifecycle.ConfigDigest(path: entry.path, digest: lifecycle.field_text(digests, entry.path) ?? "missing") for entry in config] |> sort-by { |found| found.path } |> collect()
  Ok(lifecycle.Observed(current: text(state, "current"), configs:))
}

## Deploy a plan to the fake target as the operator would: settle first, then deploy what it runs now.
export proc deploy(plan: lifecycle.Plan, bundle: Path, state_dir: Path, markers: lifecycle.Markers) [env, fs, net, process, time, error] -> Result[lifecycle.Receipt, Error] {
  if lifecycle.RUN.matches(plan.run) {
    let _ = lifecycle.settle_native(link(), host(), desired_of(plan), state_dir)?
  }
  let bound = {...plan, observed: observed(plan.config)?}
  Ok(lifecycle.deploy(link(), host(), bound, bundle, state_dir, markers)?)
}

## A nested controller: deploy the fixture under FIXTURE as RUN (with the site restart when RESTART is site, CONTENT as its configuration when given, and as an explicit rollback to the previous release when MODE is rollback) to the fake target with STATE as its state directory, until the target crashes it.
export proc crash_deploy(argv: List[Str]) [env, fs, net, process, time, error] -> Result[Unit, Error] {
  let state_dir = fp"{argv[0]}"
  let found = fixture_at(fp"{argv[1]}")?
  let restart = if argv.len() > 3 and argv[3] == "site" { SITE_RESTART } else { null }
  var plan = make_plan(found.descriptor.release, argv[2], found.descriptor, restart:)?
  if argv.len() > 4 and argv[4] != "" {
    plan = {...plan, config: [config(content: argv[4])]}
  }
  if argv.len() > 5 and argv[5] == "rollback" {
    let _ = lifecycle.rollback(link(), host(), desired_of(plan), state_dir, argv[2], observed(plan.config)?, null, no_markers_of())?
    return Ok()
  }
  let _ = deploy(plan, found.bundle, state_dir, no_markers_of())?
  Ok()
}

pure no_markers_of() -> lifecycle.Markers {
  lifecycle.no_markers()
}

## A fixture written earlier.
export proc fixture_at(directory: Path) [fs, time, error] -> Result[Fixture, Error] {
  match records.load_descriptor(fp"{directory}/descriptor.json") {
    Ok(descriptor) => Ok(Fixture(descriptor:, bundle: fp"{directory}/release.tar.gz"))
    Err(error) => Err(error.failure(error.message))
  }
}

## Make the fake target answer a failure; see inject.
export proc fail_on(needle: Str, detail: Str, current: Str? = null, skip = 0, times = 1) [env, fs, error] -> Result[Unit, Error] {
  save(inject(load()?, needle, detail, current:, skip:, times:))
}

## Give the target a configuration file the lifecycle did not write.
export proc adopt(content = "PORT=7070\n") [env, fs, error] -> Result[Unit, Error] {
  var state = load()?
  state = put(state, "configs", "/etc/synth.env", lifecycle.sha256_hex(bytes.from_text(content)))
  state = put(state, "file_text", "/etc/synth.env", ["0644", content])
  save(state)
}

## The mode and text of a configuration file the target holds.
export proc file_text(where: Str) [env, fs, error] -> Result[List[Str], Error] {
  Ok(lifecycle.strings(lifecycle.field(table(load()?, "file_text"), where)))
}

## Make the target refuse to record state: every state script containing needle whose input contains stdin fails with detail.
export proc refuse_state(needle: Str, stdin: Str, detail: Str) [env, fs, error] -> Result[Unit, Error] {
  let rule: Map[Any] = {needle: needle, stdin: stdin, detail: detail}
  save(appended(load()?, "state_refusals", rule))
}

## A state file the target keeps, as text.
export proc state_text(where: Str) [env, fs, error] -> Result[Str?, Error] {
  let kept = lifecycle.field(table(load()?, "state_files"), where)
  if kept == null {
    return Ok(null)
  }
  Ok(decoded(kept).utf8() ?? "")
}

## Replace a state file the target keeps.
export proc put_state_text(where: Str, content: Str) [env, fs, error] -> Result[Unit, Error] {
  save(put(load()?, "state_files", where, encoded(bytes.from_text(content))))
}

## Set an entry of a table field of the state.
export proc put_entry(key: Str, name: Str, value: Any) [env, fs, error] -> Result[Unit, Error] {
  save(put(load()?, key, name, value))
}

## The state with a blob the target keeps set to text.
export pure with_blob(state: Map[Any], where: Str, content: Str) -> Map[Any] {
  put(state, "blobs", where, encoded(bytes.from_text(content)))
}
