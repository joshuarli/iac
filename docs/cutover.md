# Cutover and delegation

Application repositories keep their build, test, packaging and atomic activation code. This document covers the delegation that is integrated today: choosing the host and proving that `iac` describes it. The four `iac/delegate-<scope>` branches are merged to their default branches. The previous command remains the recorded legacy writer until one deployment through `iac` is confirmed for that scope.

The merged wrapper is a preflight, not artifact selection. It proves the `iac` executable, inventory schema, scope and host; the application still builds, selects and stages its own artifact. The deployment-ownership campaign (`docs/roadmap.md`) replaces that limit with `iac`-resolved artifact, configuration, target and expected state passed to the existing activator.

A no-change cutover receipt proves parity and process continuity only. It does not
prove deployment ownership and never sets `operation_exercised` in
`inventory/ownership.toml`.

## Delegation contract

Every gated deploy entry point resolves `iac` the same way:

1. `IAC_ROOT` set: use `$IAC_ROOT/bin/iac`. If it is not executable, fail; do not try `PATH`.
2. Otherwise: use `command -v iac`. If it is absent, fail.
3. Run `iac inventory --json`. A non-zero exit fails.
4. Require `schema == 1`.
5. Require the named scope, and the named host when the command selects one, in that scope's host list.

The check runs before any remote command, artifact install, local mutation or upload. There is no sibling-checkout fallback, no relative-path lookup and no network call in the check itself. Diagnostics name the missing scope or host and the resolution that failed. A failed check exits 1; command-line usage errors keep exit 2. The stats script therefore no longer uses 2 for an unknown host or scope.

The checked inventory is the only host authority. `stats/deploy/hosts.json` keeps the build target and is compared with `iac`'s `stats` scope host list, so it is a projection rather than a second authority.

## Per-application boundary

| Application | Entry point | `iac` query | Taken from `iac` | Stays in the application |
| --- | --- | --- | --- | --- |
| stats | `make deploy-hosts` (also `make deploy-host-HOST`) | `iac package stats:agent-HOST`, `iac deploy stats:agent-HOST` | host, unit, install, switch, restart, probe, rollback | agent build and release tree |
| stats | `make observer-deploy` | `iac package stats:observer`, `iac deploy stats:observer` | unit, install, switch, restart, probe, rollback | observer and statsctl bundle |
| stats | `make recovery-deploy` | `iac package stats:recovery`, `iac deploy stats:recovery` | VM and watchdog units, install, switch, watchdog restart, probe, rollback | watchdog script |
| stuff | `make worker-deploy` (also `make deploy`) | scope `stuff` | scope presence | worker build, tests, bundle, release staging, native activation |
| discover | `make cloud-deploy`, `make cloud-preview` (also `make deploy`) | `iac package discover:MODE`, `iac deploy discover:MODE` | host, staging, verification, activator invocation, probe, rollback | workerd build, release generation, the container activator, identity contract |
| usr | `make -C tailscale apply`, `sh host/setup-deploy` | scope `usr` | scope presence | policy bytes, setup payload staging, `cf deploy`, installers |
| stats | `make stats-deploy` | `iac package stats:production`, `iac deploy stats:production` | guest, unit and conf.d, install, switch, restart, probe, rollback | receiver build and release tree |
| discover | `sh deploy/workerd/deploy.sh wine` | `iac package discover:wine`, `iac deploy discover:wine` | as for the other Discover modes | Wine build and release generation |

The last two rows were legacy writers until 2026-12-13; both now package
and deploy through `iac` (Stats `3121f289`, Discover `49e06adf`, the
revisions pinned in `tests/fixtures/delegation/integration.toml`). The close
audit checks each workload row's script for `"$iac" package` and
`"$iac" deploy` of its workload and, for a Make row, that the target reaches
that script; preflight rows keep the scope check. Every
entry in the close audit's entry-point list must appear in this table, and each
listed file must exist, so deleting a row or its command fails the audit. The
table does not discover new commands; adding an ordinary deploy command requires
adding it to `ENTRY_POINTS` as well. `make accept-close` reports a bypass for
every row that neither runs the preflight nor deploys through `iac`.

`make check`, `make test`, `make agent-build`, `make worker-bundle`, `make cloud-build` and the usr `check` target do not consult `iac`.

### Current limit

The "Taken from `iac`" column is deliberately narrow. Stats obtains transport, SSH configuration, init, elevation and placement; Stuff, Discover and usr obtain scope and host membership only. Changing the selected artifact in `iac` therefore does not yet change what the ordinary application command installs. The application checkout can pass the preflight and proceed with its own selection.

The next contract is: `iac` resolves the selected immutable artifact, environment configuration, target and expected current state, passes those verified inputs to the application's existing activator, then verifies the installed result. The application keeps the activation implementation. OWN-6 demonstrates this on one disposable Discover preview path before the other scopes transfer.

Stats and Discover have moved past this limit: their deploy commands run
`iac package` and `iac deploy`, so the selected artifact, target and
lifecycle come from `iac`. Stuff's worker and usr remain at the preflight
contract. The hand-installed Stuff and edge host units (tunnels, replica sync,
the guest store, the Stuff VM and its watchdog, edge DNS and tunnel) have no
application writer: `iac` owns their bytes in `inventory/workloads/` and
deploys them with `make deploy-units TARGET=WORKLOAD:ENV`.

## Ownership states

`inventory/ownership.toml` separates the four claims for every scope. The
highest state is reported only when the lower booleans hold.

| Scope | Inventoried | Parity | Delegation | Exercised | Highest |
| --- | --- | --- | --- | --- | --- |
| stats, discover, edge, stuff | yes | yes, rendered bytes or engine deployments | yes | yes | exercised |
| usr | yes | yes, rendered bytes | yes | no | delegated |
| inventory | yes | no | no | no | inventoried |

The disposable `operations.discover-iac-preview` record is the one exercised
operation: scope `discover`, `production = false`, with deployment and recovery
receipts plus `docs/ownership.md` as evidence. Stats and Discover are exercised
by engine deployments and rollbacks (`deployment:` and `recovery:` references
to their activation runs), which also establish parity; Discover's three
containers and the Stats receiver no longer record a legacy writer. Edge and
Stuff are exercised by the config-only deployments of their host units (the
`stuff` and `edge` workloads); the Stuff native instances and the edge
Caddy and identity units and containers keep their legacy writers, seven in
all (IAC-2). Lisa's orphaned `stuff-store` was retired on 2026-12-13. A legacy
writer is removed only after its scope is exercised; `make accept-close` fails
when one disappears before then, when a production scope claims an exercise
without deployment evidence, or when a no-change receipt is used as an exercise.

## Verification

`make check` validates the committed inventory, this document's entry-point table and the delegation fixtures without contacting a host. `make accept-life` exercises the lifecycle engine's deploy, rollback, backup and restore on a disposable target, and `docs/ownership.md` is the reference for what each operation proves. `make accept-delegation` additionally compares the four sibling repositories at the revisions in `tests/fixtures/delegation/integration.toml`.

## Close

`make accept-close` is the static close audit after the cutover. It reads the
workspace inventory, renders every scope from workspace files, and fails on an
active resource with no writer, an unmatched legacy writer and removal item, a
writer identical to its legacy writer, or an empty ledger; on a managed path
claimed by two scopes or carrying different bytes; on an ownership record that
does not match the inventory, claims a production exercise without deployment
evidence, or drops a legacy writer before its scope is exercised; on a missing
section in `docs/report.md` or a Review section without the recorded no-P1/P2
result; on a missing or bypassed deploy entry point from the table in this
document; and on a present sibling `docs/delegation.md` that lacks the historical
delegation marker. The sibling worktrees are found under `IAC_SIBLINGS` (default
`~/repos`) at `<repo>/.work/wt/iac-13-<scope>`; an absent worktree under a
non-empty root is a finding, as is an absent entry-point file, while a present
checkout that bypasses `iac` or omits its inventory check is a finding. Set
`IAC_SIBLINGS=` to skip the sibling sections explicitly. The audit contacts no
host and reads no credential.

`bin/iac project --scope usr` emits the canonical usr projection: schema 1, the
host map, the usr scope record, the rendered policy, setup and host registry file
host/path/sha256/mode, and the usr ownership state. It is deterministic and
refuses any other scope.
