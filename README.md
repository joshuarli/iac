# iac

`iac` owns deployed infrastructure: hosts and VMs, placement, environment values, shared ingress, selected artifacts, and deployment and recovery orchestration. Application repositories keep their software, build, schemas, runtime contract and atomic activation code.

The single plan and resume point is [docs/roadmap.md](docs/roadmap.md). The
campaign close report is [docs/report.md](docs/report.md).

## Layout

- `inventory/hosts.toml`: canonical hosts, VMs and workstations.
- `inventory/scopes.toml`: deployment, control and inventory scopes; one scope per resource.
- `inventory/services/`: one ledger entry per live service or container, with its owner, writer and state.
- `inventory/artifacts/`: selected artifact digests and source revisions.
- `inventory/shared/`: shared identities and paths consumed by a scope adapter.
- `units/`, `render/`: committed units and rendered configuration by scope.
- `tools/iac/`: Python standard-library validator, observer, ledger and CLI.
- `tools/iac/adapters/`: per-scope renderers and live byte checks.
- `bin/iac`: operator entry point.
- `tests/`: unit tests and fixtures.

## Commands

```sh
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
bin/iac artifacts
bin/iac artifacts --verify
bin/iac plan --scope edge
bin/iac apply --plan .work/plans/edge.json
bin/iac render --scope edge
bin/iac accept --scope edge
```

`make check` validates the committed inventory and runs the unit suite. It never contacts a host.

`make accept-observe` reads the four managed hosts without changing them and writes
schema-checked snapshots under `.work/obs/`; `bin/iac observe --check` validates them
again without a connection. The host helper is Linux-only and uses the host's
`python3` for file metadata; it installs nothing.

`make accept-ledger` observes first, then fails when a live workload has no ledger
entry, when a legacy writer has no removal item, or when an entry's evidence no
longer matches the snapshot.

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
section without the recorded no-P1/P2 result; and on a sibling
`docs/delegation.md` that is present without the historical marker. Sibling worktrees are found under
`IAC_SIBLINGS` (default `~/repos`) at `<repo>/.work/wt/iac-13-<scope>`; an absent
worktree or file is recorded and does not fail. Set `IAC_SIBLINGS=` to skip that
comparison.

## Safety

- Desired state is committed. Observations go to `.work/obs/`; receipts to `~/.local/state/iac/`.
- Adoption is zero-diff. A plan that would change a production resource is a discrepancy to record, not to apply.
- Secrets are references only: names, paths and modes. Values never enter the repository, a snapshot, a receipt, a log or a fixture.
- `iac` selects and invokes an application's activation command. It never reimplements install, swap, drain, rollback or handoff.
