##! The host commands: enroll a machine in the inventory, bring it into conformity, replace or retire it, and report drift.
##! Every step is derived from the state it leaves, so running a command again after an interruption finishes it.

use adapters.usr
use artifacts
use check
use checkout
use hostfiles
use inventory
use lock
use options
use pyjson
use records
use tailnet
use transport

const HOSTS_FILE = "inventory/hosts.toml"
const PROBE_LIMIT = 30
const SYNC_LIMIT = 3600s
const CHECK_LIMIT = 480s
const PROFILE = "server"
const USER = rx"^[a-z_][a-z0-9_-]{0,31}$"
const WORD = rx"^[A-Za-z0-9_.-]{1,64}$"
const COUNT = rx"^[1-9][0-9]{0,15}$"

## The script that a machine answers about itself. Each value is one line; what a system lacks is empty.
export const PROBE = r"""
  say() { printf '%s=%s\n' "$1" "$(printf '%s' "$2" | head -n 1)"; }
  say hostname "$(uname -n)"
  say user "$(id -un)"
  say arch "$(uname -m)"
  say os "$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')"
  say rootfs "$(awk '$2 == "/" { found = $3 } END { print found }' /proc/mounts 2>/dev/null)"
  say cpus "$(getconf _NPROCESSORS_ONLN 2>/dev/null)"
  say memory "$(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo 2>/dev/null)"
  say disk "$(df -Pk / | awk 'NR == 2 { print $2 }')"
  say free "$(df -Pk / | awk 'NR == 2 { print $4 }')"
  say mode "$(cat /etc/home/install-mode 2>/dev/null)"
  say revision "$(git -C "$HOME/usr" rev-parse HEAD 2>/dev/null)"
  say registry "$(sha256sum <"$HOME/usr/tools/sync/hosts.json" 2>/dev/null | cut -d ' ' -f 1)"
  say reserve "$(sed -n 's/^experimental_memory_reserved="\(.*\)"$/\1/p' /etc/conf.d/experimental-cgroup 2>/dev/null)"
  say address "$(tailscale ip -4 2>/dev/null)"
  """
const FACTS = ["hostname", "user", "arch", "os", "rootfs", "cpus", "memory", "disk", "free", "mode", "revision", "registry", "reserve", "address"]

enum Verb { Register, List, Doctor, Reconcile, Replace, Retire }

enum State: Str { Good = "ok", Problem = "problem", Skipped = "skipped" }

## What a machine said about itself: text that is not checked yet, empty where the system lacks it.
export type Facts = {
  hostname: Str, user: Str, arch: Str, os: Str, rootfs: Str, cpus: Str, memory: Str, disk: Str, free: Str, mode: Str, revision: Str,
  registry: Str, reserve: Str, address: Str,
}

# One comparison that doctor made or could not make; host is null for what concerns the whole inventory.
type Check = {host: Str?, check: Str, state: State, detail: Str, repair: Str?}

# What a command wants: the new text of hosts.toml, and what the operator reads before approving it.
type Goal = {text: Str, about: List[Str], registry: Str?}

# One file set in one checkout, and how far it got.
type Side = {label: Str, repo: checkout.Repo, wanted: List[checkout.Wanted], progress: checkout.Progress, message: Str}

type World = {root: Path, loaded: inventory.Inventory, net: tailnet.Tailnet, base: Map[inventory.Host], text: Str}

pure verb_of(text: Str?) -> Verb? {
  match text ?? "" {
    "register" => .Register
    "list" => .List
    "doctor" => .Doctor
    "reconcile" => .Reconcile
    "replace" => .Replace
    "retire" => .Retire
    else => null
  }
}

## The first violated usage rule of "host", or null.
export pure misuse(parsed: options.Args) -> Str? {
  guard let verb = verb_of(parsed.target) else {
    return "host needs register, list, doctor, reconcile, replace or retire"
  }
  if !parsed.host.is_empty() or parsed.out != null or parsed.obs != null or parsed.check or parsed.verify or parsed.scope != null or parsed.plan != null or parsed.state != null {
    return "only NAME, --profile, --memory-reserved, --cpu-lanes, --disk-free-min, --dry-run, --yes and --json are valid with host"
  }
  let reading = verb == .List or verb == .Doctor
  if verb == .List and parsed.release != null {
    return "host list takes no NAME"
  }
  if !reading and parsed.release == null {
    return f"host {parsed.target ?? ""} needs NAME"
  }
  if parsed.release != null and !inventory.HOST_ID.matches(parsed.release) {
    return f"{check.quote(parsed.release)} is not a host name: lower-case letters, digits and hyphens, with a letter first"
  }
  if reading and (parsed.yes or parsed.dry_run) {
    return "--yes and --dry-run are only valid with host register, reconcile, replace and retire"
  }
  if !reading and parsed.json {
    return "--json is only valid with host list and host doctor"
  }
  if verb != .Register and (parsed.profile != null or parsed.memory_reserved != null or parsed.cpu_lanes != null or parsed.disk_free_min != null) {
    return "--profile, --memory-reserved, --cpu-lanes and --disk-free-min are only valid with host register"
  }
  if parsed.cpu_lanes != null and !COUNT.matches(parsed.cpu_lanes) {
    return "--cpu-lanes needs a whole number of at least 1"
  }
  if verb == .Replace and parsed.yes {
    return "host replace is approved at a terminal, with the old and the new machine side by side; --yes is not valid with it"
  }
  null
}

pure parse_hosts(text: Str) -> Result[Map[inventory.Host], Error] {
  Ok(inventory.parse_hosts(check.table(toml.decode(text)?, HOSTS_FILE, "document")?, HOSTS_FILE)?)
}

# The machine this inventory is applied from: the one record that iac reaches without a network.
pure controller(hosts: Map[inventory.Host]) -> Result[inventory.Host, Error] {
  let found = [host for host in hosts.values() if host.transport == "local"]
  if found.len() != 1 or found[0].tailnet == null {
    fail f"{HOSTS_FILE}: expected one controller, a host with transport = \"local\" and a tailnet address"
  }
  Ok(found[0])
}

## Read the answer to PROBE: every fact once, each still untrusted text.
export pure facts_of(host: Str, text: Str) -> Result[Facts, Error] {
  var facts: Map[Str] = {}
  for line in text.lines() {
    let at = line.find("=") ?? 0
    let key = line.byte_slice(0, length: at)
    if key in FACTS {
      if key in facts.keys() {
        fail f"{host}: its answer names {key} twice"
      }
      facts[key] = line.byte_slice(at + 1, length: line.byte_len() - at - 1).trim()
    }
  }
  let missing = [key for key in FACTS if key not in facts.keys()]
  if !missing.is_empty() {
    fail f"{host}: its answer lacks {missing.join(", ")}"
  }
  Ok(Facts(
    hostname: facts.get("hostname")?, user: facts.get("user")?, arch: facts.get("arch")?, os: facts.get("os")?, rootfs: facts.get("rootfs")?,
    cpus: facts.get("cpus")?, memory: facts.get("memory")?, disk: facts.get("disk")?, free: facts.get("free")?, mode: facts.get("mode")?,
    revision: facts.get("revision")?, registry: facts.get("registry")?, reserve: facts.get("reserve")?, address: facts.get("address")?,
  ))
}

# Ask a machine about itself, without elevation and without changing it.
proc probe(hosts: Map[inventory.Host], host: inventory.Host) [env, fs, process, time, error] -> Result[Facts, Error] {
  match transport.command(hosts, {...host, elevate: "none"}, PROBE, timeout: PROBE_LIMIT) {
    Ok(answer) => facts_of(host.id, answer.stdout)
    Err(error) => {
      let said = tui.safe_single_line(error.message)
      fail f"{said}\n{host.id} must answer ssh -o BatchMode=yes {host.id}; check its host key yourself before you accept it"
    }
  }
}

pure shown(text: Str) -> Str {
  if text == "" { "nothing" } else { check.quote(tui.safe_single_line(text)) }
}

## Refuse a machine that is not the node, the name and the profile that were asked for, or whose facts are not usable.
export pure verify(name: Str, profile: Str, address: Str, facts: Facts) -> Result[Unit, Error] {
  if tailnet.first_label(facts.hostname) != name {
    fail f"{name}: the machine that answers calls itself {shown(facts.hostname)}"
  }
  if facts.address != address {
    fail f"{name}: the machine that answers has the tailnet address {shown(facts.address)}, and the node has {address}"
  }
  if facts.os != "alpine" {
    fail f"{name}: runs {shown(facts.os)}, and the profile {profile} is for Alpine"
  }
  if facts.rootfs != "xfs" {
    fail f"{name}: its root filesystem is {shown(facts.rootfs)}, not xfs; usr's host/setup.sh converts a fresh ext4 install, and anything else needs a reinstall"
  }
  if facts.mode != profile {
    fail f"{name}: /etc/home/install-mode has {shown(facts.mode)}, not {profile}; provision it first"
  }
  if !inventory.REVISION.matches(facts.revision) {
    fail f"{name}: ~/usr is not a Git checkout"
  }
  if !USER.matches(facts.user) or !WORD.matches(facts.arch) {
    fail f"{name}: its user or architecture is not usable: {shown(facts.user)}, {shown(facts.arch)}"
  }
  for pair in [["cpus", facts.cpus], ["memory", facts.memory], ["disk", facts.disk], ["free", facts.free]] {
    if !COUNT.matches(pair[1]) {
      fail f"{name}: does not say its {pair[0]}: {shown(pair[1])}"
    }
  }
  Ok()
}

pure gib(kib: Str) -> Str {
  let tenths = (kib.parse_int() ?? 0) * 10 / 1048576
  f"{tenths / 10}.{tenths % 10} GiB"
}

pure describe(facts: Facts) -> List[Str] {
  [
    f"  system    alpine {facts.arch}, {facts.rootfs} root, user {facts.user}",
    f"  capacity  {facts.cpus} CPUs, {gib(facts.memory)} memory, {gib(facts.disk)} disk with {gib(facts.free)} free",
    f"  profile   {facts.mode}, usr {facts.revision}",
  ]
}

# A record good enough to reach a machine that has none yet.
pure provisional(name: Str) -> inventory.Host {
  inventory.Host(
    id: name, lifecycle: "static", retiring: false, reconcile: [], memory_reserved: null, cpu_lanes: null, disk_free_min: null,
    kind: "host", managed: false, transport: "ssh", init: "unknown", elevate: "none", tailnet: null, placement: null,
    provisioner_profile: PROFILE, provisioner_revision: "unknown", ssh: name, ssh_config: null, ssh_host: null, port: null,
    key_reference: null, known_hosts_reference: null, host_key_alias: null, runner: null, jump: null, container: null, cloud: null,
  )
}

pure recorded(hosts: Map[inventory.Host], name: Str) -> inventory.Host? {
  if name in hosts.keys() { hosts.get(name)? } else { null }
}

# The node that is to be enrolled as name. Being in the tailnet only proposes it.
proc proposed(world: World, name: Str) [env, process, error] -> Result[tailnet.Node, Error] {
  let node = tailnet.joined(world.net, name)?
  for host in world.loaded.hosts.values() {
    if host.id != name and host.tailnet == node.address {
      fail f"{name}: its address {node.address} belongs to {host.id} in {HOSTS_FILE}"
    }
  }
  Ok(node)
}

pure choice(label: Str, value: Str?, none: Str, flag: Str) -> Str {
  if value == null { f"  {check.pad(label, 17)}{none}  (default of {PROFILE}; {flag})" } else { f"  {check.pad(label, 17)}{value}  ({flag})" }
}

pure same_request(known: inventory.Host, node: tailnet.Node, parsed: options.Args) -> Result[Unit, Error] {
  let name = known.id
  if known.retiring {
    fail f"{name}: is registered and retiring"
  }
  if known.transport != "ssh" or known.provisioner_profile != parsed.profile {
    fail f"{name}: is already registered, with profile {known.provisioner_profile} and transport {known.transport}"
  }
  if known.tailnet != node.address {
    fail f"{name}: is registered at {known.tailnet ?? "no address"}, and the tailnet has it at {node.address}; after a reinstall, run bin/iac host replace {name}"
  }
  let lanes = if known.cpu_lanes == null { "" } else { f"{known.cpu_lanes ?? 0}" }
  for pair in [
    ["--memory-reserved", parsed.memory_reserved ?? "", known.memory_reserved ?? ""], ["--cpu-lanes", parsed.cpu_lanes ?? "", lanes],
    ["--disk-free-min", parsed.disk_free_min ?? "", known.disk_free_min ?? ""],
  ] {
    if pair[1] != "" and pair[1] != pair[2] {
      fail f"{name}: is registered with another value for {pair[0]}: {shown(pair[2])}; change it in {HOSTS_FILE}"
    }
  }
  Ok()
}

proc register(world: World, name: Str, parsed: options.Args) [env, fs, process, time, error] -> Result[Goal, Error] {
  if parsed.profile != PROFILE {
    fail f"host register needs --profile {PROFILE}, the one profile it knows"
  }
  let node = proposed(world, name)?
  let known = recorded(world.loaded.hosts, name)
  if known != null {
    same_request(known, node, parsed)?
  }
  let facts = probe(world.loaded.hosts, known ?? provisional(name))?
  verify(name, PROFILE, node.address, facts)?
  # A record that an interrupted run wrote stands, although the machine's usr may have moved on since.
  let entry = hostfiles.Entry(
    name:, lifecycle: "static", reconcile: ["usr", "checkouts"], user: facts.user, tailnet: node.address,
    memory_reserved: if known == null { parsed.memory_reserved } else { known.memory_reserved },
    cpu_lanes: if known == null { parsed.cpu_lanes } else if known.cpu_lanes == null { null } else { f"{known.cpu_lanes ?? 0}" },
    disk_free_min: if known == null { parsed.disk_free_min } else { known.disk_free_min },
    profile: PROFILE, revision: if known == null { facts.revision } else { known.provisioner_revision },
  )
  let text = if name in world.base.keys() { world.text } else { hostfiles.add(world.text, hostfiles.block(entry)?) }
  let about = ["discovered", f"  node      {tailnet.describe(node)}"] + describe(facts) + [
    "policy",
    f"  lifecycle        static  (default of {PROFILE})",
    f"  reconcile        usr, checkouts  (default of {PROFILE})",
    f"  managed          false  (iac deploys nothing there)",
    choice("memory_reserved", entry.memory_reserved, "none, so agent work has no memory limit of its own", "--memory-reserved"),
    choice("cpu_lanes", entry.cpu_lanes, "none", "--cpu-lanes"),
    choice("disk_free_min", entry.disk_free_min, "none", "--disk-free-min"),
  ]
  Ok(Goal(text:, about:, registry: facts.registry))
}

proc replace(world: World, name: Str) [env, fs, process, time, error] -> Result[Goal, Error] {
  guard let old = recorded(world.base, name) else {
    fail f"{name}: is not registered; run bin/iac host register {name} --profile {PROFILE}"
  }
  if old.retiring or old.transport != "ssh" or old.tailnet == null {
    fail f"{name}: replace is for a host that is not retiring and that iac reaches over ssh in the tailnet"
  }
  let node = proposed(world, name)?
  let facts = probe(world.loaded.hosts, old)?
  verify(name, old.provisioner_profile, node.address, facts)?
  let before = old.tailnet ?? ""
  if before == node.address {
    return Ok(Goal(text: world.text, about: [f"{HOSTS_FILE} already names this machine", f"  node      {tailnet.describe(node)}"] + describe(facts), registry: facts.registry))
  }
  let current = recorded(world.loaded.hosts, name) ?? old
  let revision = if current.tailnet == node.address { current.provisioner_revision } else { facts.revision }
  let left = [item for item in world.net.nodes if item.address == before]
  let about = [
    "old machine",
    if left.is_empty() { f"  node      {before}  no longer in the tailnet" } else { f"  node      {tailnet.describe(left[0])}" },
    f"  profile   {old.provisioner_profile}, usr {old.provisioner_revision}",
    "new machine",
    f"  node      {tailnet.describe(node)}",
  ] + describe(facts)
  Ok(Goal(text: hostfiles.readdress(world.text, name, node.address, revision)?, about:, registry: facts.registry))
}

# What still names a host: placements, runners and jumps of other hosts, scopes, ledger entries, workloads and artifacts.
proc dependents(root: Path, loaded: inventory.Inventory, name: Str) [fs, error] -> Result[List[Str], Error] {
  var found = [f"host {host.id}" for host in loaded.hosts.values() if host.placement == name or host.runner == name or host.jump == name]
  found += [f"scope {scope.id}" for scope in loaded.scopes.values() if name in scope.hosts]
  found += [f"{resource.kind} {resource.id}" for resource in loaded.resources.values() if resource.host == name and resource.state != "retired"]
  found += [f"artifact {item.id}" for item in artifacts.load(root, loaded.hosts)? if item.host == name]
  let directory = root / "inventory/workloads"
  if directory.is_dir() ?? false {
    for file in fs.children(directory)? {
      if file.name.ends_with(".toml") {
        let record = records.read_workload(root, file.name.byte_slice(0, length: file.name.byte_len() - 5))?
        for environment in records.environments_of(record)? {
          let target = records.workload_target(records.load_environment(record, environment, loaded)?)
          if target.host == name {
            found += [f"workload {records.label(target)}"]
          }
        }
      }
    }
  }
  Ok(found)
}

proc retire(world: World, name: Str) [fs, error] -> Result[Goal, Error] {
  guard let host = recorded(world.base, name) else {
    fail f"{name}: is not registered"
  }
  if host.transport == "local" {
    fail f"{name}: is the controller"
  }
  let using = dependents(world.root, world.loaded, name)?
  if !using.is_empty() {
    fail f"{name}: still in use by {using.join(", ")}; move them first"
  }
  let about = [
    "effect", "  usr stops keeping this host current; its record, its policy alias and its tailnet node stay", "  nothing on the machine is changed or deleted",
  ]
  Ok(Goal(text: if host.retiring { world.text } else { hostfiles.retire(world.text, host)? }, about:, registry: null))
}

proc reconcile(world: World, name: Str) [env, fs, process, time, error] -> Result[Goal, Error] {
  guard let host = recorded(world.base, name) else {
    fail f"{name}: is not registered; run bin/iac host register {name} --profile {PROFILE}"
  }
  if host.retiring {
    fail f"{name}: is retiring, so nothing keeps it current"
  }
  var about: List[Str] = []
  var registry: Str? = null
  if host.tailnet != null {
    let nodes = [node for node in world.net.nodes if node.label == name]
    if nodes.len() != 1 or nodes[0].address != host.tailnet {
      let now = if nodes.is_empty() { "not in the tailnet" } else { f"at {nodes[0].address}" }
      fail f"{name}: is registered at {host.tailnet ?? ""} and is {now}; after a reinstall, run bin/iac host replace {name}"
    }
    if !nodes[0].online or nodes[0].expired {
      fail f"{name}: cannot be reached: {tailnet.describe(nodes[0])}"
    }
    about = [f"  node      {tailnet.describe(nodes[0])}"]
    if host.transport == "ssh" or host.transport == "local" {
      let facts = probe(world.loaded.hosts, host)?
      verify(name, host.provisioner_profile, nodes[0].address, facts)?
      about += describe(facts)
      registry = facts.registry
    }
  }
  Ok(Goal(text: world.text, about:, registry:))
}

# The usr command that brings a host up to date, as the words after "sh sync hosts"; empty for a host usr does not keep current.
pure sync_words(host: inventory.Host) -> List[Str] {
  let own = "usr" in host.reconcile
  let repositories = "checkouts" in host.reconcile
  if own and repositories {
    ["reconcile", host.id]
  } else if own {
    ["apply", host.id]
  } else if repositories {
    ["repos", host.id]
  } else {
    []
  }
}

proc sync_passes(tree: Path, words: List[Str]) [env, process, error] -> Bool {
  let command = ["sh", "sync", "hosts"] + words
  let out = cd (tree) { try run.capture --text --timeout=CHECK_LIMIT @command }?
  match out {
    Ok(found) => found.status.ok
    Err(_) => false
  }
}

# Whether usr finds nothing to do on a host, by the read-only commands that cover what it keeps there.
proc synced(tree: Path, host: inventory.Host) [env, process, error] -> Bool {
  if "checkouts" in host.reconcile and !sync_passes(tree, ["status", host.id]) {
    return false
  }
  "usr" not in host.reconcile or sync_passes(tree, ["doctor", host.id])
}

pure digest(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

pure good(host: Str?, name: Str, detail: Str) -> Check {
  Check(host:, check: name, state: .Good, detail:, repair: null)
}

pure problem(host: Str?, name: Str, detail: Str, repair: Str) -> Check {
  Check(host:, check: name, state: .Problem, detail:, repair:)
}

pure skipped(host: Str?, name: Str, detail: Str) -> Check {
  Check(host:, check: name, state: .Skipped, detail:, repair: null)
}

pure publish(root: Path, tree: Path) -> Str {
  f"IAC_ROOT={transport.quote(root.display())} make -C {transport.quote(tree.display() + "/tailscale")} apply"
}

# The inventory against what is rendered from it, here and upstream.
proc projected(loaded: inventory.Inventory, config: usr.Config, tree: Path, repair: Str) [env, fs, process, error] -> Result[List[Check], Error] {
  let stale = usr.verify_in(loaded, tree)?
  if !stale.is_empty() {
    return Ok([problem(null, "projection", line, repair) for line in stale])
  }
  var checks = [good(null, "projection", f"{tree} has what {HOSTS_FILE} renders")]
  for item in [[loaded.root.display(), HOSTS_FILE], [loaded.root.display(), config.policy], [tree.display(), config.usr_hosts], [tree.display(), config.usr_policy]] {
    let place = Path(item[0])
    match checkout.pushed(place, item[1], (place / item[1]).read_text()?) {
      null => checks += [skipped(null, "pushed", f"{place / item[1]}: the checkout tracks no branch")]
      found => if !(found ?? true) { checks += [problem(null, "pushed", f"{place / item[1]}: differs from the upstream branch", repair)] }
    }
  }
  Ok(checks + [skipped(null, "live policy", f"the tailnet's own policy is not read; publish a changed one with: {publish(loaded.root, tree)}")])
}

pure reservation(host: inventory.Host, facts: Facts) -> List[Check] {
  let declared = host.memory_reserved ?? ""
  let enforced = facts.reserve
  if declared == enforced {
    return if declared == "" { [] } else { [good(host.id, "reservation", f"{declared} of memory is reserved")] }
  }
  let rerun = f"ssh {host.id} 'doas env INSTALL_MODE={host.provisioner_profile} sh usr/host/alpine/install.sh' (LAUNCHER_FILE the first time: usr docs/host-admission.md)"
  [problem(host.id, "reservation", f"memory_reserved is {shown(declared)}, and the machine was provisioned with {shown(enforced)}", f"rerun its provisioner: {rerun}")]
}

# What a machine says about itself against its record.
proc machine(loaded: inventory.Inventory, host: inventory.Host, registry: Str) [env, fs, process, time, error] -> List[Check] {
  let facts = match probe(loaded.hosts, host) {
    Ok(found) => found
    Err(error) => {
      return [skipped(host.id, "machine", error.message)]
    }
  }
  if let Err(error) = verify(host.id, host.provisioner_profile, host.tailnet ?? "", facts) {
    return [problem(host.id, "machine", error.message, f"correct the machine, or after a reinstall run bin/iac host replace {host.id}")]
  }
  var checks = [good(host.id, "machine", f"{host.provisioner_profile} on {facts.rootfs}, usr {facts.revision.byte_slice(0, length: 12)}")]
  checks += reservation(host, facts)
  if "usr" in host.reconcile {
    checks += [if facts.registry == registry {
      good(host.id, "registry", "the machine has the current host registry")
    } else {
      problem(host.id, "registry", "the machine's usr has another host registry", f"bin/iac host reconcile {host.id}")
    }]
  }
  checks
}

pure membership(host: inventory.Host, net: tailnet.Tailnet) -> Check {
  let address = host.tailnet ?? ""
  let named = [node for node in net.nodes if node.label == host.id]
  if named.is_empty() {
    return problem(host.id, "tailnet", f"no node has this name; {address} is registered", f"join the machine to the tailnet, or run bin/iac host retire {host.id}")
  }
  let node = named[0]
  if node.address != address {
    return problem(host.id, "tailnet", f"registered at {address}, and the node is {tailnet.describe(node)}", f"bin/iac host replace {host.id}")
  }
  if node.expired {
    return problem(host.id, "tailnet", tailnet.describe(node), "log the node in to the tailnet again")
  }
  if node.online { good(host.id, "tailnet", tailnet.describe(node)) } else { skipped(host.id, "tailnet", f"{tailnet.describe(node)}; nothing on it was checked") }
}

# Every check of one host. passed says that its usr sync was found in order just now; thorough asks usr to look at the machine.
proc host_checks(loaded: inventory.Inventory, host: inventory.Host, net: tailnet.Tailnet?, tree: Path, registry: Str, thorough: Bool, passed: Bool) [env, fs, process, time, error] -> Result[List[Check], Error] {
  if host.retiring {
    return Ok([skipped(host.id, "machine", "retiring, so it is not contacted")])
  }
  if host.tailnet == null {
    return Ok([skipped(host.id, "machine", "not in the tailnet, and usr does not keep it current; bin/iac observe reads it")])
  }
  guard let live = net else {
    return Ok([skipped(host.id, "machine", "the tailnet cannot be read from here")])
  }
  let member = membership(host, live)
  if member.state != .Good {
    return Ok([member])
  }
  var checks = [member]
  let here = live.self.address == controller(loaded.hosts)?.tailnet
  if host.transport == "ssh" or (host.transport == "local" and here) {
    checks += machine(loaded, host, registry)
  } else {
    checks += [skipped(host.id, "machine", if host.transport == "local" { "only the controller itself can be asked" } else { f"transport {host.transport} cannot run commands" })]
  }
  if host.reconcile.is_empty() {
    return Ok(checks)
  }
  let repair = f"bin/iac host reconcile {host.id}"
  checks += [if !here {
    skipped(host.id, "sync", "only the controller records and runs the usr sync")
  } else if !thorough {
    skipped(host.id, "sync", f"run bin/iac host doctor {host.id} to have usr look at it")
  } else if passed or synced(tree, host) {
    good(host.id, "sync", "usr finds nothing to do")
  } else {
    problem(host.id, "sync", f"usr is not in order; see sh sync hosts doctor {host.id} in {tree}", repair)
  }]
  Ok(checks)
}

proc examine(loaded: inventory.Inventory, name: Str?, passed: Bool) [env, fs, process, time, error] -> Result[List[Check], Error] {
  let config = usr.config(loaded.root)?
  let tree = usr.usr_root(config)?
  let wanted = [host for host in loaded.hosts.values() if name == null or host.id == name]
  if wanted.is_empty() {
    fail f"{name ?? ""}: is not registered in {HOSTS_FILE}"
  }
  let kept = [host.id for host in loaded.hosts.values() if "usr" in host.reconcile]
  let repair = f"bin/iac host reconcile {name ?? (if kept.is_empty() { "NAME" } else { kept[0] })}"
  var checks = projected(loaded, config, tree, repair)?
  let policy = (loaded.root / config.policy).read_bytes()?
  let registry = [hash.sha256(item.content).hex() for item in usr.tree_files(config, loaded, policy)? if item.path == config.usr_hosts][0]
  let net: tailnet.Tailnet? = match tailnet.read() {
    Ok(found) => found
    Err(error) => {
      checks += [skipped(null, "tailnet", error.message)]
      null
    }
  }
  for host in wanted {
    checks += host_checks(loaded, host, net, tree, registry, name != null, passed)?
  }
  Ok(checks)
}

pure sound(checks: List[Check]) -> Bool {
  [item for item in checks if item.state == .Problem].is_empty()
}

pure check_lines(checks: List[Check]) -> List[Str] {
  var lines: List[Str] = []
  for item in checks {
    let detail = [tui.safe_single_line(line) for line in item.detail.lines()].join("; ")
    lines += [f"{check.pad(f"{item.state}", 8)} {check.pad(item.host ?? "-", 18)} {check.pad(item.check, 12)} {detail}"]
    if item.repair != null {
      lines += [f"         repair: {item.repair}"]
    }
  }
  lines
}

proc report(lines: List[Str]) [io, error] -> Result[Unit, Error] {
  for line in lines {
    print (line)
  }
  io.flush_stdout()
}

proc doctor(loaded: inventory.Inventory, parsed: options.Args) [env, fs, io, process, time, error] -> Result[Int, Error] {
  let checks = examine(loaded, parsed.release, false)?
  if parsed.json {
    print (pyjson.pretty({schema: 1, ok: sound(checks), checks: checks})?)
  } else {
    report(check_lines(checks))?
  }
  Ok(if sound(checks) { 0 } else { 1 })
}

pure listed(host: inventory.Host) -> Str {
  let life = if host.retiring { "retiring" } else { host.lifecycle }
  let kept = if host.reconcile.is_empty() { "-" } else { host.reconcile.join(",") }
  f"{check.pad(host.id, 20)} {check.pad(host.kind, 12)} {check.pad(life, 10)} {check.pad(host.tailnet ?? "-", 16)} {check.pad(host.provisioner_profile, 14)} {kept}"
}

proc list(loaded: inventory.Inventory, parsed: options.Args) [io, error] -> Result[Int, Error] {
  let hosts = loaded.hosts.values()
  if parsed.json {
    print (pyjson.pretty({schema: inventory.SCHEMA, hosts: [inventory.entry_json(host) for host in hosts]})?)
  } else {
    report([listed(host) for host in hosts])?
  }
  Ok(0)
}

# Refuse an edit that touches the record of any other host.
pure only(name: Str, before: Map[inventory.Host], after: Map[inventory.Host]) -> Result[Unit, Error] {
  for id in before.keys() + after.keys() {
    if id != name and recorded(before, id) != recorded(after, id) {
      fail f"{HOSTS_FILE}: the edit for {name} would change {id}; edit it by hand"
    }
  }
  Ok()
}

proc side(label: Str, repo: checkout.Repo, wanted: List[checkout.Wanted], message: Str) [env, fs, process, error] -> Result[Side, Error] {
  Ok(Side(label:, repo:, wanted:, progress: checkout.progress(repo, wanted)?, message:))
}

pure side_lines(one: Side) -> List[Str] {
  if one.progress == .Published {
    return [f"{one.label}: nothing to change"]
  }
  var lines: List[Str] = []
  for item in one.wanted {
    let changed = hostfiles.changes(item.before, item.content)
    if !changed.is_empty() {
      lines += [f"{one.repo.root / item.path}"] + [f"  {line}" for line in changed]
    }
  }
  let act = if one.progress == .Committed { "push the commit" } else { "commit and push" }
  lines + [f"{one.label}: {act} to origin/{one.repo.branch}: {one.message}"]
}

# Bring one checkout to its goal from wherever it is.
proc finish(one: Side) [env, fs, io, process, error] -> Result[Unit, Error] {
  var repo = one.repo
  if one.progress == .Open {
    repo = checkout.commit(repo, one.wanted, one.message)?
    eprint --flush f"{one.label}: committed {repo.head.byte_slice(0, length: 12)}"
  }
  if one.progress != .Published {
    checkout.push(repo)?
    eprint --flush f"{one.label}: pushed to origin/{repo.branch}"
  }
  Ok()
}

proc approved(name: Str) [env, io, net, process, error] -> Result[Bool, Error] {
  if !unix.isatty(0) {
    fail "approval needs a terminal; nothing was changed"
  }
  let _ = unix.write_fd(2, bytes.from_text(f"Type {name} to approve: "))?
  Ok(io.stdin_line()?.trim() == name)
}

proc sync_host(tree: Path, words: List[Str]) [env, process, error] -> Result[Unit, Error] {
  let argv = ["sh", "sync", "hosts"] + words
  let status = process.run(process.command_argv("sh", argv, cwd: tree, stdin: p"/dev/null", timeout: SYNC_LIMIT))?
  if !status.ok {
    fail f"sh sync hosts {words.join(" ")} failed in {tree}; correct what it names and run this command again"
  }
  Ok()
}

proc change(loaded: inventory.Inventory, verb: Verb, parsed: options.Args) [env, fs, io, net, process, time, error] -> Result[Int, Error] {
  let root = loaded.root
  let name = parsed.release ?? ""
  let action = parsed.target ?? ""
  let owner = controller(loaded.hosts)?
  let net = tailnet.read()?
  if net.self.address != owner.tailnet {
    fail f"host {action} runs only on the controller, {owner.id}; this machine is {net.self.label}"
  }
  let config = usr.config(root)?
  let tree = usr.usr_root(config)?
  let repo = checkout.inspect(root)?
  let usr_repo = checkout.inspect(tree)?
  let text = checkout.upstream_text(repo, HOSTS_FILE)?
  let base = parse_hosts(text)?
  let world = World(root:, loaded:, net:, base:, text:)
  let goal = match verb {
    Register => register(world, name, parsed)?
    Replace => replace(world, name)?
    Retire => retire(world, name)?
    else => reconcile(world, name)?
  }
  let hosts = parse_hosts(goal.text)?
  only(name, base, hosts)?
  let desired = {...loaded, hosts: hosts}
  let old_policy = checkout.upstream_text(repo, config.policy)?
  let policy = hostfiles.policy(old_policy, config.policy, inventory.host_map(desired))?
  let records = [checkout.Wanted(path: HOSTS_FILE, before: text, content: goal.text), checkout.Wanted(path: config.policy, before: old_policy, content: policy)]
  let ours = side("iac", repo, records, f"chore(inventory): {action} {name}")?
  var files: List[checkout.Wanted] = []
  for item in usr.tree_files(config, desired, bytes.from_text(policy))? {
    files += [checkout.Wanted(path: item.path, before: checkout.upstream_text(usr_repo, item.path)?, content: item.content.utf8()?)]
  }
  let theirs = side("usr", usr_repo, files, f"chore(sync): {action} {name} in the host registry")?
  let host = hosts.get(name)?
  let words = sync_words(host)
  let registry = [digest(item.content) for item in files if item.path == config.usr_hosts][0]
  let level = ours.progress == .Published and theirs.progress == .Published
  if level and (words.is_empty() or (goal.registry == registry and synced(tree, host))) {
    print f"{name}: nothing to do; every step of host {action} is done"
    return conclude(root, name, action, [], true)
  }
  let republish = ![item for item in files if item.path == config.usr_policy and item.before != item.content].is_empty()
  let steps = side_lines(ours) + side_lines(theirs) + (if words.is_empty() { [] } else { [f"usr: run sh sync hosts {words.join(" ")} in {tree}"] })
  report([f"host {action} {name}"] + goal.about + ["plan"] + steps)?
  if parsed.dry_run {
    print "dry run: nothing was changed"
    return Ok(0)
  }
  if !parsed.yes and !approved(name)? {
    eprint "iac: not approved; nothing was changed"
    return Ok(1)
  }
  finish(ours)?
  finish(theirs)?
  if !words.is_empty() {
    sync_host(tree, words)?
  }
  let left = if republish { [f"publish the tailnet policy: {publish(root, tree)}"] } else { [] }
  conclude(root, name, action, left, false)
}

# Look at the finished host and say what is left to the operator.
proc conclude(root: Path, name: Str, action: Str, left: List[Str], passed: Bool) [env, fs, io, process, time, error] -> Result[Int, Error] {
  let checks = examine(inventory.load(root)?, name, passed)?
  report(check_lines(checks) + [f"left to you: {line}" for line in left])?
  if !sound(checks) {
    eprint f"iac: host {action} {name}: its steps are done, and doctor found the problems above"
    return Ok(1)
  }
  print f"{name}: host {action} is complete"
  Ok(0)
}

## "host": enroll, list, examine, reconcile, replace or retire a host. Returns the exit status.
export proc command(loaded: inventory.Inventory, state: Path, parsed: options.Args) [env, fs, io, net, process, time, error] -> Result[Int, Error] {
  let verb = verb_of(parsed.target) ?? .List
  if verb == .List {
    return list(loaded, parsed)
  }
  if verb == .Doctor {
    return doctor(loaded, parsed)
  }
  if parsed.dry_run {
    return change(loaded, verb, parsed)
  }
  match lock.acquire(state, "hosts") {
    Ok(held) => {
      defer { let _ = lock.release(held) }
      change(loaded, verb, parsed)
    }
    Err(lock.LockError.Held {..}) => {
      fail "another iac host command is running"
    }
    Err(error) => Err(error)
  }
}
