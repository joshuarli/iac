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

`make accept-delegation` runs `tests/test_delegation.py`: disposable fixture commands and a fake `iac` shim prove `IAC_ROOT` resolution, `PATH` resolution, `IAC_ROOT` precedence, fail-closed with no `iac`, fail-closed on a set-but-invalid `IAC_ROOT`, schema and host/scope mismatch, and application build/test/package independence. It contacts no host and reads no credential.

The same module compares the fixture contract with a delegation worktree when one is present. Worktrees are found under `IAC_SIBLINGS` (default `~/repos`) at `<repo>/.work/wt/iac-13-<scope>`; set `IAC_SIBLINGS=` to skip that comparison. When present, it checks the accepted block or make recipe verbatim, runs the stats script against a fake `ssh`, and dry-runs each application's build, test and packaging targets with a poisoned `iac` first on `PATH`.

IAC-14 records the cutover. The branches are merged; the owner removes each legacy-writer entry only after confirming one deployment through `iac` for that scope. The close audit keeps them recorded with the outstanding `owner:deploy-through-iac-<scope>` action.

## Scope cutover

`make accept-cutover SCOPE=<scope>` is the production adoption proof for `edge`,
`stats`, `stuff` and `discover`. It consumes the recovery drill evidence for the
scope, observes the scope's hosts read-only, builds an empty plan from the pushed
iac revision, captures process and container identity, applies the empty plan,
and requires the same identity afterwards. `SCOPE=usr` reports that the scope has
no production apply; it observes nothing and writes no receipt. The report
records `verification: live` and a real-evidence drill claim for the four
deployment scopes, and `verification: none` with
`drill: not required (no production apply)` for `usr`.

### Plan identity

A plan is accepted only while its identity matches the current inputs.
`tools/iac/identity.py` defines that identity once for `plan`, `apply` and
`cutover`:

- **Desired inventory.** Canonical bytes of the scope record, the host records
  for the scope's resources and every resource record in the scope.
- **Rendered configuration.** The scope renderer's files through
  `tools.iac.adapters.render_scope`, digesting host, path, source, mode, owner,
  group and content. A scope with no renderer records `renderer: "absent"`
  rather than inventing an empty success.
- **Selected artifacts.** The artifact records whose owner is recorded by one
  of the scope's resources, with digest, source revision, provenance and state.
- **Implementation.** The selected iac revision and a digest of `tools/iac/*.py`,
  so a changed tool cannot reuse an identity whose revision looks current.
- **Observed facts.** Each resource's observed service state, container image,
  image ID, state and start time, and the observed hash and mode of every
  rendered configuration path the snapshot records.
- **Freshness.** Every contributing host's `observed_at` and the 300-second
  bound. The bound is stored in the plan, so a later apply cannot extend it.

`iac plan` writes the identity under `.work/plans/`. `stale` recomputes it from
the current selected revision and the current inputs; it never rebuilds with the
old plan's revision. `apply` runs the same check under the scope lock before it
writes a receipt. A stopped service still named in the snapshot, a changed
container image or image ID, a changed installed configuration hash, a changed
committed rendered byte, a changed transport or target, a changed selected
artifact, an unrelated revision, a substituted plan revision and an expired
observation all fail.

Offline snapshot evaluation and live verification are separate. `plan`, `stale`
and `apply` evaluate the identity against the snapshot set supplied on disk and
contact no host. `accept-cutover` performs live verification: it observes the
scope's hosts again, builds and applies under the same identity check, then
re-observes and compares process, service, container and boot identity. The
apply receipt records both the plan digest and the identity digest, so a
receipt cannot be reused for inputs it did not bind.

```sh
make accept-cutover SCOPE=edge
make accept-cutover SCOPE=stats
make accept-cutover SCOPE=stuff
make accept-cutover SCOPE=discover
make accept-cutover SCOPE=usr
```

### Drill evidence

`bin/iac recover --require-real --evidence <path>` writes a versioned drill
record; the default is `~/.local/state/iac/drills/latest.json` and
`make accept-recovery` writes the same default. The record carries:

- `schema`, `kind` and `produced_at`.
- The implementation revision and the `tools/iac/*.py` digest from
  `tools.iac.identity`.
- The desired identity for every selected scope: inventory digest, renderer,
  configuration digest, artifact digest, and each selected artifact's id, name,
  path and digest.
- Every rollback and reconstruction result with its scope, kind, name and
  outcome.
- Every input's state and detail, including `verified`, `synthetic`, `missing`,
  `invalid` and `not-exercised`.
- The real-gate mode (`require_real`, `offline`, `real_gate`) and the exact
  omission lines.
- `ok`, `complete` and the drill errors.

The record contains no secret values. A failed drill is still recorded with
`ok: false`; an interrupted write is `complete: false`. A cutover therefore
rejects a failed or aborted record instead of treating absence as success.

`cutover` reads the record before it resolves a revision or observes a host. It
rejects a record when the implementation revision or digest, scope identity,
selected artifacts, configuration, inventory digest, drill result, mode or
omissions do not match the current inputs. A production scope requires real
evidence: a local record with `mode.real_gate = "not-required"` proves the local
mechanics but is not a cutover prerequisite. A matching real record lets the
report claim `drill: passed (real evidence <revision> at <time>)`. A synthetic
record is reported by `recover`; it never produces a cutover drill claim.

`--evidence <path>` on `cutover` selects another record. The `drill` field is
always a fact about the consumed record, never a constant.

### Revision

The plan and receipt revision is the pushed inventory revision, by default
`git rev-parse origin/master`, or `IAC_REVISION` when set. The helper does not
require the local branch to equal `origin/master`; it requires the selected
revision to be reachable from `origin/master`, the tracked tree to be clean,
and the working tree's `inventory/`, `units/` and `render/` to match the
selected revision. A dirty tracked tree, an unpushed revision, a missing
`origin/master`, or a working tree that differs from the selected revision
fails before any host is contacted. Local helper commits stay out of the
recorded revision. The plan identity also carries the implementation digest, so
a dirty `tools/iac/` tree invalidates a plan even when the requested revision
still resolves. Drill evidence carries the running implementation revision and
the same tools digest; a record from another implementation fails the cutover
even when its desired inputs otherwise match.

### Preconditions

- The scope is a deployment scope with `production_apply = true`.
- A real-mode recovery evidence record matches this scope's implementation
  revision and digest, inventory, selected artifacts and configuration, and it
  records a passing result for the scope. A missing, failed, aborted, local-mode
  or mismatched record fails before any host is contacted. The cutover report
  names the evidence file it consumed. `usr` has no production apply and reports
  `drill: not required (no production apply)`.
- Every active resource in the scope still records both `legacy_writer` and
  `removal_item`. The cutover does not remove a legacy writer. The owner removes
  it after merging the delegation branch and confirming one deployment; IAC-15
  keeps it recorded with that outstanding action.
- Every host observation is at most 300 seconds old. A stale observation
  fails; the cutover does not reuse an earlier `.work/obs/` snapshot.
- The plan has no changes. The helper reports the changes and does not call
  `apply`. `tools.iac.apply` independently refuses a non-empty plan.

### Process filter

The filter is derived from committed facts, never from the live process list:

1. Read every `*.openrc` file under `units/<scope>/` and `render/<scope>/`.
2. Take each `command=`, `command_args=`, `agent_args=` and `qemu=` assignment.
   Multiple argument assignments in one unit are alternatives. Tokens with
   shell expansions are dropped.
3. Keep distinctive tokens: executable and configuration paths, `--name`
   values, `HostKeyAlias=` and `UserKnownHostsFile=` values, loopback tunnel
   endpoints, and qemu disk or ISO basenames. Generic wrappers (`/bin/sh`,
   `/bin/setpriv`, `/usr/local/bin/docker`, `/usr/bin/docker`, `/usr/bin/ssh`)
   are dropped.
4. Map a unit to a resource when its file stem equals the resource name, is the
   resource name without a `stuff-` prefix, is the resource name's dot-suffix
   prefix (`stats-node` for `stats-node.main`), or is `native` for a
   `stuff-native.*` instance.
5. A process matches a rule when every retained token is present in its
   arguments. The capture keeps every process matching any rule. A service
   resource must have at least one matching live process or the cutover fails.

Typical scope filters:

| Scope | Filters |
| --- | --- |
| edge | four docker units: `--name stuff-edge`, `stuff-dns`, `stuff-identity`, `stuff-tunnel`, with their image and configuration paths |
| stats | Stats agent and observer paths, the direct-proxy container name and image, the SSH tunnel endpoint and key paths, the recovery-VM qemu path with `stats.qcow2`, and both watchdogs |
| stuff | store container names and images, registry node path, replica-sync script, both tunnel endpoints, the primary-VM qemu path with `os.qcow2`/`data.qcow2`, and its watchdog |
| discover | no OpenRC units; the identity is the observed container name and `started_at` for production, preview and wine |

The capture command is `ps -eo pid=,lstart=,args=` over `tools.iac.transport`.
Alpine BusyBox `ps` does not implement `lstart`; on those hosts the helper
falls back to `/proc/sys/kernel/random/boot_id` and field 22 of each
`/proc/<pid>/stat`, producing the same stable start identity. The cutover's own
`ps`, SSH and observation commands match no unit rule, so they are not compared;
a service whose unit facts match is always compared.

Containers use `containers[].started_at` from the observation and require the
same container set. Service state and boot identity are compared too. A
disappeared PID, a new PID, a changed start time or arguments, a changed
container start time, a changed service state, or a changed boot id fails the
cutover. If the filter is ambiguous the helper names the resource and category
and stops; the filter is corrected from committed unit facts, never by
accepting a changed PID.

### Receipt

The only production effect is the empty-plan apply, which writes one
`no-change` receipt under `~/.local/state/iac/receipts/`. The helper verifies the
receipt's schema, scope, revision, plan digest, identity digest, resource list,
`no-change` outcome and timestamp. Observations and plans stay under `.work/`;
neither is committed. The report records the evidence file that supplied the
drill claim, so a receipt is never paired with an unrecorded drill.

### Failure summary

| Condition | Result |
| --- | --- |
| Scope has no production apply (`usr`) | Reports `no production apply`, `verification: none`, `drill: not required (no production apply)`; no evidence read, observation, apply or receipt |
| Evidence file absent, unreadable or wrong schema | Fails before contact, naming the file |
| Evidence from a failed, aborted, local-mode or gate-failed drill | Fails before contact |
| Evidence implementation revision or digest, inventory, configuration, selected artifacts or renderer differs | Fails before contact |
| Evidence omits the scope, its identity or its rollback result, or a result failed | Fails before contact |
| Evidence omits an input state or an omission for a non-verified input | Fails before contact |
| Revision unpushed, dirty tree, inventory drift, missing `origin/master` | Fails before contact |
| Missing legacy writer or removal item | Fails before the plan |
| Stale or future observation, or one past the plan's bound | Fails before the plan |
| Non-empty plan, including a stopped service or absent container | Reports each change; no apply |
| Changed container image, image ID, configuration hash, transport, rendered byte, selected artifact or implementation identity | Identity mismatch; no apply |
| Missing process/container or live filter ambiguity | Fails before apply |
| Apply receipt missing or inconsistent, including a changed identity digest | Fails after apply |
| Any PID, start time, service state, container or boot identity change | Fails after apply |

`make check` covers the parsers, filter derivation, revision rules, freshness,
legacy-writer check, plan-identity binding for desired inventory, rendered
configuration, selected artifacts, observed facts, implementation identity and
revision, the empty-plan receipt, drill-evidence binding and every evidence
failure with fixtures; it contacts no host. It also covers ownership-record
fields and monotonic states, the no-change-versus-exercised distinction, the
legacy-writer retention rule, the deploy entry-point table, a bypassed entry
point, and the deterministic usr projection.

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
