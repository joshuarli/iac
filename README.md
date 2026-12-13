# iac

`iac` owns deployed infrastructure: hosts and VMs, placement, environment values, shared ingress, selected artifacts, and deployment and recovery orchestration. Application repositories keep their software, build, schemas, runtime contract and atomic activation code.

The single plan and resume point is [docs/roadmap.md](docs/roadmap.md). The
campaign close report is [docs/report.md](docs/report.md).

## Prerequisites

- Python 3.12 or newer. The fleet runs 3.15 (3.15.1), which stays the production
  pin; the code keeps to the 3.12 floor.
- `jaq` 3.0 or newer on `PATH`; the fleet pins 3.2.0.

`make check-prereqs` reports both versions and fails with one diagnostic naming the
missing or unsupported tool. `make check` and `make accept-delegation` depend on it,
so an absent `jaq` is one message rather than a broken suite.

`make accept-delegation` compares the four sibling repositories at the revisions
pinned in `tests/fixtures/delegation/integration.toml`. It requires a checkout per
scope: `IAC_SIBLING_STATS`, `IAC_SIBLING_STUFF`, `IAC_SIBLING_DISCOVER` and
`IAC_SIBLING_USR` point at a checkout directly, and `IAC_SIBLINGS` (default
`~/repos`) finds `<repository>/.work/wt/iac-13-<scope>`. `make accept-delegation`
sets `IAC_REQUIRE_SIBLINGS=1`, so an absent checkout or a checkout at another
revision fails. `make check` runs the same comparison when a checkout is present and
prints why it skipped one when it is absent.

## Layout

- `inventory/hosts.toml`: canonical hosts, VMs and workstations.
- `inventory/scopes.toml`: deployment, control and inventory scopes; one scope per resource.
- `inventory/services/`: one ledger entry per live service or container, with its owner, writer and state.
- `inventory/artifacts/`: selected artifact digests and source revisions.
- `inventory/deployments/`: disposable deployment targets and their pinned facts.
- `inventory/ownership.toml`: per-scope inventory, parity, delegation and exercised-operation state with its evidence references, plus the disposable operation record.
- `inventory/shared/`: shared identities and paths consumed by a scope adapter.
- `units/`, `render/`: committed units and rendered configuration by scope.
- `tools/iac/`: Python standard-library validator, observer, ledger and CLI.
- `tools/iac/adapters/`: per-scope renderers and live byte checks.
- `bin/iac`: operator entry point.
- `tests/`: unit tests and fixtures.

## Commands

```sh
make check-prereqs
make check
make accept-observe
make accept-ledger
make accept-inventory
make accept-artifacts
make accept-engine
make accept-scope SCOPE=edge
make discover-drill
make accept-drill
make accept-recovery
make accept-delegation
make accept-cutover SCOPE=edge
make accept-close
bin/iac -h
bin/iac --version
bin/iac inventory
bin/iac inventory --json
bin/iac hosts
bin/iac hosts --json
bin/iac validate
bin/iac validate --json
bin/iac observe
bin/iac observe --host lisa
bin/iac observe --check
bin/iac status
bin/iac status --json
bin/iac status --check
bin/iac project --scope usr
bin/iac project --scope usr --json
bin/iac project --scope usr --out .work/usr-projection.json
bin/iac artifacts
bin/iac artifacts --verify
bin/iac plan --scope edge
bin/iac apply --plan .work/plans/edge.json
bin/iac render --scope edge
bin/iac accept --scope edge
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact --check
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact --recovery
bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact --recovery --check
bin/iac status tansu
bin/iac deploy tansu --yes
bin/iac deploy tansu --artifact ../tansu/.work/release --yes
bin/iac deploy discover:iac-preview --artifact .work/artifact
bin/iac rollback tansu --yes
bin/iac rollback tansu 0123456789ab --yes
```

`make check` validates the committed inventory and runs the unit suite. It never contacts a host.

`.github/workflows/check.yml` runs `make check`, `make accept-engine`, `make accept-close`
and `make accept-delegation` on push and pull request with the installed Python floor
and pin and the pinned `jaq`; it checks out the four sibling repositories at the
revisions in `tests/fixtures/delegation/integration.toml`.

`make accept-observe` reads the four managed hosts without changing them and writes
schema-checked snapshots under `.work/obs/`; `bin/iac observe --check` validates them
again without a connection. The host helper is Linux-only and uses the host's
`python3` for file metadata; it installs nothing.

`make accept-ledger` observes first, then fails when a live workload has no ledger
entry, when a legacy writer has no removal item, or when an entry's evidence no
longer matches the snapshot.

`bin/iac status` also prints the four ownership states per scope from
`inventory/ownership.toml`: inventoried, parity, delegation and exercised. A
no-change cutover receipt advances parity only; it never sets
`operation_exercised`. The disposable Discover preview is the one exercised
operation, and the four production scopes remain at delegation.

`bin/iac project --scope usr` emits the versioned, deterministic usr projection:
schema 1, the host map, the usr scope record, the rendered policy and setup file
host/path/sha256/mode, and the usr ownership state. `--out FILE` writes the same
bytes atomically; any other scope is refused.

`make accept-artifacts` hashes every selected file or release tree on its host and
fails on a digest mismatch. An artifact with an unknown source revision stays
`unverified`; it is never promoted by inference.

`make accept-engine` proves the plan contract on fixtures. A plan records the scope,
the observed boot identities and the ledger resources; applying it rechecks those
identities, takes one lock per scope, refuses any non-empty change set, and writes a
no-change receipt under `~/.local/state/iac/`. Plan files stay under `.work/plans/`.

`make accept-scope SCOPE=edge` refreshes the scope's read-only snapshots, requires an
empty plan, renders the committed files and compares each live file's bytes, mode and
owner through the scope adapter. Render output stays under `.work/render/`.

`make accept-close` is the static close audit. It reads committed files only, so
it contacts no host and reads no credential. It fails on an active resource with
no writer, an unmatched legacy writer and removal item, a writer identical to its
legacy writer, or an empty ledger; on a managed path that two scopes claim or
that carries different bytes; on a missing `docs/report.md` section or a Review
section without the recorded no-P1/P2 result; on an ownership record that does
not match the inventory, claims a production exercise without deployment
evidence, or removes a legacy writer before its scope is exercised; and on a
missing or bypassed deploy entry point in `docs/cutover.md` and its sibling
checkout. A sibling is found through `IAC_SIBLING_<SCOPE>` when set, otherwise
under `IAC_SIBLINGS` (default `~/repos`) at `<repo>/.work/wt/iac-13-<scope>`; an
absent worktree or file is recorded and does not fail, and an override that is
not a directory is a finding. Set `IAC_SIBLINGS=` to skip the root search for
scopes without an override.

`bin/iac deploy --deployment discover/iac-preview --artifact .work/artifact` selects
the committed disposable target, verifies the immutable artifact, uploads it and
runs the application activator. `--check` verifies the installed bytes and health
without changing anything. `--recovery` then proves the same release recovers: it
bootstraps an operator credential, checks the launch gate, runs the application's
logical export/restore command through an SSH local forward, rejects a deliberately
invalid candidate through the real activator, verifies the rollback, restarts the
container and checks that the gate persisted. `--recovery --check` verifies the
latest recovery receipt and the installed release read-only. The bootstrap token is
read from `bootstrap-token` beside `artifact.json` or `--token FILE`; it is never
printed or recorded. The effectful path and its receipt are documented in
[docs/ownership.md](docs/ownership.md).

`bin/iac deploy WORKLOAD[:ENV]`, `bin/iac status WORKLOAD[:ENV]` and
`bin/iac rollback WORKLOAD[:ENV] [RELEASE]` operate a workload from its committed
record in `inventory/workloads/`. The environment may be omitted when the workload
has one. `deploy` uses the artifact the record selects (`[environments.artifact]`,
by release and archive digest) from the local content-addressed store, or imports
the directory given by `--artifact` after verifying its descriptor and archive.
The engine binds the observed live state, holds a target lock, stages and
tree-verifies the archive, and activates. Native environments render units and
configuration, switch the release link atomically, manage OpenRC services, probe
for the expected release, retain the newest releases and roll back a failed
activation. Container environments invoke the application activator, then verify
the selected image, user, mounts, loopback port and release-aware probe. A repeat
that matches the installed state is a no-op that restarts and rewrites nothing.
`rollback` reactivates the verified previous release, or the named release, from
its recorded tree and configuration. Production targets require `--yes`.

Each healthy activation queues a Stats deployment marker with its own id; an
environment with `[environments.marker] service = NAME` posts it with the
credential in `~/.config/iac/stats/NAME-deploy.json`. A marker that cannot be
posted stays pending and is retried, in order, by the next deploy or rollback;
a marker Stats refuses outright (a 4xx other than 408 or 429) is recorded as
rejected and does not hold later ones. `status` reports pending markers.
Marker delivery never blocks a deployment. The Stats origin in
`inventory/shared/stats.toml` is a tailnet address; WireGuard encrypts the
transport, so the deploy token is not sent in clear over an untrusted network.

## Safety

- Desired state is committed. Observations go to `.work/obs/`; receipts to `~/.local/state/iac/`.
- Adoption is zero-diff. A plan that would change a production resource is a discrepancy to record, not to apply.
- Secrets are references only: names, paths and modes. Values never enter the repository, a snapshot, a receipt, a log or a fixture.
- `iac` owns the release lifecycle: install, atomic switch, service restart, readiness, retention and rollback. A container application supplies an activator that `iac` invokes; the application owns its build, schemas, runtime contract and data migrations.
