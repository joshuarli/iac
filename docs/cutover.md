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
| stats | `deploy/deploy-host.sh` | scope `stats`, host argument | transport, ssh, `ssh_config`/`ssh_host`, init, elevate, placement | agent build and version, artifact path, install, swap, drain, rollback, receipt wait |
| stuff | `make worker-deploy` (also `make deploy`) | scope `stuff` | scope presence | worker build, tests, bundle, release staging, native activation |
| discover | `make cloud-deploy`, `make cloud-preview` (also `make deploy`) | scope `discover`, host `lisa` | host and scope presence | workerd build, release generation, activation, identity contract |
| usr | `make -C tailscale apply`, `sh host/setup-deploy` | scope `usr` | scope presence | policy bytes, setup payload staging, `cf deploy`, installers |
| stats | `make stats-deploy` | none; recorded legacy writer | nothing | native build and activation until the owner removal |
| discover | `sh deploy/workerd/deploy.sh lisa wine` | none; recorded legacy writer | nothing | wine build and activation until the owner removal |

The last two rows are ordinary production commands that still bypass `iac`.
They are recorded legacy writers with the removal items
`owner:deploy-through-iac-stats` and `owner:deploy-through-iac-discover`; they
stay until one production deployment through `iac` exercises their scope. Every
entry in the close audit's entry-point list must appear in this table, and each
listed file must exist, so deleting a row or its command fails the audit. The
table does not discover new commands; adding an ordinary deploy command requires
adding it to `ENTRY_POINTS` as well. `make accept-close` reports a bypass for
every gated row and records the two legacy rows without pretending they consult
`iac`.

`make check`, `make test`, `make agent-build`, `make worker-bundle`, `make cloud-build` and the usr `check` target do not consult `iac`.

### Current limit

The "Taken from `iac`" column is deliberately narrow. Stats obtains transport, SSH configuration, init, elevation and placement; Stuff, Discover and usr obtain scope and host membership only. Changing the selected artifact in `iac` therefore does not yet change what the ordinary application command installs. The application checkout can pass the preflight and proceed with its own selection.

The next contract is: `iac` resolves the selected immutable artifact, environment configuration, target and expected current state, passes those verified inputs to the application's existing activator, then verifies the installed result. The application keeps the activation implementation. OWN-6 demonstrates this on one disposable Discover preview path before the other scopes transfer.

The two remaining direct commands are not covered by this limit: `make
stats-deploy` and `sh deploy/workerd/deploy.sh lisa wine` build and activate
without the `iac` preflight. They are recorded, not delegated. A production
deployment through `iac` per scope is still required before their removal items
retire.

## Ownership states

`inventory/ownership.toml` separates the four claims for every scope. The
highest state is reported only when the lower booleans hold.

| Scope | Inventoried | Parity | Delegation | Exercised | Highest |
| --- | --- | --- | --- | --- | --- |
| edge, stats, stuff, discover | yes | yes, no-change cutover receipt | yes | no | delegated |
| usr | yes | yes, rendered bytes | yes | no | delegated |
| inventory | yes | no | no | no | inventoried |

The disposable `operations.discover-iac-preview` record is the one exercised
operation: scope `discover`, `production = false`, with deployment and recovery
receipts plus `docs/ownership.md` as evidence. The four production scopes have no
deployment through `iac`, so their 34 legacy writers remain recorded. A legacy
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
host map, the usr scope record, the rendered policy and setup file
host/path/sha256/mode, and the usr ownership state. It is deterministic and
refuses any other scope.
