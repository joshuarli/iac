# The host commands from the command line: real Git checkouts with bare remotes, and fake tailscale, ssh and usr sync programs.

use adapters.usr
use host
use checkout
use hostfiles
use inventory
use options
use tailnet

const HOSTS = """
schema = 1

# The controller. This comment, and the odd spacing below, must survive every edit.
[hosts.hub]
lifecycle = "static"
reconcile = ["usr", "checkouts"]
kind = "host"
managed = true
transport = "local"
init = "openrc"
elevate = "doas"
tailnet   =   "100.64.0.1"
provisioner = { profile = "server", revision = "1111111111111111111111111111111111111111" }

[hosts.beta]   # an older machine
lifecycle = "static" # kept
reconcile = ["usr", "checkouts"] # both
kind = "host"
managed = false
transport = "ssh"
ssh = "me@beta"
init = "openrc"
elevate = "doas"
tailnet = "100.64.0.2" # first address
provisioner = { profile = "server", revision = "2222222222222222222222222222222222222222" } # first install

# A guest.
[hosts.guest]
lifecycle = "static"
kind = "vm"
managed = true
transport = "ssh"
ssh = "me@guest"
init = "openrc"
elevate = "root"
placement = "hub"
provisioner = { profile = "vm", revision = "unknown" }

"""
const SCOPES = """
schema = 1

[scopes.core]
kind = "deployment"
description = "Fixture"
hosts = ["hub", "guest"]
production_apply = true

[scopes.usr]
kind = "control"
description = "Fixture"
hosts = []
production_apply = false
"""
const SHARED = """
schema = 1
usr_root = "/nonexistent"

[files]
policy = "render/tailscale/policy.json"
usr_policy = "tailscale/policy.json"
usr_hosts = "tools/sync/hosts.json"
"""
const POLICY = "{\n\t\"hosts\": {\n\t\t\"hub\":  \"100.64.0.1\",\n\t\t\"beta\": \"100.64.0.2\"\n\t},\n\t\"acls\": [\n\t\t{\"action\": \"accept\", \"src\": [\"*\"], \"dst\": [\"*:*\"]}\n\t]\n}\n"
const REVISION = "3333333333333333333333333333333333333333"

const TAILSCALE = r"""
  #!/bin/sh
  case "$1" in
    status) cat "$FAKE/status.json" ;;
    lock) cat "$FAKE/lock.json" ;;
    *) exit 1 ;;
  esac
  """
const SSH = r"""
  #!/bin/sh
  printf '%s\n' "$*" >>"$FAKE/ssh-calls"
  [ ! -f "$FAKE/ssh-fails" ] || { echo 'Host key verification failed.' >&2; exit 255; }
  cat "$FAKE/probe"
  printf 'registry=%s\n' "$( (sha256sum 2>/dev/null || shasum -a 256) <"$FAKE/registry" | cut -d ' ' -f 1)"
  """
const SYNC = r"""
  #!/bin/sh
  case "$2" in
    status | doctor) [ -f "$FAKE/synced" ]; exit ;;
  esac
  [ "$(cat "$FAKE/die" 2>/dev/null)" != sync-before ] || { rm "$FAKE/die"; kill -9 "$PPID"; exit 1; }
  printf '%s\n' "$*" >>"$FAKE/sync-calls"
  [ ! -f "$FAKE/sync-fails" ] || exit 1
  cp tools/sync/hosts.json "$FAKE/registry"
  touch "$FAKE/synced"
  [ "$(cat "$FAKE/die" 2>/dev/null)" != sync-after ] || { rm "$FAKE/die"; kill -9 "$PPID"; }
  """
# Git, except that the named moment before or after one of its changes kills the command that called it.
const GIT = r"""
  #!/bin/sh
  [ -f "$FAKE/die" ] || exec "$REAL_GIT" "$@"
  moment="$(basename "$2")-$3"
  die=$(cat "$FAKE/die" 2>/dev/null)
  [ "$die" != "$moment-before" ] || { rm "$FAKE/die"; kill -9 "$PPID"; exit 1; }
  if [ "$die" != "$moment-after" ]; then exec "$REAL_GIT" "$@"; fi
  "$REAL_GIT" "$@" || exit
  rm "$FAKE/die"
  kill -9 "$PPID"
  """

type Fleet = {dir: Path, iac: Path, usr: Path, fake: Path}
type Ran = {code: Int, out: Str, err: Str}

proc git(root: Path, argv: List[Str]) -> Result[Str, Error] {
  let out = env ({GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null"}) {
    run.capture --text git -c user.name=t -c "user.email=t@example.invalid" -C $root @argv
  }?
  if !out.status.ok { fail f"git {argv.join(" ")}: {out.stderr}" }
  Ok(out.stdout.trim())
}

# Let the next run die at a moment.
proc dies_at(fleet: Fleet, moment: Str) -> Result[Unit, Error] {
  put(fleet.fake / "bin/git", GIT, mode: 0o755)?
  put(fleet.fake / "die", moment)
}

proc put(file: Path, text: Str, mode = 0o644) -> Result[Unit, Error] {
  file.parent().mkdir(parents: true)?
  file.write(text, mode:)?
  Ok()
}

# A checkout of its own bare remote, with everything below it committed and pushed.
proc publish(dir: Path, name: Str, branch: Str) -> Result[Unit, Error] {
  let bare = dir / f"{name}.git"
  let _ = git(dir, ["init", "-q", "--bare", "-b", branch, bare.display()])?
  let root = dir / name
  let _ = git(root, ["init", "-q", "-b", branch])?
  let _ = git(root, ["add", "-A"])?
  let _ = git(root, ["commit", "-q", "-m", "fixture"])?
  let _ = git(root, ["remote", "add", "origin", f"../{name}.git"])?
  let _ = git(root, ["push", "-q", "-u", "origin", branch])?
  Ok()
}

pure node(name: Str, last: Int, online = true, id = "") -> Map[Any] {
  let key = "nodekey:" + "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd" + f"{10 + last}"
  {ID: if id == "" { f"n{name}CNTRL" } else { id }, PublicKey: key, HostName: name, DNSName: f"{name}.example.ts.net.", TailscaleIPs: [f"100.64.0.{last}", "fd7a::1"], Online: online}
}

proc tailnet_is(fleet: Fleet, peers: List[Map[Any]], self_node = 1) -> Result[Unit, Error] {
  var listed: Map[Any] = {}
  for peer in peers { listed[f"{listed.len()}"] = peer }
  put(fleet.fake / "status.json", json.encode({BackendState: "Running", Self: node(if self_node == 1 { "hub" } else { "laptop" }, self_node), Peer: listed})?)
}

pure machine(name: Str, last: Int) -> Map[Str] {
  {
    hostname: name, user: "me", arch: "x86_64", os: "alpine", rootfs: "xfs", cpus: "16", memory: "65536000", disk: "975175680",
    free: "838860800", mode: "server", revision: REVISION, reserve: "", address: f"100.64.0.{last}",
  }
}

pure answer(facts: Map[Str]) -> Str {
  [f"{key}={value}\n" for {key, value} in facts].join("")
}

proc machine_is(fleet: Fleet, name: Str, last: Int, changes: Map[Str] = {}) -> Result[Unit, Error] {
  var facts = machine(name, last)
  for {key, value} in changes { facts[key] = value }
  put(fleet.fake / "probe", answer(facts))
}

proc fleet_in(dir: Path) -> Result[Fleet, Error] {
  dir.mkdir(parents: true)?
  let root = dir.resolve()?
  let fleet = Fleet(dir: root, iac: root / "iac", usr: root / "usr", fake: root / "fake")
  put(fleet.iac / "inventory/hosts.toml", HOSTS)?
  put(fleet.iac / "inventory/scopes.toml", SCOPES)?
  put(fleet.iac / "inventory/shared/tailscale.toml", SHARED)?
  put(fleet.iac / "render/tailscale/policy.json", POLICY)?
  fp"{fleet.iac}/inventory/artifacts".mkdir()?
  put(fleet.iac / "inventory/artifacts/none.toml", "schema = 1\nartifacts = []\n")?
  let config = usr.config(fleet.iac)?
  for item in usr.tree_files(config, inventory.load(fleet.iac)?, bytes.from_text(POLICY))? { put(fleet.usr / item.path, item.content.utf8()?)? }
  put(fleet.usr / "sync", SYNC)?
  publish(root, "iac", "master")?
  publish(root, "usr", "main")?
  put(fleet.fake / "bin/tailscale", TAILSCALE, mode: 0o755)?
  put(fleet.fake / "bin/ssh", SSH, mode: 0o755)?
  put(fleet.fake / "lock.json", "{\"Enabled\": true, \"FilteredPeers\": [{\"Name\": \"unsigned.example.ts.net.\"}]}")?
  put(fleet.fake / "gitconfig", "[user]\n\tname = t\n\temail = t@example.invalid\n")?
  put(fleet.fake / "registry", "an older registry")?
  tailnet_is(fleet, [node("beta", 2), node("gamma", 3)])?
  machine_is(fleet, "gamma", 3)?
  Ok(fleet)
}

proc copied(from: Fleet, dir: Path) -> Result[Fleet, Error] {
  run cp -R $from.dir $dir
  let root = dir.resolve()?
  Ok(Fleet(dir: root, iac: root / "iac", usr: root / "usr", fake: root / "fake"))
}

proc surroundings(fleet: Fleet) -> Result[Map[Str], Error] {
  Ok({
    PATH: f"{fleet.fake}/bin:{env.get("PATH") ?? ""}", REAL_GIT: process.which("git")?.display(), FAKE: fleet.fake.display(),
    IAC_USR_ROOT: fleet.usr.display(), IAC_STATE_DIR: f"{fleet.dir}/state", GIT_CONFIG_GLOBAL: f"{fleet.fake}/gitconfig", GIT_CONFIG_SYSTEM: "/dev/null",
  })
}

proc iac(fleet: Fleet, words: List[Str], input = p"/dev/null") -> Result[Ran, Error] {
  let argv = ["sh", "bootstrap/pinned", "xsh", "bin/iac.xsh", "--", "--root", fleet.iac.display(), "host"] + words
  let out = fleet.dir / "stdout"
  let err = fleet.dir / "stderr"
  let status = env (surroundings(fleet)?) { process.run(process.command_argv("sh", argv, stdin: input, stdout: out, stderr: err, timeout: 60s))? }?
  Ok(Ran(code: if status.signaled() { 128 + status.signal_number()? } else { status.exit_code()? }, out: out.read_text()?, err: err.read_text()?))
}

# The same with a terminal on which the operator has typed a line.
proc at_terminal(fleet: Fleet, words: List[Str], typed: Str) -> Result[Ran, Error] {
  let pty = unix.open_pty()?
  defer {
    let _ = unix.close_fd(pty.master)
    let _ = unix.close_fd(pty.replica)
  }
  let _ = unix.write_fd(pty.master, bytes.from_text(typed + "\n"))?
  iac(fleet, words, input: Path(pty.name))
}

const REGISTER = ["register", "gamma", "--profile", "server", "--yes"]

# Commits on the remote's branch, without the fixture's own.
proc pushed(fleet: Fleet, name: Str, branch: Str) -> Result[Int, Error] {
  let commits = git(fleet.dir / f"{name}.git", ["rev-list", "--count", branch])? as Int
  Ok(commits - 1)
}

# Everything a refused command must leave alone: what is upstream, what is committed, and the files.
proc standing(fleet: Fleet) -> Result[Str, Error] {
  var all = ""
  for pair in [["iac", "master"], ["usr", "main"]] {
    all += git(fleet.dir / f"{pair[0]}.git", ["rev-parse", pair[1]])? + git(fleet.dir / pair[0], ["rev-parse", "HEAD"])? + git(fleet.dir / pair[0], ["status", "--porcelain"])?
  }
  for file in [fleet.iac / "inventory/hosts.toml", fleet.iac / "render/tailscale/policy.json", fleet.usr / "tools/sync/hosts.json", fleet.usr / "tailscale/policy.json"] { all += file.read_text()? }
  Ok(all)
}

proc refuses(fleet: Fleet, words: List[Str], says: Str) -> Result[Unit, Error] {
  let before = standing(fleet)?
  let ran = iac(fleet, words)?
  assert ran.code == 1 and says in ran.err, f"expected {says}: {ran.code} {ran.out}{ran.err}"
  assert standing(fleet)? == before, f"{says}: something changed"
  assert !(fleet.fake / "sync-calls").exists()?, f"{says}: usr sync ran"
  Ok()
}

proc converged(fleet: Fleet, label: Str) -> Result[Unit, Error] {
  assert pushed(fleet, "iac", "master")? == 1 and pushed(fleet, "usr", "main")? == 1, f"{label}: not one commit in each repository"
  assert git(fleet.iac, ["status", "--porcelain"])? == "" and git(fleet.usr, ["status", "--porcelain"])? == "", f"{label}: local changes left"
  let loaded = inventory.load(fleet.iac)?
  assert loaded.hosts.get("gamma")?.tailnet == "100.64.0.3", label
  assert usr.verify_in(loaded, fleet.usr)? == [], label
  Ok()
}

test register_enrolls_a_host_and_a_second_run_has_nothing_to_do { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  let ran = iac(fleet, REGISTER + ["--memory-reserved", "2G", "--cpu-lanes", "4", "--disk-free-min", "50G"])?
  # The machine was provisioned before its reservation was declared, which doctor has to say.
  assert ran.code == 1 and "memory_reserved is '2G', and the machine was provisioned with nothing" in ran.out and "rerun its provisioner" in ran.out, ran.out + ran.err
  machine_is(fleet, "gamma", 3, changes: {reserve: "2G"})?
  converged(fleet, "register")?
  for text in ["16 CPUs, 62.5 GiB memory", "lifecycle        static  (default of server)", "memory_reserved  2G  (--memory-reserved)", "+ [hosts.gamma]", "left to you: publish the tailnet policy: IAC_ROOT="] {
    assert text in ran.out, f"{text} is not in {ran.out}"
  }
  let text = (fleet.iac / "inventory/hosts.toml").read_text()?
  assert text.starts_with(HOSTS + "\n[hosts.gamma]\n"), text
  let host = inventory.load(fleet.iac)?.hosts.get("gamma")?
  assert host.ssh == "me@gamma" and host.provisioner_revision == REVISION and host.cpu_lanes == 4 and !host.managed
  assert (fleet.iac / "render/tailscale/policy.json").read_text()? == POLICY.replace("\"100.64.0.2\"\n", with: "\"100.64.0.2\",\n\t\t\"gamma\": \"100.64.0.3\"\n")
  assert (fleet.fake / "sync-calls").read_text()? == "hosts reconcile gamma\n"
  let asked = (fleet.fake / "ssh-calls").read_text()?
  assert "BatchMode=yes" in asked and " -- gamma sh -c " in asked and " -- me@gamma sh -c " in asked and "doas" not in asked
  assert git(fleet.iac, ["show", "--name-only", "--format=%s", "HEAD"])? == "chore(inventory): register gamma\n\ninventory/hosts.toml\nrender/tailscale/policy.json"
  # The sync moved the machine's usr on; the recorded revision stays.
  machine_is(fleet, "gamma", 3, changes: {reserve: "2G", revision: "4444444444444444444444444444444444444444"})?
  let before = standing(fleet)?
  let again = iac(fleet, REGISTER)?
  assert again.code == 0 and "nothing to do" in again.out, again.out + again.err
  assert standing(fleet)? == before and (fleet.fake / "sync-calls").read_lines()?.len() == 1
  let other = iac(fleet, REGISTER + ["--disk-free-min", "60G"])?
  assert other.code == 1 and "another value for --disk-free-min: '50G'" in other.err, other.err
}

test nothing_changes_without_approval { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  refuses(fleet, ["register", "gamma", "--profile", "server"], "approval needs a terminal")?
  let before = standing(fleet)?
  let declined = at_terminal(fleet, ["register", "gamma", "--profile", "server"], "no")?
  assert declined.code == 1 and "not approved" in declined.err and "Type gamma to approve" in declined.err, declined.out + declined.err
  let dry = iac(fleet, ["register", "gamma", "--profile", "server", "--dry-run"])?
  assert dry.code == 0 and "dry run: nothing was changed" in dry.out and "chore(sync): register gamma" in dry.out, dry.out + dry.err
  assert "memory_reserved  none" in dry.out and !(fleet.fake / "sync-calls").exists()?
  assert standing(fleet)? == before
  let agreed = at_terminal(fleet, ["register", "gamma", "--profile", "server"], "gamma")?
  assert agreed.code == 0 and "host register is complete" in agreed.out, agreed.out + agreed.err
  converged(fleet, "approved")?
}

# Kill register at each moment, then run it again.
proc killed_and_finished(dir: Path, moments: List[Str]) -> Result[Unit, Error] {
  let whole = fleet_in(dir / "whole")?
  let done = moments |> par-map(jobs: 4) { |moment|
    let fleet = copied(whole, dir / moment)?
    dies_at(fleet, moment)?
    let killed = iac(fleet, REGISTER)?
    assert killed.code == 137 and !(fleet.fake / "die").exists()?, f"{moment}: {killed.code} {killed.out}{killed.err}"
    let again = iac(fleet, REGISTER)?
    assert again.code == 0, f"{moment}: {again.out}{again.err}"
    converged(fleet, moment)?
    moment
  }
  assert done.len() == moments.len()
  Ok()
}

test register_killed_at_any_step_in_iac_is_finished_by_the_next_run { |ctx|
  killed_and_finished(test.temp_dir(ctx)?, ["iac-add-before", "iac-commit-before", "iac-commit-after", "iac-push-after"])?
}

test register_killed_at_any_step_in_usr_is_finished_by_the_next_run { |ctx|
  killed_and_finished(test.temp_dir(ctx)?, ["usr-add-before", "usr-commit-before", "usr-commit-after", "usr-push-after"])?
}

test register_killed_around_the_sync_is_finished_by_the_next_run { |ctx|
  killed_and_finished(test.temp_dir(ctx)?, ["sync-before", "sync-after"])?
}

test a_run_that_wrote_one_file_of_two_is_finished_and_a_foreign_edit_is_not { |ctx|
  let dir = test.temp_dir(ctx)?
  let donor = fleet_in(dir / "donor")?
  assert iac(donor, REGISTER)?.code == 0
  let fleet = fleet_in(dir / "fleet")?
  let file = fleet.iac / "inventory/hosts.toml"
  let written = (donor.iac / "inventory/hosts.toml").read_text()?
  file.write(written.replace("kind = \"vm\"", with: "kind = \"vm\" # mine"))?
  refuses(fleet, REGISTER, "has changes that this command did not make")?
  file.write(written)?
  let ran = iac(fleet, REGISTER)?
  assert ran.code == 0, ran.out + ran.err
  converged(fleet, "one file")?
}

test a_failed_sync_is_tried_again { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  put(fleet.fake / "sync-fails", "")?
  let failed = iac(fleet, REGISTER)?
  assert failed.code == 1 and "sh sync hosts reconcile gamma failed" in failed.err, failed.err
  (fleet.fake / "sync-fails").remove()?
  assert iac(fleet, REGISTER)?.code == 0
  converged(fleet, "sync")?
}

test discovery_refuses_what_is_not_one_reachable_node { |ctx|
  let beta = node("beta", 2)
  let cases = [
    {peers: [beta], says: "gamma: no node of this name is in the tailnet"},
    {peers: [beta, node("gamma", 3), node("gamma", 4).set("DNSName", "gamma-1.example.ts.net.")], says: "gamma: several nodes have this name"},
    {peers: [beta, node("gamma", 3).set("DNSName", "gamma-1.example.ts.net.")], says: "is 'gamma-1' in MagicDNS"},
    {peers: [beta, node("gamma", 3, online: false)], says: "gamma: the node is offline"},
    {peers: [beta, node("gamma", 3).set("Expired", true)], says: "gamma: the node's key has expired"},
    {peers: [beta, node("gamma", 3).set("TailscaleIPs", ["203.0.113.7"])], says: "gamma: no node of this name"},
  ]
  for item in cases {
    var listed: Map[Any] = {}
    for peer in item.peers { listed[f"{listed.len()}"] = peer }
    let net = tailnet.parse(json.encode({BackendState: "Running", Self: node("hub", 1), Peer: listed})?)?
    let found = try { env ({PATH: "/nonexistent"}) { tailnet.joined(net, "gamma")? }? }
    match found {
      Ok(_) => assert false, item.says
      Err(error) => assert item.says in error.message, error.message
    }
  }
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  tailnet_is(fleet, [beta, node("gamma", 3, online: false)])?
  refuses(fleet, REGISTER, "gamma: the node is offline")?
  tailnet_is(fleet, [beta, node("gamma", 2)])?
  refuses(fleet, REGISTER, "belongs to beta")?
  assert !(fleet.fake / "ssh-calls").exists()?
  refuses(fleet, ["register", "unsigned", "--profile", "server", "--yes"], "Tailnet Lock holds this node back")?
}

test a_machine_that_is_not_what_was_asked_for_is_refused { |ctx|
  let cases = [
    {key: "hostname", value: "delta", says: "calls itself 'delta'"},
    {key: "hostname", value: "gamma\u{1b}[2J$(reboot)", says: "calls itself"},
    {key: "rootfs", value: "ext4", says: "root filesystem is 'ext4', not xfs"},
    {key: "os", value: "debian", says: "runs 'debian'"},
    {key: "mode", value: "desktop", says: "install-mode has 'desktop', not server"},
    {key: "mode", value: "", says: "install-mode has nothing"},
    {key: "address", value: "100.64.0.9", says: "has the tailnet address '100.64.0.9'"},
    {key: "revision", value: "main", says: "not a Git checkout"},
    {key: "user", value: "me\" # ", says: "user or architecture is not usable"},
    {key: "cpus", value: "many", says: "does not say its cpus"},
  ]
  for item in cases {
    match host.verify("gamma", "server", "100.64.0.3", host.facts_of("gamma", answer(machine("gamma", 3).set("registry", "").set(item.key, item.value)))?) {
      Ok(_) => assert false, item.says
      Err(error) => assert item.says in error.message and "\u{1b}" not in error.message, error.message
    }
  }
  assert host.verify("gamma", "server", "100.64.0.3", host.facts_of("gamma", answer(machine("gamma", 3).set("registry", "")))?) is Ok(_)
  assert host.facts_of("gamma", "hostname=gamma\nhostname=delta\n") is Err(_) and host.facts_of("gamma", "hostname=gamma\n") is Err(_)
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  machine_is(fleet, "gamma", 3, changes: {rootfs: "ext4"})?
  refuses(fleet, REGISTER, "root filesystem is 'ext4', not xfs")?
  machine_is(fleet, "gamma", 3)?
  put(fleet.fake / "ssh-fails", "")?
  refuses(fleet, REGISTER, "check its host key yourself")?
  (fleet.fake / "ssh-fails").remove()?
  refuses(fleet, REGISTER + ["--memory-reserved", "2G\"\nretiring = true", "--cpu-lanes", "1"], "hosts.gamma.memory_reserved: expected a size")?
  refuses(fleet, ["register", "gamma", "--yes"], "needs --profile server")?
  refuses(fleet, ["register", "beta", "--profile", "server", "--memory-reserved", "1G", "--cpu-lanes", "1", "--yes"], "registered with another value")?
  let hostile = iac(fleet, ["register", "gamma;reboot", "--profile", "server"])?
  assert hostile.code == 2 and "is not a host name" in hostile.err, hostile.err
}

test only_the_controller_changes_hosts { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  tailnet_is(fleet, [node("hub", 1), node("gamma", 3)], self_node: 8)?
  for words in [REGISTER, ["retire", "beta", "--yes"], ["reconcile", "beta", "--yes"], ["replace", "beta"]] {
    refuses(fleet, words, "runs only on the controller, hub; this machine is laptop")?
  }
  let seen = iac(fleet, ["doctor", "hub"])?
  assert seen.code == 0 and "only the controller itself can be asked" in seen.out, seen.out + seen.err
  assert iac(fleet, ["list"])?.out.lines().len() == 3
}

test a_checkout_that_is_not_fit_is_refused { |ctx|
  let dirty = fleet_in(test.temp_dir(ctx)?)?
  for root in [dirty.iac, dirty.usr] {
    put(root / "stray", "x")?
    refuses(dirty, REGISTER, "has local changes: ?? stray")?
    (root / "stray").remove()?
    let _ = git(root, ["checkout", "-q", "-b", "side"])?
    refuses(dirty, REGISTER, "on side, not on its default branch")?
    let _ = git(root, ["checkout", "-q", "-"])?
    let _ = git(root, ["commit", "-q", "--allow-empty", "-m", "mine"])?
    refuses(dirty, REGISTER, "it is not the one this command makes")?
    let _ = git(root, ["reset", "-q", "--hard", "HEAD~1"])?
  }
}

test a_checkout_behind_its_upstream_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  let whole = fleet_in(dir / "whole")?
  for name in ["iac", "usr"] {
    let behind = copied(whole, dir / name)?
    let _ = git(behind.dir, ["clone", "-q", f"{behind.dir}/{name}.git", "other"])?
    let _ = git(behind.dir / "other", ["commit", "-q", "--allow-empty", "-m", "elsewhere"])?
    let _ = git(behind.dir / "other", ["push", "-q"])?
    refuses(behind, REGISTER, "1 behind and 0 ahead")?
  }
}

test a_rejected_push_is_reported_and_finished_later { |ctx|
  let dir = test.temp_dir(ctx)?
  let whole = fleet_in(dir / "whole")?
  for name in ["iac", "usr"] {
    let fleet = copied(whole, dir / name)?
    let hook = fleet.dir / f"{name}.git/hooks/pre-receive"
    put(hook, "#!/bin/sh\necho 'not now' >&2\nexit 1\n", mode: 0o755)?
    let ran = iac(fleet, REGISTER)?
    assert ran.code == 1 and "git push failed" in ran.err and "not now" in ran.err, ran.err
    assert pushed(fleet, name, if name == "iac" { "master" } else { "main" })? == 0
    if name == "iac" { assert pushed(fleet, "usr", "main")? == 0 and git(fleet.usr, ["status", "--porcelain"])? == "" }
    assert !(fleet.fake / "sync-calls").exists()?
    hook.remove()?
    let again = iac(fleet, REGISTER)?
    assert again.code == 0, again.out + again.err
    converged(fleet, name)?
  }
}

test doctor_finds_a_stale_projection_and_names_the_repair { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  machine_is(fleet, "beta", 2)?
  put(fleet.fake / "synced", "")?
  let registry = fleet.usr / "tools/sync/hosts.json"
  put(fleet.fake / "registry", registry.read_text()?)?
  let fine = iac(fleet, ["doctor", "beta", "--json"])?
  assert fine.code == 0, fine.out + fine.err
  assert json.decode(fine.out)?.require(Map[Any])?.get("ok")? == true
  registry.write(registry.read_text()?.replace("100.64.0.2", with: "100.64.0.7"))?
  let _ = git(fleet.usr, ["commit", "-q", "-am", "stale"])?
  let _ = git(fleet.usr, ["push", "-q"])?
  let stale = iac(fleet, ["doctor", "beta"])?
  assert stale.code == 1 and "hosts.json: differs from inventory/hosts.toml" in stale.out and "repair: bin/iac host reconcile beta" in stale.out, stale.out
  let repaired = iac(fleet, ["reconcile", "beta", "--yes"])?
  assert repaired.code == 0 and "iac: nothing to change" in repaired.out, repaired.out + repaired.err
  assert pushed(fleet, "iac", "master")? == 0 and pushed(fleet, "usr", "main")? == 2
  assert iac(fleet, ["doctor", "beta"])?.code == 0
  let again = iac(fleet, ["reconcile", "beta", "--yes"])?
  assert again.code == 0 and "nothing to do" in again.out, again.out
  tailnet_is(fleet, [node("beta", 5)])?
  let moved = iac(fleet, ["doctor", "beta"])?
  assert moved.code == 1 and "repair: bin/iac host replace beta" in moved.out, moved.out
}

test retire_keeps_every_other_byte_and_refuses_a_host_in_use { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  refuses(fleet, ["retire", "guest", "--yes"], "guest: still in use by scope core")?
  refuses(fleet, ["retire", "hub", "--yes"], "hub: is the controller")?
  let ran = iac(fleet, ["retire", "beta", "--yes"])?
  assert ran.code == 0, ran.out + ran.err
  let wanted = HOSTS.replace("lifecycle = \"static\" # kept\nreconcile = [\"usr\", \"checkouts\"] # both", with: "lifecycle = \"static\" # kept\nretiring = true\nreconcile = [] # both")
  assert (fleet.iac / "inventory/hosts.toml").read_text()? == wanted
  assert (fleet.iac / "render/tailscale/policy.json").read_text()? == POLICY
  assert pushed(fleet, "iac", "master")? == 1 and pushed(fleet, "usr", "main")? == 1
  assert !(fleet.fake / "sync-calls").exists()? and !(fleet.fake / "ssh-calls").exists()?
  let again = iac(fleet, ["retire", "beta", "--yes"])?
  assert again.code == 0 and "nothing to do" in again.out, again.out + again.err
  let kept = iac(fleet, ["reconcile", "beta", "--yes"])?
  assert kept.code == 1 and "is retiring" in kept.err, kept.err
}

test retire_names_the_machines_placed_on_a_host { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  let file = fleet.iac / "inventory/hosts.toml"
  file.write(HOSTS.replace("placement = \"hub\"", with: "placement = \"beta\""))?
  let _ = git(fleet.iac, ["commit", "-q", "-am", "move"])?
  let _ = git(fleet.iac, ["push", "-q"])?
  refuses(fleet, ["retire", "beta", "--yes"], "beta: still in use by host guest")?
}

test replace_shows_both_machines_and_needs_a_terminal { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  tailnet_is(fleet, [node("beta", 6, id: "nNEWCNTRL"), node("beta-old", 2, online: false, id: "nOLDCNTRL")])?
  machine_is(fleet, "beta", 6)?
  assert iac(fleet, ["replace", "beta", "--yes"])?.code == 2
  refuses(fleet, ["replace", "beta"], "approval needs a terminal")?
  dies_at(fleet, "iac-commit-after")?
  let killed = at_terminal(fleet, ["replace", "beta"], "beta")?
  assert killed.code == 137, killed.out + killed.err
  let ran = at_terminal(fleet, ["replace", "beta"], "beta")?
  assert ran.code == 0, ran.out + ran.err
  let old = ran.out.find("100.64.0.2  node nOLDCNTRL") ?? 0
  let new = ran.out.find("100.64.0.6  node nNEWCNTRL") ?? 0
  assert old > 0 and new > old, ran.out
  let wanted = HOSTS.replace("\"100.64.0.2\" # first", with: "\"100.64.0.6\" # first").replace("2222222222222222222222222222222222222222", with: REVISION)
  assert (fleet.iac / "inventory/hosts.toml").read_text()? == wanted
  assert (fleet.iac / "render/tailscale/policy.json").read_text()? == POLICY.replace("100.64.0.2", with: "100.64.0.6")
  assert pushed(fleet, "iac", "master")? == 1 and pushed(fleet, "usr", "main")? == 1
  let again = iac(fleet, ["replace", "beta"])?
  assert again.code == 0 and "nothing to do" in again.out, again.out + again.err
}

test the_policy_edit_refuses_what_it_does_not_understand {
  let same: Map[Str] = {hub: "100.64.0.1", beta: "100.64.0.2"}
  assert hostfiles.policy(POLICY, "p", same)? == POLICY
  match hostfiles.policy(POLICY, "p", {hub: "100.64.0.1"}) {
    Ok(_) => assert false, "an entry without a host passed"
    Err(error) => assert "does not: beta" in error.message, error.message
  }
  assert hostfiles.policy("{\"hosts\": {}}", "p", same) is Err(_)
}

test the_probe_runs_in_a_plain_shell {
  # What a machine without these files answers is empty, never missing.
  let script = host.PROBE
  let out = run.capture --text sh -c $script
  assert out.status.ok, out.stderr
  let lines = out.stdout.lines()
  assert lines.len() == 14 and [line for line in lines if "=" not in line].is_empty(), out.stdout
  assert lines[0].starts_with("hostname=") and lines[0] != "hostname=" and lines[1] != "user=", out.stdout
}

test a_file_that_upstream_lacks_differs_from_it { |ctx|
  let fleet = fleet_in(test.temp_dir(ctx)?)?
  let file = "render/tailscale/policy.json"
  assert checkout.pushed(fleet.iac, file, POLICY) == true
  assert checkout.pushed(fleet.iac, file, "other") == false
  assert checkout.pushed(fleet.iac, "render/new.json", "") == false
  let _ = git(fleet.iac, ["checkout", "-q", "--no-track", "-b", "local"])?
  assert checkout.pushed(fleet.iac, file, POLICY) == null
}

test usage {
  let cases = [
    ["host", "needs register, list"], ["host list beta", "takes no NAME"], ["host retire", "needs NAME"], ["host doctor --yes", "--yes and --dry-run"],
    ["host retire beta --json", "--json is only valid"], ["host retire beta --profile server", "only valid with host register"],
    ["host register beta --cpu-lanes 0", "--cpu-lanes needs"], ["host doctor --scope usr", "are valid with host"],
  ]
  for item in cases {
    match options.parse(item[0].split(" ")) {
      options.Run(parsed) => assert item[1] in (host.misuse(parsed) ?? ""), item[0]
      else => assert false, item[0]
    }
  }
  match options.parse(["deploy", "tansu", "--dry-run"]) {
    options.Run(parsed) => assert "only valid with host" in (options.early(parsed) ?? "")
    else => assert false
  }
  assert tailnet.parse("{\"BackendState\": \"NeedsLogin\"}") is Err(_)
}
