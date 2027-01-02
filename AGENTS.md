# iac

Read [docs/roadmap.md](docs/roadmap.md) first. It is the only plan for this repository and the resume point.

`iac` owns deployed infrastructure: hosts and VMs, service placement, environment values, shared ingress, selected artifacts, deployment and recovery orchestration. Application repositories own their software, build, schemas, runtime contract and, for containers, the activator `iac` invokes.

This repository also holds [`boxes`](boxes/README.md), a separate command with its own state: personal remote development environments. Read its [charter](docs/boxes/charter.md) before design decisions. See [Boxes](#boxes) below.

## Prerequisites

- The XSH runtime and `xsht`, pinned in `bootstrap/xsh.lock` and `bootstrap/xsht.lock`; `bootstrap/pinned xsh|xsht` fetches, verifies and runs them (curl and sha256sum needed once).
- `jaq` 3.0 or newer on `PATH`; the fleet pins 3.2.0.

`make check-prereqs` prints the XSH runtime and `jaq` versions and fails with one diagnostic naming the missing or unsupported tool.

## Layout

- `inventory/hosts.toml`: canonical hosts, VMs and workstations, how long each lasts, and what usr keeps current there. Add, replace or retire a host with `bin/iac host`, which edits this file and the host map in `render/tailscale/policy.json`, renders both into usr and commits both repositories. After changing another field by hand, commit and push it, then run `bin/iac host reconcile NAME` on the controller.
- `inventory/scopes.toml`: deployment, control and inventory scopes; one scope per resource.
- `inventory/services/`: one ledger entry per live service or container, with its owner, writer and state; enriched by scope slices.
- `inventory/artifacts/`: selected artifact digests and source revisions.
- `inventory/workloads/`: one record per workload: environments, host, kind, services, configuration, probe, selected artifact and Stats marker service.
- `inventory/ownership.toml`: per-scope inventory, parity, delegation and exercised-operation state with evidence references, plus the disposable operation record.
- `trees/`: release payloads iac owns, one directory per `WORKLOAD/ENVIRONMENT`.
- `inventory/shared/`: shared identities and paths consumed by a scope adapter.
- `inventory/transient.toml`: classes of short-lived build and probe containers the ledger check excludes; a container that publishes a port never matches.
- `units/`: committed service units grouped by scope.
- `render/`: committed rendered configuration grouped by scope.
- `docs/`: [cutover and delegation](docs/cutover.md), [deployment ownership](docs/ownership.md), [recovery and state](docs/recovery.md), [the plan for the Laputa registry on R2](docs/laputa-registry.md), and the campaign close report [docs/report.md](docs/report.md).
- `bin/iac.xsh`, `lib/`: the XSH implementation: validator, observer, ledger, lifecycle engine and CLI.
- `lib/host.xsh`: `bin/iac host`. `lib/tailnet.xsh` finds the node, `lib/hostfiles.xsh` edits the two files as text, and `lib/checkout.xsh` commits and pushes a checkout. A rerun works out what is left from the repositories, so there is no journal.
- `lib/adapters/`: per-scope renderers and live byte checks.
- `bin/iac`: operator entry point; runs `bin/iac.xsh` on the pinned runtime.
- `tools/`: the close audit, prerequisite check, hosted-gate preparation and Discover drill on XSH, and `deploy-units.sh`.
- `lib/cloud.xsh`, `lib/cloud_upload.xsh`, `lib/cloud_google.xsh`, `lib/cloud_prices.xsh`, `lib/cloud_budget.xsh`, `lib/cloud_role.xsh`, `lib/google_login.xsh`, `tools/cloud*.xsh`: an [experiment](docs/cloud-engine.md) that compares Google Cloud resources with `inventory/cloud/` and changes disposable ones; nothing depends on it.
- `lib/compute*.xsh`, `lib/tailnet_key.xsh`, `tools/compute.xsh`, `inventory/cloud/compute.toml`: [leases machines](docs/compute.md) from any provider, for the commands of `boxes`. They share the ledger in `lib/cloud_budget.xsh` with the engine.
- `lib/cloud_types.xsh`, `lib/cloud_compute.json`, `tools/cloud_types.json`: made from Google's API description by `tools/cloud_schema.xsh`. Never edit them by hand.
- `lib/cloud_bootstrap.xsh`: sets up the account that the engine is to act as. It can change who may do what, so the engine must never use it.
- `lib/cloud_backup.xsh`, `bootstrap/rage.lock`: encrypted copies of the engine's state, and the pinned program that encrypts them.
- `lib/compute.xsh`, `lib/aws*.xsh`, `inventory/cloud/aws-access.json`, `tools/aws_image.xsh`: [machines from AWS](docs/aws.md) for a time, and all that they may do there. A request that needs a new permission also needs it in that file and in that document.
- `lib/aws_bootstrap.xsh`, `tools/aws_bootstrap.xsh`: sets up the user and roles for that, with the owner's key. The provider must never use it.
- `lib/azure*.xsh`, `inventory/cloud/azure-role.json`, `tools/azure_image.xsh`, `tools/azure_bootstrap.xsh`: the same for [Azure](docs/azure.md), with the same two rules.
- `lib/google.xsh`, `lib/google_machines.xsh`: [leased machines from Google](docs/google.md), with the engine's sign-in, role and prices.
- `tools/cloud_compare.lock.toml`: the pinned OpenTofu, Terraform and Google providers that the engine's plans are compared with; `iac` never needs them to run.
- `tests/xsh/`: native XSH tests (`xsht test`), with fake targets in `tests/support/`.
- `tests/models/`: searches of every order of events that the cloud engine and leased machines can meet (`make models`).
- `tests/delegation/`: sibling delegation tests (`make delegation`); `tests/drills/`: the `make accept-life` drill; `tests/fixtures/`: fixtures.

## Commands

- `make test` (or `make check`): check prerequisites, run `make xsh-check` and validate the committed inventory; never contacts a host.
- `make xsh-check`: `xsht check` and the native XSH tests (part of `make check`).
- `make models`: search every order of events for the cloud engine and leased machines. It takes minutes of CPU time and is not part of `make check`; run it after a change to `lib/cloud*.xsh`, `lib/compute*.xsh`, `lib/cloud_compute.json`, `tests/models/` or what these tests use from `tests/support/`. CI runs it on every pull request.
- `make cloud-compare`: compare the cloud engine's plans with those of OpenTofu and Terraform against a pretended Google; downloads 145 MB the first time, and is not part of `make check`.
- `make check-prereqs`: report the pinned XSH runtime and check for a supported `jaq` (3.0 or newer; pinned 3.2.0).
- `make accept-delegation`: compare the four sibling repositories at the revisions in `tests/fixtures/delegation/integration.toml`; requires a checkout per scope and fails when one is absent.
- `make accept-observe`: snapshot the four managed hosts read-only into `.work/obs/` and validate.
- `make accept-ledger`: observe, then check every live workload has one ledger entry.
- `make accept-inventory`: check the inventory scope's records and removal fixtures.
- `make accept-artifacts`: verify every selected artifact digest on its host.
- `make accept-engine`: prove plan isolation, stale-plan rejection, scope locking and an empty no-op.
- `make accept-life`: run the lifecycle engine against a disposable local Alpine/OpenRC container: atomic switch, rollback, cross-controller exclusion, crash settlement and markers.
- `make accept-scope SCOPE=SCOPE`: render a scope and verify its live bytes; discover acceptance is read-only.
- `make discover-drill`: run the effectful Discover replacement drill on Lisa; creates and removes one container and directory.
- `make deploy-units TARGET=WORKLOAD:ENV`: package the record's payload from `trees/WORKLOAD/ENV` (or a marker) at the committed revision and deploy it; for environments whose bytes iac itself owns.
- `make accept-close`: static close audit of writers, managed paths, ownership records, deploy entry points, sibling docs and the report; never contacts a host. Run it when a campaign closes; it is not part of the per-change CI gate.
- `bin/iac -h`: complete help and examples.
- `bin/iac --version`: version and source revision.
- `bin/iac inventory [--json]`: show hosts, scopes and resources.
- `bin/iac hosts [--json]`: show the tailnet host map.
- `bin/iac host list [--json]`: list every host record.
- `bin/iac host doctor [NAME] [--json]`: compare the inventory with usr's registry, the tailnet and the machines, and name the repair of each problem. It reads machines over ssh.
- `bin/iac host register|replace|reconcile|retire NAME`: change the fleet, on the controller only; see [hosts](README.md#hosts).
- `bin/iac validate [--json]`: validate the inventory and artifacts.
- `bin/iac observe [--host HOST] [--out DIR]`: write schema-checked host snapshots.
- `bin/iac observe --check [--out DIR]`: validate existing snapshots without connecting.
- `bin/iac status [--json]`: list the resource ledger, legacy writers, four ownership states per scope and the disposable operation.
- `bin/iac status --check [--obs DIR]`: compare the ledger with snapshots and report gaps.
- `bin/iac project --scope usr [--json] [--out FILE]`: emit the versioned, deterministic usr projection with the host map, usr scope, rendered files and ownership state; other scopes are refused.
- `bin/iac artifacts [--json]`: list selected artifacts and provenance.
- `bin/iac artifacts --verify`: hash each selected artifact on its host.
- `bin/iac plan --scope SCOPE`: write a scope plan from the current snapshots.
- `bin/iac apply --plan FILE`: apply an empty plan and write a no-change receipt.
- `bin/iac render --scope SCOPE`: write a scope's rendered files under `.work/render/`.
- `bin/iac accept --scope SCOPE`: refresh the scope's snapshots and verify its live bytes.
- `bin/iac status WORKLOAD[:ENV]`: live release and health, retained releases, the rollback target, recent activations and pending Stats markers.
- `bin/iac package WORKLOAD[:ENV] --tree DIR --out DIR --revision SHA (--executable PATH | --image IMAGE --user UID:GID) [--var NAME=VALUE] [--secret NAME]`: write a reproducible schema-2 archive and `artifact.json` from a built release tree; applications call it instead of writing descriptors themselves.
- `bin/iac deploy WORKLOAD[:ENV] [--artifact DIR] [--yes]`: deploy the selected artifact from the local store, or import and deploy `DIR`; production needs `--yes`.
- `bin/iac rollback WORKLOAD[:ENV] [RELEASE] [--yes]`: reactivate the verified previous release, or the named one.
- `bin/iac settle WORKLOAD[:ENV] [--takeover RUN] [--yes]`: settle an interrupted run once its process is proven gone; `--takeover` names a run from a controller the operator knows has stopped.
- `bin/iac backup WORKLOAD[:ENV] [--yes]`: run the record's backup export and keep a digest-verified copy under `~/.local/state/iac/lifecycle/backups/`.
- `bin/iac restore WORKLOAD[:ENV] BACKUP [--yes]`: upload a stored backup by digest, verify it on the target and run the record's restore.
- `bin/iac stats-guest --guest-command COMMAND`: pass stdin and a shell command to the inventory-selected Stats guest.

## Boxes

Paths are relative to `boxes/`, except `bin/boxes`.

- `bin/boxes`: the entry point; `boxes.xsh` dispatches to `lib/`. IaC and Boxes share no modules, and both have an `options.xsh`, so each has its own `xsht-config.ini`.
- `lib/options.xsh`: the one declaration of every command; parsing and help both come from it.
- `lib/engine.xsh`: environments, and the operations that change them and recover from interruption.
- `lib/sessions.xsh`: the tmux servers that jobs and interactive sessions run in.
- `lib/containers.xsh`: the containers that environments can run in, on the ctrs engine.
- `lib/limits.xsh`: the time and output limits of a command in a native environment.
- `lib/copies.xsh`: copying a workspace, and noticing that it changed meanwhile.
- `lib/remote.xsh`: running boxes on another machine over SSH.
- `lib/receipts.xsh`: what boxes tells Stats about finished changes and jobs. `lib/stats_producer.xsh` is copied verbatim from Stats and pinned by `lib/stats_producer.lock`; never edit it.
- `lib/release.xsh`: the version.
- `templates/`: one file for each way to make an environment. `image/`: the control host's image.
- `tools/setup.xsh`, `tools/tasks.xsh`: toolchain setup and tasks, run by Buildlib.
- `bootstrap/`: Buildlib's task entry, copied verbatim, and its lock, whose XSH rows repeat the root's `bootstrap/xsh.lock`.
- `sources.lock.json`, `tools.lock.json`: upstream and owned tool pins. XSH is pinned once, in the root's `bootstrap/`.
- `tests/`: `*_test.xsh`, all offline.
- Its documents: [architecture](docs/boxes/architecture.md), [development](docs/boxes/development.md), [image design](docs/boxes/rfc/BOX-1-alpine-image.md), [lifecycle design](docs/boxes/rfc/BOX-5-lifecycle.md) and [runbook](boxes/runbook/README.md).

Its rules, beside those below:

- `make -C boxes setup` once, then `make -C boxes check` before reporting a change to it done. It never contacts a host. `make check` at the root does not run it.
- Every tool comes from a lock through `make -C boxes setup`. No Homebrew, no reliance on a tool found on `PATH`.
- Change its Google Cloud resources only through the [cloud engine](docs/cloud-engine.md). They are declared in `inventory/cloud/boxes.toml`. Never use `gcloud`: its default configuration holds a work login.
- Do not copy code, configuration or credentials from Box2. See [provenance](docs/boxes/charter.md#provenance).
- Help lists only commands that work.

## Rules

- Desired state is committed under `inventory/`. Observations go to `.work/obs/`; receipts to `~/.local/state/iac/`. Neither observations nor receipts are committed.
- Adoption is zero-diff. A plan that would change a production resource is a discrepancy to record, not to apply.
- Secrets are references only: names, paths and modes. Values never enter the repository, a snapshot, a receipt, a log or a fixture.
- `iac` owns the release lifecycle (install, atomic switch, restart, readiness, retention, rollback) through one engine, `lib/lifecycle.xsh`. A container application supplies an activator that `iac` invokes; applications own their build, schemas, runtime contract and data migrations.
- XSH on the pinned runtime and its standard library only; no third-party runtime dependency. `make` targets are thin POSIX `sh`.
- Cross-repository comparisons use the revisions in `tests/fixtures/delegation/integration.toml`; a checkout at another revision fails instead of passing silently.
- Threadripper is the only controller and its host record uses `transport = "local"`: `iac` there runs its commands in a local shell under the record's elevation, never over ssh to itself. Keep one host list; do not add a second one or an environment switch for the controller.
- Scratch and worktrees live under `.work/`, never `/tmp`.
- Commits are Conventional Commits. Code comments never cite the roadmap.
- No formatters. Run the narrowest check that proves the change.
- Preserve other agents' dirty trees, processes and checkouts.
