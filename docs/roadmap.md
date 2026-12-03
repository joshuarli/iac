# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

- **Stats production:** December 3 ingress and receiver deployment moved to Threadripper. IaC recorded deployment, rollback and redeployment. Lisa's Stats ingress and forwarding units retired. See [deployment ownership](ownership.md#transition-state).
- **State:** active. Campaign **OWN** is closed at OWN-9; the IAC adoption campaign is accepted, and the migration stays open until one production deployment through `iac` is exercised per scope.
- **Integration:** `master` holds IAC-15 (`3f9ad16`), OWN-4 (`9eebb70`), OWN-3 (`d2d98d6`), OWN-1 (`f51c1a8`), OWN-5 (`ddb6fe2`), OWN-2 (`64f28a5`), OWN-6 (`ca125f0`), the deployment CLI (`2d9da44`, `766a211`), OWN-7 (`336e908`), OWN-8 (`20eac0e`) and OWN-9 (the close documentation reviewed at `cf75c40`); `make check` is green at 412 tests with `check-prereqs: Python 3.15.1, jaq 3.2.0`.
- **Last accepted:** every OWN slice through OWN-9. OWN-2 removes the `passed (IAC-12)` constant and binds production cutovers to versioned drill evidence. OWN-3 binds plans to inventory, render, artifacts, implementation and observed facts. OWN-4 adds `/home` coverage, WAL reads and read-only Discover acceptance. OWN-5 adds the Python/jaq floors and the local clean-checkout gate; its hosted gate is red at the private `discover` sibling checkout, not at `make check`, so hosted evidence stays open. OWN-6 adds `iac deploy`/`--check` and installed-byte/health receipts on the disposable Discover target. OWN-7 adds `--recovery`: bootstrap, logical export/restore, an invalid candidate rejected by the real activator after a real container cycle, restart and gate persistence. OWN-8 makes inventoried, parity, delegation and exercised states explicit, audits the eight gated and two legacy entry points, and exports the canonical `usr` projection. OWN-9 binds the close review to the implementation digest and records the hosted, production, STUF-147 and local-branch blockers in `docs/report.md`.
- **Next slice:** production deployment through `iac` for one scope at a time; then remove that scope's legacy writers. STUF-147 resumes at its window ending `2026-12-01T21:12:43Z`.
- **Resume:** "resume the roadmap"; then run `git status --short`, read `docs/report.md`, and continue with the next production deployment the owner authorizes.
- **Sibling state:** the four delegation branches are merged and pushed to their default branches: stats `master` `62065ad0c3c4`, stuff `main` `73511f5d5e3`, discover `main` `7ed4cb2b9d35`, usr `main` `083fd14a29f5`. The branches carry the delegation preflight and `docs/delegation.md`; stuff also carries the `fleet/catalog.toml` iac entry. They are a host/scope preflight, not yet artifact selection. A local, unpushed `discover-preview` branch at `3b90d9219924` carries the disposable `iac-preview` activator mode, the release preparation target, the synthetic bootstrap token file and `make iac-preview-recovery`. The `stuf-147` branch remains local and unpushed at `7a8739a6039`; nanoshop `334ea66` is live on lisa. No production deployment authority has been exercised through iac; the only deployment and recovery proof is the disposable Discover target.
- **Production:** all adopted services are unchanged.

## Charter

Every campaign's executor runs by these rules; a campaign's Decisions state only its departures.

- Decide and continue. Record a decision only when a later slice depends on it.
- The owner's grant in the campaign's authority is the boundary. A plan does not supply missing permission; park an item that needs authority outside the grant.
- Hard stops, each parking the item: a non-empty change set against a production resource; an irreversible or outside-the-repo action the grant does not cover; a secret value leaving its host; a loop that cannot check anything.
- Fix an egregious defect met on the way in its own commit with a regression test: a panic, a wrong digest accepted, a secret in output, or a check that passes while its subject is wrong. Record every other defect and leave it.
- Parity before optimization. No artifact upgrade, storage move, credential rotation, or behavior change is part of adoption.
- Parallel lanes only for the disjoint ownership sets named in **Sequence**; serial otherwise, each in a worktree at `.work/wt/<lane>`, never `/tmp`.
- An item ends on its acceptance command. The full `make check` runs at IAC-1, after each accepted scope, and at close; live checks stay per scope. Red work never lands on the integration branch.
- An acceptance command over its Baseline budget is a defect: `make check` over 60 seconds or twice its IAC-1 reading, a scope acceptance over 5 minutes, or a drill over 15 minutes is fixed in its own commit or the slice is parked with the timing.
- After each accepted slice, run the parent steering checkpoint and rewrite **Status** once. Git history is the log.
- Pushing is forbidden unless the campaign's Decisions grant a named remote and branch; this campaign grants `joshuarli/iac` `master` only.
- Every commit is a Conventional Commit; the workstream is the scope and the item ID is in the body. Code comments never cite the roadmap.
- No formatters. Run the narrowest check that proves the change.
- Preserve other agents' dirty trees, processes, and checkouts.

## Sequence

Items IAC-6 through IAC-11 own disjoint files and may run in parallel after IAC-5. IAC-12 through IAC-14 are serial per scope, and the cutover order is edge, stats, stuff, discover; usr has no production apply. The sibling entries name a local branch, never a pushed one.

| ID | Campaign | Owned files | Prerequisites | Acceptance |
| --- | --- | --- | --- | --- |
| IAC-1 | IAC | `AGENTS.md`, `README.md`, `TODO.md`, `Makefile`, `.gitignore`, `bin/iac`, `tools/iac/`, `inventory/hosts.toml`, `inventory/scopes.toml`, `tests/` | None | `make check` exits 0; each malformed fixture is rejected with a located diagnostic; `iac inventory` lists the six host records and every scope |
| IAC-2 | IAC | `tools/iac/{observe,transport}.py`, `tests/test_observe.py`, `tests/fixtures/obs/` | IAC-1 | `make accept-observe` snapshots lisa, threadripper, stuff-primary and stats-recovery-vm read-only and validates each snapshot; no write outside `.work/` |
| IAC-3 | IAC | `inventory/` service and shared entries, `tools/iac/status.py`, `tests/test_status.py` | IAC-2 | `make accept-ledger` creates the minimal entry for every live resource with one writer and one state, lists each legacy writer with its removal item, and later scope items enrich those entries |
| IAC-4 | IAC | `inventory/artifacts/`, `tools/iac/artifacts.py`, `tests/test_artifacts.py` | IAC-1 | `make accept-artifacts` verifies the observed stats, stuff and discover identities, rejects a wrong digest and a selected artifact with no digest, and keeps an unknown revision `unverified` |
| IAC-5 | IAC | `tools/iac/{plan,apply,lock}.py`, `tests/test_plan.py`, `tests/test_lock.py` | IAC-1, IAC-4 | `make accept-engine` proves scope isolation, stale-plan rejection, single-scope locking and an empty change set for a no-op plan |
| IAC-6 | IAC | `inventory/services/edge.toml`, `units/edge/`, `render/edge/`, `tools/iac/adapters/edge.py`, `tests/test_edge.py` | IAC-5 | `make accept-scope SCOPE=edge` renders byte-identical Caddyfile, Corefile and four OpenRC units, with a negative fixture per file |
| IAC-7 | IAC | `inventory/services/stats.toml`, `units/stats/`, `render/stats/` (including observer targets), `tools/iac/adapters/stats.py`, `tests/test_stats.py`; `stats:iac/delegate-stats` (`deploy/activate-agent.sh`, `deploy/native/activate.sh`) | IAC-4, IAC-5 | `make accept-scope SCOPE=stats` is an empty plan on every host in the stats manifest (lisa, threadripper, stuff-primary, stats-recovery-vm); the guest release, agent digest, unit bytes, observer targets and receipt are unchanged |
| IAC-8 | IAC | `inventory/services/stuff.toml`, `inventory/shared/cloudflare.toml`, `units/stuff/`, `render/stuff/`, `tools/iac/adapters/stuff.py`, `tests/test_stuff.py`; `stuff:iac/delegate-stuff` (`deploy/native/deploy-worker.sh`) | IAC-4, IAC-5 | `make accept-scope SCOPE=stuff` is an empty plan for the store, replica, tunnels and three native instances; reader health is `ok`, publisher authority is `native`, the artifact digest is unchanged, and the Worker routes, tunnel and bucket identities match |
| IAC-9 | IAC | `inventory/services/discover.toml`, `render/discover/`, `tools/iac/adapters/discover.py`, `tests/test_discover.py`; `discover:iac/delegate-discover` (`deploy/workerd/deploy.sh`) | IAC-4, IAC-5 | `make accept-scope SCOPE=discover` matches the three live releases and the name/DO/R2/assets/SPACE_NAME contract; the recorded snapshot schedule is unchanged; a replacement-host drill starts from recorded inputs |
| IAC-10 | IAC | `inventory/services/usr.toml`, `inventory/shared/tailscale.toml`, `render/tailscale/`, `tools/iac/adapters/usr.py`, `tests/test_usr.py`; `usr:iac/delegate-usr` (`tailscale/policy.json`, `host/workers/setup/worker.config.json`) | IAC-3 | `make accept-scope SCOPE=usr` renders the committed policy and setup config byte-identically and exports the same host map that `usr` consumes |
| IAC-11 | IAC | `inventory/services/{nanoshop,agentctl,tansu,agent-mail-hub}.toml`, `tests/test_coverage.py` | IAC-2, IAC-3 | `make accept-inventory` covers every live unit and container with owner, writer, state and evidence, records agentctl's deployed protocol as observed, and fails when a fixture entry is removed |
| IAC-12 | IAC | `tools/iac/recover.py`, `tests/drills/`, `docs/recovery.md` | IAC-7, IAC-8, IAC-9 | `make accept-drill` reconstructs discover and a scratch Stuff store in disposable targets, never production, without a production credential; it exercises the rollback path for every adopted scope and fails if a recovery path calls the service it restores |
| IAC-13 | IAC | `stats:deploy/deploy-host.sh`, `stuff:Makefile`, `discover:Makefile`, `usr:tailscale/Makefile`, `usr:host/setup-deploy`, `docs/cutover.md` | IAC-7 through IAC-10 | `make accept-delegation` proves each former command resolves `iac` by `IAC_ROOT` or `PATH`, checks the schema, fails closed without a sibling-checkout fallback, and leaves the application's build, test and packaging working without iac |
| IAC-14 | IAC | `docs/cutover.md`, live receipts under `~/.local/state/iac/` | IAC-12, IAC-13 | `make accept-cutover SCOPE=<scope>` applies an empty change set from the pushed iac revision, leaves every process matched by committed unit facts and every service start time unchanged, and writes a no-change receipt; the legacy writer stays recorded until the owner merges its branch |
| IAC-15 | IAC | `docs/`, `docs/report.md`, `README.md`, `AGENTS.md`, `Makefile`, `tools/iac/close.py`, `tests/test_close.py`, `inventory/services/`, `docs/recovery.md`, sibling documentation on the delegation branches, `fleet/catalog.toml` on a stuff branch, `.github/workflows/check.yml` | IAC-14 | `make accept-close` shows no unrecorded second writer, a clean duplicate-path audit, sibling docs that mark historical instructions, the final report, and no `ultrareview` skill P1 or P2 |

## Campaign: Infrastructure adoption

### Goal and state

Make `joshuarli/iac` the authoritative source for deployed infrastructure: host and VM inventory, service placement and environment values, shared ingress, DNS, tunnels and tailnet policy, selected artifacts, deployment and recovery orchestration, and backup schedules. Application repositories keep their software, build, schemas, runtime contract and atomic activation code. Adopt the Stats, Stuff, Discover and usr deployment surfaces without changing production behavior, and inventory every other live workload with an evidence status.

The operator surface is `iac inventory`, `status`, `validate`, `observe`, `observe --check`, `plan`, `apply`, `artifacts --verify`, `recover` and `hosts`, each with human output and stable JSON. A skill may explain or invoke these commands; no operational behavior may depend on a harness or an agent session.

State: complete. IAC-1 through IAC-15 are accepted: the repository has the validated inventory, read-only host snapshots, the resource ledger, selected artifact digests, the plan and apply engine, the edge, stats, stuff, discover and tailnet renderers, inventory-scope coverage, the local recovery drill, delegation proofs for the four sibling entry points, scoped production cutover receipts for edge, stats, stuff and discover, the static close audit, the final report, CLI and tests. The owner still merges the four local delegation branches and runs one deployment per scope; STUF-147 remains the live cutover outside this campaign.

### Decisions

#### Owner-decided (2026-11-30)

1. **Production reach: scoped cutover.** Production `apply` is authorized per scope only when that scope's plan is empty and its rollback drill (IAC-12) passed. A non-empty change set parks the scope; it is a discrepancy to record and fix in the renderer, not to apply. No artifact upgrade, storage change, credential rotation, unit change, ingress reload or service restart is part of adoption. The first real deployment through iac is a normal operation after cutover, not an adoption step.
2. **Push authority: iac only.** Accepted commits go to `joshuarli/iac` `origin/master`. Changes in stats, stuff, discover and usr stay on local `iac/delegate-<scope>` branches for the owner to review and merge. No push, pull request, merge or default-branch change in a sibling repository.
3. **Secret inspection: names only.** Read-only observation may run `doas -n` and extract variable names from root-only env files. Values never leave their host and never appear in a snapshot, receipt, log, fixture or commit. A canary test proves redaction.
4. **Recovery proof: local scratch.** Stateless reconstruction runs in a local container or VM. The stateful drill uses a scratch Stuff store copy and synthetic objects. Live R2/store backup and restore need production credentials and stay an owner runbook.

#### Prescribed

5. **Stack and schema.** Python 3.12 or newer standard library, pinned at the fleet's 3.15 for production; TOML through `tomllib`, tests through `unittest`. `jaq` 3.0 or newer is the one external test tool, pinned at 3.2.0. No third-party runtime dependency beyond that. The `make` targets are thin POSIX `sh`; `make check-prereqs` rejects a missing or older interpreter or `jaq` with one diagnostic. Inventory and observation documents carry `schema = 1`; a reader rejects an unknown version. The floor follows the code, the 3.15 pin follows fleet-owned CPython, and a measured need or a second platform reopens it.
6. **No xinfra dependency in v1.** xinfra is vendored in `laputa-systems/laputa` and has no released pin. Adoption invokes each application's existing activation program. Host provisioning enters scope only with a pinned xinfra release.
7. **iac never reimplements activation.** Each application keeps its atomic install, swap, drain, rollback and reverse-handoff code. iac selects the artifact and environment values, invokes the application's command with an explicit identity, verifies the result, and records the receipt. This preserves the activation code rather than replacing it. A convenience build may run only against an explicitly selected revision and must record the artifact; `apply` never fetches source or rebuilds from a checkout.
8. **Desired, observed and applied are separate.** Desired state is committed under `inventory/`. Observation snapshots live under `.work/obs/`. Receipts live under `~/.local/state/iac/` and record the iac revision, scope, selected artifact, configuration identity, affected resources, expected and observed state, verification result, and the `no-change` outcome. Neither observations nor receipts are committed. Operational state, its locks and its recovery are documented in `docs/recovery.md`. `iac validate`, the unit tests and a plan against a captured observation run from the iac checkout alone; no sibling checkout is required.
9. **One host authority.** `inventory/hosts.toml` is canonical. `iac hosts --json` is the consumer interface and reads local files, so diagnostics need no network. The tailnet policy is rendered from iac, `usr` consumes the rendered policy, and `stats/deploy/hosts.json` becomes a projection. No third host list is created. Each host record carries its kind, management state, transport, init, elevation, tailnet address, usr provisioner profile and the pinned usr revision; the provisioner implementation stays in usr with its committed-history ownership mechanism, and iac does not move a file the provisioner manages.
10. **Zero-diff acceptance.** Files and units must match byte-for-byte. Artifacts must match by digest, and by source revision when one is recorded. Discover matches its identity contract: worker name, Durable Object class and namespace key, R2 bucket, assets, `SPACE_NAME`, mounts, user and ports. A no-op apply leaves every process matched by committed unit facts and every service start time unchanged. An unknown observation is not a no-op; it blocks the empty-plan claim until it is resolved or recorded as a scope exception.
11. **Unknown live facts stay unknown.** An observed artifact may carry `source_revision = null` and `provenance = observed`. A revision is never inferred from HEAD, a tag or a version string. Stats' live agent revision is currently unknown; Discover's live releases predate HEAD.
12. **Scope isolation and plan identity.** Each resource belongs to exactly one scope in `inventory/scopes.toml`. A plan records the iac revision, selected artifact, scope, and the expected observed identities and digests; it is rejected when the live observation changed. Production mutation concurrency is one, and the lock is per scope.
13. **Legacy writers are explicit.** Until the owner merges a delegation branch, the old path is recorded as `legacy_writer` with the item that removes it. `iac validate --strict` fails on an active resource with no owner or with two unqualified writers.
14. **No ingress reload and no store write.** Adoption never reloads Caddy and never writes the Stuff store. The edge is already installed and byte-identical; a route change is a separate deployment. Cloudflare identities are preserved as they are: the failover Worker stays attached by routes, not custom domains, and mutation paths stay out of read failover.
15. **Pre-existing red is recorded, not fixed.** A defect that blocks a slice is fixed in its own commit with a regression test. Everything else is a baseline entry.
16. **Upgrade and rollout ordering has one owner.** `fleet/upgrades.toml` and `repomod upgrades` remain the authority for dependency and rollout order. iac refers to their stable repository, component, service and artifact identities and does not copy versions, digests or edges. A rollout relationship that exists only in iac is recorded in `upgrades.toml` through the stuff branch; iac never keeps a second editable graph.
17. **Application invariants survive adoption.** Stats keeps receiver-before-producer compatibility, SQLite durability, storage configuration, host enrollment and token rotation through `deploy/add-host.sh`; iac owns the host record and selection. Stuff keeps the single publisher, WAL, leases, fencing, authority record, replica ordering, storage identities and the rule that retained Engine depots are not rollback writers. Discover keeps one writable container per mode and never runs two writers against one state. Application rollback and state rollback stay separate; no stale writer is restarted and no old database is restored automatically. agentctl's deployed protocol is recorded, not changed; personal tool sync in usr never determines a production pin.
18. **The CLI is the only operational interface.** Skills and docs may explain and invoke `iac`; they may not hold operational logic or state. No behavior depends on Pi, Claude Code, Codex, OpenCode, another harness, or an agent session.
19. **The service record is complete.** Each record carries source repository and application identity; environment and placement; artifact digest and source revision; runtime and tool pins; entrypoint and configuration inputs; listeners, hostnames and authentication boundary; persistent storage and namespace identities; secret references; readiness and functional probes; backup and restore requirements; rollout and writer constraints; state and evidence status. A missing required field fails validation; an unknown value is recorded as unknown, not defaulted.

#### Delegated

- CLI spelling and JSON field names, until a consumer depends on them.
- Grouping of inventory files per scope and the internal renderer layout, as long as rendered bytes match.
- Verbatim file copies versus parameterized templates per unit.
- Local drill mechanism: a ctrs container or a QEMU Alpine VM under `.work/`.
- Lane order inside a workstream. Three attempts per slice, then park with the cause and retry condition.

### Baseline

Recorded 2026-11-30; the executor rechecks each value in IAC-1 and records the new reading in **Status**.

| Fact | Value |
| --- | --- |
| Repository heads | iac `8f859ba` (init), IAC-1 `548548e`, IAC-2 `f3202b0`, IAC-3 `a5f1244`, IAC-4 `2f6ccb3`, IAC-5 `74f2f22`, IAC-6 `cd66345`, IAC-7 `0f2f7b4`, IAC-8 `ddd2a6d`, IAC-9 `5929ede`, IAC-10 `6dd081f`, IAC-11 `af3103b`, IAC-12 `ff54a20`, IAC-13 `9c43b2b`, IAC-14 `6994c2e`, IAC-15 `3f9ad16`; stats `9b7256fdabf9` with `iac/delegate-stats` `62065ad0c3c4`; stuff `origin/main` `c4920fbd0223`, local `stuf-147` `7a8739a6039` and `iac/delegate-stuff` `78df635ec1df`; discover `354b4e57ea25` with `iac/delegate-discover` `7ed4cb2b9d35`; usr `origin/main` `56c84e6bbc2b` with `iac/delegate-usr` `083fd14a29f5`; nanoshop local `stuf-147-ingress` `334ea66`, deployed live on lisa |
| Working trees | stats clean; stuff clean on local `stuf-147` (ahead nine commits, not pushed, includes another session's roadmap commit); discover untracked `handoff.md` (owner work, preserve); usr clean; nanoshop clean on local `stuf-147-ingress` (ahead one, not pushed); delegation branches clean in their sibling worktrees |
| Live access | `ssh josh@lisa`, `ssh josh@threadripper`; `ssh -F ~/.config/stuff/primary/ssh_config stuff-primary`; stats guest through `stats/deploy/native/guest-ssh.sh` |
| Lisa services | `stuff-caddy`, `stuff-dns`, `stuff-identity`, `stuff-tunnel`, `stuff-store`, `stuff-reader-tunnel`, `stuff-store-tunnel`, `stuff-replica-sync`, `stats-direct-proxy`, `stats-live-tunnel`, `tansu`, `tansu-http-redirect`, `agent-mail-hub`; containers `nanoshop-native`, `agentctl-workerd`, `discover-production-workerd`, `discover-preview-workerd`, `discover-wine-workerd` |
| Threadripper services | `stats`, `stats-observer`, `openorange-rollout-watchdog`, `stats-recovery-vm`, `stats-recovery-vm-watchdog`, `stuff-primary-vm`, `stuff-primary-vm-watchdog`, `agentctl-node` |
| Edge parity | `/etc/stuff-native/edge/{Caddyfile,Corefile}` match Stuff at `0e85c0237137`; the installed `stuff-{caddy,dns,identity,tunnel}` units match `ff0be942801a`, while Stuff HEAD changed only their first-line comments in `266fb0c81e8`. IAC-6 must render the installed bytes and record the comment drift; no unit is updated to HEAD during adoption. |
| Stuff identity | release `native-db5c4ad01313`, source `bb011147f1a99281dedbddc2c0217ef6482f1c50`, artifact `db5c4ad013138adb4bb666884f63c68a3f6eac518b66bb21a7a331b29552f8b6`; authority `native`, generation 2, changed 2026-11-26T05:14:02Z |
| Discover releases | production `784137fa5640`, preview `2d5966d44f45`, wine `5cdec3e4639a`; Wine predates `activate.mjs`, so its first deployment through that script is unverified |
| Stats agent | `/usr/local/bin/stats` sha256 `6f485d4b0bc3140b00735a470a8b597b7b10b565bc356c077d1cfaab2b76a7e3`; source revision unknown |
| Host lists | `usr/tailscale/policy.json` names `work`, `lisa`, `threadripper`, `m1-max`; `stats/deploy/hosts.json` names `threadripper`, `lisa`, `stats-recovery-vm`, `stuff-primary`. Neither is complete. |
| Artifacts | 2026-11-30: four Stats binaries (lisa/threadripper `6f48…`, stuff-primary/guest `b866…`, source revision unknown), the active Stuff release `native-db5c4ad01313` (`db5c…`, source `bb011147…`, verified), and the three Discover release trees (production `485b…`, preview `a505…`, wine `8cb2…`, source unknown). Unknown revisions stay `unverified`. |
| Observation | 2026-11-30: lisa 44 services, 133 files, 9 secret files, 11 containers; threadripper 35/126/2/1; stuff-primary 34/118/5/1; stats-recovery-vm 30/92/1/0. Threadripper containers include transient source-mounted build containers, which the ledger ignores. Secret files record path, mode, owner, group and variable names only; snapshots are mode 0600 under `.work/obs/`. |
| STUF-147 cutover | 2026-11-30 19:57 UTC: guest `stuff-primary` store moved to `/var/lib/stuff-native` (ext4 label `stuff-data` on `/dev/vdb`), service/container `stuff-store`, network `stuff-native`/`stuff0` at `172.29.80.0/24`, cgroup `stuff.slice`, admin `/run/stuff-native/store-admin`. 247,536 data files, 86 version files, 2 IAM files and the publisher state hashes are unchanged; readers, publisher and replica sync report healthy. Source is local `stuf-147` `482b2999c1c`. At 20:36 UTC the installed reader/publisher unit was corrected from `after oo-store` to `after stuff-store`, and `/etc/conf.d/oo-ingress` moved to the rollback directory. At 20:51:38 UTC the canary published `stuf147-canary:canary` as generation `6ca93ff7dbb4aa6731e85f97` (manifest `sha256:82bf5f49…`); the replica sync copied 27 metadata objects and 2 blobs and moved the pointer to that generation (manual run 20:56:30–21:02:20; the scheduled run began 21:00:33). The publish took 26m36s and uploaded 29 objects/6.8 MB because the local state rebuild fsyncs all 89k objects; record it as a performance defect. The guest rebooted at 21:12:20 UTC and was back at 21:12:52; `stuff-store` started before the publisher and both readers, the store has the same 247,662 data files and identical IAM hashes, and reader and publisher `/healthz` are `ok` with authority `native`. The header and identity rename source is committed on local `stuf-147` (`48a4bfee2ff`, `642ad08d17f`, `674c2a60c79`, then docs-only `7a8739a6039`). The dual-accept app artifact `237163a97708` was built at `48a4bfee2ff`; the final artifact was rebuilt at `7a8739a6039` as `f4debb887dec853d50230df5fb5c8f5dff3cc71a311762077dd14aa4973ea9eb`, replacing the stale `9391d5e9cb36` built before the docs commit. Identity images `:2` and `:3` are the same new-only image; `:1` is old-only, so the edge Caddyfile and identity unit switch together. The shared Nanoshop route reads the same ingress header, so local `nanoshop` `stuf-147-ingress` `334ea66` adds dual acceptance, rejects a request that presents both names with different values, and is now deployed live on lisa (`shop-admin /admin` returns 200 through the current old header). Deployment remains held until the post-reboot window ends 2026-12-01T21:12:43Z; old-state removal and rollback-set deletion remain. |
| Known red | stats is `exempt-ci` and its roadmap records `7065c9e` as last accepted while HEAD is `9b7256fdabf9`; stuff CI was repaired on 2026-11-30 and its pushed tree is clean at `0e85c0237137`, while the local `stuf-147` migration branch is unpushed; discover's untracked handoff reports its gate on `73e7f607` timed out under host load and Wine is undeployed; usr USR-117 keeps `sync hosts` out of `make test`; STUF-147 canary, replica copy, guest reboot, the header/identity rename source and the Nanoshop dual-acceptance deployment are done; it still needs the 24-hour window ending 2026-12-01T21:12:43Z, the Stuff dual and final release deployments with the edge and identity switch, acceptance, and old-state removal |
| Host risk | Threadripper shows `jbd2_log_wait_commit` stalls on the shared NVMe; do not run heavy IO or drills there. The 2026-11-27 recovery-VM disk deletion and empty rebuild have no completed boot rehearsal. |
| Loop | `make check`: 11.4s (223 tests, 41 resources, 8 artifacts); `make accept-observe`: 2.0s (4 snapshots); `make accept-ledger`: 2.2s; `make accept-inventory`: 2.2s; `make accept-artifacts`: 4.3s; `make accept-engine`: 0.8s; `make accept-scope SCOPE=edge`: 1.9s; `make accept-scope SCOPE=stats`: 5.9s; `make accept-scope SCOPE=discover`: 4.3s; `make accept-scope SCOPE=stuff`: 15.0s; `make accept-scope SCOPE=usr`: 0.1s; `make accept-drill`: 13.8s warm, 76.2s cold; `make accept-delegation`: 2.4s; `make accept-cutover SCOPE=edge`: 2.0s; `SCOPE=stats`: 7.0s; `SCOPE=stuff`: 5.3s; `SCOPE=discover`: 2.0s; `SCOPE=usr`: 0.2s; `make accept-close`: 0.2s. Budgets: check under 60 seconds, observe, ledger, scope, cutover and close under 5 minutes, drill under 15 minutes. |

### Acceptance

| ID | Command | Pass | Fail |
| --- | --- | --- | --- |
| IAC-1 | `make check` | Unit tests and fixture validation pass; every invalid fixture is rejected where it is wrong | A malformed reference, scope or artifact is accepted; an accepted inventory is rejected |
| IAC-2 | `make accept-observe` | Four snapshots validate against the observation schema and contain no secret value | A snapshot is incomplete, carries a value, or a command writes outside `.work/` |
| IAC-3 | `make accept-ledger` | Every live unit and container has one owner, one writer, one state and evidence; later scope items enrich the same entries | An active resource is unowned, doubly written, or a legacy writer lacks its removal item |
| IAC-4 | `make accept-artifacts` | Stats, Stuff and Discover identities match the live digests; unknown provenance stays `unverified` | A digest is wrong, a revision is invented, or an unverified record is promoted |
| IAC-5 | `make accept-engine` | Scope isolation, stale-plan rejection, locking and empty no-op plans pass on fixtures | A plan crosses scopes, a stale plan applies, or two applies overlap |
| IAC-6 | `make accept-scope SCOPE=edge` | Six rendered files match lisa byte-for-byte; each negative fixture fails | A byte differs, a unit is missing, or the plan is non-empty |
| IAC-7 | `make accept-scope SCOPE=stats` | Empty plan on four hosts; agent digest, guest release, guest data directory, unit bytes, observer targets and fresh receipt unchanged; one representative authenticated operation from `deploy/deployed-smoke.sh` passes | A non-empty plan, a changed digest, a restart, a missing receipt, or a failed authenticated operation |
| IAC-8 | `make accept-scope SCOPE=stuff` | Empty plan; reader `/healthz` `ok`; publisher authority `native`; Worker routes, tunnel and bucket identities unchanged; each registry serves its `current` pointer and one full-body blob digest; a long download completes; artifact digest unchanged | A non-empty plan, a reader withdrawal, a store write, a byte mismatch, an identity change, a truncated download, or a Caddy reload |
| IAC-9 | `make accept-scope SCOPE=discover` | Three live releases match; identity contract holds; replacement-host drill serves a read | A name, DO/R2 identity, `SPACE_NAME`, mount or port differs; the drill needs an undocumented file |
| IAC-10 | `make accept-scope SCOPE=usr` | Rendered policy and setup config are byte-identical; exported hosts match `usr` | A host disappears, a policy byte differs, or an installer path moves |
| IAC-11 | `make accept-inventory` | Every remaining live workload has owner, writer, state and evidence; agentctl's deployed protocol is recorded | A live workload is missing or marked active without evidence |
| IAC-12 | `make accept-drill` | Discover and a scratch store reconstruct from documented inputs; every adopted scope's rollback runs; no self-dependent recovery; application and state rollback are separate | A live credential, an undocumented file, or the restored service is required |
| IAC-13 | `make accept-delegation` | Each former command fails closed without iac and delegates with the expected schema; the app still builds, tests and packages without iac | A sibling checkout or network fallback is used; a command silently succeeds without iac; packaging needs iac |
| IAC-14 | `make accept-cutover SCOPE=<scope>` | For edge, stats, stuff and discover: empty change set, unchanged processes matched by committed unit facts and start times, no-change receipt from a pushed revision, legacy writer recorded. usr has no production apply. | Any change, restart, reload, missing receipt, or an unrecorded legacy writer |
| IAC-15 | `make accept-close` | No unrecorded second writer, clean duplicate-path audit, historical instructions marked, final report names the ownership boundary, repositories and resources migrated, operator commands with examples, verification and recovery evidence, remaining blockers and changed procedures; the `ultrareview` skill has no P1 or P2 | A legacy path is unrecorded, a stale instruction claims current operations, the report misses a required section, or a P1/P2 is open |

Parity is checked in this order, per scope:

| Scope | Reference behavior | Read-only probe | Must not change |
| --- | --- | --- | --- |
| Edge | All routed hostnames reach their current upstreams; tailnet DNS answers; identity fails closed | `curl` each host through lisa; `dig` the tailnet names; read `stuff-identity` health | Caddyfile, Corefile, unit bytes, container image tags, no reload |
| Stats | Agent receipt advances; direct proxy answers; recovery VM is healthy; observer targets resolve | `curl /api/v1/hosts`; guest `/health`; observer status | Agent digest, unit bytes, guest release, SQLite layout, receipt path |
| Stuff | Readers answer `ok`; publisher authority is `native`; each registry serves its `current` pointer and a known blob digest; store paths exist | `/healthz` on `stuff` and `stuff-publish`; `/identity`; `current` and one blob per registry | Artifact digest, unit bytes, conf.d values, store paths, authority generation, no withdrawal or reload |
| Discover | Three modes serve their releases; DO/R2/assets/`SPACE_NAME` identities match; a read succeeds | `/healthz` and `/identity`; one read per mode; `docker inspect` mounts | Release selection, identity contract, mounts, user, ports, `/state` |
| usr | Tailnet policy and setup route are the committed bytes; `sync hosts` lists the same hosts | Render diff; `iac hosts --json`; `sh sync hosts plan` on a scratch home | Policy bytes, setup config, installer paths |

### Needs environment

- **Tailscale policy apply.** The owner runs `make -C tailscale apply` from `~/usr` with `TS_API_KEY` from vault after the rendered policy branch is merged.
- **Setup Worker deploy.** The owner runs `sh host/setup-deploy` from `~/usr` with the `cf` login after the iac-rendered config is merged.
- **Live stateful restore.** A real R2/store restore uses production credentials and stays an owner runbook; the campaign proves the local scratch path only.
- **Recovery-VM boot rehearsal.** The owner reboots or provisions a disposable VM with the recovery disk; the campaign must not reboot production.
- **Sibling merges.** The four delegation branches are merged and pushed under the owner's authorization; their heads are in **Status**. One deployment through iac per scope remains.
- **First real deployment.** After cutover, the owner runs one artifact-changing deployment through iac per scope; that is normal operations, not adoption.

### Execution boundary and non-goals

Authorized effects:

- Read-only SSH and HTTPS observation of lisa, threadripper, `stuff-primary`, `stats-recovery-vm` and tailnet endpoints.
- `doas -n` reads, including names-only extraction from root-only env files.
- Local commits in iac and pushes to `joshuarli/iac` `origin/master`.
- The owner-authorized merge of the four `iac/delegate-<scope>` branches to their default branches; no further sibling pushes without new consent.
- Scoped production `iac apply` only for an empty plan whose rollback drill passed; no change, restart or reload.
- Local containers or VMs under `.work/`.

Forbidden effects:

- Artifact, runtime, storage, schema or credential changes; Caddy reloads; store writes; publication-authority handoffs.
- Further sibling pushes, merges or pull requests without explicit owner consent for that post.
- Reading secret values or putting them in output, snapshots, receipts, fixtures or commits.
- Touching other agents' dirty trees, processes or checkouts, including the stuff working tree, discover's `handoff.md`, and the host load described in discover's handoff.
- Heavy IO on threadripper.
- Deleting a sibling's old config before the owner merges the delegation branch and confirms one deployment through iac.

Contract changes to surface:

- `iac` becomes authoritative for hosts, placement, environment values, units, shared edge, release selection and rollout/recovery orchestration.
- stats keeps build, telemetry, SQLite durability, app semantics and receipts; `deploy/hosts.json` and the selection half of `deploy-host.sh` and `deploy/native/deploy.sh` become projections or delegates.
- stuff keeps registries, publisher, publication semantics, store implementation, reader control and the drain/rollout primitives; iac owns the shared edge, store/reader units, environment values and the selection that drives them.
- discover keeps the worker build, DO/R2/assets contract, `/healthz`, backup/fence/restore and the local runtime; environment values, activation inputs and placement move.
- usr keeps `sync`, installers, the Alpine provisioner and the setup payload; the deployed tailnet policy and setup-worker placement move.
- `fleet/catalog.toml` gains iac; iac gains one hosted workflow that runs `make check`.

Non-goals:

- Migrating nanoshop, agentctl, tansu or agent-mail-hub deployment configuration; they are inventory-only.
- Moving the Alpine provisioner, registry implementation, publisher semantics or application builds.
- Retiring OpenOrange-era units, images or archives.
- Performance work, a new configuration language, or a second host inventory.

### Reference

- Hosts and transports: `stats/deploy/hosts.json`, `stats/deploy/deploy-host.sh:43`, `stats/deploy/deploy-host.sh:132`, `stats/deploy/native/guest-ssh.sh`.
- Shared edge: `laputa-systems/stuff/deploy/native/edge/README.md`, `Caddyfile`, `Corefile`, `caddy.openrc`, `dns.openrc`, `identity.openrc`, `tunnel.openrc`, `build-images.sh`.
- Stuff store and readers: `laputa-systems/stuff/docs/native-host.md:12`, `:63`, `:90`, `:110`, `:136`, `:152`; `deploy/native/*.openrc`; `deploy/native/rollout-reader.sh:10`; `crates/stuff-worker/cloudflare.config.ts:4`.
- Stats: `stats/deploy/native/deploy.sh:35`, `:47`, `:64`; `stats/deploy/native/*.openrc`; `stats/deploy/observer/`; `stats/agent/contrib/openrc/stats`; `stats/docs/operations.md` (storage, recovery, roster).
- Discover: `discover/deploy/workerd/deploy.sh:12`; `activate.mjs:8`, `:54`, `:86`, `:101`; `generate.mts:10`, `:28`; `serve-config.mjs`; `discover/apps/artists/cloudflare/cloudflare.config.ts`.
- usr: `usr/tailscale/policy.json:2`; `usr/tailscale/Makefile`; `usr/tools/sync/fleet.py:28`, `:69`; `usr/host/setup-deploy:12`; `usr/host/workers/setup/worker.config.json`; `usr/host/alpine/provision.py:201`.
- Upgrade planning, not duplicated: `laputa-systems/stuff/fleet/upgrades.toml`, `laputa-systems/stuff/docs/upgrades.md:3`, `laputa-systems/stuff/repomod/upgrades/manifest.py:139`.

## Campaign: Deployment ownership

### Goal and state

Make the stated ownership executable. The adoption campaign proved inventory, byte parity, no-op cutovers and application-owned activation. It did not prove that `iac` selects what the ordinary application command installs: the merged wrappers only confirm that the scope and host exist, then the application still builds, selects and stages its own artifact. Several acceptance gates can also pass on synthetic or stale evidence. This campaign corrects those gates, then demonstrates one complete artifact-changing deployment and recovery through `iac` before the other scopes transfer.

State: active. IAC-1 through IAC-15 are accepted. The four delegation branches are merged. No deployment authority has been exercised.

### Decisions

1. **Integrity failure is a failure.** A corrupted artifact, a digest mismatch or an unreadable required input can never become a successful synthetic reconstruction. Input states stay distinct: real artifact verified, synthetic fixture exercised, missing input, invalid artifact, operation not exercised. Only the first satisfies a real reconstruction gate. Expected and observed digests are separate fields.
2. **A historical acceptance is not executable evidence.** The `DRILL = "passed (IAC-12)"` constant and `ADOPTED` scope membership may label the IAC-14 cutover as historical. An executable recovery prerequisite must bind the artifact, configuration, scope, implementation revision, exercise mode, results and coverage omissions; a mismatch or missing evidence fails.
3. **Plans bind the facts that matter.** A plan identity covers relevant desired inventory, rendered configuration, selected artifact digests, implementation identity, observed runtime/configuration facts and an explicit freshness bound. `stale` evaluates the selected revision and current inputs, not the old plan's own revision. Offline snapshot evaluation and live verification are named separately. `iac apply` stays unable to mutate production until these guarantees hold.
4. **Coverage and reads are explicit.** A `/home` mount never by itself makes a container disposable build infrastructure. Exclusions are label-driven and printed. Live SQLite schedule reads include committed WAL or fail unknown; they never use `immutable=1` to skip committed state.
5. **Effects match command names.** Ordinary observe, check and accept are read-only. A drill that creates a container or writes on a host has its own command and an explicit target; it is not an invisible part of acceptance.
6. **One complete path before reuse.** Choose Discover preview or an equivalent disposable instance. `iac` resolves the immutable artifact, environment configuration, target and expected current state, invokes the application's existing activator with those inputs, verifies the installed artifact/configuration and behavior, and records provenance. The application keeps build, packaging, schema, protocol semantics and atomic activation/drain/rollback.
7. **Recovery is proven on the real application.** Synthetic fixtures stay fast tests, not recovery proof. The selected path starts the exact artifact with synthetic credentials, creates state through the application, captures a supported backup/export, attempts an invalid candidate through the real activator, verifies the real rollback, and proves authenticated reads, writes and restart persistence while the restored service is unavailable.
8. **States are explicit.** Inventory, parity, delegation and exercised ownership are separate states. A no-op or process-continuity receipt advances only the facts it proves. A legacy writer is removed only after a deployment through `iac` on that scope.
9. **Verification is reproducible.** A clean checkout declares or bootstraps the Python and `jaq` prerequisites, runs the cross-repository contract against known integration revisions, and does not silently skip required checks because a local sibling worktree is absent. A hosted check workflow runs the same gate.

### Sequence

| ID | Slice | Owned files | Prerequisites | Acceptance |
| --- | --- | --- | --- | --- |
| OWN-1 | Recovery integrity | `tools/iac/recover.py`, `tests/drills/`, `docs/recovery.md` | IAC-15 | `make accept-drill` fails a complete-looking Discover tree with wrong bytes; result fields separate expected/observed digests and the five input states; synthetic success cannot satisfy the real gate |
| OWN-2 | Drill evidence binding | `tools/iac/cutover.py`, `tools/iac/recover.py`, tests, `docs/cutover.md` | OWN-1 | A cutover prerequisite consumes recovery evidence bound to artifact, config, scope, implementation, mode, results and omissions; the constant is gone or strictly historical; mismatched evidence fails |
| OWN-3 | Plan binding | `tools/iac/plan.py`, `apply.py`, `cutover.py`, tests, `docs/cutover.md` | OWN-2 | A stopped service still named in the snapshot, a changed image, config hash, transport, artifact or implementation, an unrelated revision and an expired observation each fail; accept, plan and cutover share one success contract |
| OWN-4 | Coverage, WAL and effects | `tools/iac/status.py`, `tools/iac/adapters/discover.py`, tests, `docs/recovery.md` | OWN-3 | A persistent `/home`-mounted unrecorded container fails coverage and every exclusion is printed; a WAL-only schedule change is observed; `accept-scope SCOPE=discover` creates and writes nothing; the drill has its own command and target |
| OWN-5 | Reproducible verification | `Makefile`, `tests/test_delegation.py`, `.github/workflows/check.yml`, `README.md`, `AGENTS.md` | OWN-4 | A clean checkout with the declared Python/jaq runs `make check`, `accept-delegation` and the close audit; sibling contracts use known revisions or artifacts; required checks do not skip; the hosted workflow runs the same gate and reports the interpreter/tool versions |
| OWN-6 | First deployment ownership | `tools/iac/ownership.py`, `inventory/`, `render/`, tests, `docs/ownership.md`, a discover-preview branch | OWN-5 | One artifact-changing deployment resolves the immutable artifact and environment, selects the target, invokes the application activator, verifies installed bytes/behavior and records the result; production mutation stays disabled outside the disposable target |
| OWN-7 | Real recovery | same path, `docs/ownership.md`, recovery tests | OWN-6 | The exact artifact creates state through the application, a supported backup/export is captured, an invalid candidate is rejected by the real activator, the real rollback runs, and reads/writes/restart persist while the restored service is unavailable |
| OWN-8 | Transition accuracy | `inventory/`, `docs/cutover.md`, `docs/report.md`, sibling docs, `accept-close` | OWN-7 | Status distinguishes inventoried, parity, delegation and exercised ownership; a no-op receipt advances only its facts; every ordinary deploy entry point is audited; usr exports a versioned canonical projection; legacy writers are removed only after their deployment |
| OWN-9 | Close | `docs/report.md`, `accept-close`, roadmap | OWN-8 | The report states what each success means, the demonstrated deployment and recovery, scopes on iac's selection/execution path, integrated vs prepared changes, inventory-only resources, access blockers and clean-checkout/hosted results |

### Baseline

Review of `dffa3a3` and the current deployment paths, reproduced in local fixtures:

| Finding | Current behavior | Required |
| --- | --- | --- |
| Corrupted Discover artifact | Digest mismatch becomes unavailable input; synthetic fixture returns `ok: true`; the cached directory is later reported available; expected digest is shown as observed identity | Integrity failure fails; expected and observed digests separate; synthetic exercise cannot satisfy real reconstruction |
| Cutover drill evidence | `DRILL = "passed (IAC-12)"` and `ADOPTED` membership | Evidence bound to artifact/config/scope/implementation/mode/results/omissions, or a strict historical label |
| Plan binding | Name presence only; `stale` rebuilds with the old revision; raw apply reads saved snapshots | Desired inputs, artifact, rendered bytes, implementation identity, observed facts and freshness are bound; stopped/image/config/transport/artifact/revision changes fail |
| `/home` coverage | Any container with a `/home` mount is treated as a build container | Explicit labels or narrow exemptions; every exclusion printed; a persistent unrecorded `/home` container fails |
| Discover SQLite | `immutable=1` ignores a committed WAL schedule change | Include WAL or fail unknown; regression with checkpointed then WAL-only change |
| Discover acceptance | `verify()` creates a directory and container on Lisa | Read-only acceptance; drill has its own command and target |
| Reproducibility | 17 tests need `jaq`; malformed-TOML diagnostic uses Python 3.12-incompatible attributes; 7 sibling checks skip | Declare/bootstrap Python and jaq; support the declared floor; pinned sibling integration; hosted gate |

### Needs environment

- **Disposable Discover preview.** A local container or VM under `.work/` that can run the real artifact and its activator; no production artifact change until OWN-6 proves the path.
- **Python and jaq.** The declared minimum interpreter and a pinned `jaq` on the clean-checkout runner and the hosted workflow.
- **Hosted workflow.** `.github/workflows/check.yml` exists and its steps ran locally. The first hosted jobs were refused before start by Actions billing; later runs reached the pinned sibling checkout and failed there because `joshuarli/discover` is private and the workflow has no credential for it. Give the workflow a credential that can read that repository, or make it public, then rerun. The local gate passes.
- **Owner credentials.** The usr policy apply and setup Worker deploy remain owner-run; the campaign prepares their canonical inputs.
- **Sibling push authority.** The four delegation branches are merged. Further sibling changes require explicit owner consent for that post.

### Execution boundary and non-goals

Authorized effects: read-only observation; local commits and pushes to `joshuarli/iac` `origin/master`; local containers or VMs under `.work/`; the merged sibling default branches; a disposable Discover preview deployment.

Forbidden: production artifact, runtime, storage, schema, credential, ingress or service changes while OWN-1 through OWN-5 are incomplete; STUF-147 changes mixed into this campaign; heavy IO on threadripper; secret values in output, snapshots, receipts, fixtures or commits.

Non-goals: new scopes before one path is proven; a new configuration language; reimplementing application activation; retiring inventory-only services.

## Later

- Workload adoption for nanoshop, agentctl, tansu and agent-mail-hub, starting from their IAC-11 inventory entries.
- Retire the OpenOrange-era watchdog, units and archives after a liveness audit; they are marked legacy, not removed.
- Adopt xinfra for host provisioning when it has a released pin and provisioning enters scope.
