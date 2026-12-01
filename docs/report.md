# IAC-15 close report

This is the final report for campaign **IAC**. It records the ownership boundary,
what was migrated, the operator surface, the verification and recovery evidence,
the remaining work, the changed procedures and the review state. The close audit
behind it is `make accept-close`, which reads committed files only: it contacts
no host, opens no credential and writes nothing outside a temporary directory.

The IAC adoption campaign is closed. The deployment-ownership campaign in
`docs/roadmap.md` keeps the migration open: the merged wrappers are host and
scope preflights, the disposable Discover preview has been deployed and recovered
through `iac`, and no production deployment authority has been exercised through
`iac` yet. A no-change cutover receipt proves parity and continuity only.

## Ownership boundary

Application repositories keep their software, build, schema, runtime contract and
atomic activation code. `iac` owns hosts and VMs, service placement, environment
values, shared ingress, selected artifacts, deployment orchestration and recovery
orchestration.

`iac` selects and invokes an application's activation command. It does not
reimplement install, swap, drain, rollback or handoff. A plan that would change a
production resource is a discrepancy to record and fix in the renderer, not to
apply.

The boundary per repository is:

| Repository | Keeps | `iac` takes |
| --- | --- | --- |
| stats | agent build and version, artifact path, install, swap, drain, rollback, receipt wait, SQLite durability, telemetry | host records and selection, unit and configuration bytes, placement |
| stuff | worker build, tests, bundle, release staging, native activation, publisher and reader semantics, store implementation | shared edge, store and reader units, environment values, placement, selection |
| discover | workerd build, release generation, activation, Durable Object and R2 contract, backup, fence and restore | environment values, activation inputs, placement |
| usr | `sync`, installers, the Alpine provisioner, the setup payload, policy bytes | deployed tailnet policy, setup Worker placement, host map |
| nanoshop, agentctl, tansu, agent-mail-hub | all software and deployment | inventory records only |

## Repositories and resources migrated

The inventory holds six scopes and 41 resources:

| Scope | Kind | Hosts | Resources | Adopted surface |
| --- | --- | --- | --- | --- |
| edge | deployment | lisa | 8 | Caddyfile, Corefile, four OpenRC units |
| stats | deployment | lisa, threadripper, stuff-primary, stats-recovery-vm | 11 | agent, direct proxy, live tunnel, recovery VM, observer |
| stuff | deployment | lisa, threadripper, stuff-primary | 12 | store, replica sync, reader tunnels, publisher and readers, primary VM |
| discover | deployment | lisa | 3 | production, preview and wine workerd instances |
| usr | control | none | 0 | tailnet policy and setup Worker configuration |
| inventory | inventory | lisa, threadripper | 7 | nanoshop, agentctl, tansu and agent-mail-hub records |

The edge, stats, stuff and discover deployment surfaces were adopted under
zero-diff acceptance; usr's rendered control surface was byte-verified. The inventory scope records the remaining live workloads
with owner, writer, state and evidence; it changes nothing.

`inventory/ownership.toml` records the transition state for each scope and the
disposable operation:

| Record | Inventoried | Parity | Delegation | Exercised | Highest |
| --- | --- | --- | --- | --- | --- |
| edge, stats, stuff, discover | yes | yes, no-change cutover receipt | yes | no | delegated |
| usr | yes | yes, rendered bytes | yes | no | delegated |
| inventory | yes | no | no | no | inventoried |
| operations.discover-iac-preview | n/a | n/a | n/a | yes | exercised |

The Discover preview is the only exercised operation. Its deployment and
recovery receipts are recorded in `docs/ownership.md`; production Discover is
still at delegation. A no-change receipt never sets `operation_exercised`.

The four delegation branches are merged and pushed to their default branches:

| Repository | Default branch | Head | Documentation |
| --- | --- | --- | --- |
| stats | `master` | `62065ad0c3c4` | `docs/delegation.md` marks host selection historical |
| stuff | `main` | `73511f5d5e3` | `docs/delegation.md`; `fleet/catalog.toml` gains the iac entry |
| discover | `main` | `7ed4cb2b9d35` | `docs/delegation.md` marks host selection historical |
| usr | `main` | `083fd14a29f5` | `docs/delegation.md` marks host selection historical |

The merged wrapper is a preflight, not artifact selection. The 34 active
production resources still record a `legacy_writer` because no production
deployment through `iac` has been confirmed; the disposable Discover preview does
not exercise a production scope. Each removal action names that remaining
deployment and stays until `make accept-close` sees the scope exercised:

| Removal action | Resources |
| --- | --- |
| `owner:deploy-through-iac-stuff` | 20 (edge 8, stuff 12) |
| `owner:deploy-through-iac-stats` | 11 |
| `owner:deploy-through-iac-discover` | 3 |

| Legacy writer | Resources | Removal action |
| --- | --- | --- |
| `stuff:deploy/native` | 10 | `owner:deploy-through-iac-stuff` |
| `stuff:deploy/native/edge` | 8 | `owner:deploy-through-iac-stuff` |
| `stats:deploy/native` | 7 | `owner:deploy-through-iac-stats` |
| `discover:deploy/workerd/deploy.sh` | 3 | `owner:deploy-through-iac-discover` |
| `stuff:deploy/native/guest-store.openrc` | 2 | `owner:deploy-through-iac-stuff` |
| `stats:deploy/native/deploy.sh` | 1 | `owner:deploy-through-iac-stats` |
| `stats:deploy/observer/install.sh` | 1 | `owner:deploy-through-iac-stats` |
| `stats:deploy/native/stats-recovery-vm.openrc` | 1 | `owner:deploy-through-iac-stats` |
| `stats:deploy/native/stats-recovery-vm-watchdog.openrc` | 1 | `owner:deploy-through-iac-stats` |

The seven inventory-scope resources have one writer and no legacy path. The
close audit fails on any active resource with no writer, an unmatched
`legacy_writer` and `removal_item`, a writer identical to its legacy writer, or
an empty ledger.

## Operator commands

Every `make` target has a working example:

```sh
make check                                  # validate inventory and run the unit suite
make inventory                              # list hosts, scopes and resources
make observe                                # snapshot the four managed hosts
make accept-observe                         # snapshot and validate the four snapshots
make status                                 # list the resource ledger and legacy writers
make accept-ledger                          # observe, then check the ledger against live state
make artifacts                              # list selected artifacts and provenance
make accept-artifacts                       # hash each selected artifact on its host
make engine                                 # run the plan and lock tests
make accept-engine                          # prove plan isolation, stale-plan rejection, locking and no-op
make render SCOPE=edge                      # write the scope's rendered files under .work/render/
make accept-scope SCOPE=edge               # refresh snapshots and verify the scope's live bytes
make coverage                               # run the inventory-scope coverage tests
make accept-inventory                       # check the inventory scope and its removal fixtures
make drill                                  # run the recovery drill tests
make accept-drill                           # run the local recovery drill
make delegation                             # run the delegation contract tests
make accept-delegation                      # prove the sibling delegation contract
make cutover SCOPE=edge                     # apply an empty scope plan and verify identity
make accept-cutover SCOPE=edge             # production cutover proof for one scope
make close                                  # static close audit
make accept-close                           # static close audit with the recorded revision
make version                                # write tools/iac/_version.py
```

Every `bin/iac` command has a working example:

```sh
bin/iac -h                                  # complete help and examples
bin/iac --version                           # version and source revision
bin/iac inventory                           # show hosts, scopes and resources
bin/iac inventory --json                    # the same as stable JSON
bin/iac hosts                               # show the tailnet host map
bin/iac hosts --json                        # the host map as stable JSON
bin/iac validate                            # validate the inventory and artifacts
bin/iac validate --json                     # validation as stable JSON
bin/iac observe                             # write schema-checked snapshots under .work/obs/
bin/iac observe --host lisa                 # snapshot one host
bin/iac observe --check                     # validate existing snapshots without connecting
bin/iac status                              # ledger, legacy writers and ownership states
bin/iac status --json                       # the same as stable JSON
bin/iac status --check                      # compare the ledger with snapshots
bin/iac project --scope usr                 # emit the canonical usr projection
bin/iac project --scope usr --json          # the same projection as stable JSON
bin/iac project --scope usr --out FILE      # write the projection to a file
bin/iac artifacts                           # list selected artifacts and provenance
bin/iac artifacts --verify                  # hash each artifact on its host
bin/iac plan --scope edge                   # write a scope plan from current snapshots
bin/iac apply --plan .work/plans/edge.json  # apply an empty plan and write a no-change receipt
bin/iac render --scope edge                 # write rendered files under .work/render/edge/
bin/iac accept --scope edge                 # refresh snapshots and verify live bytes
bin/iac recover                             # run every adopted scope's recovery drill
bin/iac recover --scope discover            # run one scope's recovery drill
```

`make accept-close` is the close entry point; there is no `bin/iac close`
subcommand. The audit reads the committed inventory, renders every scope through
`tools.iac.adapters.render_scope`, checks `docs/report.md`, and compares the
sibling `docs/delegation.md` files when their worktrees are present.

## Verification evidence

Static and fixture checks, run from the IAC-15 worktree:

| Command | Result |
| --- | --- |
| `make check` | 223 tests pass (192 at IAC-14 plus 31 close tests), 41 resources, 8 artifacts; 11.8s |
| `make accept-delegation` | 21 tests pass; 2.6s |
| `make accept-drill` | 15 drill tests pass; local drill `ok in 119.3s` cold and 14.3s warm |
| `make accept-cutover SCOPE=usr` | `production_apply is false; no production apply` |
| `make accept-close` | clean: 36 managed paths across five rendered scopes, no duplicate path, no unrecorded writer, four sibling documents historical, review recorded at `dffa3a3` (2026-11-30) |

The IAC-14 acceptance loop recorded `make accept-observe` 2.0s (4 snapshots),
`make accept-ledger` 2.2s, `make accept-inventory` 2.2s, `make accept-artifacts`
4.3s, `make accept-engine` 0.8s, `make accept-scope SCOPE=edge` 1.9s,
`SCOPE=stats` 5.9s, `SCOPE=stuff` 15.0s, `SCOPE=discover` 4.3s, `SCOPE=usr` 0.1s,
and `make check` 192 tests in 11.4s. Every plan was empty.

Production cutover receipts from the pushed revision
`1997cc4f15f4371dc75e072ee420bf923ff2e97a` are recorded under
`~/.local/state/iac/receipts/` for edge, stats, stuff and discover. Each says
`outcome = no-change`, carries the scope's 8, 11, 12 or 3 resources, and was
written at 00:00Z on 2026-12-01. Every process matched by committed unit facts,
service state, container start time and boot identity were unchanged after the
empty-plan apply. These receipts are the parity evidence in
`inventory/ownership.toml`; they do not set `operation_exercised`.
`make accept-cutover SCOPE=usr` reports that the control scope has no production
apply, observes nothing and writes no receipt.

The disposable Discover preview is the only exercised operation. Its four
deployments and its recovery and rollback receipts are recorded in
`docs/ownership.md` (`20261201T002352139219Z-discover.json`,
`20261201T003951612914Z-discover.json` and
`20261201T003959419386Z-discover.json`). Production Discover, edge, stats and
stuff remain at delegated.

**STUF-147 is not adopted.** Nanoshop `stuf-147-ingress` `334ea66` is deployed
live on lisa with dual header acceptance, and the Stuff source rename is
committed on local `stuf-147`. The Stuff dual and final release deployments,
the edge and identity switch, and old-state removal still wait for the window
ending `2026-12-01T21:12:43Z`. This is a remaining blocker, not cutover evidence.

## Recovery evidence

Application rollback and state rollback are separate. A release, unit or
configuration is restored by selecting previous bytes or a previous artifact;
persistent data is restored from a copied backup or by reverting a state pointer.
Neither step silently restores the other, and no stale writer is restarted.

`make accept-drill` reconstructs a scratch Stuff store and the Discover
production release in disposable local targets, runs the edge, stats, stuff,
discover and usr application rollback paths and the stats, stuff and discover
state rollback paths, and rejects any recovery path that calls the service it
restores, names a production host or makes a non-loopback HTTP request. It uses
synthetic store credentials and no production credential.

The application's activation command owns install, swap, drain, rollback and
reverse handoff. `iac` selects and invokes it, verifies the result and records
the receipt. Live R2 and store restore remain owner runbooks because they need
production credentials; the drill proves the local scratch path only.

## Remaining blockers

1. The four delegation branches are merged. One production deployment through
   `iac` per scope remains; the disposable Discover preview is exercised, but no
   production scope is. The 34 legacy-writer entries are removed only after that
   confirmation, and `make accept-close` fails if one disappears first.
2. The STUF-147 window closes at `2026-12-01T21:12:43Z`. The Stuff dual and final
   release deployments, the edge and identity switch, acceptance and old-state
   removal are still pending.
3. The first artifact-changing production deployment through `iac` per scope is a
   normal operation, not an adoption step, and is still ahead.
4. The owner still runs the credential-bearing usr applies: `make -C tailscale
   apply` with `TS_API_KEY` and `sh host/setup-deploy` with the Cloudflare login.
5. The hosted check workflow is still blocked by GitHub Actions billing or the
   spending limit. The same gate runs locally; the hosted result stays open.

## Changed procedures

Former deploy and select commands now require `iac`:

- `stats/deploy/deploy-host.sh`, `stuff`'s `make worker-deploy` and `make deploy`,
  `discover`'s `make cloud-deploy`, `make cloud-preview` and `make deploy`, and
  usr's `make -C tailscale apply` and `sh host/setup-deploy` resolve `iac`
  through `IAC_ROOT` or `PATH`, run `iac inventory --json`, require `schema == 1`,
  and require the named scope, and the named host when one is selected.
- `IAC_ROOT` wins when set. A set-but-invalid `IAC_ROOT` fails; there is no
  fallback to `PATH`, a sibling checkout, a relative path or the network.
- A failed resolution or inventory check exits 1. Command-line usage errors stay
  exit 2.
- `inventory/hosts.toml` is the only host authority. `iac hosts --json` is the
  consumer interface. `stats/deploy/hosts.json` is a projection that keeps the
  build target.
- Build, test and packaging targets do not consult `iac` and still work without
  it.

## Review

Ultrareview covered `dffa3a3` on 2026-11-30. It found no P1 and two P2
record/acceptance defects: the missing `make accept-close` command and the stale
`IAC-14` removal items. This slice fixes both: `tools/iac/close.py` with
`tests/test_close.py` adds the audit, and the 34 legacy-writer records now name
the owner merge actions. No P1 or P2 remains.

The baseline at the reviewed revision is `make check` with 192 tests, 41
resources and 8 artifacts; the close slice raises the suite to 223 tests.

Known P3 follow-ups, none blocking adoption:

- `iac validate` accepts an empty services directory; `make check` catches the
  empty ledger, but the operator command does not.
- `writer == legacy_writer` is rejected by `make accept-close`, not by
  `iac validate`; the prescribed `iac validate --strict` does not exist.
- The env-file name extractor can mistake a continuation line inside a quoted
  value for a variable name. Occurrence is unproven; snapshots are local and
  mode 0600.
- Standalone `iac apply` compares observation content but has no observation-age
  bound; the cutover helper adds one.
- `make check` skips the sibling contract comparison unless `IAC_SIBLINGS` is
  set; `make accept-delegation` runs it explicitly.
