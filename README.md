# iac

`iac` owns deployed infrastructure: hosts and VMs, placement, environment values, shared ingress, selected artifacts, and deployment and recovery orchestration. Application repositories keep their software, build, schemas, runtime contract and atomic activation code.

The single plan and resume point is [docs/roadmap.md](docs/roadmap.md). The
campaign close report is [docs/report.md](docs/report.md).

## Prerequisites

- The XSH runtime and `xsht`, pinned in `bootstrap/xsh.lock` and `bootstrap/xsht.lock`;
  `sh bootstrap/pinned xsh|xsht` fetches, verifies and runs them (curl and sha256sum
  needed once).
- `jaq` 3.0 or newer on `PATH`; the fleet pins 3.2.0.

`make check-prereqs` reports the runtime and `jaq` versions and fails with one
diagnostic naming the missing or unsupported tool. `make check` and
`make accept-delegation` depend on it, so an absent `jaq` is one message rather
than a broken suite.

`make accept-delegation` compares the four sibling repositories at the revisions
pinned in `tests/fixtures/delegation/integration.toml`. It requires a checkout per
scope: `IAC_SIBLING_STATS`, `IAC_SIBLING_STUFF`, `IAC_SIBLING_DISCOVER` and
`IAC_SIBLING_USR` point at a checkout directly, and `IAC_SIBLINGS` (default
`~/repos`) finds `<repository>/.work/wt/iac-13-<scope>`. `make accept-delegation`
sets `IAC_REQUIRE_SIBLINGS=1`, so an absent checkout or a checkout at another
revision fails. `make check` does not run the comparison.

## Layout

- `inventory/hosts.toml`: canonical hosts, VMs and workstations. `lifecycle` says whether a host is kept (`static`) or replaced (`ephemeral`), `retiring` that it is on its way out, and `reconcile` what usr keeps current on it. `memory_reserved` and `cpu_lanes`, declared together, limit the agent work usr's `agent-admit` starts on it, and `disk_free_min` is the free space below which it starts none. Classes of short-lived machines (CI guests, swarm environments, sandboxes) get no record.
- `inventory/scopes.toml`: deployment, control and inventory scopes; one scope per resource.
- `inventory/services/`: one ledger entry per live service or container, with its owner, writer and state.
- `inventory/artifacts/`: selected artifact digests and source revisions.
- `inventory/workloads/`: one record per workload: environments, host, kind, services, configuration, probe, selected artifact and Stats marker service.
- `inventory/ownership.toml`: per-scope inventory, parity, delegation and exercised-operation state with its evidence references, plus the disposable operation record.
- `inventory/shared/`: shared identities and paths consumed by a scope adapter.
- `inventory/transient.toml`: classes of short-lived build and probe containers the ledger check excludes; a container that publishes a port never matches.
- `units/`, `render/`: committed units and rendered configuration by scope.
- `bin/iac.xsh`, `lib/`: the XSH implementation: validator, observer, ledger, lifecycle engine and CLI.
- `lib/adapters/`: per-scope renderers and live byte checks.
- `bin/iac`: operator entry point; runs `bin/iac.xsh` on the pinned runtime.
- `tools/`: the close audit, prerequisite check, hosted-gate preparation and Discover drill, and `deploy-units.sh`.
- `tests/`: XSH tests (`tests/xsh/`), the cloud engine's model searches (`tests/models/`), delegation tests, the life drill and fixtures.

## Boxes

`bin/boxes` is a separate command with its own code in `boxes/` and its own state: personal remote development environments. Start with [its README](boxes/README.md). `make -C boxes setup` installs its tools and `make -C boxes check` tests it; `make check` does neither.

## Where iac runs

Threadripper is the controller: `iac` runs on it, and its record in `inventory/hosts.toml` has `transport = "local"`. A local host runs commands on the machine `iac` runs on, under the record's `elevate` (`doas -n sh -c SCRIPT`), and uploads and downloads stream through the same elevated shell. Threadripper runs no sshd, so nothing reaches it over ssh. A guest whose `runner` is a local host (`stats-recovery-vm`) is reached by running `ssh` in a local shell with the key, known-hosts file and port from its record; that `ssh` runs as the invoking user, as it does through an ssh runner, so the key must be readable by that user. Only the threadripper record uses `local`; running `iac` against it from another machine would act on that machine. Other hosts (`lisa`, `stuff-primary`) stay on `ssh` and `ssh_config`, and a guest may still name an `ssh` runner.

## Hosts

`bin/iac host` puts a provisioned machine under management and takes it out again. The commands that change something run on Threadripper only.

```sh
bin/iac host register NAME --profile server --dry-run   # what it would do
bin/iac host register NAME --profile server             # enroll a machine that is in the tailnet
bin/iac host list                                       # every host record
bin/iac host doctor NAME                                # inventory, usr's registry, tailnet and machine compared
bin/iac host reconcile NAME                             # publish the registry and bring the host up to date
bin/iac host replace NAME                               # the same name on reinstalled hardware
bin/iac host retire NAME                                # stop keeping it current; deletes nothing on it
```

Before `register`, provision the machine with usr's Alpine provisioner, join it to the tailnet under its name, sign it when Tailnet Lock asks for that, and accept its SSH host key once after checking it. `register` then:

1. finds the one node of that name and asks the machine over ssh what it is, without changing it;
2. shows what it found, the record it would write and which values are defaults, and asks you to type the name (`--yes` skips the question);
3. commits and pushes `inventory/hosts.toml` and the host map of `render/tailscale/policy.json` here, then the files rendered from them in usr;
4. runs `sh sync hosts reconcile NAME` in usr, and `host doctor NAME`.

Both checkouts must be clean, on their default branch and level with origin. If a run stops part way, run the same command again: it finds out from the repositories what is left. A finished command run again says that there is nothing to do.

Two steps stay with you, and the command names them when they are due. It never publishes the tailnet policy: run `make -C ~/usr/tailscale apply`. When `memory_reserved` was declared after the machine was provisioned, rerun its provisioner, which reads the value from usr's `tools/sync/hosts.json`.

Remove the old node from the tailnet before `replace`. It shows the old and the new machine side by side and takes approval only at a terminal. `retire` refuses a host that a scope, service, workload, artifact or guest still names.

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
make accept-delegation
make accept-close
bin/iac -h
bin/iac --version
bin/iac inventory
bin/iac inventory --json
bin/iac hosts
bin/iac hosts --json
bin/iac host list
bin/iac host list --json
bin/iac host doctor threadripper
bin/iac validate
bin/iac validate --json
bin/iac observe
bin/iac observe --host threadripper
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
bin/iac status tansu
bin/iac package tansu --tree ../tansu/.work/tree --out ../tansu/.work/release \
  --revision "$(git -C ../tansu rev-parse HEAD)" --executable tansu
bin/iac deploy tansu --yes
bin/iac deploy tansu --artifact ../tansu/.work/release --yes
bin/iac deploy discover:iac-preview --artifact .work/artifact
bin/iac rollback tansu --yes
bin/iac rollback tansu 0123456789ab --yes
bin/iac backup tansu --yes
bin/iac restore tansu BACKUP_DIGEST --yes
```

`make check` runs `xsht check` and the XSH test suite and validates the committed inventory. It never contacts a host.

`.github/workflows/check.yml` runs `make check`, `make models`, `make accept-engine` and
`make accept-delegation` on push and pull request with the pinned XSH runtime
and `jaq`; it checks out the four sibling repositories at the revisions in
`tests/fixtures/delegation/integration.toml`.

`make accept-observe` reads the four managed hosts without changing them and writes
schema-checked snapshots under `.work/obs/`; `bin/iac observe --check` validates them
again without a connection. The host helper is Linux-only POSIX `sh` over the host's `stat`,
`sha256sum`, `awk` and `xargs` (BusyBox or GNU); it needs no Python and installs nothing.

`make accept-ledger` observes first, then fails when a live workload has no ledger
entry, when a legacy writer has no removal item, or when an entry's evidence no
longer matches the snapshot. A container named by a workload record counts as
recorded. An unrecorded container that matches a class in
`inventory/transient.toml` and publishes no port is printed as an exclusion
with its class, owner and reason instead of failing.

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

`bin/iac deploy WORKLOAD[:ENV]`, `bin/iac status WORKLOAD[:ENV]` and
`bin/iac rollback WORKLOAD[:ENV] [RELEASE]` operate a workload from its committed
record in `inventory/workloads/`. The environment may be omitted when the workload
has one. `deploy` uses the artifact the record selects (`[environments.artifact]`,
by release, archive digest and `artifact.json` digest) from the local content-addressed store, or imports
the directory given by `--artifact` after verifying its descriptor and archive.
The engine binds the observed live state, holds a target lock, stages and
tree-verifies the archive, and activates. Native environments render units and
configuration, switch the release link atomically, manage OpenRC services, probe
for the expected release, retain the newest releases and roll back a failed
activation. Container environments invoke the application activator, then verify
the selected image, user, mounts, loopback port and release-aware probe. A repeat
that matches the installed state is a no-op that restarts and rewrites nothing.
`rollback` reactivates the verified previous release, or the named release, from
its recorded tree and configuration. `backup` runs the record's
`[environments.backup]` export under the target lock and keeps a digest-verified
copy locally, holding the newest `keep` when the record sets a limit; `restore` uploads a stored copy by digest, verifies it on the target,
runs the restore and probes. Production targets require `--yes`.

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

## License

[Apache-2.0](LICENSE), with the limits in [LICENSING.md](LICENSING.md).
