##! What differs between the architectures that an image can be built for.

## An architecture that no image is built for.
export error HardwareError = Unknown(message: Str)

## The machine that an image is for, as far as QEMU can resemble it. `root` is the partition of the root filesystem on `disk`, and `data` a second disk.
## `attach` are QEMU's arguments for the drive `boot`, and `late` adds the drive `data` while the machine runs.
export type Hardware = {lock: Str, console: Str, disk: Str, root: Str, data: Str, attach: List[Str], late: Map[Str]}

## The hardware for what `uname -m` says. Google's network card for Arm, gVNIC, is not in QEMU.
export pure hardware(machine: Str) -> Result[Hardware, HardwareError] {
  match machine {
    "x86_64" => Ok(Hardware(
      lock: "packages.lock", console: "ttyS0", disk: "sda", root: "sda3", data: "sdb",
      attach: ["-device", "virtio-scsi-pci,id=scsi", "-device", "scsi-hd,bus=scsi.0,drive=boot,physical_block_size=4096,bootindex=0"],
      late: {driver: "scsi-hd", bus: "scsi.0", drive: "data", id: "data-disk"},
    ))
    "aarch64" | "arm64" => Ok(Hardware(
      lock: "packages-aarch64.lock", console: "ttyAMA0", disk: "nvme0n1", root: "nvme0n1p3", data: "nvme1n1",
      attach: ["-device", "pcie-root-port,id=spare,chassis=1", "-device", "nvme,serial=boot,drive=boot,bootindex=0"],
      late: {driver: "nvme", bus: "spare", serial: "data", drive: "data", id: "data-disk"},
    ))
    other => Err(HardwareError.Unknown(f"no image is built for {other}"))
  }
}
