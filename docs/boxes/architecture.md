# Architecture

## Shape

The control host is a Google Cloud `e2-micro`: 1 GiB of memory, a fraction of a CPU and no nested virtualization. It coordinates, and runs small, bounded XSH work that leaves enough memory to manage the host. It does not compile or run large builds.

- **Client to host:** OpenSSH over Tailscale. Boxes uses its pinned `ssh` and ignores the personal `ssh_config`, so behavior does not depend on the machine it runs from. `boxes --host HOST` runs the host's own boxes: the one on its `PATH`, or else `~/repos/iac/bin/boxes`, or else `~/repos/boxes/bin/boxes` from before boxes moved here. Both ends must have the same version: the client sends its own, and a host with another refuses and does nothing.
- **Sessions and jobs:** tmux on the host, pinned like every other tool, so both outlive the connection. Each has a server of its own that ends with it.
- **Containers:** the [ctrs](https://github.com/joshuarli/ctrs) engine that the host already runs. Whoever can use its socket is in effect root on that host.
- **Heavy work:** goes straight from the client to a worker such as Threadripper. The control host never relays bulk data, because free outbound traffic is 1 GB a month.
- **Reports:** each machine sends what it finished to [Stats](https://github.com/joshuarli/stats), if configured. A job does so when it ends, and the host's crond sends every hour what is left. Boxes runs no daemon for it. See [receipts](rfc/BOX-5-lifecycle.md#receipts-for-stats).
- **State:** one SQLite file on each machine that holds environments, through XSH's `sqlite` module. The client keeps none. The [lifecycle design](rfc/BOX-5-lifecycle.md) has the details.

## The host's internet access

Since 2026-12-23 the host has an external IPv4 address beside its IPv6 one. It is for outbound use: GitHub, its release downloads and `ghcr.io` publish no IPv6 addresses. It costs about $3.72 a month, paid from credits. Nothing is let in from the internet. The host has no GitHub login, so it can only download what is public.

The host still runs an [image built elsewhere](rfc/BOX-1-alpine-image.md) with its tools already installed, rather than provisioning itself after boot. That design dates from when it had only IPv6, and `make image-qualify` still tests the image without IPv4.

## Owners

| Responsibility | Owner |
| --- | --- |
| Tool pins, verified installs, task running | Buildlib |
| Alpine packages, services, tuning and dotfiles | `usr`, `host/alpine` |
| Agent configuration, skills and execution | `usr` |
| Host inventory, deployment, rollback, backup | IaC, once it supports this host |
| Google Cloud resources | IaC, in `inventory/cloud/boxes.toml` |
| Starting, supervising and stopping virtual machines | The fleet's shared VM tooling, starting with Buildlib's `vm.xsh` |
| Environments and sessions | Boxes |

## Infrastructure state

IaC's cloud engine owns the Google Cloud resources of boxes. Its state, changes and backups are described in [cloud-engine.md](../cloud-engine.md).

## What the control host can do

Measured on 2026-12-22 on the `e2-micro` (2 shared vCPUs, 963 MB of memory), with IaC as the workload.

| | Measured |
| --- | --- |
| Memory in use when idle | 144 MB |
| Type check of 105 XSH files, first run | 88 s |
| The 87 tests affected by one change | 2.7 s |
| Full suite of 684 tests | Not usable: 134 tests in 5 minutes, then one test passed its 2-minute limit. Threadripper runs all of it in under 5 minutes |
| Least memory still available during the suite | 325 MB; swap unused |
| CPU time received under constant load | About a seventh of one core |

CPU is the limit, not memory or disk. Short bursts run at full speed, then Google throttles the instance. So the host takes one lightweight lane: editing, affected tests, commits, and jobs that mostly wait. Full suites and builds run on Threadripper. A second lane that needs CPU is not justified; one that mostly waits would fit in memory.

When this was measured, the host could not reach GitHub, so repositories and pinned tools were pushed to it from Threadripper and fetched back from there. It can download from GitHub since 2026-12-23, but has no login there, so commits still leave it that way. `/dev/shm` is mounted `noexec`, so tests need `TMPDIR` on disk.

## Budgets

| Budget | Target | Measured |
| --- | --- | --- |
| Fixed hosting cost | $0 a month | About $3.72 for the external IPv4 address, from credits; the rest is within Google's free allowance |
| Idle memory used by boxes on the host | 20 MiB or less | |
| Idle CPU used by boxes on the host | 0.1% or less | |
| Idle outbound traffic | 100 MB a month or less | |
| Local command startup, p95 | 50 ms or less | 41 ms or less |
| Status from a reachable host, p95 | 300 ms or less | About 300 ms (311 ms with the measuring shell, control host, 40 runs of `ls`) |
| Attaching to a session, p95 | 500 ms or less | |
| Network daemons owned by boxes | 0 | 0 |

Startup was measured on 2026-12-19 on an Apple silicon Mac that `perf-gate-ready` reported as quiet: 100 runs of `boxes --version` averaged 27 ms, took at most 32 ms and used 16 MiB. The XSH runtime alone takes 9 ms. `boxes doctor --local` averaged 36 ms, and a repeated `make setup` 223 ms. To repeat it, run `hyperfine -N -w 5 -r 100 'bin/boxes --version'`. On the same day and Mac, 40 runs each of `ls`, `inspect` and `exec demo -- true` with one environment averaged 31 to 33 ms; one `ls` took 47 ms and nothing else took more than 41 ms. `new` and `rm` averaged 49 ms each, measured as a pair. After `exec` starts the command, no boxes process remains. `jobs ls` averaged 37 ms, and `exec --detach` 46 ms with a maximum of 51 ms. A running job holds one tmux server and one `sh`, about 4 MiB and 2.5 MiB. With copies added, on a Mac that was also doing other work, 40 runs each of `ls`, `snapshot ls`, `inspect`, `jobs ls` and `exec small -- true` averaged 36 to 44 ms; the slowest single run took 81 ms. `fork` of an empty environment averaged 88 ms. `fork` of a 346 MB Git checkout with 12,000 files averaged 4.2 s, most of it APFS cloning one file at a time, and each copy took about 18 MB. Over SSH to Threadripper, several sets of 40 runs of `ls` and `exec box -- true` averaged 174 to 231 ms, and `exec --detach` 325 to 355 ms, while both machines were busy; the slowest `ls` took 444 ms. Logging in takes about 100 ms of that. The budget for a reachable host is about the control host. In a container on Threadripper, under heavy load from other work, two sets of 20 runs of `exec` averaged 20 and 27 ms, against 12 and 14 ms in a native environment, and an idle container held about 1.6 MiB. Tailscale's SSH server does not close a command's output when its client disappears, so there `jobs logs -f` and `jobs wait` stay on the host until the job ends. Reporting to Stats was measured on Threadripper on 2026-12-23, on a busy host, with 150 interleaved runs of each command on a RAM disk. Version 0.5.0 without a `stats.json` took 1.1 to 1.6 ms longer than 0.4.0 in the median of the pairs, for every command alike, because the program to load is a fifth larger. A `stats.json` added at most 0.8 ms to that for `new`, `stop`, `start` and `rm`, and at most 2.0 ms at p95. The empty cells need the control host or commands that do not exist yet.
