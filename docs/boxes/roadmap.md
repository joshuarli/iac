# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

**resumed 2026-12-22.** The owner wants the control host doing real XSH work, not only running. Threadripper is the only cloud controller.
- Last accepted: `main` at `88893d5`. `make check` is green on Threadripper (119 passed).
- Threadripper holds the only cloud state, in `~/.local/state/iac/cloud/boxes`, with an encrypted copy after every change on m1-max, in `~/iac-state/boxes`. OpenTofu is gone from this repository; its last state is kept in `~/backups/boxes-opentofu/` on Threadripper. So is `gcloud`, since IaC's own sign-in acts as `iac-engine` (2026-12-23).
- Lane A: the control host has run our Alpine image since 2026-12-22, with a separate data disk. Rolling back to Ubuntu and forward again was shown the same day. The first real change was tested and committed there: IaC's `16a5d35`. A hard reset during a job was also shown: both disks recovered, the job was reported as `lost`, and its commit and worktree were intact. What the host is good for is in [What the control host can do](architecture.md#what-the-control-host-can-do).
- Lane A: BOX-3 and BOX-4 are done (2026-12-22). The Ubuntu disk is deleted, the host is in IaC's inventory, and it is reached over Tailscale only; access came back by itself after two reboots. Next: use the host for real light work through `boxes --host josh@boxes`. BOX-10 waits until Secure Boot matters.
- Lane B, next BOX-28, approved together with its model spend: first deploy ctrs at or after `e29b67a8` (bounded output) to Threadripper, then run a six-lane real-model swarm there and measure it.
- Lane C: BOX-11. Parked branch: `experiment/cloud-read`, the 2026-12-19 cloud read experiment, which IaC's engine (CE-1) superseded. It is kept for reference only; delete it once nobody needs it.
- First command: `cd ~/repos/boxes && git pull && TMPDIR=$HOME/.s/boxes make check`.

Four lanes run in parallel. Nothing in lanes B, C or D waits for the control host or touches live infrastructure.

| Lane | Goal | Now | Then |
| --- | --- | --- | --- |
| A Infrastructure | The control host runs our own Alpine image, with proven deployment and recovery | Light work on the host | BOX-10 |
| B Core product | Environments, jobs and copies work on a local machine, then over SSH | BOX-28 | |
| C Fleet compliance | Fleet policy and CI check every change | BOX-11 | |
| D Compute research | Evidence for choosing a VM backend. Storage is [measured](rfc/BOX-5-lifecycle.md#snapshots-and-forks) | Waits for the fleet's microVM comparison | VM backend |

## Milestones

| Milestone | Done when |
| --- | --- |
| Foundations | Done: pinned toolchain, one command, offline tests, live infrastructure under IaC |
| Local core | Done: an environment survives every injected interruption, on Linux and macOS |
| Own host | The control host runs our image, and a second image has been rolled without losing the data disk |
| Remote core | The same commands work on the control host, and a dropped connection loses nothing |
| Agents | `usr` runs agents in environments, including a swarm over forks: [written and tested on a Mac](https://github.com/joshuarli/usr/blob/main/docs/swarm.md), not yet on Linux with a real model |
| Workers | Heavy environments run on Threadripper or Niceforge |
| Qualification | A month of daily use, plus recovery drills, within the [budgets](architecture.md#budgets) |

## Later, or not at all

- **Depends on a backend:** suspending idle environments and waking them.
- **After the Laputa Developer environment is in daily use:** moving an environment to another host. Start with its files (`workspace/` and `home/`), not a machine's memory. An environment may start elsewhere only from a complete, verified copy, and only after the first host has given it up. `fork` stays separate and makes a new identity.
- **Evaluate through fleet infrastructure:** giving environments credentials through a proxy instead of copying them.
- **Deferred:** public HTTPS access, shared network volumes.
- **Not needed yet:** MCP, an HTTP API, SDKs.
- **Refused:** desktop streaming. Agent skills belong to `usr`.
