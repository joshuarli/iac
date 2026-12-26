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
artifacts and the release lifecycle. One engine, `lib/lifecycle.xsh`, installs, switches, restarts, probes,
retains and rolls back every managed workload. Operators use one surface:
`iac deploy|status|rollback|backup|restore WORKLOAD[:ENV]`, and applications
call `iac package` to turn a built tree into an artifact.

## Repositories and resources migrated

The inventory holds
7 hosts, 6 scopes, 37 resources and 9 workloads with 22 environments:

| Workload | Environments | Kind | Deployed by |
| --- | --- | --- | --- |
| stats | production (guest receiver), agent-lisa, agent-threadripper, agent-stuff-primary, agent-stats-recovery-vm, observer, recovery | native | Stats `make stats-deploy`, `make deploy-hosts`, `make observer-deploy`, `make recovery-deploy` |
| discover | production, preview, wine, iac-preview (disposable) | container | Discover `make cloud-deploy`, `make cloud-preview`, `deploy/workerd/deploy.sh wine` |
| nanoshop | production | container | Nanoshop `deploy/native/deploy.sh` |
| agentctl | workerd (hub), production (Threadripper node) | container, native | `iac package` and `iac deploy` |
| tansu | production | native | Tansu `make release`, then `iac deploy` |
| agent-mail-hub | production | native | `iac deploy` |
| stuff | tunnels, store, vm, vm-watchdog | native, config only | `make deploy-units` |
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
| stuff, edge | the config-only environments adopted at `11d416e253f5` without restarting a service, except the VM watchdog, whose script moved into its release; the replica-sync environment was removed on 2026-12-23 |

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
- The `stuff-failover` Worker and its routes, and the `stuff-replica-sync`
  service with its unit and env file, were removed on 2026-12-23; their
  inventory declarations and checks are gone. DNS records, the Cloudflare zone
  and the remaining Stuff services stay declared and checked.
- Cloudflare stays read-only by the owner's decision (IAC-4). The one exception,
  approved on 2026-12-22, replaced the `usr-setup` Worker with a zone redirect
  rule for `/setup.sh` ([recovery](recovery.md)). Lisa's orphaned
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

## Reliability follow-up

An external review after the close asked for recovery that does not depend on
the original controller, safe concurrent controllers, descriptor-bound
selections and declarative host preparation. Commits `27f6dfc..dd4aeba`:

- **Controller claim.** Each run holds an `flock` on
  `<state>/runs/<run>.lock` for its life, and the target lock records the
  owner's host and claim path. Settle proves a same-host owner has stopped by
  taking its claim. A run owned by another controller needs
  `iac settle --takeover RUN`. `make accept-life` races two real processes.
- **Container releases.** A release id is bound to its tree, image and user, so
  a redeploy with other bytes is refused. An identical redeploy keeps the
  first verified stage, and a stale container journal closes as `superseded`.
- **Descriptor binding.** Each selection names `descriptor`, the SHA-256 of
  `artifact.json`. The store refuses a descriptor that does not match.
- **State on the target.** Journal, activations, release records and the
  selected artifact live under `<root>/deploy/state/`, written under
  `umask 077` through a rename. A controller with an empty state directory
  reconstructs status and rollback, and fetches the artifact from the target.
  Proof: a fresh clone on lisa with an empty `IAC_STATE_DIR` reported the same
  status for `agentctl:production` and `stats:agent-threadripper`, and
  fetched both selected artifacts with matching descriptor digests.
  `iac settle --yes` seeded every deployed target; 20 also received their
  artifact.
- **Host preparation.** Native records declare `[environments.account]` and
  `[[environments.secret]]` (path, owner, mode; never a value). Deploy and
  rollback create a missing account and secret directory, and refuse a missing
  or loosely owned secret. `iac status` reports the same checks read-only. All
  ten declared environments report nothing outstanding.

Incident: before its guard existed, [historical test_inventory.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_inventory.py) ran the new
`iac settle tansu --yes` help example against lisa twice during `make check`.
The journal was already settled, so no lock was taken and no service changed.
It did write Tansu's target state as `0644`; that was set to `0600`. The
Python test then ran examples with settle mocked behind a transport that refused contact.

Backups stay on the controller by design (`docs/recovery.md`). Hosted CI does
not start until the owner resolves GitHub's billing refusal (IAC-1).

## Verification evidence

| Command | Result |
| --- | --- |
| `make check` | 697 native XSH tests pass; 7 hosts, 6 scopes, 37 resources, 4 artifacts, 6 ownership records |
| `make accept-life` | every disposable-target check passes |
| `make accept-scope SCOPE=stuff`, `SCOPE=edge`, `SCOPE=stats` | 0 changes |
| `make accept-delegation` | the sibling contract holds at the pinned revisions |
| `make accept-close` | zero findings against the implementation digest below |

## Review

The bounded review of `9a96325` on 2026-12-19 found no P1 or P2
in the changes since the XSH review. It covered service startup, writer
fencing, observation, credentials handling, network defaults, local producer routing, marker delivery and delegation.
The implementation digest
`fbfd1ae57c1d23e952915501da020315dd74e5d50557278bd21760cede930761`
covers those changes. This source review does not certify live independence.
See the [evacuation checkpoint](roadmap.md#evacuation-checkpoint--2026-12-19-utc)
for runtime evidence and open gates.

### Prior review

The bounded reliability pass covered `41b5ec3` on 2026-12-15. It found no P1 or P2
remaining in the file handling and lock contention paths reviewed. The owner
accepted this scope for XSH closeout. The pass covers implementation digest
`c1dc0e1e3f222ad8924f2a599b711b597e828da443b58f575003e853ebe43544`.

Only a missing file triggers an absent-file default. A failed lookup or read
now propagates to the caller. The scope and lifecycle locks use XSH's
`WouldBlock` error and publish new private lock files without replacing a
concurrent creator's file. The existing handling of malformed local JSON
is unchanged.

The pass ran `make check`, `make accept-engine`, `make accept-delegation`,
`make accept-life` and `make accept-close`. The scope checks and live recovery
evidence above come from the earlier campaign. No production operation was
needed for this pass.

## Historical LIFE review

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

After the fixes, no P1 or P2 remained open. The two limits accepted then, a
superseded check for native targets only and a container redeploy that replaced
the retained stage, were closed by the reliability follow-up below.

The standards gate's scout review of the whole campaign diff then added
`f2f5b95`: entry-point kinds became an enum, the import cleanup no longer
races, and `deploy-units` reports an interrupt. It deferred one finding,
converting the engine's result strings to an enum, because those strings are
the receipt format. The agentctl node record change after it (the launcher runs from the
release, and the probe binds to the new process and hub generation) is a
record-only change, verified by running the new probe against the live node and
by a deploy through the engine. The smolrunners record that followed adds no engine code. Retiring Lisa's `stuff-store` removed its ledger entries and rendered unit, and changed no engine code. The reliability follow-up below was reviewed by the standards gate's scout over
`1f4dac8..dd4aeba`. Its must-fix findings landed in the commit after
`dd4aeba`: the target lock reports a held lock on stdout instead of through
error text, a failed write removes its `.new` file, the ignored activation
mirror states why, and a corrupt target state file is refused instead of
skipped. One finding was accepted: target scripts use `stat -c`, because the
engine's targets are Alpine/OpenRC and the engine already relied on it. The
implementation digest
`17890dd1ba891579ded4b969747bfd54ffacb59e813c0a5aae932d91f6fffb6e` covers `.github`, `Makefile`, `inventory`, `render`,
`tests`, `tools` and `units`. The review reran no host effects: the
receipts are the live evidence, and `make accept-life` reran on the fixed
engine.
