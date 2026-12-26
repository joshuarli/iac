# Deployment ownership

`iac` owns the release lifecycle of every transferred workload: target
selection, artifact selection and verification, installation, the atomic
switch, service and container activation, readiness, retention, rollback,
receipts and Stats deployment markers. One engine does this,
`lib/lifecycle.xsh`, on one contract, `lib/records.xsh`.
Applications own their source, build, packaging, schemas, runtime contract and
data migrations. A container application also supplies an activator that
`iac` invokes; `iac` does not duplicate it.

## Transition state

`inventory/ownership.toml` is the authoritative per-scope transition record.
Inventory, parity, delegation and an exercised operation are separate states.
A state is reported only when every lower state holds. Each record names its
evidence, never a secret value.

| Scope | Inventoried | Parity | Delegation | Exercised | Highest |
| --- | --- | --- | --- | --- | --- |
| edge | yes | yes, no-change cutover receipt | yes | no | delegated |
| stats | yes | yes | yes | yes | exercised |
| stuff | yes | yes, no-change cutover receipt | yes | no | delegated |
| discover | yes | yes, no-change cutover receipt | yes | no | delegated |
| usr | yes | yes, rendered bytes | yes | no | delegated |
| inventory | yes | no | no | no | inventoried |

Parity for edge, stats, stuff and discover is the no-change cutover receipt at
`20261201T000000...`. It proves continuity, not deployment ownership. usr
parity is `render:usr`, the committed policy bytes.
The `operations.discover-iac-preview` record is a historical exercised
operation of the removed schema-1 path; its receipts stay in
`~/.local/state/iac/`. A no-change receipt never sets `operation_exercised`.

The service ledger (`inventory/services/`) names one writer per live unit or
container. Every workload in `inventory/workloads/` has `iac` as its writer:

| Workload | Environment | Kind | Host | Live release |
| --- | --- | --- | --- | --- |
| tansu | production | native | threadripper | `00a1b8dc3ff2` |
| tansu-dev | dev (disposable) | native | threadripper | `00a1b8dc3ff2` |
| agent-mail-hub | production | native | threadripper | `685f50f5177e` |
| boss | production | native | threadripper | `6ae57995f435` |
| discover | production, preview, wine | container | threadripper | per mode |
| discover | iac-preview (disposable) | container | threadripper | `3b90d9219924` |
| nanoshop | production | container | threadripper | `59e87fb2b4e3` |
| stats | production | native | stats-recovery-vm (guest) | `3121f2890777` |
| stats | observer | native | threadripper | `3852cf2418bf` |

For all Discover modes, root runs the activator using the fleet Node
pin outside the user-managed PATH. Install `bin/node` and `LICENSE` under
`/opt/discover-workerd/node-v26.14.0-linux-x64-musl` from the mirror's
`current/node-v26.14.0-linux-x64-musl.tar.xz` after verifying SHA-256
`ef5f1552b595f6d76856934f92512460cfdd62035384e4677c79f7689ae3c141`.
The production Discover activator accepts only production, preview and wine.
Keep the disposable activator paired with its serve-config module in the
private recovery archive. Confirm the activator hash against the original
deployment receipt before using it.

Each transfer started with an exact no-op deploy of the live release, with
the process or container identity unchanged; the Stats receiver moved onto
the engine with its first real release (see [Stats](#stats)). Edge, Stuff,
host/VM and provider resources are not workloads yet.

## Workload record

`inventory/workloads/<workload>.toml` carries `schema = 2`, `workload`, and
one `[[environments]]` table per target. Unknown keys fail. Every
environment has:

| Key | Meaning |
| --- | --- |
| `name` | Environment name, unique in the record |
| `host` | A managed host that serves the workload |
| `disposable` | `true` only for a throwaway target; production is never disposable |
| `kind` | `native` or `container` |
| `probe` | Readiness: `command`, `expect`, `timeout` and optional `release_field` |
| `artifact` | Optional selection: `release`, archive `sha256` and `descriptor`, the SHA-256 of `artifact.json` |
| `account` | Native only, optional: `name` and `home` of the system user and group the services run as. Deploy and rollback create a missing one (`addgroup -S`, `adduser -S -D -H`, `/sbin/nologin`); an existing account is never changed |
| `secret` | Native only, optional array: `path`, `owner` (`USER:GROUP`) and `mode` (no access for others) of a file the host operator provides. Deploy and rollback create a missing parent directory as `root:GROUP` 0750, then refuse before staging while the file is absent or its owner or mode differs. iac never reads or writes the content |
| `marker` | Optional `service` that receives Stats deployment markers |
| `backup` | Optional application-state backup: `path`, `export`, `restore`, `timeout`, an optional `settle` run only after the restored release passes its probe, and an optional `keep`, the number of newest backups the local store holds (all of them without it) |

A native environment adds `root` (the release tree root), `services`
(OpenRC services restarted on activation), `retain` (releases kept), an
optional `[environments.restart]` table and
`[[environments.config]]` files (`path`, `mode`, `content`, rendered
from the record; secret values never appear, only references to files the
host already holds).

`[environments.restart]` replaces `rc-service SERVICE restart` wherever the
engine restarts the environment's services (activation, revert, interrupted-run
settlement, explicit rollback and the restart of a drifted service). Its
`command` must contain `{service}`, which becomes the shell-quoted service
name, and its `timeout` (1 to 3600 seconds) bounds the command; without the
table the restart is `rc-service SERVICE restart` with the 120 s default.
Enable, stop and start are never replaced, and container environments refuse
the table.

`restart_on_release` (boolean, native only, default `true`) set to `false`
is for config-only environments whose services never read the release tree;
loading a record whose config content references the environment's own
`<root>/current` path with it set to `false` fails. A
deploy or rollback whose config files are all byte-equal to the live ones then
switches `current` and probes without restarting the services (enable still
runs, and a drifted service is still restarted and reported `recovered`). Any
changed config file restarts the services as usual. A revert restarts only
when config was restored; a failed run that changed no config touches no
service, including a failed first install over identical config.

A container environment adds `mode`, `container`, `port` (loopback),
`health_host`, `install_root`, `staging_root`, `activator` (an argv
with `{mode}`, `{release}`, `{stage}`, `{image}` and `{image_id}`
placeholders) and `mounts` (the mount destinations the container may have).

The probe command may use `{port}`, `{health_host}` and `{release}`. With
`release_field`, the engine parses the probe's last output line as JSON and
requires that field to equal the expected release, so a stale process that
still answers cannot pass. Tansu probes `/api/v2/health` for `ok == true`
and its release; Discover compares `release`.

## Artifact descriptor

The application builds an archive and an `artifact.json` (schema 2) beside it:
`workload`, `environment`, `kind`, `source_revision` (40 hex), `release`
(its first 12), `archive` (relative `path`, `sha256`, `bytes`), `files`
(path, mode, digest and size of every file, or a `link`), `tree_sha256`
over the sorted file list, `entry` (`executable` for native; a
digest-pinned `image` and `user` for container), `values` (`vars` and
secret *names* only) and `built_at`. Unknown keys and the wrong schema fail.

The application does not write the descriptor itself. It builds a release tree
and runs `iac package WORKLOAD[:ENV] --tree TREE --out DIR --revision SHA`
with `--executable` (native) or `--image` and `--user` (container), plus any
`--var NAME=VALUE` and `--secret NAME`. The archive is reproducible: entries are
sorted, owned by root, dated zero and gzip-stamped zero, so the same tree and
revision give the same digest. Package refuses special files, setuid bits, links
that leave the tree, a kind that contradicts the workload record, and a
variable whose name looks like a secret (the check reads names only; values are
never inspected, so a secret must be declared with `--secret NAME`); it re-reads what it wrote through the descriptor
parser before returning.

`iac status WORKLOAD` runs the same account and secret checks read-only and lists
what a fresh host still lacks under `prepare`.

`iac deploy WORKLOAD --artifact DIR` verifies the descriptor and archive
digest, then copies both into a content-addressed store,
`~/.local/state/iac/artifacts/<archive sha256>/`, through fsynced temporary
files and an atomic rename. Importing an archive whose digest is already stored
keeps the stored archive and, when the descriptor differs (a rebuilt image
digest, say), atomically replaces the stored descriptor and says so on stderr.
Without `--artifact`, deploy uses the record's
`[environments.artifact]` selection from that store and re-verifies it,
including the descriptor digest: the image, user, values and files a deploy
acts on are bound by the selection, so a re-imported descriptor for the same
archive is refused until the selection names it. A
deploy of an artifact other than the committed selection succeeds and prints
a note to commit the selection.

## Operations

```sh
bin/iac status tansu
bin/iac deploy tansu --yes
bin/iac deploy tansu --artifact ../tansu/.work/release --yes
bin/iac deploy discover:iac-preview --artifact .work/artifact
bin/iac rollback tansu --yes
bin/iac rollback tansu 589dbf20d3cb --yes
bin/iac settle tansu --yes
bin/iac settle tansu --takeover RUN --yes
bin/iac backup tansu --yes
bin/iac restore tansu BACKUP_DIGEST --yes
```

`WORKLOAD[:ENV]` may omit the environment when the record has one.
Production targets need `--yes`; the check runs before any contact. A
deploy exits 0 when the result is `deployed`, `no-op` or `recovered`; a
rollback exits 0 on `rolled-back`. Every other result exits 1 and prints its
errors. Native and container workloads take the same commands.

Each run:

1. Reconciles the controller's cache with the lifecycle state the target keeps
   under `deploy/state/` ([recovery.md](recovery.md#controller-independent-recovery)),
   then settles any interrupted run of the target, but only once its original
   process is proven gone (see Interrupted runs).
2. Observes the live state (the `current` link and config digests, or the
   container id, start time and image), and re-checks it under the target lock;
   any change between observation and lock refuses the run.
3. Takes the target lock, `<root>/deploy/lock`, created with `mkdir` and
   holding the run id and its owner: the controller's host name and the path
   of the run's claim file. Run ids are `<UTC microseconds>Z-<8 hex>`, unique
   across controllers in the same second. A run that finds the lock held
   by another run fails without touching the target.
4. Stages the archive and verifies every file against the descriptor's tree.

A native deploy then installs `releases/<release>`, writes each changed
config file after journaling its previous bytes, switches `current`
atomically (`ln -s` to a run-specific name, then `mv -T`), restarts the
services and probes for the new release. A matching release and config is a
no-op that restarts nothing; an unchanged release whose probe fails is
restarted and reported `recovered`. A release id names one set of bytes: when
the engine's record of `releases/<release>` holds a different manifest than the
artifact and that directory exists, the deploy fails before staging and tells
the operator to build from a new revision. A retained directory whose bytes
match the record is verified and reused, or re-extracted if it was altered. Retention keeps the newest `retain`
releases, always including the current and previous ones; only releases the
engine recorded in `releases/order` are pruned, and any other directory under
`releases/` (a legacy install) is left untouched.

A container deploy stages the tree, resolves `{image_id}` on the target,
invokes the activator, then verifies the running container's name, image,
user, mounts and loopback port, and probes for the release. Verified stages
are retained under `<staging_root>/releases/<release>` so a rollback can
reinvoke the activator with the earlier stage and image. A release id names one
tree, image and user here too: a deploy whose release is already retained with
a different recorded tree, image or user fails before staging, and a
byte-identical redeploy keeps the retained stage and discards its own.

A failure after mutation reverts: the previous config bytes are restored, the
previous release is reactivated and probed, and the result is `rolled-back`
(exit 1 for a deploy). A `rollback` whose target fails its probe is reverted
the same way but reported `failed` with the probe reason (exit 1); the release
that was running stays live. A failed revert is `rollback-failed` and is never
hidden. A first install with no previous release reports `failed`: when a config
file existed before the deploy (an adopted hand-installed service whose old
config was just restored) the services are restarted, through the declared
`restart` if any, so the legacy service comes back; when no config existed
they are stopped.

### Interrupted runs

A run holds an exclusive `flock` on `<state>/runs/<run>.lock` from taking the
target lock until it releases it; the kernel drops the claim when the process
dies. Settling a run whose target lock is still held first proves the run's
process has stopped: in the same state directory the settling process must take
that claim itself, and on the same host it must be able to lock the claim path
the target lock names. A claim that is still held refuses the settlement with
"still active", so a second CLI process sharing the state directory cannot
mistake a running deploy for an interrupted one. A run owned by another host,
or by an owner the target lock does not record, is settled only by
`iac settle WORKLOAD[:ENV] --takeover RUN`, which the operator runs once that
controller has stopped. `iac settle` without `--takeover` settles what it can
prove and prints how the run settled.

`rollback` reactivates the previous release of the latest activation, or the
named release. It requires a verified release record (manifest, tree digest,
configuration and, for containers, image and user) from an earlier deploy on
this controller, re-verifies the retained tree on the target, and refuses
when the record is missing or the tree was altered. A->B->A produces three
activations with three distinct ids.

`backup` takes the target lock, confirms the observed state, runs the
record's `export` command (native services are stopped around it, so the
export is consistent; a container's command must be safe while it runs)
under `umask 077` and then sets the file to `0600`, reads the file's digest on the target, downloads it byte for byte into
`~/.local/state/iac/lifecycle/backups/<target>/<digest>` and checks the copy
against that digest, then probes the live release. With `keep`, storing a backup
drops the oldest ones past the limit. An export that fails stores nothing and
drops nothing.

The `tansu` and `tansu-dev` exports are also restore drills. While Tansu is
stopped, the export writes its canonical export of the live state, archives the
state, unpacks the archive, mounts the unpacked copy over the state directory in
a private mount namespace, and runs the same canonical export again. The backup
fails unless both exports are identical, so every stored Tansu backup has been
opened by the running release and read back whole. The canonical export covers
notes, their history, drafts, assets and settings; it does not cover passkeys,
client tokens or import records, which the archive holds but the drill does not
compare.

`restore DIGEST`
re-verifies the local copy before any contact, uploads it, refuses a target
copy whose digest differs, runs `restore` with services stopped, probes, and
only then runs `settle`. The records' restores move the replaced state to
`<dir>.iac-previous` and `settle` deletes it, so a restore that fails its
probe leaves the earlier state beside the restored one; the next restore
refuses until an operator moves it back or removes it.
A container whose probe cannot name its release because the application is
unhealthy is taken to run the release of the engine's newest activation on this
controller, so a restore can repair broken state; with no such record the
command refuses. Native targets always read the `current` link.
After a restart, both re-probe every 2 s within the probe's timeout.
Both release the lock on failure; a hard kill can leave services stopped and
the lock held, which the next run reports instead of overriding.

An interrupt (`SIGINT` or `SIGTERM`) stops the run and keeps its journal.
The next deploy or rollback of that target settles it: a run that reached a
healthy probe is completed, anything earlier is reverted from the journal. A
native journal is reverted only while `current` still names the run's release
or the release it replaced; when another controller has since moved `current`
elsewhere, nothing is reverted and the journal is closed as `superseded`, with
the reason in its receipt.

Local state lives under `~/.local/state/iac/lifecycle/`: the journal
(`<target>.json`), release records (`releases/<target>/<release>.json`),
activations (`activations/<target>.json`) and receipts
(`<target>.<run>.receipt`). `status` reads it with the live release and
health.

## Stats markers

Each healthy activation queues one marker: id `<environment>:<host>:<run>`,
version (the release), message and activation time. An environment with
`[environments.marker] service = NAME` posts it to
`<origin>/ingest/services/NAME/deployments`, where the origin comes from
`inventory/shared/stats.toml`. The bearer token comes from
`~/.config/iac/stats/NAME-deploy.json` (mode 0600; `deployToken` and
`hostIds`), which is never committed or logged. Markers are posted in
order. An outage or a 408/429 keeps the marker pending for the next run.
Any other 4xx marks it rejected so it does not hold later markers. Marker
delivery never blocks or fails a deploy or rollback.

## Stats

The receiver is the `stats` workload: a native release under
`/opt/stats-node` on an Alpine guest reached through `guest_ssh`, served by
the `stats-node.main` OpenRC instance. The record owns `/etc/init.d/stats-node`
(which runs `/opt/stats-node/current` and derives
`APPLICATION_EVENTS_RELEASE` from the link and `STATS_SOURCE_COMMIT` from the
release's `REVISION` file) and `/etc/conf.d/stats-node.main`. `make
stats-deploy` in Stats builds the tree and runs `iac package stats` and `iac
deploy stats`; the probe requires `/health` to report `stats-node-<release>`
with status `ok` or `degraded`. `iac stats-guest --guest-command CMD`
remains the guest shell for Stats' host enrollment. A `guest_ssh` host can
omit `jump` when its runner is its placement host, and the runner then
connects to its loopback forward with the inventory's pinned guest host key.

Threadripper owns the canonical DNS address and both Stats HTTPS listeners.
The listener on port 18467 accepts application-event and deployment-marker
POSTs. The stats-edge unit translates only the local ctrs bridge source
for connections to this listener on the host’s tailnet address. The identity
socket verifies the host and Stats verifies the service credential. The rule
does not apply to 443. A request from a Workerd container without a bearer
token must get 401 on the producer path and 403 through the private gateway.

## Proof

`make check` runs the XSH suite against fake targets: lifecycle
(`tests/xsh/test-lifecycle.xsh`), containers (`tests/xsh/test-container.xsh`),
the contract (`tests/xsh/test-workloads.xsh`) and the operator surface
(`tests/xsh/test-operate.xsh`). `make accept-life` runs the
engine against a disposable Alpine 3.21/OpenRC container and checks the atomic
switch (the link is never missing), stale-process rollback, same-second
controller exclusion, tampered-rollback refusal, crash settlement, a binary
backup and restore, and distinct markers. It never contacts a managed host.

## Limits

- The atomic switch uses `mv -T`, which BusyBox and GNU coreutils support;
  native targets are Linux OpenRC hosts.
