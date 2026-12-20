use cloud
use cloud_backup
use fake_google

const TRIAL = """
project = "trial-project"
[[resources]]
kind = "network"
location = "global"
name = "iac-trial-net"
[resources.fields]
autoCreateSubnetworks = false
routingConfig = {routingMode = "REGIONAL"}

"""
const FIREWALL = """
[[resources]]
kind = "firewall"
location = "global"
name = "iac-trial-ssh"
[resources.fields]
network = "@network/iac-trial-net"
sourceRanges = ["192.0.2.0/24"]
allowed = [{IPProtocol = "tcp", ports = ["22"]}]

"""
const DAY_NS = 86400000000000

proc rage() -> Result[Path, Error] {
  cloud_backup.rage(fs.cwd()? / "bootstrap/rage.lock")
}

pure here(directory: Path) -> cloud_backup.Destination {
  cloud_backup.Destination(host: "", directory: directory.display())
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

proc go_on(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

proc stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if step == "sent" { Err(cloud_backup.BackupError.Refused("stopped")) } else { Ok() }
}

# While a change is on its way, nobody can copy the state.
proc copy_now(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if step != "sent" { return Ok() }
  let command = ["sh", "bootstrap/pinned", "xsh", "tools/cloud_backup.xsh", "--", "save", env.get("IAC_STATE")?, "/nowhere", env.get("IAC_KEY")?]
  let said = run.capture --text @command
  let _ = Path(env.get("IAC_SEEN")?).write(said.stderr)?
  Ok()
}

proc world(after: cloud.AfterStep) -> cloud.World {
  cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after:)
}

proc schema() -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc planned(google: Path, directory: Path, body: Str) -> Result[cloud.Plan, Error] {
  let wanted = cloud.declared(schema()?, body)?
  env ({IAC_FAKE_GOOGLE: google}) {
    let state = cloud.load(directory, wanted.project)?
    cloud.plan(schema()?, wanted, state, cloud.observe(world(go_on), wanted, state)?)?
  }
}

proc applied(google: Path, directory: Path, body: Str, after: cloud.AfterStep) -> Result[Unit, Error] {
  let plan = planned(google, directory, body)?
  env ({IAC_FAKE_GOOGLE: google}) { cloud.apply(world(after), schema()?, cloud.declared(schema()?, body)?, directory, plan)? }
}

pure message(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

type Kept = {google: Path, state: Path, copies: Path, key: Path, public: Str}
type Context = {core_dir: Path, file: Path, name: Str, temp_root: Path, xsh_bin: Path}

# A state with two resources, a directory for copies, and a key that is thrown away.
proc prepared(ctx: Context) -> Result[Kept, Error] {
  let dir = test.temp_dir(ctx)?
  let google = dir / "google"
  google.mkdir()?
  applied(google, dir / "state", TRIAL + FIREWALL, go_on)?
  Ok(Kept(google:, state: dir / "state", copies: dir / "copies", key: dir / "key.txt", public: cloud_backup.new_key(rage()?, dir / "key.txt")?))
}

proc saved(all: Kept) -> Result[Str, Error] {
  cloud_backup.save(rage()?, all.state, here(all.copies), all.public)
}

proc restored(all: Kept, name: Str, directory: Path) -> Result[cloud.State, Error] {
  cloud_backup.restore(rage()?, here(all.copies), name, directory, all.key)
}

proc aged(directory: Path) -> Result[Unit, Error] {
  fs.set_times(directory / "state.json", mtime_ns: fs.stat(directory / "state.json")?.mtime_ns - DAY_NS)
}

test a_lost_state_is_restored_and_nothing_is_left_to_change { |ctx|
  let all = prepared(ctx)?
  let before = (all.state / "state.json").read_text()?
  let name = saved(all)?
  all.state.remove()?
  # Without the state, the engine no longer knows that these are its own.
  assert "exists" in message(planned(all.google, all.state, TRIAL + FIREWALL))
  let state = restored(all, name, all.state)?
  assert state.resources.len() == 2 and (all.state / "state.json").read_text()? == before
  assert fs.stat(all.state / "state.json")?.mode % 512 == 0o600
  assert cloud.render(planned(all.google, all.state, TRIAL + FIREWALL)?) == "nothing to change"
  # The engine can go on from there, also with deleting.
  applied(all.google, all.state, TRIAL, go_on)?
  assert cloud.load(all.state, "trial-project")?.resources.len() == 1
}

test an_interrupted_change_is_in_the_copy_and_can_be_settled_from_it { |ctx|
  let all = prepared(ctx)?
  assert message(applied(all.google, all.state, TRIAL, stop)) == "stopped"
  assert cloud.load(all.state, "trial-project")?.intent != null
  let before = (all.state / "state.json").read_text()?
  let name = saved(all)?
  all.state.remove()?
  let _ = restored(all, name, all.state)?
  assert (all.state / "state.json").read_text()? == before
  assert env ({IAC_FAKE_GOOGLE: all.google}) { cloud.settle(world(go_on), schema()?, all.state, "trial-project")? }?
  assert cloud.load(all.state, "trial-project")?.intent == null
  assert cloud.render(planned(all.google, all.state, TRIAL)?) == "nothing to change"
}

test only_encrypted_copies_are_kept_and_the_public_key_does_not_open_them { |ctx|
  let all = prepared(ctx)?
  let name = saved(all)?
  let copy = all.copies / name
  let body = copy.read_text()?
  assert body.starts_with("-----BEGIN AGE ENCRYPTED FILE-----") and "iac-trial" not in body and "trial-project" not in body
  assert [found.path.name() for found in fs.files(all.copies, hidden: true)] == [name] and fs.stat(copy)?.mode % 512 == 0o400
  let other = {...all, key: all.key.parent() / "other.txt"}
  let _ = cloud_backup.new_key(rage()?, other.key)?
  assert "does not open" in message(restored(other, name, all.key.parent() / "new"))
  assert !(all.key.parent() / "new/state.json").exists()?
  # A second copy of the same state is a new file.
  (all.copies / "notes.txt").write("")?
  let again = saved(all)?
  assert again != name and cloud_backup.list(here(all.copies))? == ([name, again] |> sort)
}

test the_private_key_is_never_replaced { |ctx|
  let all = prepared(ctx)?
  let before = all.key.read_text()?
  assert "exists" in message(cloud_backup.new_key(rage()?, all.key)) and all.key.read_text()? == before
  assert fs.stat(all.key)?.mode % 512 == 0o600
}

test a_state_that_is_being_changed_is_not_copied { |ctx|
  let all = prepared(ctx)?
  let seen = all.key.parent() / "seen"
  let changed = TRIAL + FIREWALL.replace("\"22\"", with: "\"2222\"")
  env ({IAC_STATE: all.state, IAC_SEEN: seen, IAC_KEY: all.public}) { applied(all.google, all.state, changed, copy_now)? }?
  assert "another command is changing these resources" in seen.read_text()?
  # Nor is one brought back meanwhile.
  let name = saved(all)?
  let held = fs.lock(all.state / "lock", nonblocking: true)?
  assert "another command is changing these resources" in message(restored(all, name, all.state))
  fs.unlock(held)?
  assert restored(all, name, all.state)?.resources.len() == 2
}

test a_newer_or_unrelated_state_is_not_written_over { |ctx|
  let all = prepared(ctx)?
  let name = saved(all)?
  applied(all.google, all.state, TRIAL, go_on)?
  let newer = (all.state / "state.json").read_text()?
  assert "is newer than" in message(restored(all, name, all.state)) and (all.state / "state.json").read_text()? == newer
  # An older one of the same resources is.
  aged(all.state)?
  assert restored(all, name, all.state)?.resources.len() == 2
  # One of another project, and one of other resources in the same project, are not, however old.
  let elsewhere = all.key.parent() / "elsewhere"
  applied(all.google, elsewhere / "b", TRIAL.replace("iac-trial-net", with: "iac-trial-two"), go_on)?
  (elsewhere / "a").mkdir()?
  (elsewhere / "a/state.json").write((all.state / "state.json").read_text()?.replace("\"trial-project\"", with: "\"other-project\""))?
  for directory in [elsewhere / "a", elsewhere / "b"] {
    aged(directory)?
    let there = (directory / "state.json").read_text()?
    assert "has a state of other resources" in message(restored(all, name, directory)), directory.display()
    assert (directory / "state.json").read_text()? == there
  }
  # One that cannot be read may be anything.
  (elsewhere / "a/state.json").write("{")?
  assert restored(all, name, elsewhere / "a") is Err(_) and (elsewhere / "a/state.json").read_text()? == "{"
}

test a_damaged_copy_is_found_and_not_restored { |ctx|
  let all = prepared(ctx)?
  let name = saved(all)?
  let second = saved(all)?
  let place = here(all.copies)
  assert cloud_backup.damaged(place, [name, second])? == []
  (all.copies / name).chmod(0o600)?
  (all.copies / name).write((all.copies / second).read_text()?)?
  assert cloud_backup.damaged(place, cloud_backup.list(place)?)? == [name]
  assert "is not what was saved" in message(restored(all, name, all.state))
  assert "not the name of a copy" in message(restored(all, "../state.json", all.state))
}

# A pretended ssh: notes what it is asked to do, and does it on this machine. With the file `cut` it loses the end of what it is sent.
const SSH = """#!/bin/sh
for last; do :; done
printf '%s\\n' "$*" >>"$FAKE_SSH/asked"
if [ -e "$FAKE_SSH/cut" ]; then head -c 300 | sh -c "$last"; else tee -a "$FAKE_SSH/sent" | sh -c "$last"; fi
"""

test another_machine_gets_only_the_encrypted_state { |ctx|
  let all = prepared(ctx)?
  let fake = all.key.parent() / "fake"
  fake.mkdir()?
  (fake / "ssh").write(SSH)?
  (fake / "ssh").chmod(0o700)?
  let place = cloud_backup.destination(f"backup-host:{all.copies}")?
  env ({PATH: f"{fake}:/usr/bin:/bin", FAKE_SSH: fake}) {
    let name = cloud_backup.save(rage()?, all.state, place, all.public)?
    assert cloud_backup.list(place)? == [name] and cloud_backup.damaged(place, [name])? == []
    let asked = (fake / "asked").read_text()?
    assert false not in ["BatchMode=yes" in line and " -- backup-host sh -c " in line for line in asked.lines()]
    assert (fake / "sent").read_text()? == (all.copies / name).read_text()?
    all.state.remove()?
    assert cloud_backup.restore(rage()?, place, name, all.state, all.key)?.resources.len() == 2
    # What did not arrive whole never gets a name.
    (fake / "cut").write("")?
    assert "is not what was sent" in message(cloud_backup.save(rage()?, all.state, place, all.public))
    (fake / "cut").remove()?
    assert cloud_backup.list(place)? == [name]
  }
}

test nothing_that_a_shell_would_run_is_a_destination { |_ctx|
  for wrong in ["", "host:", ":dir", "-oProxyCommand=id:dir", "host:a b", "host:$(id)", "host:a;id", "a'b", "~/x", "host:-x", "a:b:c"] {
    assert cloud_backup.destination(wrong) is Err(_), wrong
  }
  assert cloud_backup.destination("me@host-1.example.com:.s/iac")? == cloud_backup.Destination(host: "me@host-1.example.com", directory: ".s/iac")
  assert "not a public key" in message(cloud_backup.save(p"/nowhere", p"/nowhere", here(p"/nowhere"), "-o"))
}

test a_program_that_is_not_the_pinned_one_is_not_run { |ctx|
  let dir = test.temp_dir(ctx)?
  let lock = dir / "rage.lock"
  let digest = hash.sha256(b"the real one").hex()
  # Port 1 answers nobody, so nothing can take the place of the wrong one.
  lock.write([f"{target} http://127.0.0.1:1/rage 12 {digest} {digest} 0\n" for target in ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]].join(""))?
  (dir / "iac-tools").mkdir()?
  let program = dir / f"iac-tools/rage-{digest}"
  env ({XDG_CACHE_HOME: dir}) {
    program.write("the real one")?
    assert cloud_backup.rage(lock)? == program
    program.write("another one")?
    assert cloud_backup.rage(lock) is Err(_)
  }
}
