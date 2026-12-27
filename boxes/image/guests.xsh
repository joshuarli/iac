##! Examine and qualify an image in virtual machines. usr's host/alpine/vm/module.sh runs this, with usr's `guest` and `sealed` modules and Buildlib's `vm` on the module path.
##! Usage: guests.xsh complete host|worker WORK DISK ISO SHARE | guests.xsh qualify WORK DISK ISO SHARE SSH KEY

use vmlib.vm
use guest
use hardware
use machines
use sealed

type Service = {name: Str, url: Str}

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

# Put this repository's part on the disk, then seal and examine it again, since this machine's firmware and the change itself write to it.
proc complete(kind: Str, work: Path, disk: Path, iso: Path, share: Path) -> Result[Unit, Error] {
  let booted = machines.boot_installer(work, f"file={vm.qemu_option_value(disk.display())},format=raw,discard=unmap,detect-zeroes=unmap", iso, share)?
  let rig = booted.rig
  errdefer { let _ = vm.stop(booted.running) }
  # One public key may log in on the control host, and only as the user. A leased machine is told its keys when it starts.
  let user = if kind == "host" { f"cmp /media/share/boxes.pub /mnt/home/{machines.USER}/.ssh/authorized_keys" } else { f"[ ! -s /mnt/home/{machines.USER}/.ssh/authorized_keys ]" }
  let keys = f"{user} && [ ! -s /mnt/root/.ssh/authorized_keys ]"
  for command in [
    f"mount {machines.ROOT} /mnt && mount -t vfat {machines.BOOT} /mnt/boot/efi",
    "tar -x -f /media/share/boxes.tar -C /mnt",
    "/media/share/xsh /media/share/seal.xsh -- erase /mnt",
    # A file's blocks are certain to be free only after its filesystem is unmounted.
    "umount /mnt/boot/efi /mnt",
    f"mount {machines.ROOT} /mnt && mount -t vfat {machines.BOOT} /mnt/boot/efi",
    "fstrim /mnt && fstrim /mnt/boot/efi",
    "umount /mnt/boot/efi /mnt",
    f"mount -o ro {machines.ROOT} /mnt && mount -t vfat -o ro {machines.BOOT} /mnt/boot/efi",
    "/media/share/xsh /media/share/seal.xsh -- examine /mnt",
    keys,
    "umount /mnt/boot/efi /mnt",
  ] { guest.must(rig, command, 600000)? }
  guest.poweroff(rig, booted.running)?
  sealed.clear_unused(disk)?
  let left = sealed.scan(disk, [])?
  if !left.is_empty() { return Err(machines.failed(f"the raw disk still holds {[f"{found.what} at byte {found.at}" for found in left].join(", ")}")) }
  Ok()
}

# The private half of the image's own key is not on this machine, so the overlay authorizes one more.
proc authorize(work: Path, overlay: Path, iso: Path, share: Path) -> Result[Unit, Error] {
  let booted = machines.boot_installer(work, f"file={vm.qemu_option_value(overlay.display())},format=qcow2", iso, share)?
  let rig = booted.rig
  errdefer { let _ = vm.stop(booted.running) }
  guest.must(rig, f"mount {machines.ROOT} /mnt && cat /media/share/throwaway.pub >> /mnt/home/{machines.USER}/.ssh/authorized_keys && umount /mnt")?
  guest.poweroff(rig, booted.running)
}

# Like an instance with no external IPv4 address: the internet is reached over IPv6 alone, and the IPv4 network
# leads nowhere. QEMU forwards ports only to IPv4 addresses, so the login comes in through the second.
proc start_instance(work: Path, overlay: Path, data: Path, port: Int, machine: hardware.Hardware) -> Result[machines.Booted, Error] {
  machines.start(work, 1024, [
    "-drive", f"file={vm.qemu_option_value(overlay.display())},format=qcow2,if=none,id=boot",
    "-drive", f"file={vm.qemu_option_value(data.display())},format=qcow2,if=none,id=data",
    "-netdev", "user,id=internet,ipv4=off,ipv6=on,ipv6-net=2001:db8::/64", "-device", "virtio-net-pci,netdev=internet",
    "-netdev", f"user,id=internal,ipv6=off,restrict=on,hostfwd=tcp:127.0.0.1:{port}-:22", "-device", "virtio-net-pci,netdev=internal",
  ] + machine.attach)
}

proc check_boot(remote: machines.Remote) -> Result[Unit, Error] {
  # QEMU supplies neither Google's metadata route nor an exit node. Make the competing exit route unreachable in this disposable guest.
  machines.check(remote, "only Google metadata bypasses the exit route", [
    "doas ip route add 169.254.169.0/24 dev eth1",
    "ip route get 169.254.169.253 >/dev/null",
    "doas ip route add unreachable 169.254.169.0/24 table 52",
    "doas ip rule add to 169.254.169.0/24 priority 5210 table 52",
    "if ip route get 169.254.169.253 >/dev/null 2>&1; then exit 1; fi",
    "ip route get 169.254.169.254 >/dev/null",
  ].join("; "))
  machines.check(remote, "the host is named boxes", "test \"$(cat /etc/hostname)\" = boxes && test \"$(hostname)\" = boxes && awk '$1 == \"127.0.0.1\" { for (i = 2; i <= NF; i++) { if ($i == \"boxes\") found = 1; if ($i == \"alpine\") old = 1 } } END { exit !(found && !old) }' /etc/hosts")?
  machines.check(remote, "memory", "awk '$1 == \"MemTotal:\" { print $2 \" KiB\"; exit $2 > 1048576 }' /proc/meminfo")?
  machines.check(remote, "no service crashed or is stopped", "! rc-status --all | grep -E 'crashed|stopped' | grep -v -E '^ *(savecache|killprocs|mount-ro) '")?
  machines.check(remote, "no filesystem was repaired", "log=$(doas dmesg); ! echo \"$log\" | grep -i -E 'xfs.*(recovery|corrupt|error)'")?
  machines.check_root(remote)?
  machines.check(remote, "an IPv6 address", "ip -6 address show dev eth0 scope global | awk '$1 == \"inet6\" { print $2; found = 1 } END { exit !found }'")?
  # On the running host the operator installs the private launcher, and the cgroup with it (usr's docs/host-admission.md).
  machines.check(remote, "usr's verify.sh control-plane, but for the launcher and its cgroup", f"report=$(doas env USER_NAME={machines.USER} sh usr/host/alpine/verify.sh control-plane 2>&1) || {{ later=$(echo \"$report\" | awk '$1 == \"failed\" && ($2 == \"launcher\" || $2 == \"experimental-cgroup\") {{ n++ }} END {{ print n + 0 }}'); echo \"$report\" | tail -n 1 | grep -q \" $later failed · [0-9]* up to date\" || {{ echo \"$report\"; exit 1; }}; }}; echo \"$report\" | tail -n 1", limit: 300s)
}

proc check_internet(remote: machines.Remote) -> Result[Unit, Error] {
  # The guest gets no further than this host does, so a host without IPv6 cannot tell. It is asked by address: for a name, curl on macOS answers over
  # IPv4 after all.
  if !process.run(process.command_argv("curl", ["curl", "-6", "-sS", "-m", "10", "-o", "/dev/null", "https://[2606:4700:4700::1111]/"]))?.ok {
    print --flush "skip  the internet: this host has no IPv6 of its own"
    return Ok()
  }
  machines.check(remote, "no internet over IPv4", "! curl -4 -sS -m 5 -o /dev/null https://dl-cdn.alpinelinux.org/ 2>&1")?
  for service in SERVICES {
    machines.check(remote, f"{service.name} answers", f"answer=$(curl -sS -m 30 --retry 2 -o /dev/null -w '%{{http_code}} from %{{remote_ip}}' '{service.url}'); echo \"$answer\"; [ \"${{answer%% *}}\" -lt 500 ]", limit: 120s)?
  }
  machines.check(remote, "GitHub is out of reach, as expected", "nslookup github.com >/dev/null; ! curl -sS -m 10 -o /dev/null https://github.com/ 2>/dev/null")
}

proc qualify(work: Path, disk: Path, iso: Path, share: Path, ssh: Path, key: Path) -> Result[Unit, Error] {
  let overlay = work / "boot.qcow2"
  run qemu-img create -q -f qcow2 -b $disk -F raw $overlay $GROWN_DISK
  let data = work / "data.qcow2"
  run qemu-img create -q -f qcow2 $data 1G
  authorize(work, overlay, iso, share)?
  let started = time.monotonic()?
  let port = 20000 + started / 1000 % 40000
  let machine = hardware.hardware(.Host, system.uname()?.machine)?
  let booted = start_instance(work, overlay, data, port, machine)?
  errdefer { let _ = vm.stop(booted.running) }
  let seen = vm.watch(booted.running, "login:", ["Kernel panic"], started, machines.seconds_from(started, 180))?
  print --flush f"ok    a login prompt on {machine.console} after {seen.elapsed_ms} ms"
  let remote = machines.Remote(ssh:, key:, known: work / "known_hosts", port:)
  let first = machines.answered_boot(remote, "")?
  print --flush f"ok    login over SSH by key after {(time.monotonic()? - started) / 1000000} ms"
  check_boot(remote)?
  machines.check(remote, "the boot without a data disk leaves its mount point unwritable", f"! mountpoint -q {DATA} && ! doas touch {DATA}/file 2>/dev/null")?
  machines.check(remote, "boxes refuses to run without its data disk", "if answer=$(boxes ls 2>&1); then exit 1; fi; echo \"$answer\" | grep -o 'its disk may not be mounted' || { echo \"$answer\" | head; exit 1; }")?
  check_internet(remote)?
  machines.check(remote, "a tmux session starts", "tmux new-session -d -s qualify 'sleep 600'")?
  machines.check(remote, "the tmux session outlives its connection", "tmux has-session -t qualify")?

  vm.qmp_run(work / "qmp.sock", [.QmpExecute("device_add", json.encode(machine.late)?, vm.QmpMutation)], 10000)?
  machines.check(remote, "a data disk is formatted", f"sleep 2; doas mkfs.xfs -q -L boxes-data /dev/{machine.data}")?
  let rebooted = time.monotonic()?
  let _ = machines.ask(remote, "doas reboot")
  let _ = machines.answered_boot(remote, first)?
  print --flush f"ok    the second boot answers with the same host key after {(time.monotonic()? - rebooted) / 1000000} ms"
  check_boot(remote)?
  machines.check(remote, "the second boot mounts the data disk", f"mountpoint -q {DATA}; doas chown {machines.USER}:{machines.USER} {DATA}; touch {DATA}/.boxes-data")?
  machines.check(remote, "boxes makes an environment, runs a job in it and removes it", "boxes new qualify --template native; boxes exec --detach qualify -- sh -c 'echo made by a job'; boxes jobs wait qualify 1; boxes jobs logs qualify 1; boxes exec qualify -- git --version; boxes rm qualify; [ -z \"$(boxes ls)\" ]", limit: 120s)?

  vm.qmp_run(work / "qmp.sock", [.QmpExecute("system_powerdown", "{}", vm.QmpMutation)], 10000)?
  let status = vm.wait_exit(booted.running, machines.seconds_from(time.monotonic()?, 90))?
  if !status.ok { return Err(machines.failed("QEMU failed while the guest powered off")) }
  print "ok    the ACPI power button shuts it down"
  vm.stop(booted.running)
}

proc main() -> Result[Unit, Error] {
  match args[0] {
    "complete" => complete(args[1], Path(args[2]), Path(args[3]), Path(args[4]), Path(args[5]))
    "qualify" => qualify(Path(args[1]), Path(args[2]), Path(args[3]), Path(args[4]), Path(args[5]), Path(args[6]))
    else => Err(machines.failed(f"unknown command {args[0]}"))
  }
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"image: {failure.message}"
    exit 1
  }
}
