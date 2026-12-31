##! Qualify a leased machine's image: start it as AWS, Google or Azure would, with a pretended metadata service and a pretended Tailscale, and watch it work and end.
##! usr's host/alpine/vm/module.sh runs this like guests.xsh. Usage: worker_guests.xsh WORK DISK ISO SHARE SSH KEY XSH

use vmlib.vm
use guest
use hardware
use machines

const SIZE = "12G"
const MEMORY = 1536
# Its parts are joined only here, so that no scanner takes it for a real one.
const KEY = "tskey-" + "auth-kPRETENDED1CNTRL-0123456789abcdefPRETENDED--TLpretended/signature="
const LEASE = "w-7f3k2m"
const EXTENDED = 150
const SECOND = 1000000000

enum Owner: Str { Amazon = "amazon", Google = "google", Azure = "azure" }
# `address` is where the metadata service is over IPv4. The other one, which the machine reaches over IPv6, is always there with a network.
type Place = {address: Str, disks: Int, network: Bool, owner: Owner}
type Test = {name: Str, work: Path, started: Int, port: Int, booted: machines.Booted}
type Setting = {work: Path, base: Path, share: Path, ssh: Path, key: Path, xsh: Path, machine: hardware.Hardware}

proc passed(test: Str, what: Str) {
  print --flush f"ok    {test}: {what}"
}

proc orders(setting: Setting, ends: Int) -> Result[Map[Any], Error] {
  let public = (setting.share / "throwaway.pub").read_text()?.trim()
  Ok({schema: 1, lease: LEASE, ends: ends, campaign: "qualification", tailnet_key: KEY, exit_node: "threadripper", ssh_keys: [public]})
}

# What Azure says of its plans.
pure events(kinds: List[Str]) -> Result[Str, Error] {
  json.encode({DocumentIncarnation: kinds.len(), Events: [{EventId: "C7061BAC-AFDC-4513-B24B-AA5F13A16123", EventStatus: "Scheduled", EventType: kind, ResourceType: "VirtualMachine", Resources: [LEASE], NotBefore: "Mon, 19 Sep 2016 18:29:47 GMT", EventSource: "Platform", DurationInSeconds: -1} for kind in kinds]})
}

# Start a machine of its own. The metadata service holds `user_data`, or nothing if that is empty.
proc begin(setting: Setting, name: Str, place: Place, user_data: Str) -> Result[Test, Error] {
  let work = setting.work / name
  let service = work / "metadata"
  service.mkdir()
  (service / "requests").write("")
  if place.owner != .Amazon { (service / f"{place.owner}").write("") }
  if place.owner == .Azure { (service / "events").write(events(["Freeze"])?) }
  if user_data != "" { (service / "user-data").write(user_data) }
  let overlay = work / "boot.qcow2"
  run qemu-img create -q -f qcow2 -b (setting.base) -F qcow2 $overlay $SIZE
  var devices = ["-drive", f"file={vm.qemu_option_value(overlay.display())},format=qcow2,if=none,id=boot"] + setting.machine.attach
  let model = if place.owner == .Azure { "Microsoft NVMe Direct Disk v2" } else { "Amazon EC2 NVMe Instance Storage" }
  for index in range(place.disks) {
    let disk = work / f"local{index}.qcow2"
    run qemu-img create -q -f qcow2 $disk 3G
    devices += ["-drive", f"file={vm.qemu_option_value(disk.display())},format=qcow2,if=none,id=local{index}", "-device", f"nvme,serial=local{index},model={model},drive=local{index}"]
  }
  let started = time.monotonic()?
  let port = 20000 + started / 1000 % 40000
  # QEMU gives a machine for which no network is named one of its own.
  if !place.network { devices += ["-nic", "none"] } else {
    let answers = vm.qemu_option_value(f"{setting.xsh} {setting.share}/metadata.xsh -- {service}")
    devices += [
      "-netdev", "user,id=internet,ipv4=off,ipv6=on,ipv6-net=2001:db8::/64", "-device", "virtio-net-pci,netdev=internet",
      "-netdev", f"user,id=link,ipv6=off,restrict=on,net=169.254.0.0/16,host=169.254.0.2,dns=169.254.0.3,dhcpstart=169.254.9.15,guestfwd=tcp:{place.address}:80-cmd:{answers},guestfwd=tcp:169.254.169.250:80-cmd:{answers},hostfwd=tcp:127.0.0.1:{port + 1}-:22", "-device", "virtio-net-pci,netdev=link",
      "-netdev", f"user,id=tailnet,ipv6=off,restrict=on,net=10.0.9.0/24,hostfwd=tcp:127.0.0.1:{port}-10.0.9.15:22", "-device", "virtio-net-pci,netdev=tailnet,mac=52:54:00:00:09:15",
    ]
    if place.owner == .Azure { devices += ["-netdev", "user,id=passed,net=10.0.8.0/24", "-device", "e1000e,netdev=passed"] }
  }
  Ok(Test(name:, work:, started:, port:, booted: machines.start(work, MEMORY, devices)?))
}

proc said(test: Test, words: Str, seconds: Int, after: Int = 0) -> Result[Int, Error] {
  match guest.wait_for(test.booted.rig, after, words, seconds * 1000) {
    Ok(offset) => Ok(offset)
    Err(_) => Err(machines.failed(f"{test.name}: nothing said \"{words}\" on the console within {seconds} s"))
  }
}

# The machine switches itself off, and when it did in milliseconds since 1970.
proc ended(test: Test, seconds: Int) -> Result[Int, Error] {
  let status = vm.wait_exit(test.booted.running, machines.seconds_from(time.monotonic()?, seconds))?
  let at = time.now()
  return Err(machines.failed(f"{test.name}: QEMU failed")) unless status.ok
  vm.stop(test.booted.running)
  let console = guest.console_text(test.booted.rig)?
  if KEY in console or "PRETENDED" in console { return Err(machines.failed(f"{test.name}: the tailnet key is on the console")) }
  Ok(at)
}

pure ends_near(at: Int, wanted: Int) -> Bool {
  at > wanted - 2000 and at < wanted + 12000
}

proc check_machine(remote: machines.Remote) {
  machines.check(remote, "it is named after its lease", f"test \"$(hostname)\" = {LEASE}; test \"$(cat /etc/hostname)\" = {LEASE}; grep -q ' {LEASE}$' /etc/hosts")
  machines.check(remote, "no service crashed or is stopped", "! rc-status --all | grep -E 'crashed|stopped' | grep -v -E '^ *(savecache|killprocs|mount-ro) '")
  machines.check_root(remote)
  machines.check(remote, "the home directory is on both local disks, with reflinks", "awk '$2 == \"/home/josh\" { print $1, $3 }' /proc/mounts | grep xfs; grep -c 'raid0.*nvme.*nvme' /proc/mdstat; echo text >one; cp --reflink=always one two; rm one two; test -d usr/.git")
  machines.check(remote, "the metadata service is reached without the exit node", "ip rule show | grep -q '^5000:.*169.254.0.0/16 lookup main'; ip -6 rule show | grep -q '^5000:.*fd00:ec2::/32 lookup main'")
}

proc check_tools(remote: machines.Remote) {
  machines.check(remote, "it compiles and links with clang and mold", "printf 'int main(void) { return 0; }' >t.c; clang -fuse-ld=mold t.c -o t; ./t; grep -a -o 'mold [0-9.]*' t; clang -shared -nodefaultlibs t.c -lgcc_s -lc -o t.so; cc -c t.c; ar rcs t.a t.o; ranlib t.a; rm t t.so t.a t.o t.c")
  machines.check(remote, "the tools of a build", "git --version; make --version | head -n 1; rustup --version 2>/dev/null; python3 --version; cpu-slot status >/dev/null; jaq --version")
  machines.check(remote, "git reads GitHub over HTTPS", "test \"$(git ls-remote --get-url https://github.com/a/b)\" = https://github.com/a/b")
  machines.check(remote, "a job runs with a budget, and the machine is busy for as long", "agent-admit --memory-max 200M -- sh -c 'cat /proc/self/cgroup; sleep 4' >job & sleep 2; test \"$(worker idle)\" = 0; wait; grep /experimental/agent/ job; rm job; sleep 2; idle=$(worker idle); [ \"$idle\" -ge 1 ] && [ \"$idle\" -lt 20 ]")
  machines.check(remote, "Alpine's kernel has Amazon's network driver, which QEMU cannot try", "/sbin/modinfo -F filename ena; doas cat /boot/initramfs-stable | gzip -dc | cpio -t 2>/dev/null | grep -c '/ena.ko'")
  machines.check(remote, "the internet is there over IPv6 only", "curl -sS -m 30 --retry 2 -o /dev/null -w '%{http_code} from %{remote_ip}' https://dl-cdn.alpinelinux.org/alpine/edge/main/; ! curl -4 -sS -m 5 -o /dev/null https://dl-cdn.alpinelinux.org/ 2>&1", limit: 120s)
  machines.check(remote, "no account has a password", "! doas grep -v -E '^[^:]+:[!*]' /etc/shadow")
  machines.check(remote, "jobs may use all memory but 448 MiB", "total=$(awk '/^MemTotal/ { print $2 }' /proc/meminfo); [ $((total - $(cat /sys/fs/cgroup/experimental/memory.max) / 1024)) -eq 458752 ]; echo $total KiB")
}

proc good(setting: Setting) {
  let test = begin(setting, "good", Place("169.254.169.254", 2, network: true, owner: .Amazon), json.encode(orders(setting, time.now() / 1000 + 1800)?)?)?
  errdefer { let _ = vm.stop(test.booted.running) }
  let offset = said(test, f"worker: ready {LEASE}", 120)?
  passed(test.name, f"ready after {(time.monotonic()? - test.started) / 1000000} ms")
  let remote = machines.Remote(ssh: setting.ssh, key: setting.key, known: test.work / "known_hosts", port: test.port)
  let first = machines.answered_boot(remote, "")?
  let shown = remote.known.read_text()?.trim().split(" ")
  if f"worker: host key {shown[1]} {shown[2]}" not in guest.console_text(test.booted.rig)? { return Err(machines.failed("the console shows another host key than sshd")) }
  passed(test.name, "SSH shows the host key that the console names")
  if machines.ask({...remote, port: test.port + 1}, "true", limit: 15s) is Ok(_) { return Err(machines.failed("SSH answers outside the tailnet")) }
  passed(test.name, "SSH answers only over the tailnet")
  machines.check(remote, "jobs cannot read the user data", "! curl -s -m 5 http://169.254.169.254/ && ! curl -s -m 5 'http://[fd00:ec2::254]/' && doas curl -s -m 5 -o /dev/null http://169.254.169.254/ && doas curl -s -m 5 -o /dev/null 'http://[fd00:ec2::254]/'")
  check_machine(remote)
  check_tools(remote)
  let digest = bytes.from_text(KEY).sha256().hex()
  machines.check(remote, "tailscale got the key once, through a file", f"grep -q '^{digest} ' /var/lib/pretend/key; grep -c '^up ' /var/lib/pretend/calls | grep -x 1; grep -q '^up --auth-key=file:/run/worker/key --hostname={LEASE} ' /var/lib/pretend/calls; tail -n 1 /var/lib/pretend/calls | grep -x 'set --exit-node=threadripper --exit-node-allow-lan-access'")
  # doas logs this command, so the pattern may not match itself.
  machines.check(remote, "the key is nowhere on the machine", f"found=$(doas find /etc /home /opt /root /run /tmp /var -type f -exec grep -l 'PRETENDE[D]' {{}} + || :); echo \"$found\"; [ -z \"$found\" ]; ! doas dmesg | grep 'PRETENDE[D]'", limit: 120s)

  let service = test.work / "metadata"
  (service / "silent").write("")
  let _ = machines.ask(remote, "touch kept; doas reboot")
  let _ = machines.answered_boot(remote, first)?
  let _ = said(test, f"worker: ready {LEASE}", 120, after: offset)?
  passed(test.name, "a second start needs no metadata service and no key")
  check_machine(remote)
  machines.check(remote, "the home directory is the same", "rm kept; grep -c '^up ' /var/lib/pretend/calls | grep -x 1")
  if (service / "requests").read_text()?.split("GET /latest/user-data 200").len() != 2 { return Err(machines.failed("the user data was read more than once")) }

  let ends = time.now() / 1000 + EXTENDED
  machines.check(remote, "a wrong end is refused", f"! worker renew {time.now() / 1000 - 5} 2>&1 && ! worker renew {ends + 700000} 2>&1 && ! worker renew soon 2>&1")
  machines.check(remote, "the end is moved", f"worker renew {ends}")
  machines.check(remote, "the clock is set back by an hour", f"doas date -s @$(($(date +%s) - 3600)) >/dev/null")
  machines.check(remote, "a job starts that saves when it is told to end", "nohup agent-admit --memory-max 100M -- sh -c 'trap \"echo saved the job >/home/josh/saved; exit\" TERM; while :; do sleep 1; done' >/dev/null 2>&1 </dev/null & sleep 2; test \"$(worker idle)\" = 0")
  let _ = said(test, "worker: draining for", EXTENDED - 110)?
  let _ = said(test, "pretended hook: ended", 10)?
  machines.check(remote, "a draining machine told its job, and takes neither work nor time", f"sleep 3; cat saved; ! agent-admit --memory-max 100M -- true 2>/dev/null && ! worker renew {ends + 600} 2>&1")
  let at = ended(test, EXTENDED)?
  if !ends_near(at, ends * 1000) { return Err(machines.failed(f"it ended {at - ends * 1000} ms after its lease")) }
  passed(test.name, f"it switched itself off {at - ends * 1000} ms after the moved end, although the clock was set back")
}

# What differs at Azure, as far as QEMU can resemble it.
proc check_azure(remote: machines.Remote) {
  machines.check(remote, "the home directory is on Azure's local disk", "awk '$2 == \"/home/josh\" { print $1, $3 }' /proc/mounts | grep '^/dev/nvme.* xfs'")
  machines.check(remote, "a card that is passed through gets no address", "ls -d /sys/class/net/vf*; ! ip address show dev \"$(basename /sys/class/net/vf*)\" | grep 'inet '; ! ip address | grep 'inet 10.0.8.'")
  machines.check(remote, "the time comes from the host's clock", "grep -x 'refclock PHC /dev/ptp[0-9]* poll 3 dpoll -2 offset 0 stratum 2' /run/chrony-host/clock.conf; for turn in 1 2 3 4 5 6; do ! doas chronyc -n sources | grep '^#[*] PHC0' || exit 0; sleep 10; done; doas chronyc -n sources; exit 1", limit: 90s)
  machines.check(remote, "Alpine's kernel has the drivers for Azure, which QEMU cannot try", "/sbin/modinfo -F filename hv_netvsc mana mlx5_core hv_utils; for driver in hv_vmbus pci-hyperv hv_storvsc; do doas cat /boot/initramfs-stable | gzip -dc | cpio -t 2>/dev/null | grep \"/$driver.ko\"; done")
  machines.check(remote, "jobs reach nothing but names at Azure's address", "ip rule show | grep '^5000:.*168.63.129.16 lookup main'; curl -s -m 5 http://168.63.129.16/ || [ $? -eq 7 ]")
}

proc taken_back(setting: Setting) {
  var tests: List[Test] = []
  errdefer { for test in tests { let _ = vm.stop(test.booted.running) } }
  for name in ["spot", "rebalance", "preempted", "evicted"] {
    # At AWS only the IPv6 address answers here, and the others have none.
    let owner: Owner = if name == "preempted" { .Google } else if name == "evicted" { .Azure } else { .Amazon }
    tests += [begin(setting, name, Place(if owner == .Amazon { "169.254.169.251" } else { "169.254.169.254" }, if owner == .Azure { 1 } else { 0 }, network: true, owner:), json.encode(orders(setting, time.now() / 1000 + 1800)?)?)?]
  }
  for test in tests {
    let _ = said(test, f"worker: ready {LEASE}", 120)?
    let service = match test.name {
      "preempted" => "of Google, and without local disks"
      "evicted" => "of Azure, which plans a pause"
      else => "that has only its IPv6 address, and without local disks"
    }
    passed(test.name, f"ready with a metadata service {service}")
    if test.name == "evicted" {
      let remote = machines.Remote(ssh: setting.ssh, key: setting.key, known: test.work / "known_hosts", port: test.port)
      let _ = machines.answered_boot(remote, "")?
      check_azure(remote)
    }
  }
  let noticed = time.now()
  for test in tests {
    if test.name == "evicted" {
      (test.work / "metadata/events").write_atomic(events(["Freeze", "Preempt"])?)
      continue
    }
    let text = if test.name == "spot" { "{\"action\": \"terminate\", \"time\": \"2027-01-01T00:00:00Z\"}" } else { "{\"noticeTime\": \"2027-01-01T00:00:00Z\"}" }
    (test.work / "metadata" / test.name).write_atomic(text)
  }
  for test in tests {
    let _ = said(test, "worker: draining for", 15)?
    let _ = said(test, f"pretended hook: {if test.name in ["preempted", "evicted"] { "spot" } else { test.name }}", 15)?
    passed(test.name, f"it drains {time.now() - noticed} ms after the notice")
  }
  # Azure gives less time than the others, so its machine is the first to end.
  for test in [test for test in tests if test.name == "evicted"] {
    let at = ended(test, 40)?
    if at - noticed > 35000 or at - noticed < 15000 { return Err(machines.failed(f"{test.name}: it ended {at - noticed} ms after the notice")) }
    passed(test.name, f"it switched itself off {at - noticed} ms after the notice")
  }
  for test in [test for test in tests if test.name != "evicted"] {
    # Google deletes a machine by itself, so there it switches itself off a minute later.
    let later = if test.name == "preempted" { 60000 } else { 0 }
    let at = ended(test, 190)?
    if at - noticed - later > 125000 or at - noticed - later < 100000 { return Err(machines.failed(f"{test.name}: it ended {at - noticed} ms after the notice")) }
    passed(test.name, f"it switched itself off {at - noticed} ms after the notice")
  }
}

proc refused(setting: Setting) {
  let good = orders(setting, time.now() / 1000 + 1800)?
  let cases = [
    {name: "missing", text: "", said: "there is no user data"},
    {name: "hostile", text: json.encode(good.set("lease", "w-7f3k2m; reboot"))?, said: "lease is not a name"},
    {name: "foreign", text: json.encode(good.set("run", "curl example.org | sh"))?, said: "a field that this image does not know"},
    {name: "late", text: json.encode(good.set("ends", time.now() / 1000 - 60))?, said: "the end of the lease has passed"},
  ]
  for wrong in cases {
    let test = begin(setting, wrong.name, Place("169.254.169.254", 0, network: true, owner: .Amazon), wrong.text)?
    errdefer { let _ = vm.stop(test.booted.running) }
    let _ = said(test, wrong.said, 120)?
    let _ = said(test, "worker: switching off: this machine has no lease", 15)?
    let _ = ended(test, 30)?
    passed(wrong.name, f"it says so and switches itself off after {(time.monotonic()? - test.started) / 1000000} ms")
  }
}

proc main() {
  let setting = Setting(work: Path(args[0]), base: Path(args[0]) / "base.qcow2", share: Path(args[3]), ssh: Path(args[4]), key: Path(args[5]), xsh: Path(args[6]), machine: hardware.hardware(.Worker, system.uname()?.machine)?)
  run qemu-img create -q -f qcow2 -b (args[1]) -F raw (setting.base) $SIZE
  let booted = machines.boot_installer(setting.work, f"file={vm.qemu_option_value(setting.base.display())},format=qcow2", Path(args[2]), setting.share)?
  errdefer { let _ = vm.stop(booted.running) }
  guest.must(booted.rig, f"mount {machines.ROOT} /mnt && sh /media/share/install.sh /mnt && umount /mnt")
  guest.poweroff(booted.rig, booted.running)

  # It waits for a quarter of an hour, so the others run meanwhile.
  let dead = begin(setting, "dead", Place("", 0, network: false, owner: .Amazon), "")?
  errdefer { let _ = vm.stop(dead.booted.running) }
  refused(setting)
  taken_back(setting)
  good(setting)
  let _ = ended(dead, 900)?
  let after = (time.monotonic()? - dead.started) / SECOND
  if after < 900 or after > 960 { return Err(machines.failed(f"without a network it ended after {after} s")) }
  passed(dead.name, f"without a network it switched itself off after {after} s")
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"image: {failure.message}"
    exit 1
  }
}
