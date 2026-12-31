##! The one program of a leased machine. `worker run` is its service: it gives the machine its lease and switches it off when that ends, which
##! deletes it. Everything else can fail, hang or be repeated without moving the end. `docs/boxes/development.md` says what others can rely on.

use worker_rules

const USAGE = "usage: worker run | start | renew ENDS | idle | device"
const KEPT = p"/var/lib/worker/lease.json"
# Files that are gone after a restart. Only root can read them.
const NOW = p"/run/worker"
const TREE = p"/sys/fs/cgroup/experimental"
const LAUNCHER = p"/usr/local/bin/smolrunners-launcher"
const HOOKS = p"/etc/worker/drain.d"
const SSH_KEYS = p"/etc/ssh/worker_keys"
const HOST_KEY = p"/etc/ssh/ssh_host_ed25519_key.pub"
const USER = "josh"
const HOME = p"/home/josh"
const LABEL = "worker-home"
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html
const AMAZON = ["http://169.254.169.254", "http://[fd00:ec2::254]"]
# https://docs.cloud.google.com/compute/docs/metadata/querying-metadata
const GOOGLE = "http://169.254.169.254/computeMetadata/v1"
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html
const SPOT = "meta-data/spot/instance-action"
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/rebalance-recommendations.html
const REBALANCE = "meta-data/events/recommendations/rebalance"
# https://docs.cloud.google.com/compute/docs/instances/create-use-spot
const PREEMPTED = "instance/preempted"
# https://learn.microsoft.com/en-us/azure/virtual-machines/instance-metadata-service
const AZURE = "http://169.254.169.254/metadata"
const AZURE_MACHINE = "instance/compute/vmId?api-version=2021-01-01&format=text"
const AZURE_USER_DATA = "instance/compute/userData?api-version=2021-01-01&format=text"
# https://learn.microsoft.com/en-us/azure/virtual-machines/linux/scheduled-events
const AZURE_EVENTS = "scheduledevents?api-version=2020-07-01"
# Only a disk whose name begins like this is erased. A volume that keeps something is an "Amazon Elastic Block Store" or an "MSFT NVMe Accelerator":
# https://learn.microsoft.com/en-us/azure/virtual-machines/enable-nvme-temp-faqs
const LOCAL_DISK = rx"^(Amazon EC2 NVMe Instance Storage|Microsoft NVMe Direct Disk)"
# The drivers of the card that Azure passes through beside its own:
# https://learn.microsoft.com/en-us/azure/virtual-network/accelerated-networking-how-it-works
const PASSED = rx"^(mana|mlx.*)$"
# Azure has no time server but the clock of the host: https://learn.microsoft.com/en-us/azure/virtual-machines/linux/time-sync
const HOST_CLOCK = "hyperv"
# chronyd reads what is here.
const CLOCKS = p"/run/chrony-host"
const SECOND = 1000000000
const LOOK = 5s
# A machine that nobody can reach by then is of no use.
const PATIENCE = 900 * SECOND
const REFUSED = 2
# Google deletes a machine up to 30 seconds after its end, but keeps one that switched itself off, with a disk that costs something:
# https://docs.cloud.google.com/compute/docs/instances/limit-vm-runtime
const DELETED = 60s

error WorkerError = Failed(message: Str)

enum Owner: Str { Amazon = "amazon", Google = "google", Azure = "azure" }
type Service = {owner: Owner, address: Str, token: Str}
type Tailnet = {BackendState: Str}

pure failed(message: Str) -> Error {
  WorkerError.Failed(message)
}

# The provider keeps what is written to the console, so it can be read when nothing else works.
proc say(message: Str) {
  let fd = unix.open_fd(p"/dev/console", write: true, flags: ["noctty"])?
  defer { let _ = unix.close_fd(fd) }
  let _ = unix.write_fd(fd, bytes.from_text(f"worker: {message}\n"))?
}

# --- The metadata service --------------------------------------------------

proc connect() -> Result[Service, Error] {
  for address in AMAZON {
    let asked = net.request({method: "PUT", url: f"{address}/latest/api/token", headers: [{name: "X-aws-ec2-metadata-token-ttl-seconds", value: "21600"}], timeout: 2s, max_body_bytes: 1024, redirects: 0})
    if let Ok(reply) = asked { return Ok(Service(owner: .Amazon, address:, token: reply.body as Str)) when reply.status == 200 }
  }
  let google = Service(owner: .Google, address: GOOGLE, token: "")
  if let Ok(found) = told(google, "instance/id") { return Ok(google) when found != null }
  let azure = Service(owner: .Azure, address: AZURE, token: "")
  if let Ok(found) = told(azure, AZURE_MACHINE) { return Ok(azure) when found != null }
  Err(failed("the metadata service does not answer"))
}

# What is at PATH, or null if there is nothing.
proc told(service: Service, path: Str) -> Result[Str?, Error] {
  let url = if service.owner == .Amazon { f"{service.address}/latest/{path}" } else { f"{service.address}/{path}" }
  let header = match service.owner {
    Amazon => {name: "X-aws-ec2-metadata-token", value: service.token}
    Google => {name: "Metadata-Flavor", value: "Google"}
    Azure => {name: "Metadata", value: "true"}
  }
  let reply = net.request({method: "GET", url: url, headers: [header], timeout: 2s, max_body_bytes: 65536, redirects: 0})?
  match reply.status {
    200 => Ok(reply.body as Str)
    404 => Ok(null)
    other => Err(failed(f"the metadata service answered {other}"))
  }
}

proc notice(service: Service) -> Result[worker_rules.Notice?, Error] {
  match service.owner {
    Amazon => {
      return Ok(worker_rules.Notice(reason: .Spot, seconds: worker_rules.NOTICE)) when told(service, SPOT)? != null
      return Ok(worker_rules.Notice(reason: .Rebalance, seconds: worker_rules.NOTICE)) when told(service, REBALANCE)? != null
      Ok(null)
    }
    Google => Ok(if told(service, PREEMPTED)? == "TRUE" { worker_rules.Notice(reason: .Spot, seconds: worker_rules.NOTICE) } else { null })
    Azure => worker_rules.azure_notice(told(service, AZURE_EVENTS)? ?? "")
  }
}

proc user_data() -> Result[worker_rules.Boot, Error] {
  let service = connect()?
  let path = match service.owner {
    Amazon => "user-data"
    Google => "instance/attributes/user-data"
    Azure => AZURE_USER_DATA
  }
  let found = told(service, path)? ?? ""
  return Err(worker_rules.RuleError.Refused("there is no user data")) when found == ""
  let text = if service.owner == .Azure { worker_rules.decoded(found)? } else { found }
  worker_rules.accepted(text, time.now() / 1000)
}

# --- The lease -------------------------------------------------------------

proc keep(lease: worker_rules.Lease) {
  KEPT.write_atomic(json.encode(lease)? + "\n", durability: .Full)
  (NOW / "end.json").write_atomic(json.encode(worker_rules.end_of(lease.ends, time.now(), time.boottime()?))? + "\n")
}

proc kept() -> Result[worker_rules.Lease, Error] {
  json.read(KEPT)?.require(worker_rules.Lease)
}

proc name_machine(name: Str) {
  unix.set_hostname(name)
  p"/etc/hostname".write(name + "\n")
  p"/etc/hosts".write(f"127.0.0.1 localhost.localdomain localhost {name}\n::1 localhost localhost.localdomain {name}\n")
}

# Builds are done below the home directory, so that is what the machine's own fast disks hold. The label comes last: a disk that has it is whole.
proc use_local_disks() {
  return when fs.mount_for(HOME)?.mounted_on == HOME
  let disks = [f"/dev/{entry.path.name()}" for entry in fs.children(p"/sys/class/block")? if rx"^nvme[0-9]+n[0-9]+$".matches(entry.path.name()) and LOCAL_DISK.matches((entry.path / "device/model").read_text()?)] |> sort
  return when disks.is_empty()
  let array = p"/dev/md/worker"
  if disks.len() > 1 {
    let _ = run.capture --text mdadm --assemble --scan
    if !array.exists() { run mdadm --create $array --run --quiet --homehost=any --level=0 f"--raid-devices={disks.len()}" @disks }
  }
  let device = if disks.len() > 1 { array.display() } else { disks[0] }
  if !(run.capture --text findfs f"LABEL={LABEL}").status.ok {
    run mkfs.xfs -q -f -K -m reflink=1 $device
    let place = NOW / "disk"
    place.mkdir()
    run mount -t xfs -o noatime $device $place
    run cp -a f"{HOME}/." $place
    run chown f"{USER}:{USER}" $place
    run umount $place
    run xfs_admin -L $LABEL $device
  }
  run mount -t xfs -o noatime $device $HOME
}

proc tailnet_state() -> Result[Str, Error] {
  Ok(json.decode((run.capture --text --timeout=10s tailscale status --json).stdout)?.require(Tailnet)?.BackendState)
}

# Everybody can read a program's arguments, so the key goes through a file that only root can read, for as long as it is needed.
proc join(boot: worker_rules.Boot) {
  let key = NOW / "key"
  defer { let _ = key.remove() }
  key.write(boot.tailnet_key)
  let joined = run.capture --text --timeout=90s tailscale up f"--auth-key=file:{key}" f"--hostname={boot.lease}" --timeout=60s
  return Err(failed("tailscale could not join the tailnet")) when !joined.status.ok
}

# Everything that can be repeated after it failed, was killed, or the machine was started again. The key is read again if it is still needed.
proc start() {
  # Without these rules every job could read the user data.
  run nft list table inet worker > /dev/null
  var boot: worker_rules.Boot? = null
  if !KEPT.exists() {
    let fresh = user_data()?
    SSH_KEYS.write_atomic([f"{key}\n" for key in fresh.ssh_keys].join(""))
    keep(worker_rules.Lease(lease: fresh.lease, ends: fresh.ends, campaign: fresh.campaign, exit_node: fresh.exit_node))
    boot = fresh
  }
  let lease = kept()?
  if !(NOW / "end.json").exists() { keep(lease) }
  name_machine(lease.lease)
  use_local_disks()
  let state = tailnet_state()?
  if state == "NeedsLogin" { join(boot ?? user_data()?) } else if state != "Running" { return Err(failed(f"tailscale is {state}")) }
  if let node = lease.exit_node { run --timeout=30s tailscale set f"--exit-node={node}" --exit-node-allow-lan-access }
  let host_key = HOST_KEY.read_text()?.split(" ")
  say(f"host key {host_key[0]} {host_key[1].trim()}")
  (NOW / "ready").write("")
  say(f"ready {lease.lease}")
}

# Say what is wrong, once for as long as it stays the same.
proc complain(message: Str) {
  let last = NOW / "trouble"
  return when last.read_text() == Ok(message)
  last.write(message)
  say(message)
}

# --- The end ---------------------------------------------------------------

proc off(why: Str, owner: Owner? = null) {
  say(f"switching off: {why}")
  # An ephemeral node that logs out leaves the tailnet at once.
  let _ = run.capture --text --timeout=5s tailscale logout
  if owner == .Google { time.sleep(DELETED) }
  let _ = linux.poweroff()
  p"/proc/sysrq-trigger".write("o")
}

# The processes that agent-admit started, or everything of the user but its connections where nothing keeps them apart.
proc jobs() -> Result[List[Int], Error] {
  if LAUNCHER.exists() {
    return Ok([line as Int for file in TREE.glob("**/cgroup.procs")? for line in file.read_text()?.lines()])
  }
  Ok([found.pid for found in process.list()? if found.user == USER and !found.command.starts_with("sshd")])
}

proc begin_drain(drain: worker_rules.Drain) {
  let seconds = (drain.off - time.boottime()?) / SECOND
  say(f"draining for {seconds} s: {drain.reason}")
  # agent-admit starts nothing in a tree that takes no new cgroup.
  if !TREE.exists() { TREE.mkdir() }
  (TREE / "cgroup.max.descendants").write("0")
  for pid in jobs()? { let _ = process.kill(pid, signal: "TERM") }
  let console = p"/dev/console"
  for hook in fs.children(HOOKS)? {
    let argv = ["env", f"WORKER_REASON={drain.reason}", f"WORKER_SECONDS={seconds}", hook.path.display()]
    let _ = process.spawn(process.command_argv(argv[0], argv, stdout: console, stderr: console))?
  }
}

# Under the lock that `renew` takes too, so that a lease is not renewed while it ends.
proc decide(before: worker_rules.Drain?, said: worker_rules.Notice?) -> Result[worker_rules.Drain?, Error] {
  let _held = fs.lock(NOW / "lock")?
  guard let text = (NOW / "end.json").read_text() else { return Ok(before) }
  let end = json.decode(text)?.require(worker_rules.End)?
  let boot = time.boottime()?
  let found = worker_rules.drain_of(before, worker_rules.left(end, time.now(), boot), said, boot)
  if before == null and found != null { (NOW / "draining").write("") }
  Ok(found)
}

proc watch() {
  NOW.mkdir()
  NOW.chmod(0o700)
  # Nothing may end this process to free memory.
  p"/proc/self/oom_score_adj".write("-1000")
  var starting: ProcessHandle? = null
  var service: Service? = null
  var owner: Owner? = null
  var drain: worker_rules.Drain? = null
  loop {
    let ready = (NOW / "ready").exists()?
    return off("nobody can reach this machine") when !ready and time.boottime()? > PATIENCE
    if service == null { if let Ok(found) = connect() { service = found; owner = found.owner } }
    var said: worker_rules.Notice? = null
    if let known = service {
      match notice(known) {
        Ok(found) => { said = found }
        Err(_) => { service = null }
      }
    }
    let found = decide(drain, said)?
    if let now = found {
      return off(f"{now.reason}", owner) when now.off <= time.boottime()?
      if drain == null {
        if let Err(failure) = begin_drain(now) { complain(failure.message) }
      }
    }
    drain = found
    var pause = LOOK
    if let now = drain {
      let rest = time.millis((now.off - time.boottime()?) / 1000000)
      if rest < pause { pause = rest }
    }
    if let child = starting {
      if let done = process.wait_timeout([child], pause)? {
        starting = null
        return off("this machine has no lease") when done.status.exit_code() == Ok(REFUSED)
      }
    } else {
      time.sleep(pause)
      if !(NOW / "ready").exists() { starting = spawn run worker start ? }
    }
  }
}

# --- Devices ---------------------------------------------------------------

# mdev runs this for each network card and clock that appears.
proc device() {
  let name = env.get("MDEV")?
  match env.get("SUBSYSTEM")? {
    "net" => {
      # The second card belongs to the first one and may not get an address of its own. dhcpcd looks only after eth*.
      let driver = fp"/sys/class/net/{name}/device/driver"
      return unless driver.exists()? and PASSED.matches(driver.readlink()?.name())
      run ip link set $name name (f"vf{env.get("IFINDEX")?}") ?
    }
    "ptp" => {
      return unless fp"/sys/class/ptp/{name}/clock_name".read_text()?.trim() == HOST_CLOCK
      CLOCKS.mkdir()
      (CLOCKS / "clock.conf").write(f"refclock PHC /dev/{name} poll 3 dpoll -2 offset 0 stratum 2\n")
    }
    else => ()
  }
}

# --- Commands --------------------------------------------------------------

proc renew(word: Str) {
  let ends = word as Int
  let _held = fs.lock(NOW / "lock")?
  return Err(failed("this machine is already draining")) when (NOW / "draining").exists()
  keep({...kept()?, ends: worker_rules.accepted_end(ends, time.now() / 1000)?})
  print f"{ends}"
}

# For how many seconds agent-admit has had no job. It adds a line to its record when one ends.
proc idle() {
  return Err(failed("jobs on this machine have no budget, so nothing knows whether one runs")) when !LAUNCHER.exists()
  if "populated 1" in (TREE / "cgroup.events").read_text()? { print 0; return }
  var last = (NOW / "ready").metadata()?.modified
  if let Ok(record) = (HOME / ".local/state/agent-admit/jobs.tsv").metadata() { if record.modified > last { last = record.modified } }
  let seconds = time.now() / 1000 - last
  print f"{if seconds > 0 { seconds } else { 0 }}"
}

proc main() {
  match args {
    ["run"] => watch()
    ["start"] => start()
    ["renew", ends] => renew(ends)
    ["idle"] => idle()
    ["device"] => device()
    else => Err(failed(USAGE))
  }
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    if args == ["start"] { complain(failure.message) } else { eprint f"worker: {failure.message}" }
    match failure {
      worker_rules.RuleError.Refused {..} => exit REFUSED
      else => exit 1
    }
  }
}
