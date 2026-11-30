# Recovery and state

`iac` separates desired state, observations and applied results:

| Fact | Location | Lifetime |
| --- | --- | --- |
| Desired state | `inventory/`, `units/`, `render/` | committed |
| Observation snapshots | `.work/obs/` | disposable |
| Rendered scope output | `.work/render/<scope>/` | disposable |
| Plans | `.work/plans/` | disposable |
| Drill inputs, targets and containers | `.work/drill/` | disposable |
| Drill evidence | `~/.local/state/iac/drills/` | operator state |
| Apply receipts and scope locks | `~/.local/state/iac/` | operator state |

A receipt records the iac revision, scope, selected artifact, configuration identity,
affected resources, expected and observed state, verification result and the
`no-change` outcome. A lock is one file per scope. A production apply refuses a
non-empty plan, a stale plan, or a scope that already holds its lock.

Nothing under `.work/` is a durable handoff. The drill may be deleted at any time.
An evidence file kept under `.work/` is disposable for the same reason; the
default evidence path is operator state.

## Recovery rules

- **Application rollback and state rollback stay separate.** A release, unit or
  configuration is restored by selecting previous bytes or a previous artifact.
  Persistent data is restored from a copied backup or by reverting a state pointer.
  Neither step silently restores the other.
- **Recovery never depends on the service it restores.** The inputs for the
  previous release, the previous configuration and the data snapshot come from
  the repository, a previous artifact directory, or a local copy. A recovery
  path fails when it calls the live service that is being restored.
- **The drill runs locally.** Local containers and files under `.work/drill/`
  are the only targets. It does not write, restart, reload or publish anything in
  production, and it does not read a production credential.
- **Inputs are documented.** A recovery input is a committed file, an image
  digest named by a unit or the Discover contract, or a read-only copy of the
  path that contract names. Any other path is rejected by the drill.
- **Unavailable inputs are recorded, not invented.** The report names the input,
  the reason it is unavailable, and the exact effect on the acceptance claim.
  Discover falls back to a contract health fixture only when the release tree is
  absent; the Stuff store has no fallback and a missing store image fails the
  drill.
- **Integrity failure is a failure.** A cached release tree or artifact that is
  present but has the wrong bytes, a digest mismatch, an incomplete tree, or an
  unreadable required file is an invalid input. It never selects the synthetic
  fallback, it fails the drill, and it is never reported as available. Remove the
  cached copy to fetch the input again.
- **Input states stay distinct.** Each input reports exactly one of `verified`
  (the real artifact matched its expected digest), `synthetic` (a synthetic
  fixture stood in because the real input was absent), `missing` (absent with no
  substitute), `invalid` (present but failed integrity), or `not-exercised` (a
  deliberate scope boundary). The state recorded by the verifier is the state in
  the report; a later existence check never overwrites it.
- **Expected and observed are separate.** A reconstruction result carries
  `expected_sha256` from the selected artifact and `observed_sha256` from the
  bytes the drill actually read. A synthetic result has no observed digest; it
  never repeats the expected digest as if it had been observed.

## Scope recovery paths

| Scope | Application rollback | State rollback | Owner-run boundary |
| --- | --- | --- | --- |
| edge | Restore the previous `Caddyfile`, `Corefile` and four OpenRC units. A failed activation restores the previous bytes without reloading Caddy. | None. The edge is stateless for adoption; Caddy's TLS data is not part of this path. | A route change or ingress reload is a separate deployment. |
| stats | Restore `/usr/local/bin/stats.prev` and restart the agent; restore the previous `stats_release` in `/etc/conf.d/stats-node.main` and restart the guest receiver. | Restore `stats.sqlite` and its observation directories from the local backup. The release selection is not changed. | Token rotation, receiver-before-producer ordering and guest rebuilds stay in the Stats runbooks. |
| stuff | Set `stuff_release` and `stuff_source_commit` to the previous artifact, then use `rollout-reader.sh`: check the other reader, withdraw, drain, restart, restore. Restart the publisher on the selected release. | Restore the store data, versions and IAM directories from the local snapshot. Reader and publisher state are not restored by this step. | A real store or R2 restore needs production credentials and is an owner runbook. A writer handoff after a native mutation is a fenced reverse handoff, not a reader rollback. |
| discover | Restore the previous workerd container against the same state after a failed activation. The failed candidate is removed; the previous container keeps serving. | Restore the Durable Object state directory from the local snapshot, or revert `SPACE_NAME` to select a retained space. The release is not changed. | Restoring into a `replacement-` space, rotating credentials and `OPERATOR_BOOTSTRAP_SHA256` stay in the Discover runbook. |
| usr | Restore the previous `tailscale/policy.json` and `host/workers/setup/worker.config.json` bytes. | None. The live policy and setup Worker are applied by their owners. | `make -C tailscale apply` and `sh host/setup-deploy` need the owner's Tailscale and Cloudflare credentials. |

Edge and usr are byte-defined: the drill reads their committed files through the
scope renderers and verifies the restored bytes against them. Stats, Stuff and
Discover restore artifact or state identities, so their drill fixtures restore
the selected release or the local snapshot rather than a rendered file tree.

## The drill

```sh
make accept-drill
make accept-recovery
bin/iac recover
bin/iac recover --require-real
bin/iac recover --scope discover
bin/iac recover --scope stuff --offline
bin/iac recover --require-real --evidence .work/evidence.json
bin/iac recover --keep --work .work/drill
bin/iac recover --json
```

`make accept-drill` runs the unit tests under `tests/drills/` and then the full
local drill. It is the fast drill: an absent release may be replaced by the
contract health fixture, and the machine result lists the synthetic inputs and
the omitted coverage. `make accept-recovery` runs the same drill with
`--require-real`. `bin/iac recover` runs every adopted scope; `--scope` selects
one. `--offline` uses only cached inputs and local images. `--keep` leaves the
session containers and files for inspection; without it the session is removed.

`--require-real` is the real reconstruction gate. It fails unless every required
release input for the selected scopes is `verified` against its expected digest
and exercised: for Discover the release tree and runtime image, and for Stuff the
release artifact and store image. A corrupted cache, an absent cache, or a
reconstruction that only ran the synthetic fixture fails the gate; it is not
satisfied by a later existence check. Synthetic credentials and local targets
are still allowed. When the gate fails because an input is absent, the command
exits 1 with the input, its state, and the expected and observed digests in the
report; it does not crash and it does not start the real workload.

### Discover acceptance and drill

Read-only acceptance is `make accept-scope SCOPE=discover` or
`bin/iac accept --scope discover`. It inspects the three live containers, reads
their descriptors and health, and reads schedule databases in a read-only
transaction that includes committed WAL. It creates no directory, container or
other resource on a host.

The replacement drill is separate and effectful: `make discover-drill` targets
Lisa, creates `/home/josh/.work/discover-drill-<nonce>` and one wine-image
container, checks `/healthz`, then removes both on exit or signal. Ctrl-C stops
after the current remote step and the shell reports 130. It is not part of
ordinary acceptance. An unreadable schedule database is a failure, never the
previous schedule.

Ctrl-C or SIGTERM stops after the current local operation, removes the drill
session and container names it started, prints one interruption line to stderr,
and dies by the signal so the shell reports 130. A second signal forces exit.
Re-running is safe: cached `.work/drill/inputs/` copies are reused and a new
session is created.

A passing drill does all of the following:

1. Copies the Discover production release tree, verifies its tree digest against
   `inventory/artifacts/discover.toml`, and starts it in the pinned Debian image
   on a loopback port. `/healthz` must report the committed release. A tree that
   is present but has the wrong digest fails the drill; it is not replaced.
2. Starts a Versity gateway with the pinned store image and synthetic root
   credentials in a scratch directory, creates a bucket, writes one synthetic
   object, restarts the container, and reads the same bytes.
3. Runs the edge, Stats, Stuff, Discover and usr application rollback paths and
   the Stats, Stuff and Discover state rollback paths in disposable targets.
4. Rejects a probe recovery path that names the service it restores, a recovery
   command that names a production host, and a recovery HTTP request outside
   loopback.
5. Records every input's state and its effect. A missing store image fails the
   drill. A missing Discover release or runtime image falls back to the contract
   health fixture, and the report marks the input `synthetic` and lists the
   omitted coverage. An invalid input fails the drill.
6. Writes the drill evidence record described below.

`bin/iac recover` exits 0 only when the drill passed. `--require-real` also
requires the `verified` states and the real reconstruction modes described
above, so a successful synthetic drill is not recovery evidence.

### Drill evidence

`bin/iac recover --evidence <path>` writes a versioned JSON record of the run;
the default is `~/.local/state/iac/drills/latest.json`, and
`make accept-recovery` writes the same default. `--require-real` sets the
record's mode to the real gate; without it the record says
`real_gate: not-required`.

The record carries:

- `schema`, `kind` and `produced_at`.
- The implementation revision and the `tools/iac/*.py` digest from
  `tools.iac.identity`.
- The desired identity for every selected scope: inventory digest, renderer,
  configuration digest, artifact digest, and each selected artifact's id, name,
  path and digest.
- Every rollback and reconstruction result with its scope, kind, name and
  outcome.
- Every input's state and detail, which stays one of `verified`, `synthetic`,
  `missing`, `invalid` or `not-exercised`.
- The real-gate mode (`require_real`, `offline`, `real_gate`), the exact
  omission lines, the drill outcome and any errors.

It contains no secret values and no drill session path. A failed drill is still
recorded, with `ok: false`; an interrupted write is `complete: false`.
`bin/iac cutover` consumes the record before contacting a host and rejects a
missing, failed, aborted, local-mode or mismatched record. A local-mode record
proves the local mechanics but cannot support a production cutover claim.

The pinned Debian image is preferred. If it is unavailable, the contract health
fixture stands in and the real workerd binary is not exercised. A local x86-64
runtime is emulated on arm64 hosts.

### Documented inputs

| Input | Source | If unavailable |
| --- | --- | --- |
| Discover contract | `render/discover/contract.json` | The drill fails; there is no release identity to render. |
| Discover release tree | `lisa:/opt/discover-workerd/releases/production-784137fa5640` | Absent: the contract health fixture stands in and the input is `synthetic`; the real bundle and tree digest are not exercised. Present with wrong bytes: `invalid`, and the drill fails. |
| Discover runtime image | `render/discover/contract.json` `modes.production.image` | Absent: the contract health fixture stands in and the runtime is omitted. Present: the real binary runs. |
| CA bundle | `lisa:/etc/ssl/certs/ca-certificates.crt` | The local system CA bundle is used. |
| Stuff release | `stuff-primary:/opt/stuff-native/releases/db5c4ad01313` | Absent: the reader rollback fixture uses a synthetic release directory and the input is `synthetic`; the artifact digest is not exercised. Present with wrong bytes: `invalid`, and the drill fails. |
| Stuff store image | `units/stuff/lisa/store.openrc` `image` | The scratch store cannot be reconstructed; the drill fails. |
| Edge, Stats and usr files | `render/` and `units/` | The drill fails; the committed desired state is missing. |
| Discover `serve.capnp` | `lisa:/etc/discover-workerd/production/serve-784137fa5640.capnp` | Omitted: generated at deploy and may hold the Stats ingest token. The drill runs the release with the descriptor entrypoint. |
| Stuff Node runtime | `stuff-primary:/opt/stuff-native/node-v26.13.1-linux-x64-musl` | Omitted: the reader and publisher are not started. The reader rollback runs against a local control fixture. |
| Edge runtime images | `stuff-native/caddy:2.11.9-cf0.2.4`, `stuff-native/identity:1` | Omitted: Caddy and the identity sidecar are not started. The drill restores bytes and checks structure. |
| Stats guest release | `stats-recovery-vm:/opt/stats-node/releases/2d848e680d70` | Omitted: the release directory in the fixture is synthetic. The selection and restart path are exercised. |
| usr live apply | `usr/tailscale/Makefile`, `usr/host/setup-deploy` | Owner-run: the drill restores bytes only. |

Inputs reported as `not-exercised` are deliberate scope boundaries, not missing
files. Every other absent input is reported with the fallback that ran and the
verification it could not perform. A `synthetic` input is not a pass for
`--require-real`.

Read-only host copies are made once into `.work/drill/inputs/` and reused. They
contain no secret values. The scratch store credentials are generated for the
session, written to a mode-0600 local env file, and never appear in argv, a
report, a receipt or a log.

## Operator state

An apply acquires `~/.local/state/iac/locks/<scope>.lock` with a nonblocking
exclusive lock and writes a receipt under `~/.local/state/iac/receipts/` only
after the plan is verified empty. A receipt is evidence, not a recovery input:
recovery uses the artifact and configuration identities recorded in the
inventory and scope renderers.

### Live operations that stay with the owner

- A real R2 or Stuff store backup and restore, including the path and credential
  to the retained generation.
- A recovery-VM boot rehearsal or a production reboot.
- Tailscale policy apply and the setup Worker deploy.
- Credential rotation and any change to the single-writer or authority record.
- The first artifact-changing deployment after cutover.

These need credentials or production effects that the drill does not have. The
drill proves the local reconstruction and rollback mechanics; it does not claim
to have executed an owner runbook.
