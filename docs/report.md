# Deployment ownership close report

This is the close report for campaign **OWN** in `docs/roadmap.md`. It records
what the campaign proved, what remains open, and how each claim is checked. The
close audit is `make accept-close`; it reads the workspace, contacts no host,
reads no credential and writes nothing outside a temporary directory.

The campaign closure does not close the migration. `iac` has deployed and
recovered one disposable Discover artifact through the application's own
activator. IaC also exercised the Stats receiver production deployment,
rollback and redeployment on Threadripper on December 3. Edge, Stuff and
Discover production remain delegated; their migration stays open until each
scope exercises a production deployment through IaC.

## Ownership boundary

Application repositories keep their software, build, schema, runtime contract and
atomic activation code. `iac` owns hosts and VMs, service placement, environment
values, shared ingress, selected artifacts, deployment orchestration and recovery
orchestration.

`iac` selects and invokes an application's activation command. It does not
reimplement install, swap, drain, rollback or handoff. A plan that would change a
production resource is a discrepancy to record and fix in the renderer, not to
apply.

| Repository | Keeps | `iac` takes |
| --- | --- | --- |
| stats | agent build and version, artifact path, install, swap, drain, rollback, receipt wait, SQLite durability, telemetry | host records and selection, unit and configuration bytes, placement |
| stuff | worker build, tests, bundle, release staging, native activation, publisher and reader semantics, store implementation | shared edge, store and reader units, environment values, placement, selection |
| discover | workerd build, release generation, activation, Durable Object and R2 contract, backup, fence and restore | environment values, activation inputs, placement |
| usr | `sync`, installers, the Alpine provisioner, the setup payload, policy bytes | deployed tailnet policy, setup Worker placement, host map |
| nanoshop, agentctl, tansu, agent-mail-hub | all software and deployment | inventory records only |

## Repositories and resources migrated

The inventory holds six hosts, six scopes, 43 resources, eight selected artifacts
and six ownership records. The four deployment scopes were adopted under
zero-diff acceptance; `usr`'s rendered control surface was byte-verified; the
inventory scope records the remaining live workloads without changing them.

`inventory/ownership.toml` separates inventoried, parity-verified,
delegation-integrated and operation-exercised ownership. The highest state is
reported only when every lower state holds.

| Record | Inventoried | Parity | Delegation | Exercised | Highest |
| --- | --- | --- | --- | --- | --- |
| edge, stuff, discover | yes | yes, no-change cutover receipt | yes | no | delegated |
| stats | yes | yes | yes | yes | exercised |
| usr | yes | yes, rendered bytes | yes | no | delegated |
| inventory | yes | no | no | no | inventoried |
| operations.discover-iac-preview | n/a | n/a | n/a | yes | exercised |

The no-change cutover receipts at `20261201T000000...` prove parity and
continuity only. They never set `operation_exercised`. The Stats receiver's
production deployment, rollback and redeployment receipts are recorded in
`inventory/ownership.toml`. The disposable Discover preview's deployment and
recovery receipts are described below.

The four delegation branches are merged and pushed to their default branches:

| Repository | Default branch | Delegation merge | Documentation |
| --- | --- | --- | --- |
| stats | `master` | `62065ad0c3c4` | `docs/delegation.md` marks host selection historical |
| stuff | `main` | `73511f5d5e3` | `docs/delegation.md`; `fleet/catalog.toml` gains the iac entry |
| discover | `main` | `7ed4cb2b9d35` | `docs/delegation.md` marks host selection historical |
| usr | `main` | `083fd14a29f5` | `docs/delegation.md` marks host selection historical |

These are the delegation merge revisions pinned in
`tests/fixtures/delegation/integration.toml`; the default branches may carry
later commits.

The merged wrapper is a preflight, not artifact selection. After the
2026-12-13 transfers, 27 resources still record a `legacy_writer`: the old
writer path exists for the edge and Stuff scopes and six Stats resources
(agents, observer and the recovery VM), and nanoshop's direct build script
remains. Discover's three modes and the Stats receiver deploy only through
`iac package` and `iac deploy`. The
transferred tansu, agentctl-node, agent-mail-hub, agentctl-workerd and
Discover/nanoshop activation paths record `iac` as the only writer. Each
removal action names the remaining path and stays until it is retired:

| Removal action | Resources |
| --- | --- |
| `owner:deploy-through-iac-stuff` | 20 (edge 8, stuff 12) |
| `owner:deploy-through-iac-stats` | 6 |
| `owner:retire-nanoshop-direct-deploy` | 1 |

Eight ordinary entry points are gated by the merged `iac` preflight. The
pinned Discover and Stats revisions still carry two direct production paths:
`make stats-deploy` runs `stats/deploy/native/deploy.sh`, and
`deploy/workerd/deploy.sh` builds production and preview without the canonical
workload selection. The pushed `discover-preview` branch (`e953e53e`) removes
the direct wine mode after the wine transfer; the branch is not merged to
`main`. The direct paths are recorded legacy writers with removal items and are
listed in `docs/cutover.md`; the close audit checks that their files exist and
never treats them as delegated.

The `usr` projection is versioned and deterministic. `bin/iac project --scope
usr --json` emits schema 1 with the four-host tailnet map, the `usr` scope,
rendered file digests and ownership state; it refuses every other scope.
`render/tailscale/policy.json` matches the pinned usr bytes.

## Operator commands

`make` targets used by the close:

```sh
make check                                  # validate inventory and run the unit suite
make status                                 # ledger, legacy writers and ownership states
make accept-ledger                          # observe, then check the ledger against live state
make accept-artifacts                       # hash each selected artifact on its host
make accept-engine                          # prove plan isolation, stale-plan rejection, locking and no-op
make accept-scope SCOPE=discover            # refresh snapshots and verify the scope's live bytes
make accept-delegation                      # prove the sibling delegation contract
make accept-drill                           # run the local recovery drill
make accept-recovery                        # run the drill with the real-input gate
make accept-close                           # static close audit
make close                                  # the same audit without regenerating the revision
```

`bin/iac` commands used by the close:

```sh
bin/iac -h                                  # complete help and examples
bin/iac --version                           # version and source revision
bin/iac inventory [--json]                  # hosts, scopes and resources
bin/iac hosts [--json]                      # tailnet host map
bin/iac validate [--json]                   # validate inventory and artifacts
bin/iac observe [--host HOST] [--out DIR]   # write schema-checked snapshots
bin/iac observe --check                     # validate snapshots without connecting
bin/iac status [--json]                     # ledger, legacy writers and ownership states
bin/iac status --check                      # compare the ledger with snapshots
bin/iac project --scope usr [--json]        # canonical usr projection
bin/iac artifacts [--verify]                # list or hash selected artifacts
bin/iac plan --scope SCOPE                  # write a scope plan
bin/iac apply --plan FILE                   # apply an empty plan and write a no-change receipt
bin/iac render --scope SCOPE                # write rendered files under .work/render/
bin/iac accept --scope SCOPE                # refresh snapshots and verify live bytes
bin/iac recover [--scope SCOPE]             # run the local recovery drill
bin/iac deploy --deployment ID --artifact PATH [--check]
bin/iac deploy --deployment ID --artifact PATH --recovery --token FILE
```

`bin/iac deploy` resolves the immutable artifact, refuses a non-disposable
target, invokes the application activator, verifies installed bytes and health,
and writes a receipt. `--check` verifies only. `--recovery` starts the
application's logical export/restore, rejects an invalid candidate through the
real activator, restarts the target and records a recovery receipt. The token is
read from a path and passed to the application on stdin; the receipt records the
path only.

## Verification evidence

| Command | Result |
| --- | --- |
| `make check` | 533 tests pass; 6 hosts, 6 scopes, 43 resources, 8 artifacts, 6 ownership records |
| `make accept-engine` | empty-plan apply, stale-plan rejection, scope locking and no-op pass |
| `make accept-close` | clean: 38 managed paths across five rendered scopes, no duplicate path, no unrecorded writer, four sibling documents historical, review bound to the implementation digest |
| `make accept-delegation` | 27 tests pass against the four pinned sibling revisions |
| `bin/iac status --json` | 43 resources, 31 legacy writers, three delegated production scopes, one exercised production scope (Stats), one exercised disposable operation |
| `bin/iac project --scope usr --json` | two runs byte-identical; schema 1; only `usr` accepted |

OWN-5 accepted the local clean-checkout gate with the declared Python and `jaq`
floors; this close re-ran the same suite in the worktree. The original hosted gate
failed before `make check`: on run `46550164536`
(the `0b8cc3b` push) both jobs failed at “Check out the pinned sibling
revisions”, where `git fetch --depth 1 origin 7ed4cb2b9d351b80fe64b132303be3c7488ce936`
exited 128. `joshuarli/discover` is private and the workflow has no credential
for it; `git ls-remote` anonymously fails with “could not read Username”. Later
runs reached this step, so the earlier billing annotation no longer describes
the failure. The hosted gate now omits only Discover's source comparison;
full delegation acceptance still needs a checkout of the pinned revision.

The disposable target ran `3b90d9219924` at close. Its deployment receipts are
under `~/.local/state/iac/deployments/`: install from absent at `e0e76039f467`,
updates through `28f48a679877`, `ae1349e06ed4` and `3b90d9219924`
(`20261201T002231728708Z`), a reinstall from absent at `3b90`
(`20261201T002352139219Z`), two later redeploys of the same release, a failed
first install and the rejected candidate. The deployment and recovery commands
target only the disposable preview; production resources were not contacted by
those runs.

**STUF-147 is not adopted.** Nanoshop `stuf-147-ingress` `334ea66` is deployed
live on lisa with dual header acceptance, and the Stuff source rename is
committed on local `stuf-147`. The Stuff dual and final release deployments, the
edge and identity switch, acceptance and old-state removal wait for the window
ending `2026-12-01T21:12:43Z`. This is a remaining blocker, not cutover
evidence.

## Recovery evidence

Application rollback and state rollback are separate. A release, unit or
configuration is restored by selecting previous bytes or a previous artifact;
persistent data is restored from a copied backup or by reverting a state pointer.
Neither step silently restores the other, and no stale writer is restarted.

The live recovery receipt is
`~/.local/state/iac/recoveries/20261201T003951612914Z-discover.json`. It records:

- bootstrap HTTP 200 and a launch gate written and read back;
- export `backup-1796085595634`, manifest
  `66f64ac7b098627f287aa9b290ded4666290b257bc681e63e66e984b02dafcf9`,
  20 rows and 1 chunk;
- restore into `replacement-iac-0a693f82` with 20 of 20 rows and
  `epochMatches`;
- an invalid candidate `0477621bc67c` rejected by the real activator after a
  real container cycle (start time `00:24:55` to `00:41:18`), rolled back to
  `3b90d9219924` with a `rolled-back` deployment receipt;
- a post-rollback verification that reports the base release healthy;
- a container restart with a changed start time, final byte and health
  verification, and the gate still `open` after the rollback and restart.

The recovery verifier rejects a receipt whose rollback did not cycle the
container, whose candidate or target differs from the rollback receipt, whose
post-rollback verification failed, whose bootstrap failed, or whose token is not
recorded as a path. The runtime reports point-in-time recovery unavailable, so
recovery uses the application's supported logical export and restore rather
than a runtime PITR drill. The application owns the export, restore, replacement
space and rollback; `iac` starts the command and validates its report.

`make accept-drill` reconstructs a scratch Stuff store and the Discover
production release in disposable local targets, runs the edge, stats, stuff,
discover and usr application rollback paths and the stats, stuff and discover
state rollback paths, and rejects any recovery path that calls the service it
restores, names a production host or makes a non-loopback HTTP request. It uses
synthetic store credentials. Live R2 and store restore remain owner runbooks
because they need production credentials; the drill proves the local scratch
path only.

## Remaining blockers

1. The 27 remaining legacy writers and their removal items stay until their
   operations are exercised through IaC. Discover, edge and Stuff production
   remain delegated; the Stats receiver deployment does not exercise the
   remaining Stats legacy operations, and nanoshop's direct build script still
   invokes its activator itself.
2. The pinned Discover checkout still has a direct wine mode; the pushed
   `discover-preview` branch removes it, but Discover `main` has not merged
   that branch and still has direct production/preview activation. The
   agentctl-node upgrade is parked on a matching hub deployment because main
   carries a breaking uplink protocol change.
3. The hosted gate checks the pinned public siblings but does not have access
   to the private Discover checkout. Full delegation acceptance still requires
   the pinned Discover revision. `make accept-ledger` remains red on other
   agents' transient build containers; the disposable Discover target is an
   explicit exclusion owned by its deployment record.
4. The STUF-147 window closes at `2026-12-01T21:12:43Z`. The Stuff dual and
   final release deployments, the edge and identity switch, acceptance and
   old-state removal are still pending.
5. The owner still runs the credential-bearing usr applies: `make -C tailscale
   apply` with `TS_API_KEY` and `sh host/setup-deploy` with the Cloudflare
   login.
6. The Discover `discover-preview` branch is pushed (`e953e53e`) but not
   merged to `origin/main`; `3b90d9219924` is not on `main`. The disposable and
   production artifacts are reproducible from that branch, and the production
   records pin the live source revisions.

Known P3 follow-ups, none blocking the campaign close:

- `iac validate` accepts an empty services directory; `make check` catches the
  empty ledger, but the operator command does not.
- The prescribed `iac validate --strict` does not exist; `make accept-close`
  catches `writer == legacy_writer`.
- The env-file name extractor can mistake a continuation line inside a quoted
  value for a variable name. Occurrence is unproven; snapshots are local and
  mode 0600.
- Standalone `iac apply` compares observation content but has no observation-age
  bound; the cutover helper adds one.
- `make check` skips the sibling contract comparison unless `IAC_SIBLINGS` is
  set; `make accept-delegation` runs it explicitly.
- The recovery report still treats any `pitr-drill` omission as a method note
  regardless of its stated reason, and the close audit does not resolve
  `receipt:no-change:` references to files.
- `--token FILE` is accepted at deployment time but the recovery verifier
  requires the recorded basename to be `bootstrap-token`; another name produces
  a receipt the verifier then refuses.
- A rollback receipt that is valid JSON but not an object raises instead of
  producing a failed verification, and the candidate archive and tree facts are
  not cross-checked against the rollback receipt.
- The implementation digest excludes any file named `_version.py` under the
  reviewed roots, not only `tools/iac/_version.py`, and its `os.walk` traversal
  does not report permission errors.
- The legacy entry-point audit checks that the recorded script exists, not that
  `make stats-deploy` still resolves to it.
- The Agent Mail Hub probe checks OpenRC status and a TCP connection; the hub
  has no release identity endpoint, so the probe cannot distinguish a healthy
  old process from the selected release.
- The Discover parity artifacts combine the live release content with the
  canonical activator from `3b90d921`; the descriptor's `source_revision`
  names the release, not every file in the tree.

## Changed procedures

Eight former deploy or select commands now require `iac`:

- `stats/deploy/deploy-host.sh`, `stuff`'s `make worker-deploy` and
  `make deploy`, `discover`'s `make cloud-deploy`, `make cloud-preview` and
  `make deploy`, and usr's `make -C tailscale apply` and
  `sh host/setup-deploy` resolve `iac` through `IAC_ROOT` or `PATH`, run
  `iac inventory --json`, require `schema == 1`, and require the named scope,
  and the named host when one is selected.
- `IAC_ROOT` wins when set. A set-but-invalid `IAC_ROOT` fails; there is no
  fallback to `PATH`, a sibling checkout, a relative path or the network.
- A failed resolution or inventory check exits 1. Command-line usage errors stay
  exit 2.
- `inventory/hosts.toml` is the only host authority. `iac hosts --json` is the
  consumer interface. `stats/deploy/hosts.json` is a projection that keeps the
  build target.
- Build, test and packaging targets do not consult `iac` and still work without
  it.

The direct commands in “Remaining blockers” keep their build and activation
paths, are listed in `docs/cutover.md`, and are removed only after their scope
is exercised through `iac`. The Discover wine mode is already removed on the
pushed `discover-preview` branch; production/preview remain until `main`
merges that branch.

The canonical workload path is now `bin/iac deploy --workload WORKLOAD
--environment ENVIRONMENT --artifact DESCRIPTOR --archive ARCHIVE`, with
`--allow-production` for a non-disposable target. It renders and installs
native units or invokes a container activator, verifies the installed tree,
image, user, mounts, loopback port and release-aware probe, and rolls back a
failed activation. The sibling merges `tansu 448545c` and `agentctl f8b971d`
retire their host-side deploy scripts; the ledger records `iac` as the only
writer for tansu and agentctl-node.

## Review

Ultrareview covered `d645862` on 2026-12-12 and found no P1 or P2. This pass
reviewed the container image-id resolution, the new Discover, agentctl-workerd,
nanoshop and agent-mail-hub workload records and probes, the disposable-target
exclusion, the ledger writer changes and the sibling merges. The implementation
digest
`fa92e4c798fcc63b144f38fce0cc22bba85e7f74979e4a5a904f4c816a577d0f` over
`.github`, `Makefile`, `inventory`, `render`, `tests`, `tools` and `units`.
The remaining findings are P3; the two new ones are the Agent Mail Hub probe
(service status and TCP only, no release identity) and the Discover parity
artifacts, whose canonical activator comes from `3b90d921` while their release
content comes from the live source revision.

Ultrareview covered `cf75c40` on 2026-12-01 and found no P1 or P2. The first
pass over `0b8cc3b` found four P2 findings: a `rolled-back` result inferred from
an unchanged container, a hosted blocker attributed to billing instead of the
private sibling checkout, an entry-point audit that omitted two direct commands
and could skip every sibling, and a close review bound to an older revision. All
four are addressed in the reviewed tree: rollback now requires a changed start
time and the recovery verifier checks the rollback receipt and post-rollback
health; the docs name the sibling checkout failure; the two direct commands are
listed and their files are checked; and the review is bound to the implementation
digest
`800ec9f12061865888915e607b466e5f06bcab0c37996f575d73b87c56e9d2a6` over
`.github`, `Makefile`, `inventory`, `render`, `tests`, `tools` and `units`.
The re-review left only P3 follow-ups; the code ones are listed under Remaining
blockers. The review did not rerun host effects; the receipts remain the live
evidence.
