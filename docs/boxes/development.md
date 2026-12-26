# Development

Run these commands in `boxes/`, or as `make -C boxes TARGET` from the root of the repository. The paths below are relative to `boxes/`. Run `make setup` once, then:

| Command | Does |
| --- | --- |
| `make check` | Everything `make lint` and `make test` do. Run it before reporting a change done |
| `make lint` | Type-checks the XSH code |
| `make test` | Type-checks and tests the XSH code |
| `make clean` | Removes the links in `.tools`. `make setup` restores them from the cache |

Only the `image` commands and the first `make setup` use the network. The tests keep their temporary files in `~/.s/boxes`, because tmux needs short socket paths.

The `boxes-lint` and `boxes-test` workflows run the same commands, for changes to boxes only. IaC's `check` and `ci` workflows skip those changes. Record a local `make check` in the pull request, on Linux as well as macOS.

## The control host's image

These commands need Linux with KVM, QEMU 10 or later with its UEFI firmware, and GNU tar. They change nothing in Google Cloud.

| Command | Does |
| --- | --- |
| `make image` | Builds the disk from `image/packages.lock`, checks it and exports it for import |
| `make image-qualify` | Starts the newest exported image in QEMU and checks it, over IPv6-only internet |
| `make image-lock` | Resolves Alpine edge as it is now, rewrites the lock and prints what changed |

[usr](https://github.com/joshuarli/usr)'s `host/alpine/disk.sh` installs, provisions and seals the disk. `image/image.xsh` pins the revision of usr that it uses, and `image/finish.sh` adds what only Google Cloud needs. It also sets the host name to `boxes` in `/etc/hostname` and the `127.0.0.1` line of `/etc/hosts`. `make bundle` packs only boxes, to [update a host that runs](../../boxes/runbook/README.md#update-boxes-on-the-running-host). `image/bundle.xsh` puts boxes as of this repository's last commit in `/opt/boxes`, with the pinned programs it runs on a host; `/usr/local/bin/boxes` starts it with the data disk as its data directory, and `/etc/periodic/hourly/boxes-receipts` sends what is left for Stats. The [design](rfc/BOX-1-alpine-image.md) says why.

Everything large stays in `~/alpine`: the packages in `store`, and each image in a directory of `images` named by the time it was built, with `disk.tar.gz` and its `manifest.json`. Keep the store, because Alpine deletes old packages. After a failure, the files and logs stay in the `images/.work.*` directory that the command names; delete it when you are done.

usr seals the disk: it removes everything that must be unique or secret, such as host keys, logs and password hashes, and fails if its examination still finds any, also in space that no file uses. Adding boxes changes the disk, so the build then seals and examines it again with the same code. It also fails if the disk lets any key but `image/boxes.pub` log in.

The private half of `image/boxes.pub` is on another machine, so qualification adds a throwaway public key to its copy of the disk before the first boot. Everything else is the exported archive. QEMU's user network assigns IPv6 addresses only by router advertisement, so qualification does not exercise DHCPv6, which Google Cloud requires. It also cannot show that the image takes Google's IPv4 lease, whose gateway is outside the leased `/32`, or the network's MTU. Try an image on a throwaway instance before it replaces the host: no account has a password, so without a network nobody can log in, not even on the serial console. On 2026-12-20 the image built from `bf6d07f` was imported and started that way, as an `e2-micro` with Secure Boot off and only an external IPv6 address, like the host. It took its IPv6 address by DHCPv6 and its IPv4 lease with the gateway outside the `/32`, used the MTU of 1460, grew its root filesystem, and answered over IPv6 with `image/boxes.pub`. Every service ran, `verify.sh control-plane` passed, a data disk attached while it ran mounted by its label after a reboot with the same host key, and boxes made an environment, ran a job in it and removed it. Its IPv4 network reaches nothing, as on the host. The network interface has to name `type = "DIRECT_IPV6"` for its IPv6 access, which Google requires when an instance is made.

The disk starts by UEFI only. The Google Cloud image made from it needs the guest OS feature `UEFI_COMPATIBLE`. Its data disk is found by the label `boxes-data` and mounted at `/var/lib/boxes`; without one, the host starts and nothing can be written there. A new data disk belongs to root and is not yet a data directory: format it with the label `boxes-data` only if it is blank, mount it, give it to `josh` and add the `.boxes-data` marker file. The [runbook](../../boxes/runbook/README.md#first-steps-after-a-new-data-disk) lists the commands.

### An image for ARM64

The same commands build an image for the architecture of the machine that they run on, because usr's builder makes no other. **None has been built for ARM64 yet.** On an ARM64 machine, with Linux and KVM or an Apple silicon Mac, run `make image-lock` once to write `image/packages-aarch64.lock`, commit that, and then run `make image image-qualify`. The image for Google Cloud's [ARM worker](../cloud-engine.md#the-arm-worker) has the console `ttyAMA0` and has to start from an NVMe disk. `image/hardware.xsh` lists what differs. Its declaration needs the guest OS features `UEFI_COMPATIBLE` and `GVNIC`.

QEMU has no gVNIC, Google's network card. The build only checks that Alpine's kernel has its driver, `gve`; that it works shows only in Google Cloud. On 2026-12-26 QEMU on Threadripper, which has to emulate ARM64, started Alpine's installer image with the disks that qualification attaches: the console was `ttyAMA0`, `grow-root`'s code grew an XFS root on `nvme0n1p3`, and a second NVMe disk that was attached while it ran could be formatted. Alpine's `linux-stable` 7.3.10 for ARM64 has the drivers `nvme` and `gve`.
