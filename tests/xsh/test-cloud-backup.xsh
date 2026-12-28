use cloud
use cloud_backup
use cloud_budget
use fake_google
use stamp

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
  cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after:, admit: fake_google.admit)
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

proc restored(all: Kept, name: Str, directory: Path) -> Result[cloud_backup.Restored, Error] {
  cloud_backup.restore(rage()?, here(all.copies), name, directory, all.key)
}

proc changed_at(directory: Path) -> Result[Int, Error] {
  Ok(fs.stat(directory / "state.json")?.mtime_ns)
}

proc aged(directory: Path) -> Result[Unit, Error] {
  fs.set_times(directory / "state.json", mtime_ns: changed_at(directory)? - DAY_NS)
}

test credit_changes_keep_encrypted_copies_and_failed_delivery_is_retryable { |ctx|
  let all = prepared(ctx)?
  let home = all.key.parent()
  let cache = env.get_or("XDG_CACHE_HOME", f"{env.get("HOME")?}/.cache")?
  let backup = ["sh", "bootstrap/pinned", "xsh", "tools/cloud_backup.xsh", "--"]
  let cloud = ["sh", "bootstrap/pinned", "xsh", "tools/cloud.xsh", "--"]
  let day = cloud_budget.month_after(cloud_budget.month_of(stamp.now_seconds()))
  env ({HOME: home, XDG_CACHE_HOME: cache, GOOGLE_OAUTH_ACCESS_TOKEN: "none"}) {
    let enabled = run.capture --text @backup enable-ledger $all.copies $all.public
    assert enabled.status.ok, enabled.stderr
    let first = run.capture --text @cloud budget credit tester 250.00 f"{day}-01" fixture
    assert first.status.ok, first.stderr
    let place = here(all.copies)
    let names = cloud_backup.list(place)?
    assert names.len() == 1
    let recovered = home / "first"
    cloud_backup.restore_ledger(rage()?, place, names[0], recovered, all.key)?
    assert cloud_budget.load(recovered)? == cloud_budget.load(cloud_budget.place()?)?
    let status = run.capture --text @cloud budget status
    assert status.status.ok and cloud_backup.list(place)? == names
    let moved = home / "moved"
    all.copies.rename(to: moved)?
    all.copies.write("blocked")?
    let second = run.capture --text @cloud budget credit tester 240.00 f"{day}-01" fixture
    assert !second.status.ok and "save-ledger" in second.stderr, second.stderr
    all.copies.rename(to: home / "blocker")?
    moved.rename(to: all.copies)?
    let copied = run.capture --text @backup save-ledger
    assert copied.status.ok, copied.stderr
    let latest = home / "second"
    cloud_backup.restore_ledger(rage()?, place, copied.stdout.trim(), latest, all.key)?
    assert cloud_budget.load(latest)? == cloud_budget.load(cloud_budget.place()?)?
    assert cloud_budget.load(latest)? != cloud_budget.load(recovered)?
    let recorded = run.capture --text sh bootstrap/pinned xsh tools/compute.xsh -- credits record --provider aws --amount 90USD --expires f"{day}-01" --who tester --source fixture
    assert recorded.status.ok, recorded.stderr
    assert cloud_backup.list(place)?.len() == 3
    assert cloud_backup.finish_ledger(fs.cwd()? / "bootstrap/rage.lock", cloud_budget.place()?, "", 7)? == 7
    assert cloud_backup.list(place)?.len() == 4
    let enabled_again = run.capture --text @backup enable-ledger $all.copies $all.public
    assert enabled_again.status.ok, enabled_again.stderr
    assert enabled_again.stdout.trim() in cloud_backup.list(place)?
    assert cloud_backup.list(place)?.len() == 5
  }?
}

test ledger_recovery_preserves_open_leases_and_refuses_overwrites { |ctx|
  let all = prepared(ctx)?
  let place = here(all.copies)
  let source = all.key.parent() / "budget"
  let target = all.key.parent() / "recovered"
  assert cloud_backup.save_ledger(rage()?, source, place, all.public) is Err(_)
  let lease = cloud_budget.Lease(provider: cloud_budget.GOOGLE, campaign: "build", worker: null,
    directory: "trial", project: "trial-project", kind: "instance", location: "zones/us-west1-b",
    name: "worker", machine: "n4a-standard-8", architecture: "aarch64", list: 31, most: 31,
    since: 100, until: 200, ends: true, released: null)
  let credit = cloud_budget.Credit(provider: cloud_budget.GOOGLE, plan: null, who: "trial", recorded: 100, nanos: 120, expires: 300, source: "fixture")
  let report = cloud_budget.Reported(provider: cloud_budget.GOOGLE, month: "2026-12", read: 110, through: 107, gross: 20, free: 1, credits: 3, charged: 16)
  let original = cloud_budget.Ledger(leases: [lease], credits: [credit], reported: [report])
  cloud_budget.saved(source, original)?
  let name = cloud_backup.save_ledger(rage()?, source, place, all.public)?
  let state = saved(all)?
  let names = cloud_backup.list(place)?
  assert names.len() == 2 and name in names and state in names and cloud_backup.damaged(place, names)? == []
  assert restored(all, name, target) is Err(_)
  assert cloud_backup.restore_ledger(rage()?, place, state, target, all.key) is Err(_)
  cloud_backup.restore_ledger(rage()?, place, name, target, all.key)?
  assert cloud_budget.load(target)? == original
  let active = cloud_budget.Ledger(leases: [lease], credits: [], reported: [])
  cloud_budget.saved(target, active)?
  assert cloud_backup.restore_ledger(rage()?, place, name, target, all.key) is Err(_)
  assert cloud_budget.load(target)? == active
}

test a_lost_state_is_restored_and_nothing_is_left_to_change { |ctx|
  let all = prepared(ctx)?
  let before = (all.state / "state.json").read_text()?
  let name = saved(all)?
  all.state.remove()?
  # Without the state, the engine no longer knows that these are its own.
  assert "exists" in message(planned(all.google, all.state, TRIAL + FIREWALL))
  let back = restored(all, name, all.state)?
  assert back.state.resources.len() == 2 and back.kept == null and (all.state / "state.json").read_text()? == before
  assert fs.stat(all.state / "state.json")?.mode % 512 == 0o600
  assert cloud.render(planned(all.google, all.state, TRIAL + FIREWALL)?) == "nothing to change"
  # The engine can go on from there, also with deleting.
  applied(all.google, all.state, TRIAL, go_on)?
  assert cloud.load(all.state, "trial-project")?.resources.len() == 1
}

test a_copy_that_an_earlier_engine_made_is_restored { |ctx|
  let all = prepared(ctx)?
  let whole = (all.state / "state.json").read_text()?
  let old = json.encode(json.decode(whole)?)?.replace("\"restart\":null,", with: "")
  assert "restart" in whole and "restart" not in old
  let program = rage()?
  let public = all.public
  let sealed = run.bytes $program --encrypt --armor -r $public < (bytes.from_text(old))
  let name = f"{saved(all)?.split("Z-")[0]}Z-{hash.sha256(sealed).hex()}.age"
  (all.copies / name).write(sealed)?
  all.state.remove()?
  let _ = restored(all, name, all.state)?
  assert json.encode(cloud.load(all.state, "trial-project")?, pretty: true)? + "\n" == whole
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
  assert env ({IAC_FAKE_GOOGLE: all.google}) { cloud.settle(world(go_on), schema()?, all.state, "trial-project")? != null }?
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
  assert restored(all, name, all.state)?.state.resources.len() == 2
}

test a_newer_or_unrelated_state_is_not_written_over { |ctx|
  let all = prepared(ctx)?
  let name = saved(all)?
  applied(all.google, all.state, TRIAL, go_on)?
  let newer = (all.state / "state.json").read_text()?
  assert "is newer than" in message(restored(all, name, all.state)) and (all.state / "state.json").read_text()? == newer
  # Nor is one that changed later in the same second, or at its start, because the copy's name has no more than that.
  let second = changed_at(all.state)? / 1000000000 * 1000000000
  let other = all.key.parent() / "other"
  other.mkdir()?
  (other / "state.json").write(newer)?
  let late = {...all, state: other}
  for part in [0, 900000000] {
    fs.set_times(other / "state.json", mtime_ns: second)?
    let named = cloud_backup.save(rage()?, other, here(all.copies), all.public)?
    applied(all.google, all.state, TRIAL + FIREWALL, go_on)?
    fs.set_times(all.state / "state.json", mtime_ns: second + part)?
    assert "is newer than" in message(restored(late, named, all.state)), f"{part}"
    applied(all.google, all.state, TRIAL, go_on)?
  }
  # An older one of the same resources is, and it is kept.
  aged(all.state)?
  let old = changed_at(all.state)?
  let before = (all.state / "state.json").read_text()?
  let back = restored(all, name, all.state)?
  assert back.state.resources.len() == 2 and back.kept != null
  let kept = back.kept ?? p"/nowhere"
  assert kept.parent() == all.state and kept.read_text()? == before and kept.name().starts_with(f"replaced-{time.format(old, "%Y-%m-%dT%H.%M.%SZ", utc: true)?}-") and fs.stat(kept)?.mode % 512 == 0o600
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

test a_late_copy_of_an_old_state_is_an_old_one { |ctx|
  let all = prepared(ctx)?
  let first = saved(all)?
  # The state moves to another directory, and is changed there.
  let moved = all.key.parent() / "moved"
  let _ = restored(all, first, moved)?
  assert changed_at(moved)? == changed_at(all.state)? / 1000000000 * 1000000000
  time.sleep(time.millis(1100))?
  applied(all.google, moved, TRIAL, go_on)?
  let newer = (moved / "state.json").read_text()?
  let second = cloud_backup.save(rage()?, moved, here(all.copies), all.public)?
  # Only now is the directory saved that was left behind.
  let late = saved(all)?
  assert "is newer than" in message(restored(all, late, moved)) and (moved / "state.json").read_text()? == newer
  assert cloud_backup.list(here(all.copies))?[-1] == second
  # The other way round is fine.
  assert restored(all, second, all.state)?.state.resources.len() == 1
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
  # The same for bytes that are no text, and for a file that cannot be read. The rest is looked at all the same.
  let third = saved(all)?
  (all.copies / name).write(bytes.concat([b"\xff\xfe", (all.copies / second).read_bytes()?]))?
  (all.copies / second).remove()?
  (all.copies / second).mkdir()?
  assert cloud_backup.damaged(place, [name, second, third])? == [name, second]
  assert "is not what was saved" in message(restored(all, name, all.state))
  let command = ["sh", "bootstrap/pinned", "xsh", "tools/cloud_backup.xsh", "--", "check", all.copies.display()]
  let said = run.capture --text @command
  assert said.status.exit_code()? == 1 and (said.stdout.lines() |> sort) == (["3 copies, 2 damaged", f"damaged: {name}", f"damaged: {second}"] |> sort), said.stdout + said.stderr
  for bad in [name, second] { (all.copies / bad).remove()? }
  let fine = run.capture --text @command
  assert fine.status.ok and fine.stdout.trim() == "1 copies, 0 damaged"
  # A destination without any copy is nothing to rely on.
  (all.copies / third).remove()?
  let none = run.capture --text @command
  assert none.status.exit_code()? == 1 and none.stdout.trim() == "0 copies, 0 damaged"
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
    assert cloud_backup.restore(rage()?, place, name, all.state, all.key)?.state.resources.len() == 2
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

# Answers one request with the file that is named first, and writes its port to the second.
const SERVE = """
let listener = net.listen("127.0.0.1", 0)?
Path(f"{args[1]}.new").write(f"{listener.port}")?
Path(f"{args[1]}.new").rename(to: Path(args[1]))?
let body = Path(args[0]).read_bytes()?
let peer = listener.accept(timeout: 20s)?
let _ = peer.recv(65536, timeout: 20s)?
peer.send(bytes.concat([bytes.from_text(f"HTTP/1.1 200 OK\\r\\nContent-Length: {body.len()}\\r\\nConnection: close\\r\\n\\r\\n"), body]))?
"""

test an_archive_that_is_not_the_pinned_one_is_not_unpacked { |ctx|
  let dir = test.temp_dir(ctx)?
  (dir / "rage").write("the real one")?
  (dir / "license").write("not a program")?
  archive.create(dir / "rage.tar.xz", dir, [p"license", p"rage"], .Tar, compression: .Xz)?
  let body = (dir / "rage.tar.xz").read_bytes()?
  let program = hash.sha256(b"the real one").hex()
  let runner = fs.cwd()? / "bootstrap/pinned"
  let server = dir / "serve.xsh"
  server.write(SERVE)?
  for case in [{archive: hash.sha256(b"another").hex(), says: "is not what"}, {archive: hash.sha256(body).hex(), says: "accepted"}] {
    let port = dir / f"port-{case.archive}"
    let archived = dir / "rage.tar.xz"
    let serving = spawn run sh $runner xsh $server -- $archived $port ?
    for _i in range(200) { if !port.exists()? { time.sleep(time.millis(50))? } }
    let lock = dir / "rage.lock"
    lock.write([f"{target} http://127.0.0.1:{port.read_text()?}/rage {body.len()} {case.archive} {program} 0\n" for target in ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]].join(""))?
    let said = env ({XDG_CACHE_HOME: dir / "cache"}) { message(cloud_backup.rage(lock)) }?
    let _ = wait serving?
    assert case.says in said, said
    let cached = dir / f"cache/iac-tools/rage-{program}"
    assert (if cached.exists()? { cached.read_text()? } else { "" }) == (if case.says == "accepted" { "the real one" } else { "" })
  }
}

# Each command that changes the state saves a copy where the state directory's setting says, and says when none is set up.
test a_changed_state_is_copied_where_its_setting_says { |ctx|
  let all = prepared(ctx)?
  var before = cloud_backup.digest(all.state)?
  applied(all.google, all.state, TRIAL, go_on)?
  # Without a setting, or without a change, rage is not needed, so a missing one fails nothing.
  assert cloud_backup.kept(p"/nowhere/rage.lock", all.state, before)? == cloud_backup.AfterCommand(changed: true, name: null)
  assert cloud_backup.kept(p"/nowhere/rage.lock", all.state, cloud_backup.digest(all.state)?)? == cloud_backup.AfterCommand(changed: false, name: null)
  assert "not a public key" in message(cloud_backup.enable(all.state, f"{all.copies}", "AGE-SECRET-KEY-1"))
  assert cloud_backup.enable(all.state, "host:$(id)", all.public) is Err(_)
  cloud_backup.enable(all.state, f"{all.copies}", all.public)?
  # The setting holds references only.
  assert all.public in (all.state / "backup.json").read_text()? and "SECRET" not in (all.state / "backup.json").read_text()?
  # A plan changes nothing, so nothing is copied.
  before = cloud_backup.digest(all.state)?
  let _ = planned(all.google, all.state, TRIAL + FIREWALL)?
  assert cloud_backup.kept(fs.cwd()? / "bootstrap/rage.lock", all.state, before)? == cloud_backup.AfterCommand(changed: false, name: null) and cloud_backup.list(here(all.copies))? == []
  applied(all.google, all.state, TRIAL + FIREWALL, go_on)?
  let after = cloud_backup.kept(fs.cwd()? / "bootstrap/rage.lock", all.state, before)?
  let name = after.name ?? ""
  assert after.changed and cloud_backup.list(here(all.copies))? == [name]
  # The copy is the state as the command left it.
  assert cloud_backup.restore(rage()?, here(all.copies), name, all.key.parent() / "back", all.key)?.state == cloud.load(all.state, "trial-project")?
  # A destination that cannot be reached is refused when it is set, and one that is lost later fails the copy, not silently.
  assert cloud_backup.enable(all.state, "/nonexistent-iac-test/copies", all.public) is Err(_)
  all.copies.rename(to: all.key.parent() / "moved")?
  all.copies.write("not a directory")?
  before = cloud_backup.digest(all.state)?
  applied(all.google, all.state, TRIAL, go_on)?
  assert cloud_backup.kept(fs.cwd()? / "bootstrap/rage.lock", all.state, before) is Err(_)
}
