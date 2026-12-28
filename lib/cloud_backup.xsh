##! Keep encrypted copies of the engine's state in a directory here or on another machine, and bring one back.
##!
##! A copy is an age file (https://age-encryption.org/v1), made by the pinned `rage` for a public key. Whoever makes copies can therefore not
##! read them, and the state leaves this machine only encrypted.

use cloud
use cloud_budget
use files
use stamp
use transport

## Why a copy could not be made, found or brought back.
export error BackupError = Invalid | Refused | Unreachable | Damaged

## Where copies are kept. An empty host means this machine.
export type Destination = {host: Str, directory: Str}

const PATHS = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH; umask 077; "
const HOST = rx"^[A-Za-z0-9][A-Za-z0-9@._-]*$"
# Such a path needs no quotes in a shell.
const DIRECTORY = rx"^[A-Za-z0-9._/][A-Za-z0-9._/-]*$"
const NAME = rx"^(state|ledger)-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}[.][0-9]{2}[.][0-9]{2}Z-[0-9a-f]{64}[.]age$"
const PUBLIC_KEY = rx"^age1[02-9ac-hj-np-z]{58}$"
const DIGEST = rx"^[0-9a-f]{64}$"

## A destination, as `DIRECTORY` or `HOST:DIRECTORY`.
export pure destination(text: Str) -> Result[Destination, BackupError] {
  let parts = text.split(":", maxsplit: 1)
  let found = if parts.len() == 2 { Destination(host: parts[0], directory: parts[1]) } else { Destination(host: "", directory: text) }
  if (parts.len() == 2 and !HOST.matches(found.host)) or !DIRECTORY.matches(found.directory) {
    return Err(BackupError.Invalid(f"not DIRECTORY or HOST:DIRECTORY, with letters, digits, dots, dashes and slashes only: {text}"))
  }
  Ok(found)
}

const TARGETS: Map[Str] = {
  "Darwin arm64": "aarch64-apple-darwin", "Linux x86_64": "x86_64-unknown-linux-musl", "Linux aarch64": "aarch64-unknown-linux-musl", "Linux arm64": "aarch64-unknown-linux-musl",
}

type Pinned = {url: Str, size: Int, archive: Str, program: Str}

proc pinned(lock: Path) -> Result[Pinned, Error] {
  let host = system.uname()?
  let target = TARGETS.get(f"{host.sysname} {host.machine}") ?? ""
  for line in lock.read_text()?.lines() {
    let words = line.split(" ")
    if words.len() == 6 and words[0] == target and DIGEST.matches(words[3]) and DIGEST.matches(words[4]) { return Ok(Pinned(url: words[1], size: words[2].parse_int()?, archive: words[3], program: words[4])) }
  }
  Err(BackupError.Invalid(f"{lock} has no rage for {host.sysname} {host.machine}"))
}

## The pinned `rage`, fetched the first time. What is in the cache is compared with the lock each time.
export proc rage(lock: Path) -> Result[Path, Error] {
  let wanted = pinned(lock)?
  let cache = Path(env.get_or("XDG_CACHE_HOME", f"{env.get("HOME")?}/.cache")?) / "iac-tools"
  let program = cache / f"rage-{wanted.program}"
  if program.exists()? and hash.sha256(program)?.hex() == wanted.program { return Ok(program) }
  let reply = net.request({method: "GET", url: wanted.url, timeout: 120s, max_body_bytes: wanted.size})?
  if reply.status != 200 { return Err(BackupError.Unreachable(f"{wanted.url}: HTTP {reply.status}")) }
  if hash.sha256(reply.body).hex() != wanted.archive { return Err(BackupError.Damaged(f"{wanted.url} is not what {lock} says")) }
  files.private_directory(cache)?
  let stage = fs.tempdir_in(cache)?
  defer { let _ = stage.close() }
  let unpacked = stage.host_path()? / "unpacked"
  archive.extract(reply.body, unpacked, .Tar, compression: .Xz)?
  for found in fs.files(unpacked) {
    if hash.sha256(found.path)?.hex() != wanted.program { continue }
    found.path.chmod(0o700)?
    found.path.rename(to: program, overwrite: true)?
    return Ok(program)
  }
  Err(BackupError.Damaged(f"{wanted.url} holds no program that {lock} knows"))
}

## Make a key pair: the private key in a new file, and the public one as the answer.
export proc new_key(rage: Path, target: Path) -> Result[Str, Error] {
  if target.exists()? { return Err(BackupError.Refused(f"{target} exists, and copies may depend on it")) }
  # It also writes the public key to its error output.
  let made = run.capture --text $rage keygen
  if !made.status.ok { return Err(BackupError.Refused(f"no key was made: {last(bytes.from_text(made.stderr))}")) }
  let _ = files.write_atomic(target.parent(), target.name(), made.stdout)?
  let public = run.text $rage keygen -y $target
  Ok(public.trim())
}

# The last line that a command wrote about why it failed.
pure last(text: Bytes) -> Str {
  let lines = (text.utf8() ?? "").trim().lines()
  if lines.is_empty() { "no reason given" } else { lines[-1] }
}

# Run a script at the destination, with some input, and return its output. What is damaged need not be text.
proc there(place: Destination, script: Str, input: Bytes) -> Result[Bytes, Error] {
  let local = ["sh", "-c", PATHS + script]
  let argv = if place.host == "" { local } else {
    ["ssh", "-o", "BatchMode=yes", "-o", f"ConnectTimeout={transport.CONNECT_TIMEOUT}", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2", "--", place.host, transport.join(local)]
  }
  let out = run.capture --bytes --timeout=120s @argv < (input)
  if !out.status.ok { return Err(BackupError.Unreachable(f"{shown(place)}: {last(out.stderr)}")) }
  Ok(out.stdout)
}

pure shown(place: Destination) -> Str {
  if place.host == "" { place.directory } else { f"{place.host}:{place.directory}" }
}

pure digest_of(name: Str) -> Str {
  name.split("Z-")[1].split(".")[0]
}

# When the state in a copy last changed, in nanoseconds since 1970.
proc time_of(name: Str) [time] -> Int {
  (stamp.parse(name.byte_slice(6, length: 20).replace(".", with: ":")) ?? 0) * 1000000000
}

# The state in a directory, or null if there is none.
proc state_in(directory: Path) -> Result[cloud.State?, Error] {
  let source = directory / "state.json"
  if !source.exists()? { return Ok(null) }
  Ok(cloud.state_of(source.read_text()?)?)
}

# When the state in a directory last changed.
proc changed(directory: Path) -> Result[Str, Error] {
  stamp.format(fs.stat(directory / "state.json")?.mtime_ns)
}

type Taken = {body: Str, at: Str}

proc taken(directory: Path) -> Result[Taken, Error] {
  if !(directory / "state.json").exists()? { return Err(BackupError.Invalid(f"there is no state in {directory}")) }
  let _held = cloud.locked(directory)?
  let state = state_in(directory)?
  if state == null { return Err(BackupError.Invalid(f"there is no state in {directory}")) }
  Ok(Taken(body: json.encode(state, pretty: true)? + "\n", at: changed(directory)?))
}

## Encrypt the state for a public key, put the copy at the destination, read it back, and only then give it its name, which is returned.
## Names record when the state changed, so late copies of old state retain their original order.
export proc save(rage: Path, directory: Path, place: Destination, public_key: Str) -> Result[Str, Error] {
  seal(rage, place, public_key, .State, directory)
}

enum Kind { State, Ledger }

pure prefix(kind: Kind) -> Str {
  if kind == .State { "state" } else { "ledger" }
}

proc budget(directory: Path) -> Result[Taken, Error] {
  let _held = cloud_budget.locked(directory)?
  let source = directory / "ledger.json"
  if !source.exists()? { return Err(BackupError.Invalid(f"there is no ledger in {directory}")) }
  let ledger = cloud_budget.load(directory)?
  Ok(Taken(body: json.encode(ledger, pretty: true)? + "\n", at: stamp.format(fs.stat(source)?.mtime_ns)?))
}

## Copy the shared budget under its writer lock. Release it before contacting the backup host.
export proc save_ledger(rage: Path, directory: Path, place: Destination, public_key: Str) -> Result[Str, Error] {
  seal(rage, place, public_key, .Ledger, directory)
}

proc seal(rage: Path, place: Destination, public_key: Str, kind: Kind, directory: Path) -> Result[Str, Error] {
  if !PUBLIC_KEY.matches(public_key) { return Err(BackupError.Invalid(f"not a public key of age: {public_key}")) }
  let state = if kind == .State { taken(directory)? } else { budget(directory)? }
  let sealed = run.bytes --timeout=60s $rage --encrypt --armor -r $public_key < (bytes.from_text(state.body))
  let name = f"{prefix(kind)}-{state.at.replace(":", with: ".")}-{hash.sha256(sealed).hex()}.age"
  let partial = f"{place.directory}/.{name}.partial"
  if there(place, f"mkdir -p {place.directory} && cat >{partial} && chmod 400 {partial} && sync {partial} && cat {partial}", sealed)? != sealed {
    return Err(BackupError.Damaged(f"what arrived at {shown(place)} is not what was sent; it was left as .{name}.partial"))
  }
  let _ = there(place, f"mv {partial} {place.directory}/{name} && sync {place.directory}", b"")?
  Ok(name)
}

## The names of the copies at a destination, that of the oldest state first.
export proc list(place: Destination) -> Result[List[Str], Error] {
  Ok([name for name in there(place, f"cd {place.directory} && printf '%s\\n' state-*.age ledger-*.age", b"")?.utf8()?.lines() if NAME.matches(name)] |> sort)
}

proc fetched(place: Destination, name: Str) -> Result[Bytes, Error] {
  if !NAME.matches(name) { return Err(BackupError.Invalid(f"not the name of a copy: {name}")) }
  # A file that the other machine cannot read is as bad as a changed one, and no reason not to look at the next.
  let sealed = there(place, f"cat {place.directory}/{name} || true", b"")?
  if hash.sha256(sealed).hex() != digest_of(name) { return Err(BackupError.Damaged(f"{name} is not what was saved, or cannot be read")) }
  Ok(sealed)
}

## The copies that are no longer what was saved. This needs no key, and does not tell whether one opens them.
export proc damaged(place: Destination, names: List[Str]) -> Result[List[Str], Error] {
  var out: List[Str] = []
  for name in names {
    match fetched(place, name) {
      Ok(_) => {}
      Err(BackupError.Damaged {..}) => { out += [name] }
      Err(failure) => return Err(failure)
    }
  }
  Ok(out)
}

proc opened_copy(rage: Path, place: Destination, name: Str, private_key: Path, kind: Kind) -> Result[Str, Error] {
  if NAME.matches(name) and !name.starts_with(f"{prefix(kind)}-") { return Err(BackupError.Invalid(f"expected a {prefix(kind)} copy")) }
  let sealed = fetched(place, name)?
  let opened = run.capture --text --timeout=60s $rage --decrypt -i $private_key < (sealed)
  if !opened.status.ok { return Err(BackupError.Refused(f"{private_key} does not open {name}: {last(bytes.from_text(opened.stderr))}")) }
  Ok(opened.stdout)
}

## Restore only to an empty recovery location. Replacing a live budget could forget open leases.
export proc restore_ledger(rage: Path, place: Destination, name: Str, directory: Path, private_key: Path) -> Result[Unit, Error] {
  let text = opened_copy(rage, place, name, private_key, .Ledger)?
  let ledger = json.decode(text)?.require(cloud_budget.Ledger)?
  let _held = cloud_budget.locked(directory)?
  if (directory / "ledger.json").exists()? { return Err(BackupError.Refused(f"{directory} already holds a ledger")) }
  cloud_budget.saved(directory, ledger)
}

## A state that was brought back, and the file that now holds the one it replaced.
export type Restored = {state: cloud.State, kept: Path?}

## Bring a copy back. Refuses if the directory has a state that is not certainly an older one of the same resources, and keeps what it replaces.
export proc restore(rage: Path, place: Destination, name: Str, directory: Path, private_key: Path) -> Result[Restored, Error] {
  let text = opened_copy(rage, place, name, private_key, .State)?
  let state = cloud.state_of(text)?
  let _held = cloud.locked(directory)?
  let before = state_in(directory)?
  if before == state { return Ok(Restored(state:, kept: null)) }
  var kept: Path? = null
  if before != null {
    let away = "Move that directory away first if you are sure"
    if !related(before, state) { return Err(BackupError.Refused(f"{directory} has a state of other resources. {away}")) }
    if fs.stat(directory / "state.json")?.mtime_ns >= time_of(name) { return Err(BackupError.Refused(f"the state in {directory} is newer than {name}. {away}")) }
    let there_now = (directory / "state.json").read_text()?
    kept = files.write_atomic(directory, f"replaced-{changed(directory)?.replace(":", with: ".")}-{hash.sha256(bytes.from_text(there_now)).hex()}.json", there_now)?
  }
  let written = files.write_atomic(directory, "state.json", text)?
  # Otherwise a copy of it would pass for a newer state.
  fs.set_times(written, mtime_ns: time_of(name))?
  Ok(Restored(state:, kept:))
}

# Two directories can be about different resources of the same project.
pure related(before: cloud.State, copy: cloud.State) -> Bool {
  if before.project != copy.project { return false }
  let ids = [item.id for item in copy.resources]
  before == cloud.State(project: copy.project, resources: [], intent: null, abandoned: []) or true in [item.id in ids for item in before.resources]
}

## Where the copies of one state directory go, kept in that directory. These are references only: never a key that opens a copy.
export type Setting = {destination: Str, public_key: Str}

const SETTING = "backup.json"

## From now on, keep copies of the state in `directory` at `place`, for `public_key`, after every command that changes it. Refuses a
## destination that cannot be reached now.
export proc enable(directory: Path, place: Str, public_key: Str) -> Result[Unit, Error] {
  let found = destination(place)?
  if !PUBLIC_KEY.matches(public_key) { return Err(BackupError.Invalid(f"not a public key of age: {public_key}")) }
  let _ = there(found, f"mkdir -p {found.directory}", b"")?
  let _ = files.write_atomic(directory, SETTING, json.encode(Setting(destination: place, public_key:), pretty: true)? + "\n")?
  Ok()
}

## Where the copies of the state in `directory` go, or null if that was never set.
export proc setting(directory: Path) -> Result[Setting?, Error] {
  let source = directory / SETTING
  if !source.exists()? { return Ok(null) }
  let found = json.decode(source.read_text()?)?.require(Map[Any])?
  Ok(Setting(destination: found.get("destination")?.require(Str)?, public_key: found.get("public_key")?.require(Str)?))
}

## The digest of the state in `directory`, or "" if it has none, so that a command can tell afterwards whether it changed the state.
export proc digest(directory: Path, ledger = false) -> Result[Str, Error] {
  let source = directory / (if ledger { "ledger.json" } else { "state.json" })
  if !source.exists()? { return Ok("") }
  Ok(hash.sha256(source)?.hex())
}

## What became of the state after a command: whether it changed, and the name of the copy that was saved, null if none is set up.
export type AfterCommand = {changed: Bool, name: Str?}

## Save a copy where the setting says, if the state is no longer the one whose digest was `before`. The `rage` that `lock` pins is
## fetched only then.
export proc kept(lock: Path, directory: Path, before: Str, ledger = false) -> Result[AfterCommand, Error] {
  if digest(directory, ledger: ledger)? == before { return Ok(AfterCommand(changed: false, name: null)) }
  let wanted = setting(directory)?
  if wanted == null { return Ok(AfterCommand(changed: true, name: null)) }
  let kind: Kind = if ledger { .Ledger } else { .State }
  Ok(AfterCommand(changed: true, name: seal(rage(lock)?, destination(wanted.destination)?, wanted.public_key, kind, directory)?))
}

## Check the committed ledger even after a failed command. Keep stdout available for machine-readable results.
export proc finish_ledger(lock: Path, directory: Path, before: Str, status: Int) -> Result[Int, Error] {
  match kept(lock, directory, before, ledger: true) {
    Ok(copy) => {
      if copy.changed and copy.name == null { eprint "budget changed without a backup destination; see tools/cloud_backup.xsh enable-ledger" }
    }
    Err(failure) => {
      eprint f"budget backup failed: {failure.message}. The ledger may already have changed. Retry tools/cloud_backup.xsh save-ledger, not the financial command."
      if status == 0 { return Ok(1) }
    }
  }
  Ok(status)
}
