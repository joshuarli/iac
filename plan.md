**Yes. I would create `joshuarli/iac` and make it the authoritative home for your deployed infrastructure.** Your fleet has reached the point where an application repository is an awkward place to own shared machines, routing, identity, storage, and recovery.

The key boundary should be:

> **Application repos define and build the software. `iac` defines which versions run, where they run, how they connect, and how they are operated and recovered.**

That means moving environment-specific deployment configuration into `iac` even when it belongs to only one application. Otherwise, you would still need to inspect several repos to understand production.

## Why this fits your current repos

I checked the current default branches of `stats`, `stuff`, `discover`, and `usr`. There is already substantial infrastructure ownership spread across all four:

| Repository | Infrastructure currently mixed into it |
|---|---|
| **`stats`** | Host inventory, production guest management, SSH transports, tunnels, the private producer proxy, and deployment orchestration. Its deployment script combines building the application with knowledge of Lisa, Threadripper, guest access, and production paths. |
| **`stuff`** | Shared Caddy, CoreDNS, identity, and Cloudflare tunnel definitions, alongside registry deployment, storage, replication, and recovery. These services support multiple applications. |
| **`discover`** | Production and preview hostnames, listener ports, container identities, persistent directories, runtime configuration, and remote activation. |
| **`usr`** | The host inventory consumed by `sync hosts`, Tailscale policy, and the deployment of the `usr-setup` Worker serving your setup script. |

Sources: [Stats deployment and host inventory](https://github.com/joshuarli/stats/tree/9b7256fdabf9a63f05d9bf2f9700eced815648b7/deploy), [Stuff shared edge](https://github.com/laputa-systems/stuff/blob/cd07724f70a5097a9a110a6314c91fafff782ad1/deploy/native/edge/README.md), [Discover activation](https://github.com/joshuarli/discover/blob/354b4e57ea25f32f618d57f2a993d9d2fac02ce6/deploy/workerd/activate.mjs), [usr host selection](https://github.com/joshuarli/usr/blob/4a766fbcee3c393d105451d4f57f9d03701749f5/tools/sync/fleet.py), and [usr setup Worker configuration](https://github.com/joshuarli/usr/blob/4a766fbcee3c393d105451d4f57f9d03701749f5/host/workers/setup/worker.config.json).

The timing is also good. The latest Stats retirement record says Lisa’s OpenOrange/Rivet runtime was removed and the independent services took over. However, older configuration and documentation still coexist with those newer records. **A reconciled inventory is therefore an essential first step.** Copying the old deployment directories wholesale would import contradictory descriptions of production. This assessment comes from repository code and records; the executing agent should verify the actual hosts before transferring ownership. [Retirement record](https://github.com/joshuarli/stats/blob/9b7256fdabf9a63f05d9bf2f9700eced815648b7/campaign-no-oo.md).

## The ownership boundary I would use

| Concern | Authoritative owner |
|---|---|
| Hosts, VMs, server profiles, service placement, resource limits | `iac` |
| DNS, routes, tunnels, tailnet policy, shared ingress and identity configuration | `iac` |
| Production and preview configuration, secret references, storage attachments | `iac` |
| Selected application artifacts, runtime versions, rollout and recovery orchestration | `iac` |
| Backup schedules, retention, destinations, restore procedures | `iac`, invoking application-owned backup/restore operations |
| Application source, schemas, migrations, protocols, health/readiness behavior | Application repo |
| Build, test, packaging, release artifacts, runtime/configuration contract | Application repo |
| Personal workstation configuration, agent harnesses, reusable installation machinery | `usr` |
| Repository governance, software dependency analysis, upstream tracking, build qualification | Existing `stuff` fleet tooling |

That last distinction matters because your new `repomod upgrades` machinery already has a dependency graph, qualification evidence, bootstrap handling, and a place for rollout relationships. **Integrate `iac` with that work.** Let the existing tooling determine which software is qualified for adoption, while `iac` owns the deployed selection and executes the rollout. Any overlapping deployment-order metadata should have one authority and a defined consumer. [Current upgrade-planning contract](https://github.com/laputa-systems/stuff/blob/cd07724f70a5097a9a110a6314c91fafff782ad1/docs/upgrades.md).

### Three things I would insist on

**1. Make the initial migration an ownership transfer with unchanged production behavior.**

Keep the current artifacts, service names, storage paths, resource identities, and routing. First demonstrate that the new repository describes what is already running. Then transfer the commands and workflows that manage it. Runtime upgrades and storage changes should remain separate changes with their own evidence.

This is particularly relevant to Stuff: its operations documentation records Caddy reloads resetting keep-alive connections and describes reader withdrawal/draining as the established rollout mechanism. A directory reorganization should not trigger an ingress reload. [Stuff operations](https://github.com/laputa-systems/stuff/blob/cd07724f70a5097a9a110a6314c91fafff782ad1/docs/native-host.md).

**2. Make reconstruction possible.**

Discover’s current activator inspects an existing container, obtains configuration from its mounts, and hardlinks its existing `workerd` binary into the next release. That can update a running installation, but it cannot independently describe how to build a replacement. The extraction should capture those missing inputs and establish an explicit bootstrap/recovery path. [Activator source](https://github.com/joshuarli/discover/blob/354b4e57ea25f32f618d57f2a993d9d2fac02ce6/deploy/workerd/activate.mjs).

**3. Keep everyday operations simple and harness-agnostic.**

A small CLI over validated inventory and your existing proven operations is enough. It should answer “what runs where?”, show a scoped plan, perform a deployment, explain drift, and recover a service. Skills can invoke those commands; the operational logic and state should live outside agent instructions.

One repository can own all of this while retaining separate deployment scopes and locks. Updating Discover should not implicitly touch Stuff or shared networking.

## Coding-agent prompt

```text
Create or adopt joshuarli/iac as the authoritative repository for my deployed
infrastructure, and implement the migration across the affected repositories.

Carry this through working code, cross-repo integration, verification, and
documentation. Do not stop at an architecture proposal or a copied deploy
directory.

Objective
=========

From one checkout, I should be able to determine:

- Which managed hosts and VMs exist.
- Which services and environments run on them.
- The exact selected and observed application/runtime versions.
- How requests reach each service.
- Where authoritative state lives and who may write it.
- How secrets are supplied, without exposing their values.
- How each service is deployed, checked, backed up, and recovered.
- Which resources remain unverified or outside automated management.

Application repositories own software and its operational contract.
iac owns deployed instances, environment configuration, release selection,
infrastructure resources, and operations.

Keep the implementation small, explicit, and harness-agnostic. Reuse the
existing proven mechanisms. Avoid turning this extraction into a new
application platform.

1. Read the governing instructions and reconcile current state
==============================================================

Read the applicable AGENTS.md files, current usr engineering/TODO/campaign
guidelines, and the relevant stuff fleet policies and skills.

Refresh the repositories and record the revisions inspected. Preserve other
agents' work and dirty working trees.

Start with:

- joshuarli/stats
- laputa-systems/stuff
- joshuarli/discover
- joshuarli/usr

Follow actual deployment references to the other deployed applications,
including Nanoshop, agentctl, Wine, preview instances, failover Workers,
bootstrap endpoints, scheduled jobs, and any other workloads discovered.

Use the existing repository catalog and read-only infrastructure inspection
to establish scope. A repository containing deployment-related code is not,
by itself, proof that its deployment is active.

Inspect source, installed configuration, running services, provider resources,
and recent migration records. Resolve discrepancies explicitly.

Classify resources as active, standby, parked, retired, historical, or
unverified. Keep desired configuration separate from observed state and
record the observation time and evidence.

Recent records describe the retirement of OpenOrange/Rivet and adoption of
standalone/native services. Verify that state. Do not reintroduce old services
because a stale apps.toml, README, or recovery document still describes them.

Establish the applicable fleet-green baseline and source-repository gates.
Distinguish repository CI health from live service health. This migration
must not implicitly launch unrelated dependency upgrades or fork rebases.

2. Establish ownership before moving files
==========================================

Create a concise ownership/migration ledger covering:

- Resource or service instance.
- Current source files and operational commands.
- Observed resource identity and installed configuration.
- Every existing writer: scripts, workflows, schedules, provisioners,
  controllers, and manual procedures.
- New authoritative owner.
- Persistent state and secret references.
- Dependencies and affected services.
- Adoption procedure and verification.
- Recovery procedure.
- Current migration status and unresolved evidence.

For every deployed resource, there must ultimately be one authoritative
configuration path and one coordinated mutation path.

Move to iac:

- Canonical host/VM inventory and host-specific provisioning choices.
- Service placement and production/preview instance configuration.
- Shared ingress, DNS, tunnels, tailnet policy, and identity wiring.
- Installed service units, timers, mounts, permissions, resource limits,
  and environment-specific runtime configuration.
- Cloud/provider resource identities and attachments.
- Selected immutable application/runtime artifacts.
- Deployment, rollback, drift inspection, and recovery orchestration.
- Backup/replication schedules, destinations, retention, and restore runbooks.
- Fleet monitoring targets and deployment-specific verification policies.

Keep with application source:

- Application implementation and tests.
- Schemas, migrations, data formats, and protocol compatibility.
- Build and packaging logic.
- Runtime/configuration requirements.
- Health, readiness, drain, and shutdown behavior.
- Application-semantic export/import, backup validation, and migration logic.
- Local development and disposable test environments.
- Generic installers or service templates that are part of the product.

Keep personal tools, home configuration, and agent/harness machinery in usr.
Keep reusable provisioning implementations there initially where moving them
would add risk; iac should select their revision/profile and own deployment
inputs.

Keep repomod and software-production policy in their existing owner.
Do not move an entire directory solely because it is called deploy, host,
fleet, or cloudflare.

3. Create the canonical inventory and operating model
=====================================================

Create joshuarli/iac if it does not exist. Preserve an existing repository if
it does. Use private visibility initially unless my existing instructions
or repository choice establish otherwise, because the migration crosses
repositories with different visibility.

Use a small, versioned, validated data model. Prefer a familiar data format
and a thin implementation over a new configuration language.

Represent hosts, service instances, shared resources, release selections,
and operational dependencies with stable identifiers.

For each service instance, capture the applicable information:

- Source repository and application identity.
- Environment and host/VM placement.
- Immutable artifact identity, digest, and full source revision.
- Required runtime/tool versions and their provenance.
- Entrypoint and configuration inputs.
- Listeners, ingress, domains, authentication boundary, and network access.
- Persistent storage and storage namespace identities.
- Secret references and expected ownership/permissions.
- Readiness and functional verification commands.
- Backup/restore requirements.
- Rollout, compatibility, and writer-authority constraints.

Capture existing identities faithfully. Do not infer active production
versions from repository HEAD or floating tags.

Unknown live facts must remain visibly unknown. Desired state, observed
state, and successful application receipts are different things.

Keep secrets, databases, provider state containing secrets, and runtime
receipts out of source control. Document where operational state lives,
how it is locked, and how it is recovered.

Use independent scopes for services and shared infrastructure. One repo
must not imply one all-or-nothing apply operation.

4. Separate application packaging from environment deployment
============================================================

Establish the smallest useful artifact/contract boundary.

Application repos should produce a tested deployable artifact with:

- Full source revision.
- Content digests.
- Runtime requirements.
- Entrypoint.
- Required configuration/binding names.
- Health/readiness and compatibility information.
- References to supported migration and recovery operations.

iac selects and installs that artifact and supplies environment-specific
values. Preserve existing provenance and release-gate checks.

Split current scripts where they combine building an app with SSH,
production paths, domains, service management, and activation.

A convenience command may build an explicitly selected source revision and
then delegate, but it must preserve the boundary and record the actual
artifact. Applying an infrastructure plan must not silently fetch latest
source or rebuild from a mutable sibling checkout.

Normal application development, testing, and packaging must continue to
work without production secrets or an iac checkout.

Keep app configuration schemas and logical binding requirements with the
app. Put actual domains, resource attachments, secret references, and
deployment values in iac.

5. Provide a small operator interface
=====================================

Provide a documented CLI with capabilities equivalent to:

- inventory/status: explain what runs where, with desired versus observed
  versions, evidence freshness, and unknowns.
- validate: check schema, references, ownership, resource conflicts,
  artifact requirements, and dependency consistency.
- plan: show the exact scoped changes and their affected resources.
- apply: execute a previously identified plan with precondition checks.
- check/drift: inspect actual configuration and service behavior.
- rollback/recover: invoke the supported service-specific recovery path.

Command spelling is your choice. Prefer existing machinery where suitable.
Provide useful human output and stable JSON for automation.

Validation and planning must not mutate production. Separate capturing live
observations from planning against captured inputs when that makes behavior
clearer.

Plans must identify their configuration revision, artifact selection,
scope, and relevant expected current state. Reject stale/conflicting plans
before mutation. An unknown observation is not proof that nothing changes.

Use appropriate locks for shared resources and deployments. Default
production mutation concurrency to one.

Preserve atomic installation, artifact verification, existing drain logic,
failure recovery, and interruption behavior. Do not replace robust
activation code with an unstructured sequence of SSH restarts.

Record application revision, artifact digest, iac revision, configuration
identity, affected resources, and verification results in deployment receipts.

A no-op plan/apply must leave target resources unchanged, with no service
restart, ingress reload, or provider update. Writing a local audit receipt
does not count as changing the target.

6. Perform adoption without changing production behavior
========================================================

Sequence the work so each step is independently reviewable:

A. Capture the reconciled inventory, current writer paths, and live baseline.

B. Establish packaging/contracts and implement iac configuration and
   operations without changing live release selection.

C. Compare iac's intended installed configuration with actual configuration.
   Produce a no-change adoption plan, or explicitly identify discrepancies
   requiring separate treatment.

D. Transfer authority one scope at a time. Preserve resource IDs, application
   versions, service names, paths, storage, credentials, and network behavior.

E. Switch former deployment commands and workflows to thin, explicit iac
   delegation, or retire them with actionable instructions.

F. Verify the new path, idempotency, scope isolation, and service behavior.

Stage coordinated cross-repo changes so old commands cannot unexpectedly
resume independent writes during the transition. Compatibility wrappers must
resolve a known compatible iac installation/revision and fail clearly when
it is missing.

Do not require a particular sibling-directory arrangement or mutable
network fetch merely to run local validation.

Where an existing stateful IaC tool already manages a resource, use its
supported ownership/state-transfer mechanism. Do not recreate a resource
to change which repository owns it.

Centralization must preserve current behavior. Keep runtime upgrades,
filesystem conversion, storage relocation, credential rotation, and
application schema changes outside this migration unless separately
required and explicitly justified.

7. Address the concrete repository traps
========================================

Stats
-----

Inspect deploy/hosts.json, deploy/native/, deploy/deploy-host.sh,
deploy/add-host.sh, observer configuration, and current recovery tooling.

Move actual host/guest topology, SSH transports, tunnels, producer-proxy
configuration, service placement, deployment selection, and operational
policies into iac.

Keep Stats application code, telemetry protocols, statsctl, reusable agent
installation support, and application-level recovery semantics with Stats.

Preserve receiver-before-producer compatibility requirements.

Do not change SQLite durability or storage configuration as part of this
extraction. Preserve the known storage-incident evidence and distinguish
pre-existing health failures from migration regressions.

Stuff
-----

Inspect deploy/native/edge/, native registry deployment, tunnels, Store,
replication, guest definitions, failover configuration, and remaining active
definitions under historical deployment directories.

Move shared edge and deployed topology into iac. Keep registry implementation,
publication semantics, native adapters, and application correctness tools in
Stuff.

Preserve established reader withdrawal, draining, restart, and restoration.
Avoid ingress reloads caused solely by the repository move.

Preserve the single authoritative publisher, fencing, leases, publication
state, storage identities, and replica ordering.

Retained old Engine depots are historical archives. They are not safe
rollback writers after the native publisher has accepted mutations.

Preserve Cloudflare resource identities and the distinction between Worker
routes and custom domains. Preserve the exclusion of mutation paths from
read failover.

Discover
--------

Inspect deploy/workerd/deploy.sh, activate.mjs, serve-config.mjs,
generate.mts, application cloud configuration, Make targets, and gate checks.

Keep artifact generation and local test-runtime support with Discover.
Extract environment-specific names and values from mixed generators.

The current activator depends on an existing container and reuses its runtime.
Capture those dependencies explicitly and provide a replacement-host path.

Preserve Worker names, Durable Object class/namespace identities, bucket
identities, SPACE_NAME, and persistent directories. A namespace rename can
silently select different state.

Preserve the existing single-writer activation model for durable state.
Do not launch simultaneous writable instances against the same state as an
attempt at generic blue/green deployment.

usr
---

Inspect tailscale/, tools/sync/fleet.py, host/setup-deploy,
host/workers/setup/, and server-provisioning inputs.

The current sync-host inventory comes from the Tailscale policy's hosts map.
Migrate consumers to the canonical inventory instead of creating another
independently maintained host list.

Keep sync hosts convenient through an explicit inventory interface or
versioned projection. Keep local diagnostic use possible without a fresh
network fetch.

Move deployed Tailscale policy and setup-Worker placement/routes into iac.
Keep setup application code and reusable installer implementation in usr.

The Alpine provisioner recognizes managed files using committed source
history and requires a full clone. Preserve that ownership mechanism.
Keep its implementation in place unless you implement and verify a real
ownership migration.

Personal tool synchronization may deliberately follow current releases.
That behavior must not silently determine production runtime pins.

Other services
--------------

Inventory every discovered deployed workload and its operational owner.

In particular, distinguish an application's current source protocol from
its deployed protocol. Existing agentctl deployment records describe a v2
release while newer source requires a coordinated host rollout. Verify the
current situation and preserve the selected deployed release during adoption.

8. Integrate with existing fleet tooling
========================================

Register iac with the existing repository catalog and applicable CI/policy
checks.

Inspect current repomod upgrades tooling and fleet/upgrades.toml before
adding dependency or rollout metadata.

Keep source/build dependency analysis, upstream tracking, and qualification
with existing tooling. iac owns actual deployment instances and selected
releases.

Reference stable repository, component, service, and artifact identities.
Where rollout relationships overlap, choose one authority and adapt its
consumer; do not maintain duplicate editable graphs.

Preserve the distinction between build order, runtime dependencies,
compatibility rollout order, and optional telemetry relationships.

Skills may explain and invoke the CLI. No operational behavior should
depend on Pi, Claude Code, Codex, another harness, or undocumented agent
session state.

9. Prove recovery and operational independence
==============================================

For each managed service, document the base-host prerequisites, required
artifacts, secret provisioning, persistent-state restore, startup, and
functional verification.

Implement missing reconstruction steps discovered during extraction.
Clearly identify substrate prerequisites that remain outside automation.

Demonstrate reconstruction in disposable infrastructure for representative
stateless and stateful services. Exercise actual supported backup/restore
semantics and report the coverage precisely.

Preserve a verified recovery path when Stuff, Stats, or the normal ingress
is unavailable. Recovery tooling must not depend exclusively on the very
service it is trying to restore.

Keep independent deployment/health evidence. Reporting to Stats must not
be the sole record of success or the prerequisite for restoring Stats.

Treat application rollback and state rollback separately. A previous binary
is usable only when compatible with current state. Never automatically
restore an old database or restart a stale writer to recover a deployment.

10. Verify the meaningful risks
===============================

Reuse existing tests and add focused checks for the ownership and execution
boundary. Cover at least:

- Invalid inventory, conflicting ownership, missing references, and
  incompatible artifact/configuration contracts rejected before mutation.
- Artifact digest/provenance failures rejected before activation.
- Scoped plans that cannot mutate unrelated services or shared resources.
- No-op adoption and repeated apply leaving target resources unchanged.
- Stale plans, concurrent operations, interruption, and partial activation
  failures preserving a recoverable state.
- Recovery using documented inputs instead of unexplained files copied
  from a live machine.
- Former commands and workflows delegating correctly, without bypassing
  release qualification.
- Production configuration and secret values staying out of artifacts,
  logs, and inappropriate public repositories.

Use real functional probes in addition to process/health checks.

For Stuff, preserve availability throughout ownership transfer and verify
full response bodies/digests, registry endpoints, and long downloads where
relevant. Preserve acknowledged publication state.

For Stats and other applications, verify representative authenticated
operations, state continuity, ingestion or background work as applicable,
and correct release attribution.

Perform fault and restore drills in disposable environments. Production
should not be wiped, reinstalled, or deliberately interrupted to prove this
repository extraction.

11. Finish the migration and make the result understandable
==========================================================

Update README, AGENTS sources/templates, operational docs, Make targets,
workflows, and relevant campaign/TODO records.

Application docs should explain their software contract and point to iac
for the actual deployment. Mark historical infrastructure instructions
clearly so they cannot be mistaken for current operations.

Remove duplicate active configuration and independent production mutation
paths after their replacements are verified. Preserve useful provenance,
incident records, and source history.

Completion criteria:

- Every discovered deployed workload is represented with an explicit owner
  and evidence status.
- iac is authoritative for infrastructure and environment deployment choices.
- App repos still build/test independently and produce verified artifacts.
- Existing deployment commands have a clear migration/delegation path.
- Canonical inventory consumers, including usr, are integrated.
- Applicable no-op adoption and real deployment/recovery paths are verified.
- Shared resources have coordinated ownership and scoped locks.
- Live state and writer authority are preserved.
- No superseded configuration remains an accidental active deployment path.
- Remaining access or automation gaps are specific and visible.

Make coherent, scoped commits and satisfy the required repository gates.

The final report must include:
- The resulting ownership boundary.
- Repositories and resources migrated.
- Canonical operator commands with examples.
- Verification and recovery evidence.
- Exact remaining blockers or unverified resources.
- Any former commands or operational procedures that changed.

If access blocks a resource, complete the independent work and identify
the precise missing access/evidence. Do not present a copied directory,
an unverified inventory, or an implementation plan as completed migration.
```