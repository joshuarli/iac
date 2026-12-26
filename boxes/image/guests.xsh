##! Examine and qualify an image in virtual machines. usr's host/alpine/vm/module.sh runs this, with usr's `guest` and `sealed` modules and Buildlib's `vm` on the module path.
##! Usage: guests.xsh complete WORK DISK ISO SHARE | guests.xsh qualify WORK DISK ISO SHARE SSH KEY

use vmlib.vm
use guest
use hardware
use sealed
use vm_qemu

error GuestsError = Failed(message: Str)

type Booted = {rig: guest.Rig, running: vm.Guest}
type Remote = {ssh: Path, key: Path, known: Path, port: Int}
type Service = {name: Str, url: Str}

const USER = "josh"
# As the installer image sees the disk, on every architecture.
const ROOT = "/dev/sda3"
const BOOT = "/dev/sda1"
const GROWN_DISK = "10G"
const DATA = "/var/lib/boxes"
const SERVICES = [
  Service(name: "Tailscale control", url: "https://controlplane.tailscale.com/key?v=130"),
  Service(name: "Tailscale packages", url: "https://pkgs.tailscale.com/stable/"),
  Service(name: "Alpine packages", url: "https://dl-cdn.alpinelinux.org/alpine/edge/main/"),
  Service(name: "fleet mirror", url: "https://mirror.17166969.xyz/current/dwl-0.9.tar.xz"),
  Service(name: "fleet registry", url: "https://pypi.17166969.xyz/current/"),
  Service(name: "Anthropic", url: "https://api.anthropic.com/v1/models"),
  Service(name: "OpenAI", url: "https://api.openai.com/v1/models"),
  Service(name: "OpenRouter", url: "https://openrouter.ai/api/v1/models"),
  Service(name: "OpenCode", url: "https://opencode.ai/"),
  Service(name: "Gemini", url: "https://generativelanguage.googleapis.com/v1beta/models"),
  Service(name: "npm", url: "https://registry.npmjs.org/npm/latest"),
  Service(name: "PyPI", url: "https://pypi.org/simple/pip/"),
  Service(name: "crates.io", url: "https://index.crates.io/config.json"),
  Service(name: "Go proxy", url: "https://proxy.golang.org/golang.org/x/sys/@latest"),
  Service(name: "Docker Hub", url: "https://registry-1.docker.io/v2/"),
]

pure failed(message: Str) -> Error {
  GuestsError.Failed(message)
}

proc seconds_from(now: Int, seconds: Int) -> Int {
  now + seconds * 1000000000
}

# The installer image reads the disk as another machine would, without starting anything on it.
proc boot_installer(work: Path, drive: Str, iso: Path, share: Path) -> Result[Booted, Error] {
  let config = vm.qemu_config(vm.host_target()?)?
  let firmware = vm.firmware(config)?
  let _ = vm_qemu.prepare_vars_store(firmware, work)?
  run qemu-img create -q -f qcow2 (work / "disk.qcow2") 1M
  let linked = work / "share"
  if !linked.exists()? { fs.symlink(share, linked)? }
  let rig = guest.Rig(work:, arch: config.target.arch, config:, firmware:, mirror: "", root_password: "", user_password: "", nic: "none", devices: [
    "-device", "virtio-scsi-pci",
    "-drive", f"{drive},if=none,id=image",
    "-device", "scsi-hd,drive=image",
    "-drive", f"file={vm.qemu_option_value(iso.display())},if=none,id=iso,media=cdrom,readonly=on",
    "-device", "scsi-cd,drive=iso,bootindex=0",
  ])
  # QEMU's UEFI firmware sometimes hangs before it starts a boot loader when the machine is busy.
  let running = retry [1s] { guest.boot(rig)? }?
  errdefer { let _ = vm.stop(running) }
  guest.login(rig)?
  guest.mount_share(rig)?
  guest.must(rig, "modprobe xfs")?
  Ok(Booted(rig:, running:))
}

# Put boxes on the disk, then seal and examine it again, since this machine's firmware and the change itself write to it.
proc complete(work: Path, disk: Path, iso: Path, share: Path) -> Result[Unit, Error] {
  let booted = boot_installer(work, f"file={vm.qemu_option_value(disk.display())},format=raw,discard=unmap,detect-zeroes=unmap", iso, share)?
  let rig = booted.rig
  errdefer { let _ = vm.stop(booted.running) }
  for command in [
    f"mount {ROOT} /mnt && mount -t vfat {BOOT} /mnt/boot/efi",
    "tar -x -f /media/share/boxes.tar -C /mnt",
    "/media/share/xsh /media/share/seal.xsh -- erase /mnt",
    # A file's blocks are certain to be free only after its filesystem is unmounted.
    "umount /mnt/boot/efi /mnt",
    f"mount {ROOT} /mnt && mount -t vfat {BOOT} /mnt/boot/efi",
    "fstrim /mnt && fstrim /mnt/boot/efi",
    "umount /mnt/boot/efi /mnt",
    f"mount -o ro {ROOT} /mnt && mount -t vfat -o ro {BOOT} /mnt/boot/efi",
    "/media/share/xsh /media/share/seal.xsh -- examine /mnt",
    # One public key may log in, and only as the user.
    f"cmp /media/share/boxes.pub /mnt/home/{USER}/.ssh/authorized_keys && [ ! -s /mnt/root/.ssh/authorized_keys ]",
    "umount /mnt/boot/efi /mnt",
  ] { guest.must(rig, command, 600000)? }
  guest.poweroff(rig, booted.running)?
  sealed.clear_unused(disk)?
  let left = sealed.scan(disk, [])?
  if !left.is_empty() { return Err(failed(f"the raw disk still holds {[f"{found.what} at byte {found.at}" for found in left].join(", ")}")) }
  Ok()
}

# The private half of the image's own key is not on this machine, so the overlay authorizes one more.
proc authorize(work: Path, overlay: Path, iso: Path, share: Path) -> Result[Unit, Error] {
  let booted = boot_installer(work, f"file={vm.qemu_option_value(overlay.display())},format=qcow2", iso, share)?
  let rig = booted.rig
  errdefer { let _ = vm.stop(booted.running) }
  guest.must(rig, f"mount {ROOT} /mnt && cat /media/share/throwaway.pub >> /mnt/home/{USER}/.ssh/authorized_keys && umount /mnt")?
  guest.poweroff(rig, booted.running)
}

# Like an instance with no external IPv4 address: the internet is reached over IPv6 alone, and the IPv4 network
# leads nowhere. QEMU forwards ports only to IPv4 addresses, so the login comes in through the second.
proc start_instance(work: Path, overlay: Path, data: Path, port: Int, machine: hardware.Hardware) -> Result[Booted, Error] {
  let config = vm.qemu_config(vm.host_target()?)?
  let target = config.target
  let firmware = vm.firmware(config)?
  let vars = vm_qemu.prepare_vars_store(firmware, work)?
  let console_log = work / "console.log"
  let qemu_log = work / "qemu.log"
  let board = if target.arch == "x86_64" { ["-M", "pc,accel=kvm"] } else { ["-M", target.machine] + target.machine_args }
  let argv = [
    config.qemu.display(), @board, "-vga", "none", "-display", "none", "-cpu", target.cpu, "-smp", "2", "-m", "1024",
    "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={vm.qemu_option_value(firmware.code.display())}",
    "-drive", f"if=pflash,format=raw,unit=1,file={vm.qemu_option_value(vars.display())}",
    "-drive", f"file={vm.qemu_option_value(overlay.display())},format=qcow2,if=none,id=boot",
    "-drive", f"file={vm.qemu_option_value(data.display())},format=qcow2,if=none,id=data",
    "-netdev", "user,id=internet,ipv4=off,ipv6=on,ipv6-net=2001:db8::/64", "-device", "virtio-net-pci,netdev=internet",
    "-netdev", f"user,id=internal,ipv6=off,restrict=on,hostfwd=tcp:127.0.0.1:{port}-:22", "-device", "virtio-net-pci,netdev=internal",
    "-qmp", f"unix:{vm.qemu_option_value((work / "qmp.sock").display())},server=on,wait=off",
  ] + machine.attach + vm.console_argv(work / "serial.sock", console_log)?
  for name in ["serial.sock", "qmp.sock"] { (work / name).remove()? }
  let running = vm.start(config.qemu, argv, console_log, qemu_log)?
  let rig = guest.Rig(work:, arch: config.target.arch, config:, firmware:, mirror: "", root_password: "", user_password: "", nic: "", devices: [])
  Ok(Booted(rig:, running:))
}

proc ask(remote: Remote, command: Str, limit: Duration = 60s) -> Result[Str, Error] {
  let {ssh, key, ..} = remote
  let out = run.capture --text --timeout=limit $ssh -F none -i $key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o f"UserKnownHostsFile={remote.known}" -p f"{remote.port}" f"{USER}@127.0.0.1" $command
  if !out.status.ok { return Err(failed(f"{command}\n{out.stdout}{out.stderr}")) }
  Ok(out.stdout.trim())
}

# The boot that answers, once it is another one than `before`.
proc answered_boot(remote: Remote, before: Str) -> Result[Str, Error] {
  let deadline = seconds_from(time.monotonic()?, 180)
  var last = ""
  while time.monotonic()? < deadline {
    match ask(remote, "cat /proc/sys/kernel/random/boot_id", limit: 15s) {
      Ok(boot) if boot != before => { return Ok(boot) }
      Ok(_) => {}
      Err(failure) => { last = failure.message }
    }
    time.sleep(500ms)?
  }
  Err(failed(f"no login over SSH within 180 s: {last}"))
}

proc require(remote: Remote, what: Str, command: Str, limit: Duration = 60s) -> Result[Unit, Error] {
  match ask(remote, f"set -eu; {command}", limit:) {
    Ok("") => { print --flush f"ok    {what}" }
    Ok(answer) => { print --flush f"ok    {what}: {answer.lines().join("; ")}" }
    Err(failure) => { return Err(failed(f"{what}: {failure.message}")) }
  }
  Ok()
}

proc check_boot(remote: Remote, machine: hardware.Hardware) -> Result[Unit, Error] {
  require(remote, "the host is named boxes", "test \"$(cat /etc/hostname)\" = boxes && test \"$(hostname)\" = boxes && awk '$1 == \"127.0.0.1\" { for (i = 2; i <= NF; i++) { if ($i == \"boxes\") found = 1; if ($i == \"alpine\") old = 1 } } END { exit !(found && !old) }' /etc/hosts")?
  require(remote, "memory", "awk '$1 == \"MemTotal:\" { print $2 \" KiB\"; exit $2 > 1048576 }' /proc/meminfo")?
  require(remote, "no service crashed or is stopped", "! rc-status --all | grep -E 'crashed|stopped' | grep -v -E '^ *(savecache|killprocs|mount-ro) '")?
  require(remote, "no filesystem was repaired", "log=$(doas dmesg); ! echo \"$log\" | grep -i -E 'xfs.*(recovery|corrupt|error)'")?
  require(remote, "the root filesystem fills the disk", f"set -- $(df -k / | awk 'NR == 2 {{ print $2 }}') $(cat /sys/class/block/{machine.disk}/size) $(cat /sys/class/block/{machine.root}/start); [ $(($1 * 2 + 250000)) -gt $(($2 - $3)) ]; echo $1 KiB")?
  require(remote, "an IPv6 address", "ip -6 address show dev eth0 scope global | awk '$1 == \"inet6\" { print $2; found = 1 } END { exit !found }'")?
  require(remote, "usr's verify.sh control-plane", f"report=$(doas env USER_NAME={USER} sh usr/host/alpine/verify.sh control-plane 2>&1) || {{ echo \"$report\"; exit 1; }}; echo \"$report\" | tail -n 1", limit: 300s)
}

proc check_internet(remote: Remote) -> Result[Unit, Error] {
  require(remote, "no internet over IPv4", "! curl -4 -sS -m 5 -o /dev/null https://dl-cdn.alpinelinux.org/ 2>&1")?
  for service in SERVICES {
    require(remote, f"{service.name} answers", f"answer=$(curl -sS -m 30 --retry 2 -o /dev/null -w '%{{http_code}} from %{{remote_ip}}' '{service.url}'); echo \"$answer\"; [ \"${{answer%% *}}\" -lt 500 ]", limit: 120s)?
  }
  require(remote, "GitHub is out of reach, as expected", "nslookup github.com >/dev/null; ! curl -sS -m 10 -o /dev/null https://github.com/ 2>/dev/null")
}

proc qualify(work: Path, disk: Path, iso: Path, share: Path, ssh: Path, key: Path) -> Result[Unit, Error] {
  let overlay = work / "boot.qcow2"
  run qemu-img create -q -f qcow2 -b $disk -F raw $overlay $GROWN_DISK
  let data = work / "data.qcow2"
  run qemu-img create -q -f qcow2 $data 1G
  authorize(work, overlay, iso, share)?
  let started = time.monotonic()?
  let port = 20000 + started / 1000 % 40000
  let machine = hardware.hardware(system.uname()?.machine)?
  let booted = start_instance(work, overlay, data, port, machine)?
  errdefer { let _ = vm.stop(booted.running) }
  let seen = vm.watch(booted.running, "login:", ["Kernel panic"], started, seconds_from(started, 180))?
  print --flush f"ok    a login prompt on {machine.console} after {seen.elapsed_ms} ms"
  let remote = Remote(ssh:, key:, known: work / "known_hosts", port:)
  let first = answered_boot(remote, "")?
  print --flush f"ok    login over SSH by key after {(time.monotonic()? - started) / 1000000} ms"
  check_boot(remote, machine)?
  require(remote, "the boot without a data disk leaves its mount point unwritable", f"! mountpoint -q {DATA}; ! doas touch {DATA}/file 2>/dev/null")?
  require(remote, "boxes refuses to run without its data disk", "if answer=$(boxes ls 2>&1); then exit 1; fi; echo \"$answer\" | grep -o 'its disk may not be mounted' || { echo \"$answer\" | head; exit 1; }")?
  check_internet(remote)?
  require(remote, "a tmux session starts", "tmux new-session -d -s qualify 'sleep 600'")?
  require(remote, "the tmux session outlives its connection", "tmux has-session -t qualify")?

  vm.qmp_run(work / "qmp.sock", [.QmpExecute("device_add", json.encode(machine.late)?, vm.QmpMutation)], 10000)?
  require(remote, "a data disk is formatted", f"sleep 2; doas mkfs.xfs -q -L boxes-data /dev/{machine.data}")?
  let rebooted = time.monotonic()?
  let _ = ask(remote, "doas reboot")
  let _ = answered_boot(remote, first)?
  print --flush f"ok    the second boot answers with the same host key after {(time.monotonic()? - rebooted) / 1000000} ms"
  check_boot(remote, machine)?
  require(remote, "the second boot mounts the data disk", f"mountpoint -q {DATA}; doas chown {USER}:{USER} {DATA}; touch {DATA}/.boxes-data")?
  require(remote, "boxes makes an environment, runs a job in it and removes it", "boxes new qualify --template native; boxes exec --detach qualify -- sh -c 'echo made by a job'; boxes jobs wait qualify 1; boxes jobs logs qualify 1; boxes exec qualify -- git --version; boxes rm qualify; [ -z \"$(boxes ls)\" ]", limit: 120s)?

  vm.qmp_run(work / "qmp.sock", [.QmpExecute("system_powerdown", "{}", vm.QmpMutation)], 10000)?
  let status = vm.wait_exit(booted.running, seconds_from(time.monotonic()?, 90))?
  if !status.ok { return Err(failed("QEMU failed while the guest powered off")) }
  print "ok    the ACPI power button shuts it down"
  vm.stop(booted.running)
}

proc main() -> Result[Unit, Error] {
  let paths = [Path(word) for word in args[1..]]
  match args[0] {
    "complete" => complete(paths[0], paths[1], paths[2], paths[3])
    "qualify" => qualify(paths[0], paths[1], paths[2], paths[3], paths[4], paths[5])
    else => Err(failed(f"unknown command {args[0]}"))
  }
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"image: {failure.message}"
    exit 1
  }
}
