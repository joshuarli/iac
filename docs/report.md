# Deployment lifecycle close report

This is the close report for the LIFE campaign in `docs/roadmap.md`. It covers
what `iac` owns after the campaign, the evidence behind each claim, what stays
open and why, and how much code the fleet now carries for deployment. The static
close audit is `make accept-close`. It reads the workspace and the sibling
checkouts pinned in `tests/fixtures/delegation/integration.toml`, and it
contacts no host.

## Ownership boundary

Applications own their software, build, schemas, runtime contract and data
migrations; a container application also owns the activator that `iac`
invokes. `iac` owns hosts and VMs, placement, environment values, selected
artifacts and the release lifecycle. One engine, `tools/iac/lifecycle.py`, installs, switches, restarts, probes,
retains and rolls back every managed workload. Operators use one surface:
`iac deploy|status|rollback|backup|restore WORKLOAD[:ENV]`, and applications
call `iac package` to turn a built tree into an artifact.

## Repositories and resources migrated

The inventory holds
6 hosts, 6 scopes, 42 resources and 9 workloads with 25 environments:

| Workload | Environments | Kind | Deployed by |
| --- | --- | --- | --- |
| stats | production (guest receiver), agent-lisa, agent-threadripper, agent-stuff-primary, agent-stats-recovery-vm, observer, recovery | native | Stats `make stats-deploy`, `make deploy-hosts`, `make observer-deploy`, `make recovery-deploy` |
| discover | production, preview, wine, iac-preview (disposable) | container | Discover `make cloud-deploy`, `make cloud-preview`, `deploy/workerd/deploy.sh wine` |
| nanoshop | production | container | Nanoshop `deploy/native/deploy.sh` |
| agentctl | workerd (hub), production (Threadripper node) | container, native | `iac package` and `iac deploy` |
| tansu | production | native | Tansu `make release`, then `iac deploy` |
| agent-mail-hub | production | native | `iac deploy` |
| stuff | tunnels, replica-sync, store, vm, vm-watchdog | native, config only | `make deploy-units` |
| edge | dns, tunnel | native, config only | `make deploy-units` |
| smolrunners | pilot | native | `iac deploy`, once the owner provisions the GitHub App |

Four production scopes (stats, discover, stuff, edge) are `exercised`: each
has engine deployments recorded as `deployment:` evidence in
`inventory/ownership.toml`. `usr` is `delegated` (byte-verified rendered
files, no production apply), and `inventory` is `inventoried`.

## Operator commands

```sh
bin/iac status WORKLOAD[:ENV]             # live release, health, rollback target, recent runs
bin/iac package WORKLOAD[:ENV] --tree DIR --out DIR --revision SHA (--executable PATH | --image IMAGE --user UID:GID)
bin/iac deploy WORKLOAD[:ENV] [--artifact DIR] [--yes]
bin/iac rollback WORKLOAD[:ENV] [RELEASE] [--yes]
bin/iac backup WORKLOAD[:ENV] [--yes]
bin/iac restore WORKLOAD[:ENV] BACKUP [--yes]
make deploy-units TARGET=WORKLOAD:ENV     # package trees/WORKLOAD/ENV at HEAD and deploy it
bin/iac status [--json]                   # ledger, legacy writers, ownership states
```

## Recovery evidence

All production unless noted. Each run's receipt is under
`~/.local/state/iac/lifecycle/` and outside the repository.

| Workload | Evidence |
| --- | --- |
| discover:preview (preview) | A to B to A, rollback to B through the retained release; backup `63d69686` restored and healthy |
| discover:wine, discover:production | `5cdec3e4639a` to `49e06adfb352`; production `784137fa5640` to `474aa21f680b` |
| nanoshop | `59e87fb2b4e3` deployed from an `iac package` tree; backup `8d3af971` |
| stats:production | `0e8ef0ad19b0` to `3121f2890777`; backup and restore (`5fae5b9905a0`) settled |
| stats agents, observer, recovery | `be8185602f54` on four hosts, observer `101c68b995ba`, recovery watchdog `be8185602f54` |
| tansu | `589dbf20d3cb` to `448545ccf0df`; backup and restore (`c014ee95ba91`) settled |
| agent-mail-hub | backup and restore (`93687ccf7eae`) settled |
| agentctl | backup and restore (`3a84fd422772`) settled; hub and Threadripper node moved together to uplink v3 as `85411881b8ed` |
| stuff, edge | seven config-only environments adopted at `11d416e253f5` without restarting a service, except the VM watchdog, whose script moved into its release |

`make accept-life` runs the engine against a disposable Alpine/OpenRC
container. It covers the atomic switch, stale-process rollback, cross-controller
exclusion, crash settlement, tampered-rollback refusal, backup and restore with
settle, the declared restart command and Stats markers. It passes on the
reviewed tree.

## Remaining blockers

Seven resources keep a `legacy_writer`. `make accept-close` fails if a writer is
dropped before its scope is exercised, and it fails if a writer lacks its removal
item.

| Resources | Writer | Blocker |
| --- | --- | --- |
| Stuff native publisher and readers A and B (3) | Stuff `make worker-deploy` | STUF-147 (the header rename) is owned by another session; the native release has to follow it |
| edge Caddy and identity, units and containers (4) | `stuff:deploy/native/edge` | The same STUF-147 change: Stuff `main` renames the Caddy headers and moves identity to `:3`, while live runs `:1` |

Also outside the engine:
- The m1-max agentctl node runs under launchd outside the inventory. It moves by
  hand, as `docs/operations.md` in agentctl describes.
- The replica-sync scripts in `/opt/stuff-native/replica-sync` stay
  hand-installed until Stuff `main` matches live.
- Cloudflare stays read-only by the owner's decision (IAC-4). Lisa's orphaned
  `stuff-store` and its container were retired on 2026-12-13.
- The smolrunners pilot has a record (`smolrunners:pilot`), a stored artifact
  and a prepared Threadripper (runtime and Debian image). Its coordinator cannot
  start until the owner provisions the GitHub App configuration and key.

## Changed procedures

- Stats, Discover and Nanoshop keep their make targets and scripts. Each one now
  builds a tree and runs `iac package` then `iac deploy`, and rolls back with
  `iac rollback`. `docs/cutover.md` lists every entry point, and the close
  audit checks each one.
- Tansu builds with `make release`. The Tansu, Agent Mail Hub and agentctl
  workloads deploy with `iac deploy`.
- The Stuff and edge host units are edited in `inventory/workloads/` and
  shipped with `make deploy-units`. The `units/` and `render/` copies of
  those files are gone.
- An agentctl uplink protocol change moves the hub, the Threadripper node and
  the m1-max node together, in that order. agentctl's `docs/operations.md`
  describes it.

## Code size

Runtime code in `tools/iac`: 15,839 lines at `d20e7e8` and 10,473 now
(`tools/iac/**/*.py` plus `tools/deploy-units.sh`), a drop of 34%. The engine
replaced the schema-1 deploy path, the recovery drill, the cutover tooling, the
Stats-specific deploy command and the rendered copies of every record-owned
file.

Each sibling's deployment code changed as follows, counted from the commit
before its first LIFE change to its default branch today:

| Repository | Paths | Change |
| --- | --- | --- |
| tansu | `deploy`, `Makefile` | +12 -1,310 |
| stats | `deploy` | +171 -658 |
| discover | `deploy` | +67 -29 |
| nanoshop | `deploy` | +125 -43 |
| agentctl | `packaging`, `apps/node/deploy` | +223 -50 (adds the workerd activator) |

Across the fleet, deployment code shrank by about 6,850 lines: 5,366 in
`iac` and 1,492 net in the siblings. The siblings no longer install, switch or
roll back releases. Each one builds a tree and calls `iac package` and
`iac deploy`; Discover, Nanoshop and the agentctl hub keep a container
activator.

## Verification evidence

| Command | Result |
| --- | --- |
| `make check` | 498 tests pass; 6 hosts, 6 scopes, 43 resources, 4 artifacts, 6 ownership records |
| `make accept-life` | every disposable-target check passes |
| `make accept-scope SCOPE=stuff`, `SCOPE=edge`, `SCOPE=stats` | 0 changes |
| `make accept-delegation` | the sibling contract holds at the pinned revisions |
| `make accept-close` | clean once the review below names the current implementation digest |

## Review

The ultrareview pass for this close covered `169b16a` on 2026-12-13. It was an
independent expert-model review of `d645862..6a9ccb7`, which found five P2 and three P3 defects. The fixes landed in
`432df1b..169b16a`, each with a regression test that fails without it:

- An explicit rollback whose target failed its probe and was reverted
  reported success. It now reports `failed`.
- Redeploying a release id with different bytes replaced the live tree. It is
  now refused before anything changes.
- A container restore was refused whenever the application was unhealthy. It
  now falls back to the engine's activation record.
- `stuff:vm-watchdog` skipped the restart while running code from its
  release. It now restarts, and `restart_on_release = false` is rejected for
  any config that runs from `current`.
- Settling an interrupted run could revert a later controller's deploy. A
  journal whose release is no longer live now closes as `superseded`.
- `make deploy-units` packaged uncommitted files. It now uses
  `git archive`.
- `docs/ownership.md` claimed `iac package` checks variable values. It
  checks names.
- Re-importing an archive kept a stale descriptor. The stored descriptor is
  now replaced.

After the fixes, no P1 or P2 remains open. Two limits are known and accepted:

- The superseded check covers native targets only. A container journal records
  no container id until its activator runs, so skipping a revert there could
  leave a half-activated container.
- A container redeploy of the same release id still replaces the retained
  stage.

The standards gate's scout review of the whole campaign diff then added
`f2f5b95`: entry-point kinds became an enum, the import cleanup no longer
races, and `deploy-units` reports an interrupt. It deferred one finding,
converting the engine's result strings to an enum, because those strings are
the receipt format. The agentctl node record change after it (the launcher runs from the
release, and the probe binds to the new process and hub generation) is a
record-only change, verified by running the new probe against the live node and
by a deploy through the engine. The smolrunners record that followed adds no engine code. Retiring Lisa's `stuff-store` removed its ledger entries and rendered unit, and changed no engine code. The implementation digest
`5bfe6a7573d25b43093e5578e7300496674c87e67742a03f060cef3d299ab2b6` covers `.github`, `Makefile`, `inventory`, `render`,
`tests`, `tools` and `units`. The review reran no host effects: the
receipts are the live evidence, and `make accept-life` reran on the fixed
engine.
