# Fleet deployment lifecycle census (LIFE-1)

Recorded 2026-12-12. LIFE-1 enumerates every active managed resource, every
deploy/rollback/restart/recover/backup/provision/config writer, and the
implicit host/secret/route authorities, maps each to a lifecycle primitive and
a migration lane, and records pinned revisions, baseline counts and gaps.
Unknowns block only their affected lane.

## Pinned revisions (2026-12-12)

All checkouts clean.

| Repository | Branch | Revision |
| --- | --- | --- |
| iac | master | 063beca95ab4 |
| stats | master | a83308aa57f8 |
| stuff | main (laputa-systems) | 61cfa81b55e2 |
| discover | main | 3f58add98fa7 |
| usr | main | 191d98948a88 |
| tansu | master | 7a4315045669 |
| nanoshop | main | 5ca5ac39dd92 |
| agentctl | main | 24c48adeaeae |

The four delegation integration pins in
`tests/fixtures/delegation/integration.toml` (stats `62065ad0c3c4`, stuff
`73511f5d5e3`, discover `7ed4cb2b9d35`, usr `083fd14a29f5`) are the merged
delegation revisions and stay the contract pins; the default branches have
moved on as shown above.

## Live resources (read-only, 2026-12-12)

`bin/iac validate`: 6 hosts, 6 scopes, 43 resources, 8 artifacts,
6 ownership records. Live snapshots: lisa 42 services / 11 containers,
threadripper per baseline, stuff-primary 34 / 1, stats-recovery-vm 30 / 0.
Secret files carry names only; snapshots are mode 0600 under `.work/obs/`.

Ownership states are unchanged: stats exercised; edge, stuff, discover and
usr delegated; inventory inventoried; one exercised disposable operation
(`discover-iac-preview`).

## Writer census

| Workload | Deploy writer | Entry points | Rollback / recover / backup | Lane |
| --- | --- | --- | --- | --- |
| tansu, tansu-http-redirect (lisa) | `tansu:deploy` (`deploy/deploy.sh`, `install.sh`, 869 lines; `deploy-state.sh` markers; `lifecycle-check.sh`, `recovery-check.sh`) | `make deploy`, `deploy-check/status/smoke/sync`, `rollback REV` (`Makefile`, 214 lines, `DEPLOY_HOST ?= josh@lisa`) | rollback to retained release via `install.sh --rollback`; recovery via app scripts; Stats marker outbox in `deploy-state.sh` | LIFE-4 |
| agent-mail-hub (lisa) | `agent-mail-hub:deploy` | repo-local ops scripts | per app contract | LIFE-5 |
| agentctl workerd (lisa), node (threadripper) | `agentctl:deploy` (`scripts/ops/`, `packaging/`) | repo-local ops scripts | backup/restore ops scripts | LIFE-5 |
| nanoshop-native (lisa) | `nanoshop:deploy/native/activate_linux.sh` (`deploy.sh` 32 lines, `NATIVE_HOST ?= lisa`) | `make deploy` | per app contract | LIFE-6 |
| discover production/preview/wine (lisa) | `discover:deploy/workerd/deploy.sh` via iac preflight; direct `sh deploy/workerd/deploy.sh lisa wine` still bypasses iac | `make cloud-deploy`, `cloud-preview`, `deploy` (all `require-iac` except the direct wine path) | app fence/backup/restore, proven disposable | LIFE-6 |
| stats agents, receiver, observer, guest/recovery VM, edge, tunnels, watchdogs | `stats:deploy/native`, `deploy-host.sh` (315 lines), `add-host.sh` (438 lines), observer `install.sh`; receiver now via `iac stats-deploy` | `make stats-deploy`, `deploy-host-%`, `rollback-host-%`, `add-host`, `push-hosts` | receiver rollback proven Dec 3; enrollment via `add-host.sh` | LIFE-7 |
| stuff store, readers, publisher, replica, tunnels, VMs, shared edge | `stuff:deploy/native` (edge, units, `guest-store.openrc`, `rollout-reader.sh`, `activate-worker.mjs`, `handoff.mjs`, `parity.mjs`) | reader rollout, handoff/parity scripts | replica sync, store backup as owner runbook | LIFE-8 |
| hosts, guests, tailnet policy, setup Worker, provider resources | usr provisioner (`host/alpine/provision.py`), `tailscale/Makefile` + `apply`, `host/setup-deploy` (owner-run, credentialed) | `make -C tailscale apply`, `sh host/setup-deploy` | guest reconstruction, provider dry-run | LIFE-9 |
| openorange-rollout-watchdog (threadripper) | `openorange:deploy`, parked | none active | none | retiring, LIFE-9 |

Implicit authorities: production hosts/secret material live in application
Makefiles (`DEPLOY_HOST`, `NATIVE_HOST`, `STATS_DEPLOY_TOKEN_FILE`,
`TANSU_PUBLIC_ORIGIN`), deploy scripts (SSH target, `doas -n` elevation),
Cloudflare/tailnet credentials held for owner-run usr applies, and the
`fleet/upgrades.toml` dependency authority in stuff (not duplicated in iac).

No CI workflow invokes a production deploy path: CI across stats, discover,
usr, tansu, nanoshop and stuff runs build, test, lint and release packaging
only; `make deploy` targets are manual entry points.

## Primitive mapping

Native executable/release tree: tansu, agent-mail-hub, agentctl-node,
nanoshop, stats agents/receiver. Container/workerd: discover three modes,
agentctl-workerd, stats-edge containers, edge DNS/identity/tunnel containers.
Managed configuration/unit/ingress: edge Caddyfile/Corefile plus eight
OpenRC units, tansu OpenRC units and `conf.d`, stats/observer units.
Host/VM/provider: six hosts, stuff-primary and stats-recovery-vm guests,
tailnet policy, setup Worker, Cloudflare routes/tunnels/buckets.

## Baseline (2026-12-12)

- iac runtime: `tools/iac` (since replaced by `lib/` on XSH) 13,628 lines including adapters (discover 697,
  stuff 702, stats 231, usr 112, edge 55); `ownership.py` 1,407,
  the recovery drill 2,463 (since removed), `close.py` 935, the cutover tool 984 (since removed).
- App deploy/runtime lifecycle code: tansu deploy+Makefile 1,625; stats
  deploy tree 4,741 shell/mjs/mts lines excluding node_modules and tests;
  stuff native deploy scripts 794; discover `deploy.sh` 37 plus
  `activate.mjs` 135; usr policy/setup surface 82; nanoshop deploy 100.
- Ordinary deploy entry points: 8 gated by the iac preflight, 2 direct
  (`make stats-deploy` native path, `sh deploy/workerd/deploy.sh lisa wine`).
- `make check`: 418 tests pass, 7 skipped, in 96.046s; validate reports
  6 hosts, 6 scopes, 43 resources, 8 artifacts, 6 ownership records.

## Gaps

1. `make check` ran 96s against the 60s Charter budget. Over-budget
   acceptance tooling is a defect in its own commit or parks the slice with
   the timing; the cause (sibling network fetch vs suite growth from 412 to
   418 tests) is unconfirmed. Blocks nothing except its own budget claim.
2. `status --check` reports 4 live containers with no ledger entry, all
   classified non-managed: `fearless_einstein` (threadripper, another agent's
   asterinas dev container, worktree-mounted, started 2026-12-12),
   `nb-crypto-x86` and `nb-crypto-x86-bare` (threadripper, another agent's
   alpine build containers, node-build-mounted, started 2026-12-12), and
   `discover-iac-preview-workerd` (lisa, disposable preview residue on
   127.0.0.1:18466, started 2026-12-05, owned by the exercised disposable
   operation). No exclusion was added: the dev containers are transient and
   a name-based exemption would outlive them. Re-check read-only; if any
   persists or serves production traffic it moves to the matching lane.
3. `inventory/hosts.toml` provisioner revisions still pin usr `2137ac89`
   while usr `main` is at `191d9894`. Recorded, not changed: the pin update
   belongs to the LIFE-9 provisioner lane with verification.
4. STUF-147 and the private-Discover hosted-gate credential stay outside
   this campaign's authority; the lanes proceed on independent evidence.
