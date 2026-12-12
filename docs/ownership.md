# Deployment ownership

`iac` selects and verifies the immutable Discover artifact, selects the
disposable target, invokes the application's own activator, verifies the
installed bytes and behavior, and records a receipt. The application keeps
build, packaging, schema, protocol and atomic activation, swap, drain and
rollback. The separate Stats receiver operation has exercised production
deployment and rollback through Threadripper.

## Transition state

`inventory/ownership.toml` is the authoritative transition record. Inventory,
parity, delegation and an exercised operation are separate states; the highest
state is reported only when every lower state holds. Each record names its
evidence references, never a secret value.

| Scope | Inventoried | Parity | Delegation | Exercised | Highest |
| --- | --- | --- | --- | --- | --- |
| edge | yes | yes, no-change cutover receipt | yes | no | delegated |
| stats | yes | yes | yes | yes | exercised |
| stuff | yes | yes, no-change cutover receipt | yes | no | delegated |
| discover | yes | yes, no-change cutover receipt | yes | no | delegated |
| usr | yes | yes, rendered bytes | yes | no | delegated |
| inventory | yes | no | no | no | inventoried |

Parity for edge, stats, stuff and discover is the no-change cutover receipt at
`20261201T000000...` and proves continuity, not deployment ownership. usr parity
is `render:usr`, the committed policy and setup configuration bytes; the control
scope has no production apply. The separate
`operations.discover-iac-preview` record is the one exercised operation: scope
`discover`, `production = false`, `exercised = true`, evidenced by the deployment
and recovery receipts in `~/.local/state/iac/` and this document. The recovery
receipt is `20261201T003951612914Z-discover.json`; the current deployment receipt
is `20261201T002352139219Z-discover.json`; the rejected-candidate rollback is
`20261201T003959419386Z-discover.json`. A no-change receipt never sets
`operation_exercised`.

`iac stats-deploy --check` reads the production receiver through the inventory
runner. `make stats-deploy` in Stats builds the artifact and passes its archive,
source revision, and activator to IaC. On December 3 IaC deployed
`0e8ef0ad19b0`, restored `6b59676ee407`, then redeployed `0e8ef0ad19b0`.
The three receipt IDs are recorded in `inventory/ownership.toml`.

Threadripper owns the canonical DNS address and both Stats HTTPS listeners.
The listener on port 18467 accepts application-event and deployment-marker
POSTs. Lisa's Workerd bridge uses a scoped egress rule for that listener.
The shared Lisa ingress has no Stats site, and Lisa's old Stats proxy and SSH
tunnel are retired. Lisa continues to run its host telemetry agent.

Legacy writers for remaining operations stay recorded with their removal items.
The hosted check workflow is red before
`make check`: its pinned sibling checkout fetches the private
`joshuarli/discover` repository anonymously and exits 128. `docs/report.md`
records that blocker; the local gate passes.

## Deployment contract

A `guest_ssh` host can omit `jump` when its SSH runner is its placement
host. In that case the runner connects directly to its loopback forward
using the inventory's pinned guest host key.

A deployment record is committed under `inventory/deployments/`. Each file
carries `schema = 1` and one or more `[[deployments]]` tables. Every field is
required and unknown fields fail:

| Field | Meaning |
| --- | --- |
| `id` | `scope/name`, matching the record location |
| `scope`, `host` | An existing scope that contains an existing managed host |
| `mode` | The activator mode; only `iac-preview` is accepted |
| `container` | The target container name |
| `port` | The loopback port published by the target |
| `installed_root` | The target root, under `/home/<user>/.work` |
| `staging_root` | The upload and extraction root, under `/home/<user>/.cache` |
| `worker_name` | The expected `wrangler.json` name |
| `health_host` | The `Host` header the target answers on |
| `image` | The pinned bootstrap image; the activator reuses it for updates |
| `user` | The container user; `65532:65532` |
| `disposable` | Must be `true` |

The committed record is `discover/iac-preview`: scope `discover`, host `lisa`,
container `discover-iac-preview-workerd`, port `18466`, installed root
`/home/josh/.work/discover-iac-preview`, staging root
`/home/josh/.cache/discover-iac-preview`.

`tools/iac/ownership.py` derives the application layout from the installed
root: releases under `releases/<mode>-<release>`, configuration under
`config/<mode>/wrangler-<release>.json`, state under `state/`, and locks under
the activator's own `run/` directory. It never reimplements the activator.

## Artifact descriptor

The application produces an `artifact.json` beside its archive. `iac` requires
schema 1 and rejects unknown keys. The descriptor must carry:

- `scope`, `mode`, `host`, `container`, `port` and `root`, all equal to the
  deployment record.
- `source_revision` (40 lowercase hex) and `release` (12 lowercase hex and the
  revision prefix).
- `artifact.path`, `artifact.sha256` and `artifact.bytes` for the archive.
- `tree_sha256` and `files`, one entry per regular file with `path`, `mode`,
  `sha256` and `bytes`.
- `worker_prefix` (`worker`; a trailing `/` is accepted and normalized), the
  `activator_sha256`, `descriptor_sha256` and `runtime_sha256` digests.
- `environment.vars` and `environment.secrets`. Secret values never appear:
  a variable named in `secrets` cannot appear in `vars`, and a secret-shaped
  variable name outside `secrets` fails.

The tree digest is the SHA-256 of the newline-joined lines
`<mode> <bytes> <sha256> <path>` in path order. The archive must hold exactly
the manifest files, with no absolute paths, parent components, symlinks,
hardlinks, devices or duplicate members. Each member's digest, size and mode
must match; `activate.mjs`, `serve-config.mjs`, `wrangler.json`, `workerd` and
at least one `worker/` file must exist; the three recorded digests must match
their files; `wrangler.json` must name the target worker and carry the
artifact release, `workerd` runtime and `iac-preview` space.

This module implements the iac side of that contract. The discover
`discover-preview` branch emits `files`, `worker_prefix` and the tree digest
formula above, and its `iac-preview` mode uses port `18466`; the real descriptor
is accepted by `load_artifact` and `verify_artifact`. Its archive contains the
pinned linux-amd64 runtime and the CA bundle the disposable container needs. The
branch is local and unpushed, and `3b90d9219924` is not on `origin/main`, so the
demonstration is reproducible from that local branch rather than a published
revision.

## Resolution and refusal

Every resolution runs before any host contact. `iac` fails a target unless all
of these hold:

1. The deployment record loads, names a known scope and host, and the host is
   managed and a member of that scope.
2. `disposable` is `true` and the mode is not `production`, `preview` or
   `wine`; only `iac-preview` is accepted.
3. The container is not the name of any inventory resource with
   `apply = true`.
4. The installed root is an absolute path under `/home/<user>/.work`, the
   staging root under the same home's `.cache`, and they differ.
5. The descriptor target equals the record, and the archive, manifest, tree
   digest, required files and environment all verify.

A production scope is still refused unless the disposable record is exact:
`discover` has `production_apply = true`, but only `iac-preview` with the
committed root, container, port, image, user and worker name passes.

## Execution

Run one deployment and its read-only verification with:

```
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact --check
```

`--artifact` accepts the artifact directory or its `artifact.json`. The target
record is committed, so a deployment cannot select another host, container, port
or root. `--state` changes the receipt directory.

1. Read the target container with `docker inspect`. On update, the image and
   user must already match the record; a mismatch fails before any upload.
2. Create a unique run directory under the staging root, stream the archive
   there over SSH (`umask 077; cat > <path>`), and re-check its SHA-256 and
   byte count on the host.
3. Extract it into a unique `stage` directory, reject any non-file entry, and
   recompute the tree digest with the record formula.
4. Run `node <stage>/activate.mjs iac-preview <release> <stage>` with the
   host's elevation (`doas -n` on lisa). The activator performs its own
   bootstrap, stop, rename, start, health wait and rollback.

## Verification

After activation, and again from the read-only `verify` path:

- The target container exists, is running, and has the record image and user.
- Mounts are exactly `/app` (release, read-only), `/app/wrangler.json`
  (config, read-only), `/state` (read-write), the application CA bundle at
  `/etc/ssl/certs/ca-certificates.crt` (read-only), plus `/tmp`; no
  `serve.capnp` mount appears.
- The restart policy, loopback port binding and `discover.release` label match.
- The release path and config path are the derived paths for the release.
- Every `worker/` file matches its digest and size in path order, with the read
  bits the activator grants; `workerd` matches the recorded runtime digest,
  size and mode `0755`; the CA bundle matches the artifact; the release
  `wrangler.json` is the empty placeholder; the installed config names the
  target worker, release, runtime, environment and space.
- `/healthz` returns `ok: true` and the artifact release; a `name` field, when
  present, must be the target worker name.

## Receipts

`deploy` writes one atomic JSON receipt under
`~/.local/state/iac/deployments/` for every attempt, including failures. The
receipt records:

- `schema`, `started_at`, `finished_at`, `scope`, `host` and the full `target`.
- `source_revision`, `release`, `artifact` path/sha256/bytes/tree digest and the
  activator digest.
- `before` and `after` container facts and release, `health` facts, and the
  installed release/config paths, worker count and installed worker tree
  digest.
- `cleanup`: the staging run directory and whether it was removed, with the
  error when it was not.
- The exact command argument vector and the elevation used.
- `result`: `deployed`, `failed` or `rolled-back`, and every error.

No environment value, secret name value, process argument containing a secret
or configuration content enters a receipt. On any failure `deploy` writes the
receipt and raises `DeploymentFailed`; only a fully verified run reports
`deployed`.

## Resolution, activation, verification and recovery

These are separate proofs. Artifact resolution proves the inputs iac selected;
activation proves the application installed them; verification proves the
installed bytes and `/healthz` match the selected release. None of them proves
recovery. A receipt advances deployment ownership only: it does not prove a
backup, a restore, a rejected candidate or rollback of application state.

## Recovery proof

`iac deploy ... --recovery` proves recovery after the deployment has installed
the selected release. The proof is effectful: it bootstraps an operator
credential, changes the launch gate, runs the application's logical
export/restore command through a tunnel, deploys a deliberately invalid
candidate, and restarts the target. `--check --recovery` is the read-only
counterpart; it checks the latest receipt and the installed release and never
bootstraps, runs the application command, uploads a candidate or restarts.

```
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact --recovery
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact --recovery --check
```

`--token FILE` names the bootstrap token; without it, `bootstrap-token` beside
`artifact.json` is read. The file must hold exactly 64 lowercase hex
characters with no trailing newline. The value is passed to the remote scripts
on stdin and to the application command in
`DISCOVER_RESEARCH_OPERATOR_TOKEN`; it never enters a receipt, a command line,
a log or an error. `--app-root DIR` and `--recovery-command COMMAND` select the
application checkout and command; their defaults are `~/repos/discover` and
`make iac-preview-recovery`.

The proof follows this order:

1. Verify the selected artifact against the deployment record and read the
   token. No host contact happens before these checks pass.
2. `POST /api/v1/operator/bootstrap` with the token as the bearer credential.
   The response is the credential summary; the token remains the credential
   for the later requests. No credential secret is recorded.
3. `GET /api/v1/operator/status`, then write the launch gate to the opposite
   of its current value with a unique idempotency key and, when the status
   carries one, the current `dataEpoch`, and read the status back. This is
   iac's independent write/read check; the application command performs its
   own gate work.
4. Open an SSH local forward from `127.0.0.1:<port>` to `127.0.0.1:<port>` on
   the target and run the application command with
   `DISCOVER_RESEARCH_URL=http://127.0.0.1:<port>`,
   `DISCOVER_RESEARCH_OPERATOR_TOKEN` and `WORK` set to a scratch directory.
   The forward and scratch directory are removed afterwards, including on
   failure.
5. Read the status again and require the live gate to equal the final gate the
   command reports. The receipt keeps the export job id, manifest hash, row
   and chunk counts, gate before/after, restore target, restore verification
   and omitted-step list; the command's other output stays out of the receipt.
6. Build an invalid candidate from the verified base artifact: copy every
   member, corrupt the file `wrangler.json` names as `main`, set a distinct
   12-hex release and matching source revision, set `RELEASE` in
   `wrangler.json`, and recompute the manifest, per-file digests, tree digest,
   archive digest and size, descriptor digest and `environment.vars.RELEASE`.
   The existing artifact verifier must accept the candidate locally.
7. Run `ownership.deploy` on the candidate. The real activator must reject it
   and roll back; the deployment receipt must say `rolled-back`, the active
   release must be the base release, the container start time must differ from
   before (proof the container was cycled), and a fresh verification must show
   the base release healthy. An activation failure that leaves the container
   untouched with the same start time is `failed`, never `rolled-back`.
8. Read the status and gate after rollback, run `docker restart` on the target,
   wait for `/healthz` to report the base release, verify the installed bytes
   again, and read the gate after the restart. The gate value the command
   reported must survive the rollback and the restart.
9. Write one atomic receipt under `<state>/recoveries/` with the result
   `recovered` or `failed` and every error. A non-`recovered` result raises and
   the CLI exits non-zero.

The application command must print one JSON object, on its own line if it also
prints logs. The canonical shape is:

```json
{
  "export": {
    "job_id": "export-20261130",
    "manifest_hash": "<64 lowercase hex>",
    "rows": 1170,
    "chunks": 47
  },
  "launch_gate": {"before": "closed", "after": "open"},
  "restore": {"space": "replacement-20261130", "verified": true},
  "omitted": []
}
```

The parser accepts the documented aliases for these fields (for example
`jobId`, `manifestHash`, `row_count`, `chunk_count`, `gate_before`,
`gate_after`, `target`, `restore_verified`) and ignores extra non-secret
fields. It also accepts the app's current report shape, where `restore` carries
`verification.epochMatches`, `manifestRows` and `restoredRows` instead of a
single boolean, and where `omitted` lists the unavailable `pitr-drill` with the
logical-restore reason; that entry is recorded as a method note, not a coverage
omission. A restore target must start with `replacement-`; a missing job id,
manifest hash, row or chunk count, invalid gate, unverified restore, or any
other omitted/skipped step fails the proof. The PITR drill itself is not used:
this runtime answers `503` for `POST /api/v1/operator/drill/pitr`, so recovery
is the application's logical export and restore.

`iac` does not reimplement the export, restore or activation. It starts the
application command and validates its report; the application owns the logical
snapshot format, the replacement space, the restore verification and the
rollback.

### Demonstrated path

On 2026-12-01 the disposable Lisa target was installed from absent at
`e0e76039f467` and updated through `28f48a679877`, `ae1349e06ed4` and the
current `3b90d9219924`
(`~/.local/state/iac/deployments/20261201T002231728708Z-discover.json`). It was
then reinstalled from absent at `3b90`
(`20261201T002352139219Z-discover.json`) and twice more; the receipts also keep a
failed first install and the rejected candidate. The target root, container name
and port stayed fixed; production Discover containers and their start times did
not change.

The recovery run at
`~/.local/state/iac/recoveries/20261201T003951612914Z-discover.json` recorded:
bootstrap 200; export `backup-1796085595634`, manifest
`66f64ac7b098627f287aa9b290ded4666290b257bc681e63e66e984b02dafcf9`, 20 rows and
1 chunk; launch gate `closed` to `open`; restore into
`replacement-iac-0a693f82` with 20 of 20 rows and `epochMatches`; the invalid
candidate `0477621bc67c` rejected by the real activator and rolled back to
`3b90d9219924` (`20261201T003959419386Z-discover.json`); a container restart
with the same release healthy; and the gate still `open` after the rollback and
restart. The token value is absent from the receipt. Production and the live
preview/production/wine instances were not touched.

### Recovery receipt

The receipt carries `schema`, `started_at`, `finished_at`, `scope`, `host` and
the full `target`; the base `artifact` release/sha256/source revision/tree
digest; the token path only; the bootstrap result; status and gate reads
before, after the gate write, after the command, after rollback and after
restart; the command's normalized export/restore/gate facts; the candidate
release/source revision/archive digest/bytes/tree digest/descriptor digest and
corrupted file; the rollback receipt path, result and release; the after
rollback and final verification; the restart command and container start
times; `result`; and `errors`.

`verify_recovery` checks the receipt's schema and internal consistency, the
rollback receipt, the selected artifact and the current installed release and
health. It does not re-read the live gate: doing so needs the operator token
and a bootstrap, which is effectful. The receipt's gate reads are the evidence
that the gate persisted; the live deployment and health are re-checked on
every read-only run.

## Canonical deploy contract (LIFE-2)

`tools/iac/deploy.py` is the canonical deploy and artifact contract. Schema 2
descriptors carry `workload`, `environment`, `kind` (`native` or `container`),
`source_revision`, `release`, a relative-path `archive` with digest and bytes,
a `tree_sha256` over the file list, a kind-specific `entry` (an executable in
the file list for native, a digest-pinned image and user for container),
`values` with `vars` and secret-name-only `secrets`, and `built_at`. No
workerd, release-file, runtime-name or secret-name set is required. Targets
are typed `workload:environment@host` triples with an explicit disposable
flag, resolved against the inventory: the workload must name one authority,
the host must be managed and serve the workload, and production must not be
disposable. Binding checks descriptor-to-target equality, archive digest and
bytes, and observation freshness before any contact; all of them are pure.

Schema 1 stays the explicitly versioned legacy workerd contract served by
`tools/iac/ownership.py` for the exercised disposable Discover preview path.
Each loader refuses the other schema by name. The `discover-preview`
deployment record is unchanged. Migration of that record and its descriptors
to the canonical contract rides with the container convergence lane (LIFE-6);
the shared lifecycle engine (LIFE-3) consumes the canonical contract.

## Shared lifecycle engine (LIFE-3)

`tools/iac/lifecycle.py` is the one lifecycle implementation on the canonical
contract. It resolves a typed target, binds the descriptor, checks observation
freshness and archive identity before any contact, then holds a target-side
lock, stages and tree-verifies the archive, installs the release tree, writes
unit and config files atomically, enables and restarts OpenRC services,
probes readiness, prunes to the retained releases, and emits deduped markers
from a local outbox. A failed activation rolls back to the previous retained
release and re-probes; a failed rollback is reported as `rollback-failed`, not
hidden. A no-op never restarts; a drifted service with an unchanged release
is restarted and reported `recovered`. Markers stay pending across a telemetry
outage without touching the healthy deployment. `tools/iac/deploy.py` stays
the pure contract; the engine imports it and adds no second validator.

Proven 2026-12-12 on a disposable local Alpine 3.21/OpenRC container through
the new `docker` transport, with a synthetic native workload: first deploy,
byte-identical no-op with an unchanged service pid, upgrade, failed-health
rollback, explicit rollback, retention, lock contention, marker outage and
retry dedupe, contact loss and same-run resume. The proof found and fixed two
real portability defects before any production use: busybox `mv` follows a
symlinked `current` directory instead of replacing it, so the engine swaps the
link with `rm` plus `ln -s`; and `ls -1t` ordering is unreliable for
retention, so installs append to a target-side order file the prune reads.
Unit coverage lives in `tests/test_lifecycle.py` (fake target) and
`tests/test_transport.py` (docker command shape); existing Discover and Stats
suites stay green.

## Tansu end-to-end (LIFE-4)

`inventory/workloads/tansu.toml` is the committed desired state for the
production Tansu workload: both OpenRC units, both `conf.d` files, the
release-aware probe and retain 5, byte-matched to the live units on lisa.
`bin/iac` exposes the canonical `deploy` and `rollback` commands on that
contract, covered in `tests/test_cli.py`. The engine adds snapshot
export/import around the same lock, stop, digest-check, start and probe
sequence, so a substituted backup is rejected before the service restarts.

Rollback restores config as well as the release. The disposable proof caught
the gap: a release whose config moved the service port rolled back to the
prior release but left the changed config behind, so the post-rollback probe
kept failing. Deploy now records the prior content of every changed config
file in the run journal and the rollback path restores each one before
restarting services; explicit rollback reuses the same backup when the run
journal carries it.

Proven 2026-12-12 on a disposable local Alpine 3.21/OpenRC container through
the `docker` transport, using the actual Tansu binary built at three separate
source revisions plus synthetic vault data: first deploy, byte-identical
no-op with an unchanged daemon pid, upgrade, failed-health rollback with
config restoration, export, data-loss import recovery, marker outage and
retry dedupe, lock contention and explicit rollback. Snapshot commands run
as the service user and the restore spec recreates the data directory with
service ownership first; a root-run restore leaves root-owned files the
daemon cannot write.

Deployed 2026-12-12 through the canonical contract on the owner's grant. The
live release's binary and redirect were copied into a schema-2 artifact
(digests `59e43f70…` and `5c7c11a4…`); both units and `conf.d` files matched
the committed bytes. The deploy installed `releases/589dbf20d3cb` with the
same binary, restarted both services and passed the release-aware probe. A
repeat was an exact no-op with an unchanged pid. The first run exposed a
retention ordering defect that deleted the previous release; it is fixed in
`b521c61` with a regression test, and the previous full-revision release was
restored from the verified artifact. The Tansu-side deletion branch
`life-4-iac-prep` is merged to `master` (`448545c`); with the app writer
retired, the ledger records `iac` as the only writer for both units.

## Second native consumer (LIFE-5 design review)

The second consumer is agentctl-node on threadripper. Its writer
(`apps/node/deploy/deploy-host.sh`) already keeps a release tree with a
`current` symlink, retain-and-rollback semantics, and a hub-observed probe, so
the migration is a change of invoker, not of shape. Agent Mail Hub is
deferred: it has no source checkout and its writer is unknown, and migrating
it blind risks a live service; the owner locates its source first.

No engine change. The artifact is a prebuilt self-contained tree (workspace
sources plus production dependencies packed for the target) so the existing
stage/verify/install path is reused byte-for-byte; target-side package
installation is not added to the engine. The probe stays a target-side
command: service status plus a listener check parsed from the node's READY
line, with the release embedded per plan. The 0600 credential files and the
state directory stay outside the release tree and outside managed config; the
stable launcher wrapper keeps resolving `current` itself, so a release swap
needs no unit change. Retention stays 3 to match current behavior. Deletion is
measured against `deploy-host.sh` and its callers.

Proven 2026-12-12 on a disposable local `node:26-alpine` OpenRC container
through the `docker` transport, using the actual agentctl workspace closure
packed from two revisions and synthetic loopback credentials: first deploy
over a stale same-release tree, byte-identical no-op with an unchanged node
pid and an untouched release directory, upgrade, failed-health rollback,
explicit rollback, backup export, data-loss restore, marker outage and retry
dedupe, and lock contention. The artifact pack excludes pnpm's
`node_modules/.modules.yaml` and `node_modules/.pnpm-workspace-state-v1.json`,
which carry build-machine paths and timestamps nothing reads at runtime.

The proof found two engine defects before any production use. An existing
release directory was trusted from the previous run's journal instead of
verified, so a same-release tree rebuilt with different bytes failed
deployment; the interim fix then re-extracted the release on every new run,
which rewrote a live release under a running service while the receipt said
`no-op`. The engine now verifies an existing release tree before reuse,
reinstalls and restarts when the bytes differ, and reports that activation as
`deployed`; a verified tree is the no-op path and is left untouched. Both
behaviors are covered in `tests/test_lifecycle.py`. The proof's readiness
command also waits for the restarted process's listener instead of accepting
the previous READY line, which a first deploy raced.

The app-side prep branch `life-5-iac-prep` (pushed) deletes
`apps/node/deploy/deploy-host.sh` (50 lines of target-side install, switch,
restart, hub-generation probe, rollback and retention) and adds
`packaging/tree/build.sh` plus its in-container step (39 lines) for the
self-contained Alpine/musl tree. The net script change is a deletion of 11
lines; the lifecycle moves to the shared engine. `install-service.sh` stays
as the portable launcher and unit bootstrap, and `docs/operations.md`
delegates release selection to `bin/iac deploy` and `bin/iac rollback`. The
branch is merged to `main` (`a3d4cc6`); `f8b971d` adds the workerd activator.

Handed over in production on the owner's grant: the live `89216b431926` tree
was copied into a schema-2 artifact and a canonical deploy was an exact no-op;
the service, container and pid were untouched. An upgrade to the branch head
(`a3d4cc6`) installed and restarted, then failed the hub uplink; the engine
rolled back to the healthy `89216b4` release. Main contains a breaking
protocol change (`c800226`), so a node upgrade needs a matching hub
deployment; that upgrade is parked with that cause. With the merge in place,
the ledger records `iac` as the only writer for `agentctl-node`.

The workerd container transferred separately on 2026-12-12. Its live release
`f1189d8a1dc7` was copied into a schema-2 artifact with the Debian bootstrap
image and UID/GID 65532; `packaging/workerd/activate.sh` installs the release
under `/opt/agentctl-workerd/releases`, keeps the private `serve.capnp`,
control-plane state and loopback port 18465, waits for the release-aware
health endpoint and restores the previous container on failure. The canonical
deploy was an exact no-op with an unchanged container id and start time, and
the activator's own no-op path was exercised first. The ledger records `iac`
as the writer; the manual procedure is now recovery guidance, not a writer.

## Container and workerd convergence (LIFE-6 design review)

Recorded 2026-12-12. The next backend is the container/workerd class:
Discover's three modes, `agentctl-workerd`, `nanoshop-native` and the edge and
Stats containers. The schema-1 `tools/iac/ownership.py` already stages,
digests, tree-verifies, invokes the application activator, checks the
container and health, and writes a receipt for the disposable Discover
preview. That is the primitive to generalize; it is not a second engine to
keep.

The split repeats the native one. iac owns target selection
(workload/environment/host), canonical descriptor binding (digest-pinned
image, user, archive, tree, source revision), staging and tree verification
over the existing transport, the per-target lock, receipts and journals,
retention bookkeeping, the readiness and functional probe, the marker outbox,
and the rollback decision and evidence. The application keeps a narrow
activator: Discover's `activate.mjs` keeps the container stop, rename, start,
mount, Durable Object, R2, asset and namespace checks and its release health
contract; Nanoshop's `activate_linux.sh` keeps its image and container
identity checks. Both receive explicit typed inputs (mode, release, stage) and
report normalized results. No activator selects hosts, artifacts,
credentials, ingress or rollout policy, and iac never reimplements the
activator.

A container environment carries record data for the container name, published
loopback port, health host, install root, staging root, activator path and the
mount destinations and source prefixes it may accept. The canonical schema-2
descriptor carries the immutable image digest and user; no Discover-specific
required field enters it. After activation iac verifies the running
container's name, image, user, mounts and probe against the record and
descriptor; an app hook may add the storage, Durable Object, R2 and asset
identities only it can inspect. State rollback stays with the activator or a
declared successful restore; iac never silently replaces a container and
calls it a rollback.

The migration order is:

1. Add the container environment fields and the canonical container
   descriptor path, then one container backend in `lifecycle.py` that reuses
   staging, verification, locking and receipts; the native path stays
   unchanged.
2. Migrate the disposable Discover preview first: same artifact, parity, an
   exact no-op, failed-activation rollback and the exercised recovery path
   through the shared engine, then delete the schema-1 `iac-preview`-only
   path.
3. Transfer Discover production and wine, then `agentctl-workerd` and
   `nanoshop-native`, each with its own record, probe and authorized window.
   Production transfers stay grant-gated; the preview proof is not evidence
   for them.
4. Remove the direct `sh deploy/workerd/deploy.sh lisa wine` bypass, the
   census's second direct entry point, only after the wine transfer, and
   retire the app deploy scripts that remain.

Tests cover malformed and ambiguous container descriptors (image pinning,
user, an executable field), target substitution (container, image, user,
port, host, environment), tree and mount identity, a wrong image rejected
before contact, activator failure with rollback evidence, a no-op without
restart, probe failure, lock contention, interruption and retry, and one real
disposable container cycle with the actual workerd artifact.

Implemented 2026-12-12 in `tools/iac/deploy.py` and `lifecycle.py`:
`ContainerDesired` and the workload fields, `ContainerPlan` and
`deploy_container`, with the tests above in `tests/test_deploy.py` and
`tests/test_container.py`. The live disposable preview migrated on its own
record (`inventory/workloads/discover.toml`, environment `iac-preview`): the
artifact was rebuilt from the deployed source revision `3b90d9219924` and its
activator digest matched the installed one; two canonical deploys were exact
no-ops with an unchanged container id and start time; the legacy read-only
verify still passed; and a deliberately broken candidate (`deadbeefcafe`)
failed the real activator and was rolled back to the same container and
healthy release, with the candidate release and config removed. The first CLI
deploy attempt exposed a timestamp-format defect that made every CLI deploy a
stale observation; it is fixed in `c065975` with a CLI test.

The remaining Discover modes then migrated on their own records with the
canonical activator: `preview` (`2d5966d44f45`), `production`
(`784137fa5640`) and `wine` (`5cdec3e4639a`). Each artifact was built from the
live release tree at its full source revision plus the canonical activator,
tree-verified on the target, and deployed with `--allow-production`; each was
an exact no-op with the live container id and start time unchanged. The
production and preview modes retain their `serve.capnp` and Stats binding;
wine has no Stats mount. The direct `sh deploy/workerd/deploy.sh lisa wine`
mode is removed on the `discover-preview` branch (`e953e53e`), so wine can no
longer bypass the inventory check; the branch is pushed and is not merged to
`main`.

`agentctl-workerd` and `nanoshop-native` followed. The workerd parity is an
exact no-op on `f1189d8a1dc7` with the private config, state and port
unchanged. Nanoshop's activator now accepts the digest-pinned image reference
rather than rebuilding a local tag from the release; its live image
`nanoshop-native@sha256:b8f042…` was pinned in the descriptor and the parity
deploy was an exact no-op with the container id and start time unchanged. The
container engine now resolves `{image_id}` from the selected image on the
target before activation, so a locally built image is passed as its real
image id.

Agent Mail Hub was the last source-unknown native service. Its source is
`usr/tools/mail/mail.py` with the `dotfiles/base/.local/bin/agent-mail`
wrapper; the installed file matched `usr` `685f50f5177e`. The canonical
workload installs that wrapper and source as a release tree, rewrites the
OpenRC unit to resolve `current`, and probes service status plus a TCP
connection to the tailnet listener. The production deploy installed
`685f50f5177e`, restarted the hub, and a repeat was an exact no-op with the
same service pid and listener. The ledger records `iac` as the writer.

The recovery-convergence and Stats/edge container transfers remain. Each
needs its own activator record, probe and authorized window; the parity
transfers above are not evidence for them.

