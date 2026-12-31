# Development

Run these commands in `boxes/`, or as `make -C boxes TARGET` from the root of the repository. The paths below are relative to `boxes/`. Run `make setup` once, then:

| Command | Does |
| --- | --- |
| `make check` | Everything `make lint` and `make test` do. Run it before reporting a change done |
| `make lint` | Type-checks the XSH code |
| `make test` | Type-checks and tests the XSH code |
| `make clean` | Removes the links in `.tools`. `make setup` restores them from the cache |

Only the `image` commands and the first `make setup` use the network. The tests keep their temporary files in `~/.s/boxes`, because tmux needs short socket paths.

To check a locally loaded candidate development container image on Linux with
ctrs, run from `boxes/`:

```sh
timeout -s TERM -k 5 180 agent-admit --name boxes-image-check --memory-max 128M -- \
  env XSH_MODULE_PATH=lib .tools/bin/xsh tools/container-qualify.xsh -- sha256:IMAGE_ID
```

It starts disposable Boxes containers with the committed template budget,
clones a local Git fixture, builds and runs a C program through CMake and Make,
imports Python modules, and checks timeout and output limits. It needs room in
the host's agent budget. It does not pull an image or contact the network for
the checkout. HTTPS trust, representative builds, and lifecycle and recovery
qualification remain separate checks.

The check prints its scratch path and both container names before starting the
engine. If the outer timeout fires, cleanup is not guaranteed: a stalled engine
request may finish later. Before retrying, wait for the engine to settle and
inspect both printed names with `.tools/bin/ctrs client --host unix:///run/ctrs/docker.sock
ps --all --filter name=NAME`; also check the matching admission leaf under
`/sys/fs/cgroup/experimental/agent/`. Remove only the containers and scratch
directory named by that run after confirming no request is still in flight.

The `boxes-lint` and `boxes-test` workflows run the same commands, for changes to boxes only. IaC's `check` and `ci` workflows skip those changes. Record a local `make check` in the pull request, on Linux as well as macOS.

## The control host's image

Use Linux with KVM or an Apple silicon Mac with QEMU 10 or later and UEFI firmware. Put GNU tar on PATH as `tar` for the Google Cloud archive. These commands change nothing in Google Cloud.

| Command | Does |
| --- | --- |
| `make image` | Builds the disk from `image/packages.lock`, checks it and exports it for import |
| `make image-qualify` | Starts the newest exported image in QEMU and checks it, over IPv6-only internet |
| `make image-lock` | Resolves Alpine edge as it is now, rewrites the lock and prints what changed |

[usr](https://github.com/joshuarli/usr)'s `host/alpine/disk.sh` installs, provisions and seals the disk. `image/hardware.xsh` pins the revision of usr that it uses and names the parts of `image/finish` that make up the script that adds what only Google Cloud needs. Some of those parts are the [leased machine's](#the-leased-machines-image) too; a test fails if the script for the control host changes. It also sets the host name to `boxes` in `/etc/hostname` and the `127.0.0.1` line of `/etc/hosts`. `make bundle` packs only boxes, to [update a host that runs](../../boxes/runbook/README.md#update-boxes-on-the-running-host). `image/bundle.xsh` puts boxes as of this repository's last commit in `/opt/boxes`, with the pinned programs it runs on a host; `/usr/local/bin/boxes` starts it with the data disk as its data directory, and `/etc/periodic/hourly/boxes-receipts` sends what is left for Stats. The [design](rfc/BOX-1-alpine-image.md) says why.

Everything large stays in `~/alpine`: the packages in `store`, and each image in a directory of `images` named by the time it was built, with `disk.tar.gz` and its `manifest.json`. Keep the store, because Alpine deletes old packages. After a failure, the files and logs stay in the `images/.work.*` directory that the command names; delete it when you are done.

usr seals the disk: it removes everything that must be unique or secret, such as host keys, logs and password hashes, and fails if its examination still finds any, also in space that no file uses. Adding boxes changes the disk, so the build then seals and examines it again with the same code. It also fails if the disk lets any key but `image/boxes.pub` log in.

The private half of `image/boxes.pub` is on another machine, so qualification adds a throwaway public key to its copy of the disk before the first boot. Everything else is the exported archive. QEMU's user network assigns IPv6 addresses only by router advertisement, so qualification does not exercise DHCPv6, which Google Cloud requires. It also cannot show that the image takes Google's IPv4 lease, whose gateway is outside the leased `/32`, or the network's MTU. Try an image on a throwaway instance before it replaces the host: no account has a password, so without a network nobody can log in, not even on the serial console. On 2026-12-20 the image built from `bf6d07f` was imported and started that way, as an `e2-micro` with Secure Boot off and only an external IPv6 address, like the host. It took its IPv6 address by DHCPv6 and its IPv4 lease with the gateway outside the `/32`, used the MTU of 1460, grew its root filesystem, and answered over IPv6 with `image/boxes.pub`. Every service ran, `verify.sh control-plane` passed, a data disk attached while it ran mounted by its label after a reboot with the same host key, and boxes made an environment, ran a job in it and removed it. Its IPv4 network reaches nothing, as on the host. The network interface has to name `type = "DIRECT_IPV6"` for its IPv6 access, which Google requires when an instance is made.

The disk starts by UEFI only. The Google Cloud image made from it needs the guest OS feature `UEFI_COMPATIBLE`. Its data disk is found by the label `boxes-data` and mounted at `/var/lib/boxes`; without one, the host starts and nothing can be written there. A new data disk belongs to root and is not yet a data directory: format it with the label `boxes-data` only if it is blank, mount it, give it to `josh` and add the `.boxes-data` marker file. The [runbook](../../boxes/runbook/README.md#first-steps-after-a-new-data-disk) lists the commands.

### An image for ARM64

Build on the target architecture. On the M1 Max, run `make setup` for the Mac tools and the Linux guest tools. The builder needs the installer ISO in `~/alpine/store` under the SHA-256 in `image/packages-aarch64.lock`. Keep that store with the lock. If tracked inputs are unavailable, regenerate the lock in an isolated checkout with `make image-lock`, review the package changes and run `make image image-qualify`. The qualification boots the exported Linux bundle, which cannot run directly on macOS.

The image for Google Cloud's [ARM worker](../cloud-engine.md#the-arm-worker) has the console `ttyAMA0` and has to start from an NVMe disk. `image/hardware.xsh` lists what differs. Its declaration needs the guest OS features `UEFI_COMPATIBLE` and `GVNIC`.

On 2026-12-27 `make image-qualify` on the M1 Max booted the sealed archive, grew the root filesystem, refused to run Boxes without its data disk, attached the disk, rebooted, ran a job and removed its environment. It skipped the internet tests because the host lacked IPv6 connectivity. The private launcher and its cgroup are operator-installed and excluded from this check.

On reboot the data disk can take the boot disk's NVMe number. Both image checks look up the mounted root in `/proc/self/mountinfo` and use its device number in `/sys/dev/block` to check partition 3 against its parent disk.

A separate trial installed the static ARM64 launcher from [Niceforge’s private prerelease](https://github.com/joshuarli/niceforge/releases/tag/smolrunners-launcher-3d497a93c52768f58f3dffdd384e69d0e712a496) and usr's `experimental-cgroup` service on a disposable overlay. With 448 MiB reserved for the guest, a job ran as the operator with limits of 64 MiB and 32 tasks. A 2 GiB request exited 75 before starting the command. The sealed archive omits the launcher until usr pins it for ARM64.

QEMU has no gVNIC, Google's network card. The build only checks that Alpine's kernel has its driver, `gve`; that it works shows only in Google Cloud. On 2026-12-26 QEMU on Threadripper, which has to emulate ARM64, started Alpine's installer image with the disks that qualification attaches: the console was `ttyAMA0`, `grow-root`'s code grew an XFS root on `nvme0n1p3`, and a second NVMe disk that was attached while it ran could be formatted. Alpine's `linux-stable` 7.3.10 for ARM64 has the drivers `nvme` and `gve`.

## The leased machine's image

A machine that `boxes acquire` gets from AWS, Azure or Google starts from a disk of its own. The same code builds it, from usr's `server` mode instead of its `control-plane` mode.

| Command | Does |
| --- | --- |
| `make worker` | Builds the disk from `image/packages-worker.lock` and checks it. It is `disk.raw`, beside its `manifest.json`, in a directory of `~/alpine/workers` named by the time |
| `make worker-qualify` | Starts the newest one in QEMU and watches it work and end. It takes about 17 minutes |
| `make worker-lock` | Resolves Alpine edge as it is now, rewrites the lock and prints what changed |

`tools/aws_image.xsh upload DISK ARCH`, at the root of the repository, takes the `disk.raw`, and `tools/azure_image.xsh` the same one. The store in `~/alpine/store` must first hold smolrunners-launcher, whose release is private; usr's [Build a disk](https://github.com/joshuarli/usr/blob/main/host/alpine/README.md#build-a-disk) has the command. On an ARM64 machine the commands build the image for ARM64, from `image/packages-worker-aarch64.lock`, so run `make worker-lock` there once and commit it. No launcher is released for ARM64, so there jobs run without a budget and `worker idle` fails.

On the disk is what every worker needs: Alpine edge with `linux-stable`, git, clang with lld and mold, make, rustup without a toolchain, Python, usr with `agent-admit` and `cpu-slot`, the pinned XSH and Tailscale. What one campaign needs, it fetches. There is no container engine, no cloud-init and no systemd, and no account has a password. The disk is 8 GiB, of which 1.4 GB are used: clang, LLVM and lld take 0.5 GB of that, the kernel with its drivers 0.16 GB, Tailscale, uv, Python and GCC's libraries 0.13 GB, and usr with XSH and its tools most of the rest.

### The program `worker`

`image/worker` holds the files as they are on the disk. The OpenRC service `worker` runs `worker run`, which does everything that must not fail: it looks at the end of the lease every five seconds and switches the machine off. All else is `worker start`, a child that it starts again until it succeeds:

1. It reads the user data from the metadata service: at AWS from 169.254.169.254 or fd00:ec2::254, with a token, at Google the attribute `user-data` from 169.254.169.254, and at Azure `userData` from there, which is in Base64.
2. It checks every field, and keeps the lease in `/var/lib/worker/lease.json` without the tailnet key. A machine whose user data is missing or wrong says why on the console, without repeating a value, and switches itself off.
3. It names the machine after its lease and puts the SSH keys into `/etc/ssh/worker_keys`.
4. If there are NVMe disks that AWS calls "Amazon EC2 NVMe Instance Storage" or Azure "Microsoft NVMe Direct Disk", it joins them into one, as RAID 0, and moves the home directory there, on XFS with reflinks. Swap stays on the partition that usr makes.
5. It joins the tailnet and sets the exit node. The metadata, name, address and time services stay on the machine's own network.
6. It writes `worker: host key ssh-ed25519 ...` and `worker: ready LEASE` to the console.

After a restart the same happens, from the lease that it kept.

Others rely on these, over SSH as `josh`:

| Command | Does |
| --- | --- |
| `worker renew ENDS` | Moves the end to `ENDS`, in seconds since 1970, and prints it. It fails if that has passed, is more than a week ahead, or the machine is already draining |
| `worker idle` | Prints for how many seconds no job of `agent-admit` has run, and 0 while one does |

**The end.** The machine is switched off at `ends` by the time of day or by the time since it started, whichever comes first, so setting the clock cannot prolong a lease. AWS deletes it then, if its instance-initiated shutdown behavior is `terminate`. Google deletes a machine at the end that it was made with, but keeps the disk of one that switched itself off before. So there the machine waits a minute to be deleted, and switches itself off only if that does not happen. Azure ends the machine at the same time by itself, because [one that is only switched off](../azure.md#what-happens) still costs its full price. A machine that is not ready 15 minutes after it started, for example because the network never came, switches itself off as well.

**Draining** begins 120 seconds before the end, or when the metadata service has a Spot interruption notice or a rebalance recommendation, or at Google says `preempted`; then 110 seconds are left. At Azure it begins when the scheduled events have a `Preempt`, and then 20 seconds are left, because Azure gives only 30. Pauses, restarts and moves to another host do not end a lease. `agent-admit` starts nothing more, every job gets SIGTERM, and each program in `/etc/worker/drain.d` is started as root with `WORKER_REASON` (`ended`, `spot` or `rebalance`) and `WORKER_SECONDS`. Nothing waits for them beyond that.

**What gets in.** `/etc/nftables.nft` drops everything that does not come over the tailnet, and rejects connections to the metadata service, and to all but the name server at Azure's 168.63.129.16, from every user but root. `josh` may use `doas`, so this keeps a job from reading the user data by accident, not on purpose; the key in it has been used by then, and works once.

### What the qualification shows

`image/pretend` holds a pretended metadata service and a pretended `tailscale`, which `make worker-qualify` puts on a copy of the disk. The machines have NVMe disks that call themselves what AWS calls them, internet over IPv6 only, and a metadata service at a link-local address. It checks a good start, a second one without the metadata service, a moved end with the clock set back, a Spot notice and a rebalance recommendation with only the IPv6 address, missing and wrong user data, a machine that Google takes back, one that Azure pauses and then takes back, and a machine without a network.

At Azure a [second network card](https://learn.microsoft.com/en-us/azure/virtual-network/accelerated-networking-how-it-works) belongs to the first one and may have no address of its own, and the only source of time is [the host's clock](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/time-sync). mdev runs `/opt/worker/device` for both. Alpine's chronyd is killed by its own system call filter when it reads such a clock, so there it runs without the filter. QEMU has neither, so a card of Intel and QEMU's own clock stand for them.

It cannot show Amazon's network card, ENA, Google's, gVNIC, or Azure's, MANA and Mellanox, nor the disks and cards of Hyper-V, which QEMU does not have: the build only checks that Alpine has their drivers. Nor does it show DHCPv6, an exit node, Tailnet Lock, or the console of Graviton. Those need a machine at AWS, with the boot mode `uefi`, ENA support, tokens required and the metadata service's IPv6 endpoint enabled.
