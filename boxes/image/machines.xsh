##! Virtual machines that read or start a disk, for guests.xsh and worker_guests.xsh.

use vmlib.vm
use guest
use vm_qemu

error MachineError = Failed(message: Str)

## A machine that runs.
export type Booted = {rig: guest.Rig, running: vm.Guest}
## How to log in as `USER`.
export type Remote = {ssh: Path, key: Path, known: Path, port: Int}

## Who logs in.
export const USER = "josh"
## The root partition of an image as the installer image sees them, on every architecture.
export const ROOT = "/dev/sda3"
## Its boot partition.
export const BOOT = "/dev/sda1"

## A failure with a message.
export pure failed(message: Str) -> Error {
  MachineError.Failed(message)
}

## A monotonic time so many seconds after another.
export proc seconds_from(now: Int, seconds: Int) -> Int {
  now + seconds * 1000000000
}

## The installer image reads the disk as another machine would, without starting anything on it.
export proc boot_installer(work: Path, drive: Str, iso: Path, share: Path) -> Result[Booted, Error] {
  let config = vm.qemu_config(vm.host_target()?)?
  let firmware = vm.firmware(config)?
  let _ = vm_qemu.prepare_vars_store(firmware, work)?
  run qemu-img create -q -f qcow2 (work / "disk.qcow2") 1M
  let linked = work / "share"
  if !linked.exists() { fs.symlink(share, linked) }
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
  guest.login(rig)
  guest.mount_share(rig)
  guest.must(rig, "modprobe xfs")
  Ok(Booted(rig:, running:))
}

## Start a disk as its own machine would. `devices` are its drives and networks.
export proc start(work: Path, memory: Int, devices: List[Str]) -> Result[Booted, Error] {
  let config = vm.qemu_config(vm.host_target()?)?
  let target = config.target
  let firmware = vm.firmware(config)?
  let vars = vm_qemu.prepare_vars_store(firmware, work)?
  let console_log = work / "console.log"
  let board = if target.arch == "x86_64" { ["-M", "pc,accel=kvm"] } else { ["-M", target.machine] + target.machine_args }
  let argv = [
    config.qemu.display(), @board, "-vga", "none", "-display", "none", "-cpu", target.cpu, "-smp", "2", "-m", f"{memory}",
    "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={vm.qemu_option_value(firmware.code.display())}",
    "-drive", f"if=pflash,format=raw,unit=1,file={vm.qemu_option_value(vars.display())}",
    "-qmp", f"unix:{vm.qemu_option_value((work / "qmp.sock").display())},server=on,wait=off",
  ] + devices + vm.console_argv(work / "serial.sock", console_log)?
  for name in ["serial.sock", "qmp.sock"] { (work / name).remove() }
  let running = vm.start(config.qemu, argv, console_log, work / "qemu.log")?
  let rig = guest.Rig(work:, arch: config.target.arch, config:, firmware:, mirror: "", root_password: "", user_password: "", nic: "", devices: [])
  Ok(Booted(rig:, running:))
}

## What a command says that has to work.
export proc ask(remote: Remote, command: Str, limit: Duration = 60s) -> Result[Str, Error] {
  let {ssh, key, ..} = remote
  let out = run.capture --text --timeout=limit $ssh -F none -i $key -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o f"UserKnownHostsFile={remote.known}" -p f"{remote.port}" f"{USER}@127.0.0.1" $command
  return Err(failed(f"{command}\n{out.stdout}{out.stderr}")) unless out.status.ok
  Ok(out.stdout.trim())
}

## The boot that answers, once it is another one than `before`.
export proc answered_boot(remote: Remote, before: Str) -> Result[Str, Error] {
  let deadline = seconds_from(time.monotonic()?, 180)
  var last = ""
  while time.monotonic()? < deadline {
    match ask(remote, "cat /proc/sys/kernel/random/boot_id", limit: 15s) {
      Ok(boot) if boot != before => { return Ok(boot) }
      Ok(_) => {}
      Err(failure) => { last = failure.message }
    }
    time.sleep(500ms)
  }
  Err(failed(f"no login over SSH within 180 s: {last}"))
}

## Device numbers can change when the guest reboots with its data disk attached.
export proc check_root(remote: Remote) -> Result[Unit, Error] {
  check(remote, "the root filesystem fills the disk", r"""
part=/sys/dev/block/$(awk '$5 == "/" {print $3}' /proc/self/mountinfo)
test "$(cat "$part/partition")" = 3
sectors=$(cat "$part/../size")
start=$(cat "$part/start")
kib=$(df -kP / | awk 'NR == 2 {print $2}')
test "$kib" -gt 0
test "$((kib * 2 + 250000))" -gt "$((sectors - start))"
echo "$(readlink -f "$part") $kib KiB"
""")
}

## A check of the qualification, which prints its result.
export proc check(remote: Remote, what: Str, command: Str, limit: Duration = 60s) -> Result[Unit, Error] {
  match ask(remote, f"set -eu; {command}", limit:) {
    Ok("") => { print --flush f"ok    {what}" }
    Ok(answer) => { print --flush f"ok    {what}: {answer.lines().join("; ")}" }
    Err(failure) => { return Err(failed(f"{what}: {failure.message}")) }
  }
  Ok()
}
