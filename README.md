# iac

`iac` owns deployed infrastructure: hosts and VMs, placement, environment values, shared ingress, selected artifacts, and deployment and recovery orchestration. Application repositories keep their software, build, schemas, runtime contract and atomic activation code.

The single plan and resume point is [docs/roadmap.md](docs/roadmap.md).

## Layout

- `inventory/hosts.toml`: canonical hosts, VMs and workstations.
- `inventory/scopes.toml`: deployment, control and inventory scopes; one scope per resource.
- `inventory/artifacts/`, `inventory/services/`: selected artifacts and service records, added by their slices.
- `tools/iac/`: Python standard-library validator and CLI.
- `bin/iac`: operator entry point.
- `tests/`: unit tests and fixtures.

## Commands

```sh
make check
make accept-observe
bin/iac -h
bin/iac --version
bin/iac inventory
bin/iac inventory --json
bin/iac validate
bin/iac validate --json
bin/iac observe
bin/iac observe --host lisa
bin/iac observe --check
```

`make check` validates the committed inventory and runs the unit suite. It never contacts a host.

`make accept-observe` reads the four managed hosts without changing them and writes
schema-checked snapshots under `.work/obs/`; `bin/iac observe --check` validates them
again without a connection. The host helper is Linux-only and uses the host's
`python3` for file metadata; it installs nothing.

## Safety

- Desired state is committed. Observations go to `.work/obs/`; receipts to `~/.local/state/iac/`.
- Adoption is zero-diff. A plan that would change a production resource is a discrepancy to record, not to apply.
- Secrets are references only: names, paths and modes. Values never enter the repository, a snapshot, a receipt, a log or a fixture.
- `iac` selects and invokes an application's activation command. It never reimplements install, swap, drain, rollback or handoff.
