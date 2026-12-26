##! What differs between the images, and between the architectures that an image can be built for.

## An architecture that no image is built for.
export error HardwareError = Unknown(message: Str)

## The control host at Google Cloud, and a leased machine at AWS.
export enum Kind: Str { Host = "host", Worker = "worker" }

## The machine that an image is for, as far as QEMU can resemble it. `usr` is the revision of usr that builds it, and `finish` are the parts of the
## script that finishes it. `root` is the partition of the root filesystem on `disk`, and `data` a second disk.
## `attach` are QEMU's arguments for the drive `boot`, and `late` adds the drive `data` while the machine runs.
export type Hardware = {lock: Str, usr: Str, finish: List[Str], console: Str, disk: Str, root: Str, data: Str, attach: List[Str], late: Map[Str]}

const HOST_FINISH = ["google-machine.sh", "boot.sh", "google-network.sh", "grow-root.sh", "google-host.sh"]
const WORKER_FINISH = ["worker-machine.sh", "boot.sh", "grow-root.sh", "worker-host.sh"]
const USR = "5fcd02ac96d0143c37cec6f1024928369f75739f"

## The hardware for what `uname -m` says. Neither Google's network card for Arm, gVNIC, nor Amazon's, ENA, is in QEMU.
export pure hardware(kind: Kind, machine: Str) -> Result[Hardware, HardwareError] {
  let nvme = Hardware(
    lock: "packages-worker.lock", usr: USR, finish: WORKER_FINISH, console: "ttyS0", disk: "nvme0n1", root: "nvme0n1p3", data: "",
    attach: ["-device", "nvme,serial=boot,model=Amazon Elastic Block Store,drive=boot,bootindex=0"], late: {},
  )
  match [f"{kind}", machine] {
    ["host", "x86_64"] => Ok(Hardware(
      lock: "packages.lock", usr: "1643f7c5d4fdfea12955bdf1bf1fb44ecffef9fb", finish: HOST_FINISH, console: "ttyS0", disk: "sda", root: "sda3", data: "sdb",
      attach: ["-device", "virtio-scsi-pci,id=scsi", "-device", "scsi-hd,bus=scsi.0,drive=boot,physical_block_size=4096,bootindex=0"],
      late: {driver: "scsi-hd", bus: "scsi.0", drive: "data", id: "data-disk"},
    ))
    ["host", "aarch64"] | ["host", "arm64"] => Ok(Hardware(
      lock: "packages-aarch64.lock", usr: USR, finish: HOST_FINISH, console: "ttyAMA0", disk: "nvme0n1", root: "nvme0n1p3", data: "nvme1n1",
      attach: ["-device", "pcie-root-port,id=spare,chassis=1", "-device", "nvme,serial=boot,drive=boot,bootindex=0"],
      late: {driver: "nvme", bus: "spare", serial: "data", drive: "data", id: "data-disk"},
    ))
    ["worker", "x86_64"] => Ok(nvme)
    ["worker", "aarch64"] | ["worker", "arm64"] => Ok({...nvme, lock: "packages-worker-aarch64.lock", console: "ttyAMA0"})
    other => Err(HardwareError.Unknown(f"no image is built for {machine}"))
  }
}
