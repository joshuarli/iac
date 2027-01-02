# Roadmap

This is the single plan for this repository: all current and future work, and the handoff for resuming it. Campaigns are sections below, and their items interleave in **Sequence**. "Resume the roadmap" means continue from **Status**.

## Status

- Owner direction, 2027-01-01: prove the [XVMM-backed Boxes VM lane](#xvmm-backed-vm-proof) for trusted single-operator workloads, dogfooding XSH. This is technology qualification, not a commercial service campaign. Resume the Boxes VM lane from its proof gates when working on Boxes; other campaigns retain their existing status and sequence.

**resumed 2026-12-22 (owner: get the boxes VM into useful fleet service).** Campaign: [cloud engine](#campaign-cloud-engine), boxes first. The owner declared the Lisa evacuation complete on 2026-12-20.
- Last accepted: `master` at `9802155`. `make xsh-check` passes (669) in a fresh clone on Threadripper. `make accept-close` left the per-change CI gate on 2026-12-21 (owner decision) and runs when a campaign closes; it still reports the stale review digest in docs/report.md, which the next close records.
- Threadripper is boxes' only controller since 2026-12-21 (the state and its encrypted copies are there; the key stays with the owner). Its sign-in works: a read-only `plan` of the real state there shows nothing to change, though the service account is not looked at without a `cloud-platform` token.
- Done: iac runs on Threadripper itself (`transport = "local"` for threadripper; a guest behind a local runner is reached through a local `ssh`), checked read-only: `stats:production` status and `accept-scope` edge and stats show no change.
- Done: CE-2. Its first complete instance drill passed on Threadripper on 2026-12-21 at `9802155` (04:06 to 05:21 UTC): 165 changes killed, none left unfinished, all settled, nothing left in Google. The run before it stopped at a change that Google had done but not yet listed; `settle` now waits for the listing instead of taking the engine's own change for someone else's.
- Done: CE-1, CE-3, CE-4 and state copies. The service account was adopted on 2026-12-22 on Threadripper with a `cloud-platform` token from the owner's `gcloud` sign-in on `sentry`, which was not kept. A plan of the real state, account included, then showed nothing to change.
- Next slices, in order:
  1. Done 2026-12-22: the role condition and the grant are applied, and the free drill (30 changes killed, all settled) and the probe pass as `iac-engine`.
  2. Done 2026-12-23: the kept sign-in on Threadripper acts as `iac-engine`. Google offers the scope `auth/iam` at sign-in. With it, `probe` passes, and a plan of the real state, service account included, shows nothing to change. `gcloud` and its Python are removed from boxes by its PR #26.
  3. Done 2026-12-22: CE-5 with boxes BOX-3. The instance runs from its Alpine disk with a separate data disk. Going back to Ubuntu and forward again through the engine was shown, each in under two minutes; then the Ubuntu disk was deleted, and what is left fits the free allowance. boxes no longer uses OpenTofu. `gcloud` goes after the sign-in of step 2.
  4. Done 2026-12-22: BOX-4. `boxes` is in `inventory/hosts.toml`, `observe` reads it, and it is reached over Tailscale only: the public SSH rule is deleted, and access came back by itself after two reboots. The first real XSH change was tested and committed there (`16a5d35`).
- Next, in this order (owner, 2026-12-22):
  1. One host registry, which is `inventory/hosts.toml`; boxes and usr do not keep their own. Done early, at the owner's request of 2026-12-22, because usr reads them now: `lifecycle`, `retiring` and `reconcile`, which usr takes as the rendered `tools/sync/hosts.json` and uses for `sh sync hosts repos`. `boxes` is `static` and has its `tailnet` address, but is not resynced, because its `reconcile` is empty; its swarm environments stay unregistered. Its admission limits, `memory_reserved` and `cpu_lanes`, are declared, and usr's `agent-admit` refuses to start work there until a budget tree enforces them; that tree waits for a published launcher (USR-246). `threadripper` declares a free-disk floor, `disk_free_min`. `bin/iac host` enrolls, examines, reconciles, replaces and retires a host, so no one edits the record, the policy's host map and usr's copies by hand; it has not run against a live host yet. Still to come: add a field only when usr reads it to place work: architecture, OS, CPU, memory, disk, isolation, supported work, cost class. What is observed (free capacity, active leases) is runtime state and stays out of Git. usr places and admits work from it (USR-246). Threadripper and boxes qualify through the same interface. No daemon, scheduler or cluster software.
  2. Done 2026-12-23: one `e2-standard-2` ran for three hours, for about $0.21 at list prices, and Google deleted it and its disk at the announced time. Nothing is left. A job cost between $0.01 and $0.15 by its run time, but the worker is slow, and it gains nothing over asking Threadripper for the right amount of memory (2 GB for `xsht test` here, not 4). So step 3 is not justified now: [what the trial showed](cloud-engine.md#what-the-trial-showed). Google lists $10 a month of Cloud credit for Google AI Pro ([plans](https://developers.google.com/program/plans-and-pricing)). Whether this billing account receives it, and when it expires, is not checked.
  3. Starting workers on demand, Spot and other providers: only if that trial justifies it.
  4. In work since 2026-12-26 (owner): [AWS compute](#campaign-aws-compute), for machines much larger than these.
  5. Native ARM64 workers within the [monthly budget](cloud-engine.md#the-budget). On 2026-12-27 the controller recorded the confirmed credit and the live IAM probe passed. A short [Axion trial](cloud-engine.md#the-arm-worker) built XWeb's Stats page, matched x86-64 byte for byte and left no open Google leases. It used the cloud engine directly. Qualify the shared lease interface and admission on the worker once usr pins the [ARM64 launcher](boxes/development.md#an-image-for-arm64). Before [removing IPv4](cloud-engine.md#an-external-ipv4-address), install the metadata route on the existing control host and prove recovery without that address.
- Boxes moved into this repository on 2026-12-23. Its plan is [below](#boxes); its commands and state stay separate.
- Done 2026-12-23: removed the `stuff-failover` Cloudflare Worker and its routes, and the `stuff-replica-sync` service with `/etc/init.d/stuff-replica-sync` and `/etc/stuff-native/replica-sync.env` on Threadripper. Their inventory declarations, adapter checks and tests are gone; DNS records, the Cloudflare zone and the remaining Stuff services stay declared and checked.
- Parked: none from this campaign. The `evacuation/cutover` worktree and the `xsh4-container-tests` branch belong to other lanes.
- First command, on Threadripper: `cd ~/repos/iac && git pull && TMPDIR=$PWD/.work/tmp make xsh-check`.

## Campaign: AWS compute

**Goal (owner, 2026-12-26).** One command gets a large machine from AWS, the fleet works on it, and it is gone when its lease ends. The first user is Manganese. The owner's brief also named Akamai/Linode; the owner has no account there, so it is out of scope. Prefer working functions over completeness, and few parts over many.

**Started from:** iac `a1f295b28`, usr `67f9fc0a4`, xsh `9e5f075b6`, stats `d930a30a1`, manganese `c75d52f39`.

### Decisions

- **Leases, not declarations.** The cloud engine changes declared Google resources by reviewed plans. A worker is never declared: a lease makes it, keeps it and ends it. [`lib/compute.xsh`](../lib/compute.xsh) is all that a provider has to do, and the one interface that the lanes share.
- **Commands.** `boxes providers|offers|acquire|hosts|renew|release|gc|costs|credits` start `tools/compute.xsh` in this repository. It runs on Threadripper, which holds the credentials and the ledger. The control host's bundle does not have it.
- **One ledger.** `lib/cloud_budget.xsh` already writes a lease down before a request that costs money. It learns whose lease it is, and has limits for each provider and for all together. AWS starts at $0 out of pocket: only credit that AWS confirms, or that the owner has recorded, can be spent.
- **`RunInstances` with a client token,** one offer after the other in the order that `offers` prints. It makes one machine however often it is repeated, and says which offer was full. No fleets, launch templates or Spot requests that last. Spot always names the highest price, and never becomes on-demand by itself.
- **A machine ends without us.** Three things end it, and each works alone: a one-time schedule at AWS (EventBridge Scheduler), the machine's own timer (it is made so that switching off deletes it), and `boxes gc` on Threadripper.
- **Our own Alpine disk.** `boxes/image` builds it, and the EBS direct API writes it into a snapshot, block by block, without S3 or a conversion. XFS, musl, no systemd, and what a worker needs is already in it.
- **IPv6 only,** with no rule that lets anything in. A machine is reached over the tailnet, and reaches GitHub through Threadripper as [exit node](cloud-engine.md#reaching-ipv4-without-an-address). `--ipv4 REASON` buys an address for $0.005 an hour.
- **A worker gets no secret that is worth keeping:** one key for the tailnet that works once, for a short time and only with `tag:cloud-worker`. AWS credentials, vault contents and lasting Tailscale keys stay on Threadripper.
- **vCPUs are not cores.** `offers` shows both, from what AWS reports for each type.
- **No AWS CLI or SDK in what we ship.** The CLI is installed on Threadripper for the owner's sign-in, and to compare answers during development.

### What a new account allows

Seen in the account on 2026-12-26: it is on the free plan, which charges nobody and [ends after six months or with the credit](https://aws.amazon.com/blogs/aws/aws-free-tier-update-new-customers-can-get-started-and-explore-aws-with-up-to-200-in-credits). AWS denies it Spot instances, and it starts only types of the Free Tier, of which the largest have 2 vCPUs. So a machine of 16 vCPUs needs the paid plan. That is the owner's decision; nothing here does it.

### The first machine

An `m7i-flex.large` (2 vCPUs, 8 GiB, $0.10671 an hour with its disk) ran for 38 minutes on 2026-12-26 and built XSH at `d3eddeef`, in the debug profile with two jobs:

| Step | Time |
| --- | --- |
| From the request until it joined the tailnet | 48 s |
| Clone XSH, then the first install of the toolchain | 5 s and 30 s |
| Clean build | 225 s |
| Incremental build after a change to one file | 15 s |
| Test shard `core/tests/test-a`, 327 tests, all passed | 285 s |

- **It cost** at most $0.17 of credit with everything that was tried before it.
- **It had** an encrypted disk grown to its full size, no public IPv4 address, GitHub over IPv4 through Threadripper, and an end that `boxes renew` moved in the ledger, at AWS and in the machine.
- **Nothing was left** after `boxes release`, by AWS's own lists: no machine, disk, address, interface or schedule. The image stays.
- **8 GiB is too little** for XSH's optimized profiles, where one `rustc` needs 5.6 GiB. The build was killed for memory, and the machine lived on.
- **A larger shard** was stopped after 12 minutes. By then 1,336 of its tests had passed and 5 had failed; nobody has looked at why.

### Lanes

| Lane | Result | Owns | Accepted when |
| --- | --- | --- | --- |
| A1 Provider | `lib/aws*.xsh`: signing, credentials, EC2, prices, quotas, plan and credit, the end schedule, snapshots and images; a pretended AWS | `lib/aws*.xsh`, `tests/support/fake_aws.xsh`, `tests/xsh/test-aws*.xsh` | AWS's signing vectors pass; every request and error is tested without a network; read-only calls agree with the AWS CLI |
| A2 Lifecycle | Offers, acquire, renew, release, gc, costs and credits over any provider; the ledger for all of them | `lib/compute*.xsh`, `lib/cloud_budget.xsh`, `tools/compute.xsh`, `inventory/cloud/budget.toml`, `boxes/boxes.xsh` | Parallel acquisitions cannot pass the budget, and a coordinator killed at any step leaves nothing that is not found again, both shown with a pretended provider |
| A3 Worker | An Alpine image for x86_64 and ARM64 that starts on AWS, joins the tailnet, ends on time, and says when AWS takes it back | `boxes/image/`, usr's `host/alpine/` | The image starts in QEMU with NVMe and a pretended metadata service, and does all of that |
| A4 Fleet | A worker takes work through `agent-admit` and `cpu-slot`, reports to Stats, and leaves the inventory when it ends; Manganese builds on it | usr, `lib/host*.xsh`, Manganese's rules | A pretended worker is used and drained by the existing commands |
| A5 Real | One small machine, then Manganese: a clean build, an incremental build and a test shard; Google's ARM worker through the same commands | | The three results are recorded here, with what they cost |

A1, A2 and A3 run at the same time. A4 follows A2 and A3, and A5 needs the account, the quota and a credit budget.

### Azure

Added by the owner on 2026-12-26. It is a second provider behind the same [`lib/compute.xsh`](../lib/compute.xsh), with the same commands, ledger, worker image and boot data. Vultr follows when the owner has an account there; Akamai/Linode is dropped.

- **What a new account allows.** A free account has [$200 for 30 days and a spending limit](https://learn.microsoft.com/en-us/azure/cost-management-billing/manage/spending-limit) that stops everything when the credit is gone. It may run [few vCPUs and cannot ask for more](https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/azure-subscription-service-limits). Large machines need the change to pay-as-you-go, which [keeps the credit until day 30](https://learn.microsoft.com/en-us/azure/cost-management-billing/manage/upgrade-azure-subscription) but removes the spending limit for good. That is the owner's decision; nothing here does it.
- **One resource group for each lease.** It holds the machine, its disk and its network interface, so deleting the group ends everything that costs money, and a group without a lease is a leftover. The network costs nothing and stays, in a group of its own for each region.
- **Switched off is not free.** A machine that shuts itself down in Azure still costs its full price. The end at the provider is an [auto-shutdown schedule](https://learn.microsoft.com/en-us/azure/virtual-machines/auto-shutdown-vm), which releases the processor; `boxes gc` deletes the group. A Spot machine is deleted when Azure takes it back.
- **A specialized image.** The disk is ours and complete, so Azure needs no agent in it and gives no user a password. The boot data comes from the metadata service as user data.

| Lane | Result | Owns | Accepted when |
| --- | --- | --- | --- |
| Z1 Provider | `lib/azure*.xsh`: sign-in, the Resource Manager, sizes, prices, quotas, machines, the end schedule, images, a bootstrap; a pretended Azure | `lib/azure*.xsh`, `tests/support/fake_azure.xsh`, `tests/xsh/test-azure*.xsh` | Every request, long-running operation and error is tested without a network |
| Z2 Worker | The worker image starts on Azure: Hyper-V, NVMe and MANA drivers, boot data and notices from Azure's metadata service | `boxes/image/` | The image starts in QEMU with a pretended Azure metadata service |
| Z3 Real | One worker within the credit that the owner has allowed | | It joins, builds and is gone, and what it cost is recorded here |

Z1 is merged. Z2 passed its qualification in QEMU on 2026-12-31, together with the checks for AWS and Google. It found that Alpine's clock service dies on a machine that takes its time from the host, as every one at Azure does, which is [solved in the image](boxes/development.md#what-the-qualification-shows). Z3 is next: it needs the image at Azure and a budget that the owner allows. The first credit ends on 2027-01-25.

### Not planned

Spot Fleet, Auto Scaling, reserved capacity, savings plans, NAT gateways, load balancers, a scheduler of our own, a daemon, a benchmark suite of providers.

## Boxes

The `boxes` command, its host image and their documents live here since 2026-12-23, with their history from `joshuarli/boxes`. Read the [charter](boxes/charter.md) before design decisions. Tickets keep their `BOX-` numbers in [work/tickets](../work/tickets).

- Threadripper runs the full suites and builds. What the control host is good for is in [What the control host can do](boxes/architecture.md#what-the-control-host-can-do).
- The state that OpenTofu last had is kept in `~/backups/boxes-opentofu/` on Threadripper.
- First command: `cd ~/repos/iac && git pull && make -C boxes setup check`.

### Development container without Alpine

The `container` template still selects the Alpine musl toolchain image. A
local x86-64 root passed the same [development smoke test](boxes/development.md)
as the incumbent image with the normal container budget. A production
replacement needs a release containing the shell fix in
[ish #132](https://github.com/joshuarli/ish/pull/132), a published non-copyleft
Make implementation that preserves the existing workload, and qualified
portable trust acquisition and updates. Rebuild it from published pins and
qualify HTTPS checkout,
representative fleet builds, lifecycle, budgets, Git safety and recovery on each
target. The local x86-64 trial did not prove those gates or ARM64. Existing
environments retain their stored template. The control host and leased-machine
Alpine provisioner stay separate; no desktop is required.

The lanes run in parallel. Lanes B, C and D do not wait for the control host or touch live infrastructure.

| Lane | Goal | Now | Then |
| --- | --- | --- | --- |
| A Infrastructure | The control host does real light work, through `boxes --host josh@boxes` | Light work on the host | BOX-10, once Secure Boot matters |
| B Core product | Environments, jobs and copies work on a local machine, then over SSH | BOX-28 | |
| C Fleet compliance | Fleet policy and CI check every change | BOX-11 | |
| D VM proof | Trusted local VM environments on [XVMM](https://github.com/laputa-systems/xvmm), dogfood XSH | [XVMM-backed VM proof](#xvmm-backed-vm-proof): pin and qualify the narrow consumer surface | Local lifecycle, then real workload and fork/restore measurements |

| Open milestone | Done when |
| --- | --- |
| Own host | A second image has been rolled without losing the data disk |
| Remote core | The same commands work on the control host, and a dropped connection loses nothing |
| Agents | `usr` runs agents in environments, including a swarm over forks: [swarm](https://github.com/joshuarli/usr/blob/main/docs/swarm.md) ran on Threadripper with unmodified boxes and a real model on 2026-12-24 |
| Workers | Heavy environments run on Threadripper or Niceforge |
| Qualification | A month of daily use, plus recovery drills, within the [budgets](boxes/architecture.md#budgets) |

### XVMM-backed VM proof

**Owner decision, 2027-01-01.** The VMM for Boxes' experimental `Vm` isolation backend is [XVMM](https://github.com/laputa-systems/xvmm), the XSH-native monitor, rather than a separate Firecracker integration. Dogfood XSH as extensively as practical; use Firecracker as the parity/conformance/performance reference only. Keep the charter's single operator and existing CLI; the longer-term business context is in `joshuarli/inc`. Do not turn this lane into a product service.

**Scope:** trusted founder-controlled guest images and workloads, initially on an authorized isolated x86 Linux KVM host. No tenant isolation framework, tenant identity or authorization, durable commercial usage/metering ledger, payment/billing implementation, customer-facing API/SDK, signup, public exposure, paid pilot, or commercial scheduler/control plane. These are outside the roadmap, not next milestones after proof. Only a separate explicit owner decision can open a commercialization phase. Preserve real guest/host VM boundaries, resource limits, fail-closed isolation semantics and upstream conformance. Never run untrusted guests.

**Dependency and ownership.** Read [XVMM's roadmap](https://github.com/laputa-systems/xvmm/blob/main/docs/roadmap.md), architecture and parity contract first. Its README at `9716c518de546a99b2982dcc341a483a5d9d2873` describes Linux/Asterinas x86 boot and an in-progress qualification campaign; the monitor/isolation are not qualified for untrusted use. Check the exact approved XVMM consumer cases, XSH runtime, host capabilities and guest inputs at execution time; do not use an unreviewed scratch candidate or silently change the upstream score/gates. XVMM owns VMM/device/boot/memory/snapshot logic and XSH owns the existing native seams. Buildlib/fleet VM tooling owns shared supervision and pins. Boxes owns environment/job lifecycle and local state; reuse those contracts and avoid a duplicate VM engine. No changes to upstream/siblings, live personal infrastructure, provider accounts, or purchases are authorized by this roadmap edit.

**Sequence, acceptance and resume point:**

| Slice | Result | Accepted when |
| --- | --- | --- |
| D1 Consumer feasibility (next) | Identify the minimal reviewed XVMM/XSH consumer surface and reproducible pinned artifacts; inspect the shared Buildlib VM interface. Choose a disposable authorized KVM test host; the existing e2-micro cannot run nested virtualization. | Exact revisions, hashes, required operations, qualification status and host limits are recorded. Existing offline checks pass; unavailable/unsupported capabilities are explicit blockers, not fallback paths. |
| D2 Local lifecycle | Add a narrow XSH backend for `Vm` in Boxes, using the appropriate reviewed XVMM consumer interface. Typed, pinned guest configuration; create, ready, exec/output/status, stop and destroy. | Trusted real guest executes a known workload on the authorized host; repeat/interrupt/recover tests pass; no orphan VMM, disk or network resources; fail closed if backend unavailable. No native/container or other VMM fallback. Preserve current native/container behavior. |
| D3 Workload dogfood | Use own XSH and representative build/test/agent workloads through the existing Boxes interface; disk clone/fork and snapshot/restore only to the extent qualified. | Record actual versions, host, workload, repetitions, cold start p50/p95/p99, CPU/RAM/disk, fan-out throughput, failures, cleanup and costs. Prove recovery across relevant external side effects and bounded resource use. Do not claim a file copy is a live VM checkpoint. |
| D4 Review | Consolidate evidence and remaining defects/unsupported functions; compare equivalent workload with references when available. | Existing Boxes checks plus actual trusted VM qualification documented. Report useful gains and limitations to owner; stop at technology proof. No automatic product or commercialization phase. |

D1 is the current unstarted slice; no implementation or new qualification is implied by this document. Use `make -C boxes setup check` with pinned tools, obey host admission and use existing scratch conventions. Keep tests offline by default; real KVM qualification is separate and requires authorized host resources. Do not dispatch or interfere with the XVMM controller, claims, live grading or publication. The owner can separately approve upstream fixes where needed. No new BOX ticket numbers are assigned here.

Later, or not at all:

- **Depends on a backend:** suspending idle environments and waking them.
- **After the Laputa Developer environment is in daily use:** moving an environment to another host. Start with its files (`workspace/` and `home/`), not a machine's memory. An environment may start elsewhere only from a complete, verified copy, and only after the first host has given it up. `fork` stays separate and makes a new identity.
- **Evaluate through fleet infrastructure:** giving environments credentials through a proxy instead of copying them. The first trial (BOX-31) passed on 2026-12-24; xfx is the first lasting consumer.
- **Deferred:** public HTTPS access, shared network volumes.
- **Not needed yet:** MCP, an HTTP API, SDKs.
- **Refused:** desktop streaming. Agent skills belong to `usr`.

## Evacuate Lisa

Threadripper is the only required physical server. Keep the publisher, both
readers and store in stuff-primary and Stats in stats-recovery-vm. Preserve
release identities, client URLs, credentials, authentication and access boundaries.

1. Reconcile `bin/iac observe`, `bin/iac status --check`, scope acceptance,
   listeners, Serve, DNS, jobs, volumes, local Git refs and sessions. Classify
   bpoz-linux-fixtures on both hosts from the owning build and writable mounts.
   Preserve unique work, qualification evidence, journals and recovery points
   off Lisa with digest and restore checks. Leave source disks intact.
2. Stage CoreDNS on the destination tailnet address and qualify Caddy and
   identity beside Stats. Resolve the shared 443 listener before promotion.
   Keep tunnel origins loopback-only. Test untrusted headers, peer identity,
   certs, private routes and denial from public ingress. IAC-4 governs DNS
   writes. Check A records for stuff-publish, hq-admin, hq-preview-admin,
   wine-admin, shop-admin, agentctl, tansu and stats-next. Account for the
   old Tansu Serve redirect and mail clients using a literal IP.
3. Move reader/store forwards and the public connector. Transfer replica
   checkpoints and schedule with one sync owner. Verify origin and replica
   freshness, authenticated publication, blobs, mirrors, Cargo, npm, PyPI,
   OCI and independent cold builds. Never duplicate the publisher.
4. In parallel prepare Discover production, preview, Wine and disposable
   preview, Nanoshop, Tansu, agent mail and the Agentctl Workerd hub.
   Keep the Node uplink. Prove mailbox delivery, registration, callbacks,
   sessions and application reads and writes. For each writer qualify an
   isolated restore, verify a backup, quiesce, copy and compare final state,
   activate one writer, route, probe and disable source startup. Rollback
   fences the target and reconciles new writes before routing back.
5. Replace required Lisa builds, Docker contexts, harnesses, runners,
   bootstrap, deployment, backups and health checks. Keep historical Stats
   and benchmark data. Verify ingestion, queries, markers and VM supervision.
6. With an independent management path and active work accounted for, isolate
   Lisa reversibly. Repeat all service and supply checks, IaC observation,
   validation, deployment and rollback, runner jobs and a fresh bootstrap.
   Compare errors and latency at idle and under concurrent fleet builds,
   recording CPU, memory, swap, disk and I/O pressure. Prove unattended
   startup and recovery. Observe continuously through every relevant job
   interval and investigate failed checks or attempted Lisa connections.
   Only then drop mandatory placement, obsolete units, routes, defaults and
   projections. Verify the final ledger and pushed revisions. Leave physical
   disconnection to the owner.

### Evacuation checkpoint · 2026-12-19 UTC

**Do not unplug Lisa.** The first isolation attempt failed. During the
08:57:06–09:17:19 UTC window Lisa was off Tailscale, with independent LAN
management. Pre-cutover agent-mail processes on sentry, m1-max and
Threadripper kept polling its literal IP. A temporary tailnet-only SSH forward
to Threadripper restored service to those clients. The temporary LAN grant and key have been removed.

### Current placement

- The two guests retain their writers. Threadripper runs both guest forwards,
  shared Caddy and identity, CoreDNS, the public connector and the agent mail hub. Preserve identity v1 and X-OO headers
  together until STUF-147. All seven active private A records changed to
  Threadripper under one-time owner authorization. Provider management
  remains read-only under IAC-4. The unrelated stats-next record belongs to
  the failed scale fixture. See Stats bench/results/2026-11-16-campaign-closeout.
- Discover production, preview, Wine, the disposable preview, Nanoshop,
  Tansu and Agentctl Workerd run on Threadripper. The Node uplinks on
  Threadripper and m1-max require the hub. Both reconnected after its
  telemetry release. Tansu's canonical HTTPS origin and passkeys are
  unchanged. The device-specific HTTP redirect is now on threadripper:3000.
  The old lisa:3000 alias no longer redirects.
- Keep source disks intact. Source writers and obsolete ingress are disabled.
  Do not start them against stale state. Fence the destination and reconcile
  newer writes before any reversal. Threadripper holds root-only application
  recovery copies in /var/lib/iac-evacuation/recovery and private Git bundles,
  worktree changes and evidence in ~/qualification-evidence/lisa. Final
  transfer archives were compared before activation. Of 153,749 old registry
  files, 153,744 matched the guest at the same paths by SHA-256. The five old
  pointers and 15,206 Discover archive objects are separately verified under
  registry-pointers and discover-archive. Run sha256sum -c SHA256SUMS in each.
- Stats retains Lisa history. Six service registrations and their marker
  targets now use Threadripper. A Tansu configuration rollout recorded an
  automatic marker. The local producer rule on port 18467 restored fresh
  Agentctl and Discover ingestion after the first drill. Repeat isolation
  with that fix. Keep port 443 closed to bridge clients.

### Repeat and close

1. Refresh the old mail adapters at their owning harnesses without interrupting
   active work. Confirm authenticated delivery from those sessions and zero
   polls to 100.68.104.43:47832 before running
   `ssh -S ~/.s/evac-mail -O exit threadripper` on Lisa. Never restart the
   former hub. Establish independent management again before isolating.
2. Tansu's ingest 401 is resolved: its ingest token was rotated and its events
   arrive. Its deployment marker of 2026-12-23 is pending until the next
   deploy, because Threadripper had no copy of the deploy credential then.
   Check the five Workerd and Nanoshop health responses against
   Stats' required service, status and checks fields. Their 200 responses
   currently fail decoding. Investigate the Niceforge HTTP and SSH probes
   separately from the drained smolrunners controller. Coordinate with the
   active Mac benchmark and qualify a real runner job after restoration.
3. Recheck `bin/iac observe`, `bin/iac status --check`, per-environment
   status, artifact verification and edge, stuff, discover and stats scope
   acceptance. Discover's three observed trees still lack full provenance.
   The disposable preview has no selected predecessor. Preserve its original
   activator in recovery/disposable-activator until a fresh deploy and
   rollback pass. The separate Wine replacement and disposable OpenRC
   lifecycle drills passed. Confirm authenticated application writes,
   backups and restores. The isolated Tansu note survived restart.
4. Repeat cold bootstrap and registry builds. Fresh Cargo builds, npm,
   PyPI and OCI blob checks passed during isolation. PyPI republish found
   1,142 unchanged objects. Prove a real authenticated write and subsequent
   complete registry cycle. The replica sync was removed on 2026-12-23.
   Use current Stuff for `doctor --sample-artifacts` with Alpine packages.
5. Two loaded samples across Stats, publisher, Discover, Nanoshop and Tansu
   returned 800/800 HTTP 200. Per-service p95 was 36–85 ms.
   Investigate the separate OCI connection reset and PyPI probe failure
   even though 30 retries each passed. Compare to idle. Coordinate a reboot
   around active builds and sessions, then verify VM recovery, listeners,
   cgroups, startup order and sustained health through scheduled jobs.
   Do not count an enabled runlevel or a smoke test as an unattended boot.

## Maintenance baseline

**Owner decision, 2026-12-16: demand-driven maintenance after the XSH port.** Maintain existing deployment contracts, reliability and named integration needs (including Niceforge's imported smolrunners engine). No speculative deployment-engine expansion; preserve the separate live-change authorization boundary and existing acceptance gates.

**Cloud engine trial (owner-authorized 2026-12-19):** one slice that creates, updates and deletes a throwaway Google Cloud network and firewall rule. It is an exception to the decision above, and it is done: see the [experiment](cloud-engine.md) and the [campaign](#campaign-cloud-engine), which now carries the owner's direction.

**Fewer and faster (owner-authorized 2026-12-17):** a bounded [simplification investigation](#campaign-fewer-and-faster) of transport amplification, duplicated state and Python compatibility artifacts. FF-0 is done (baseline and ranked candidates recorded); FF-1 starts with its top-ranked high-confidence candidates. It adds no engine capability.

**The XSH port closed on 2026-12-15.** `bin/iac` runs only the pinned XSH runtime. The bounded reliability pass at `41b5ec3` covered file lookup failures and lock contention. The close audit checks the implementation digest, revision, date and verdict in [the report](report.md#review). The owner accepted this pass for closeout without a separate ultrareview.

The XSH port passed 428 tests and inventory validation. `make accept-engine`, `make accept-delegation`, `make accept-life` and `make accept-close` passed. Hosted CI still needs billing and private sibling access (IAC-1). IAC-2 waits on STUF-147. See IAC-3 for the remote pilot. Provider configuration stays read-only (IAC-4).

LIFE (closed):

2026-12-13: LIFE is closed. The owner closed it with handoffs: the remaining work is ticketed in `work/tickets/` (IAC-2 Stuff native and edge Caddy/identity after STUF-147, IAC-3 the smolrunners deploy after the owner's GitHub App, IAC-4 provider configuration stays read-only). The close report is `docs/report.md`.

Reliability follow-up (2026-12-13, after an external review), pushed to `master`:
- `27f6dfc`: every run holds an `flock` claim under the controller's state directory; settle proves the owning process is gone (same host) or needs `iac settle --takeover RUN` (another controller). Two-process race proven in `make accept-life`.
- `e857ff0`: a container release id is bound to its tree, image and user; a redeploy of the same id keeps the first verified stage; a stale container journal closes as `superseded`.
- `6797e02`: selections carry `descriptor`, the SHA-256 of `artifact.json`, not only the archive digest.
- `658ccfd`, `63e703a`: journal, activations, release records and the selected artifact live on the target under `<root>/deploy/state/` (mode 0600 via `umask 077`); a fresh controller with an empty state directory reconstructs status, rollback and the artifact from the target. Proven from a fresh clone on lisa for two Threadripper targets. Every deployed target was seeded with `iac settle --yes`.
- `6f96cc8`, `dd4aeba`: native records declare `[environments.account]` and `[[environments.secret]]`; deploy and rollback create a missing account and directory and refuse a missing or wrongly owned secret; `iac status` reports preparation read-only. All ten declared environments report none outstanding.
- Hosted CI does not start: GitHub refuses jobs over a failed payment or spending limit (owner action), and IAC-1 still needs the private-sibling credential.

Accepted and pushed, in order (iac `master`):
- `ad8375b` hardens the engine: atomic switch, journaled config writes, rollback bound to verified records, collision-free run ids, observed-state binding, release-aware Tansu probe.
- `9f18961` and `31b19d0` add `iac deploy|status|rollback`, the content-addressed store and per-activation Stats markers.
- `e2499e5` and `381d7e9` delete the schema-1 path, the recovery drill and the cutover tooling.
- `b4e4654` and `6c42418` add `iac backup|restore`.
- `5c2a283` and `7221baa` add explicit transient container classes.
- `9f10753` adds `iac package`: applications build a tree and iac writes the reproducible schema-2 archive and descriptor. The native drill builds its artifacts with it.
- `51fab5e` queues Stats markers only for workloads with a marker service.
- `43ee018` makes backup and restore re-probe until the probe timeout after their restart.
- The close review's findings: `iac package` validates in a staging directory before replacing an artifact; backup exports run under `umask 077` and end `0600` (the seven backup files already on lisa and the Stats guest were `0644` and were set to `0600`); probe retries stay within the probe timeout.
- Restores keep the replaced state as `<dir>.iac-previous` until the probe passes, then run the record's new `settle`; a restore refuses while an unsettled one exists. The Stats record writes `/etc/init.d/stats-node.main` itself (a rebuilt guest needs no hand-made link; the live link is replaced at the next Stats deploy, leaving `/etc/init.d/stats-node` as residue to remove), refuses a release without `REVISION`, and waits 60 s in `start_post`.
- Discover is exercised (engine deploys and rollbacks as evidence) and its three containers and the Stats receiver no longer record legacy writers: 27 remained then (edge 8, Stuff 12, Stats agents/observer/VM 6, Nanoshop 1). The close audit pins Stats `3121f289` and Discover `49e06adf` and checks workload entry points for `"$iac" package`/`"$iac" deploy`.
- Discover production: `784137fa5640` -> `474aa21f680b` through `make deploy` and the engine (run `20261213T034507908720Z-907d3687`). Its release gate had failed on missing media tooling: ffmpeg-build FFB-1 (`16105a7`, PR #106) adds the libwebp and mjpeg encoders and the `wrapped_avframe` decoder, and Discover `474aa21f` resolves ffmpeg from PATH and generates fixtures with `testsrc2`. The gate ran against the verified local build in `~/repos/laputa-systems/ffmpeg-build/.work/wt/ffb-1-webp/.work/stage/aarch64-apple-darwin/tools/bin`; that worktree stays until an ffmpeg-build release carrying `16105a7` is installed with `sh sync tools ffmpeg`, after which it is retired. The next Discover deploy needs that release or the same `PATH` prefix.
- Nanoshop: production deployed through the engine as `59e87fb2b4e3` (run `20261213T040336191613Z-294391e5`). Nanoshop `59e87fb2` stops building an image per release: `deploy/native/deploy.sh` builds the release tree on lisa's engine, `iac package` ships it on the pinned `alpine@sha256:f59abe65…` base, and the activator mounts it read-only; `/healthz` reports the code release as `code` (read from the tree's `REVISION`), which the probe checks. Backup `8d3af971` taken afterwards. Its legacy writer is gone: 26 remain.
- `188cf53` moves the Stats receiver onto the engine and deletes `iac stats-deploy` and its upload/activator path.

Real lifecycle evidence (production unless noted):
- Tansu: `589dbf20d3cb` -> `448545ccf0df` built by Tansu, packaged by `iac package`, deployed by the engine; backup `a5cd8956` taken first.
- Discover preview: A->B->A (`217eac38de71`, `49e06adfb352`, rollback to `217eac38de71` through the retained release, rollback to `49e06adfb352`); backup `63d69686` restored and healthy.
- Discover wine: `5cdec3e4639a` -> `49e06adfb352`; backup `d53505c9` first.
- Stats: `0e8ef0ad19b0` -> `3121f2890777` through `guest_ssh`, the unit and conf.d written by the engine; backup `4a9ecd7d` (3 GB) afterwards.
- Backups also taken: Discover production `df00a119`, Agent Mail Hub `8ddf8e88`, agentctl workerd `77af61a9`.

Sibling commits pushed under the owner's grants: Discover `main` `49e06adf` (retained-release reuse, deploy through iac, `require-iac` removed), agentctl `main` `f6e7ae7` (retained-release reuse and the `previous=` reset that broke every real switch), Stats `master` `3121f289` (deploy through iac; activator deleted). Tansu `8901084` on local branch `chore/iac-package` in `~/repos/tansu/.work/wt/iac-package` (`make release`, current deploy docs) is not pushed: Tansu was not among the granted repositories.

Runtime LOC: `tools/iac` 15,839 at `d20e7e8`, 10,378 now (-34%), including the new packager. Stats deploy code is down a net 194 lines; Discover, agentctl and Tansu changed by +24, +20 and +19.

Verification: `make check` (all tests), `make accept-delegation` (28), `make accept-life` with packaged artifacts, `make accept-close` with the one expected finding (the recorded close review predates these slices).

Open, in order:
1. agentctl: done. The Threadripper unit runs the launcher shipped in each release (`current/apps/node/deploy/agentctl-node`), and the probe requires the newest node process to have logged a connected uplink and the hub to have probed its current generation. The m1-max node stays outside iac by design (a launchd agent on a laptop).
2. Stuff and edge remainder: IAC-2. The seven resources wait on STUF-147. Lisa's orphaned `stuff-store` and its container were retired on 2026-12-13 at the owner's decision (service stopped and removed from the runlevel, unit and container removed, `/var/lib/stuff-native/store` kept). The `stuff-failover` Worker and its routes, and the `stuff-replica-sync` service with its unit and env file, were removed on 2026-12-23; their inventory declarations and checks are gone. The owner decided Cloudflare stays read-only (IAC-4).
3. Close: recorded in `docs/report.md` (review bound to the implementation digest, fleet code size with siblings); `make accept-close` reports no findings.
4. smolrunners: IAC-3 done. Release `b1d0c2415721` on Threadripper owns all six active lanes through the authenticated Aqua Mac worker; the Mac coordinator is disabled and fenced. Root-only App, TLS and per-repository registration files are provisioned and the rendered lane policies match the active Mac configuration. Real pilot jobs proved success, failure, cancellation and worker disconnect/reconnect with one execution, exact cleanup and zero leftover runners. The OpenRC unit no longer hides helper paths and a failed first install stops its service before removing its unit. Keep the standalone observer through Stats parity; the old Linux-local guest selection still needs a musl SmolVM build.

Done on 2026-12-13:
- Restore proofs in production: Tansu (`c014ee95ba91`), Agent Mail Hub (`93687ccf7eae`), agentctl workerd (`3a84fd422772`) and Stats (`5fae5b9905a0`) each took a fresh backup, restored it, probed healthy and settled with no `.iac-previous` left. The first Stats attempt exposed a unit defect: after the backup's restart the receiver needed about 2.5 minutes to answer `/health` while agents drained queued uploads, the unit's 60-second `start_post` wait failed the start while supervise-daemon kept serving, and Stats returned 502 for about four minutes. `23a1b53` leaves readiness to the engine probe (five minutes).
- Tansu `chore/iac-package` (`8901084`) is on Tansu `master`. The `tansu` account, `/etc/tansu` and `stats.env` are declared in the record since `6f96cc8` (see the reliability follow-up below).
- The Stats agents (four hosts), the observer and the recovery VM watchdog are environments of the `stats` workload (`364bcc8`, Stats `101c68b995ba`), deployed through the engine; their legacy writers, `/usr/local/bin/stats{,.prev}`, the old observer tools, the stopped `stats-node-agent` service and hand-made `.pre-*` unit copies are removed. `e393e5e` keeps one stored descriptor per environment so one archive can serve several environments.

- Stuff and edge host units are workloads (`11d416e`, engine changes `bcdd19a`..`86d49f9`): `stuff:{tunnels,store,vm,vm-watchdog}` and `edge:{dns,tunnel}`, config-only environments built by `make deploy-units` from `trees/`, with `restart_on_release = false` so adoption restarted nothing but the watchdog, whose script moved from `/usr/local/libexec/vm-watchdog` into its release. The `replica-sync` environment was removed on 2026-12-23. The engine gained a per-environment restart command and timeout, a first install that restarts rather than stops services whose config was already in place, and pruning limited to releases it recorded. Eleven legacy writers are gone (nine remain) and the adapters no longer render the record-owned files.

- agentctl moved to uplink v3 together: hub `agentctl:workerd` and the Threadripper node `agentctl:production` deployed through the engine as `85411881b8ed` (agentctl `8541188`), and the m1-max node switched by hand to the same release; both hosts report `connected` with AHP ready. The first hub attempt was rolled back because `/healthz` reports the `RELEASE` binding of the private `serve.capnp`, generated once for `f1189d8a1dc7`; agentctl `8541188` makes the activator write a per-release `serve-<release>.capnp`, and `8536d60` drops the dangling workspace links that made `iac package` refuse the node tree. Backup `131bb097` was taken first.

Notes: backup exports stay on the target at the declared path (Stats keeps a 3 GB tar under `/var/lib/stats-node`). x86_64 builds cannot run under amd64 emulation on Apple Silicon (the fleet Alpine image's `wget` uses graviola, which requires ADX/AVX2); build Tansu with `DOCKER_HOST=ssh://lisa` and the Stats agent from a `git archive` on lisa. A backup stops the workload's services; for Stats that is an ingest gap of several minutes.

Resume: say "resume the roadmap". Item 1 and 4 wait on coordinated rollouts and host preparation; 2 starts with the engine changes; 3 follows the rest.

## Charter

Every campaign's executor runs by these rules; a campaign's Decisions state only its departures.

- Decide and continue. Record a decision only when a later slice depends on it.
- The owner's grant in the campaign's authority is the boundary. A plan does not supply missing permission; park an item that needs authority outside the grant.
- Hard stops, each parking the item: a non-empty change set against a production resource; an irreversible or outside-the-repo action the grant does not cover; a secret value leaving its host; a loop that cannot check anything.
- Fix an egregious defect met on the way in its own commit with a regression test: a panic, a wrong digest accepted, a secret in output, or a check that passes while its subject is wrong. Record every other defect and leave it.
- Parity before optimization. No artifact upgrade, storage move, credential rotation, or behavior change is part of adoption.
- Parallel lanes only for the disjoint ownership sets named in **Sequence**; serial otherwise, each in a worktree at `.work/wt/<lane>`, never `/tmp`.
- An item ends on its acceptance command. The full `make check` runs at IAC-1, after each accepted scope, and at close; live checks stay per scope. Red work never lands on the integration branch.
- An acceptance command over its Baseline budget is a defect: `make check` over 60 seconds or twice its IAC-1 reading, a scope acceptance over 5 minutes, or a drill over 15 minutes is fixed in its own commit or the slice is parked with the timing.
- After each accepted slice, run the parent steering checkpoint and rewrite **Status** once. Git history is the log.
- Pushing is forbidden unless the campaign's Decisions grant a named remote and branch; this campaign grants `joshuarli/iac` `master` only.
- Every commit is a Conventional Commit; the workstream is the scope and the item ID is in the body. Code comments never cite the roadmap.
- No formatters. Run the narrowest check that proves the change.
- Preserve other agents' dirty trees, processes, and checkouts.

## Sequence

Immediate work is the [fewer and faster](#campaign-fewer-and-faster) campaign; LIFE is closed. IAC and OWN tables are historical acceptance records; their owned-file columns name files from those campaigns, not current assignments. Items IAC-6 through IAC-11 owned disjoint files and could run in parallel after IAC-5. IAC-12 through IAC-14 are serial per scope, and the cutover order is edge, stats, stuff, discover; usr has no production apply. The sibling entries name a local branch, never a pushed one.

| ID | Campaign | Owned files | Prerequisites | Acceptance |
| --- | --- | --- | --- | --- |
| IAC-1 | IAC | `AGENTS.md`, `README.md`, `work/tickets/`, `Makefile`, `.gitignore`, `bin/iac`, `tools/iac/`, `inventory/hosts.toml`, `inventory/scopes.toml`, `tests/` | None | `make check` exits 0; each malformed fixture is rejected with a located diagnostic; `iac inventory` lists the six host records and every scope |
| IAC-2 | IAC | [historical Python observe and transport modules](https://github.com/joshuarli/iac/tree/1d09dc57420127d4974a912dc275febbd359459e/tools/iac), [historical test_observe.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_observe.py), `tests/fixtures/obs/` | IAC-1 | `make accept-observe` snapshots lisa, threadripper, stuff-primary and stats-recovery-vm read-only and validates each snapshot; no write outside `.work/` |
| IAC-3 | IAC | `inventory/` service and shared entries, [historical status.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/status.py), [historical test_status.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_status.py) | IAC-2 | `make accept-ledger` creates the minimal entry for every live resource with one writer and one state, lists each legacy writer with its removal item, and later scope items enrich those entries |
| IAC-4 | IAC | `inventory/artifacts/`, [historical artifacts.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/artifacts.py), [historical test_artifacts.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_artifacts.py) | IAC-1 | `make accept-artifacts` verifies the observed stats, stuff and discover identities, rejects a wrong digest and a selected artifact with no digest, and keeps an unknown revision `unverified` |
| IAC-5 | IAC | [historical Python plan, apply and lock modules](https://github.com/joshuarli/iac/tree/1d09dc57420127d4974a912dc275febbd359459e/tools/iac), [historical test_plan.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_plan.py), [historical test_lock.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_lock.py) | IAC-1, IAC-4 | `make accept-engine` proves scope isolation, stale-plan rejection, single-scope locking and an empty change set for a no-op plan |
| IAC-6 | IAC | `inventory/services/edge.toml`, `units/edge/`, `render/edge/`, [historical edge.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/adapters/edge.py), [historical test_edge.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_edge.py) | IAC-5 | `make accept-scope SCOPE=edge` renders byte-identical Caddyfile, Corefile and four OpenRC units, with a negative fixture per file |
| IAC-7 | IAC | `inventory/services/stats.toml`, `units/stats/`, `render/stats/` (edge, tunnel and recovery VM configuration; the agent, observer and watchdog units belong to the `stats` workload record), [historical stats.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/adapters/stats.py), [historical test_stats.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_stats.py); `stats:iac/delegate-stats` (`deploy/activate-agent.sh`, `deploy/native/activate.sh`) | IAC-4, IAC-5 | `make accept-scope SCOPE=stats` is an empty plan on every host in the stats manifest (lisa, threadripper, stuff-primary, stats-recovery-vm); the guest release, the rendered unit bytes and the receipt are unchanged; the agent, observer and watchdog bytes are verified as workload deployments |
| IAC-8 | IAC | `inventory/services/stuff.toml`, `inventory/shared/cloudflare.toml`, `units/stuff/`, `render/stuff/`, [historical stuff.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/adapters/stuff.py), [historical test_stuff.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_stuff.py); `stuff:iac/delegate-stuff` (`deploy/native/deploy-worker.sh`) | IAC-4, IAC-5 | `make accept-scope SCOPE=stuff` is an empty plan for the store, tunnels and three native instances; reader health is `ok`, publisher authority is `native`, the artifact digest is unchanged, and the tunnel, DNS records and publication host match |
| IAC-9 | IAC | `inventory/services/discover.toml`, `render/discover/`, [historical discover.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/adapters/discover.py), [historical test_discover.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_discover.py); `discover:iac/delegate-discover` (`deploy/workerd/deploy.sh`) | IAC-4, IAC-5 | `make accept-scope SCOPE=discover` matches the three live releases and the name/DO/R2/assets/SPACE_NAME contract; the recorded snapshot schedule is unchanged; a replacement-host drill starts from recorded inputs |
| IAC-10 | IAC | `inventory/services/usr.toml`, `inventory/shared/tailscale.toml`, `render/tailscale/`, [historical usr.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/adapters/usr.py), [historical test_usr.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_usr.py); `usr:iac/delegate-usr` (`tailscale/policy.json`, `host/workers/setup/worker.config.json`) | IAC-3 | `make accept-scope SCOPE=usr` renders the committed policy and setup config byte-identically and exports the same host map that `usr` consumes |
| IAC-11 | IAC | [historical nanoshop, agentctl, tansu and agent-mail-hub service records](https://github.com/joshuarli/iac/tree/1d09dc57420127d4974a912dc275febbd359459e/inventory/services), [historical test_coverage.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_coverage.py) | IAC-2, IAC-3 | `make accept-inventory` covers every live unit and container with owner, writer, state and evidence, records agentctl's deployed protocol as observed, and fails when a fixture entry is removed |
| IAC-12 | IAC | [historical recover.py](https://github.com/joshuarli/iac/blob/5c2a2838362c7886363f2e0ce027ad6d19c5368f/tools/iac/recover.py), `tests/drills/`, `docs/recovery.md` | IAC-7, IAC-8, IAC-9 | `make accept-drill` reconstructs discover and a scratch Stuff store in disposable targets, never production, without a production credential; it exercises the rollback path for every adopted scope and fails if a recovery path calls the service it restores |
| IAC-13 | IAC | `stats:deploy/deploy-host.sh`, `stuff:Makefile`, `discover:Makefile`, `usr:tailscale/Makefile`, `usr:host/setup-deploy`, `docs/cutover.md` | IAC-7 through IAC-10 | `make accept-delegation` proves each former command resolves `iac` by `IAC_ROOT` or `PATH`, checks the schema, fails closed without a sibling-checkout fallback, and leaves the application's build, test and packaging working without iac |
| IAC-14 | IAC | `docs/cutover.md`, live receipts under `~/.local/state/iac/` | IAC-12, IAC-13 | `make accept-cutover SCOPE=<scope>` applies an empty change set from the pushed iac revision, leaves every process matched by committed unit facts and every service start time unchanged, and writes a no-change receipt; the legacy writer stays recorded until the owner merges its branch |
| IAC-15 | IAC | `docs/`, `docs/report.md`, `README.md`, `AGENTS.md`, `Makefile`, [historical close.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/close.py), [historical test_close.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_close.py), `inventory/services/`, `docs/recovery.md`, sibling documentation on the delegation branches, `fleet/catalog.toml` on a stuff branch, `.github/workflows/check.yml` | IAC-14 | `make accept-close` shows no unrecorded second writer, a clean duplicate-path audit, sibling docs that mark historical instructions, the final report, and a recorded review with no open P1 or P2 |

## Campaign: Fewer and faster

### Goal and state

Owner-authorized 2026-12-17: a bounded simplification investigation under demand-driven maintenance. Reduce the work iac performs and the state it keeps; it adds no engine capability. FF-0 is done: the baseline and ranked candidates are below (measured at `5351b69`). FF-1 landed the top-ranked high-confidence candidates (1, 2 and 3) and then the medium-confidence candidates 4 to 7, one attributable commit each, marked in the table below; candidate 8 landed by resyncing this copy of usr's `xsh-run`; 9 and 10 remain; candidates 11 and 12 are capability cuts and wait for owner authorization.

### Preserve

The journal, atomic activation, locking, artifact verification, production authorization and rollback. Investigations read live hosts only through the existing read-only commands; a non-empty change set against a production resource remains a hard stop.

### Method

- Measure architectural complexity (components, execution paths, independently kept state, dependencies, lines) and computational cost (operations, subprocesses, round trips, parses, bytes, CPU, memory, wall time) separately. Do not combine them into one score.
- For each area, follow a real operation end to end and count the work it performs before timing it. Reuse existing metrics and records (`make check` and acceptance timings, run receipts, the [report](report.md)); do not build new measurement machinery to start.
- Rank deletion candidates by measured benefit and regression risk. Land the high-confidence reductions first, one attributable commit each, with the narrowest check that proves the preserved contract and the before/after measurement in the commit body. Report capability cuts separately; they need owner authorization.
- Eliminate before accelerating: remove an unnecessary operation, state, dependency or path before optimizing what remains.
- File XSH deficiencies met on the way in laputa-systems/xsh rather than working around them silently.
- Stop when the remaining candidates do not pay for their risk. Record the ranked table and its conclusions here; the evidence lives in the commits.
- This does not reopen the paused speculative performance work.

### Slices

| ID | Priority | Slice | Acceptance |
| --- | --- | --- | --- |
| FF-0 | — | Baseline: SSH sessions and subprocesses per command (`status`, `observe`, `deploy` no-op, `validate`), inventory parses per run, `make check` time | The ranked candidate table below |
| FF-1 | P0 | SSH and subprocess amplification in `lib/transport.xsh`; repeated inventory parsing; a no-op deployment that does work | Fewer sessions, subprocesses and parses per command with identical output; `make check`, `make accept-engine`, `make accept-life` |
| FF-2 | P1 | Duplicated ledger, ownership and runtime state; legacy adoption and migration machinery; Python compatibility artifacts (`lib/pyjson.xsh` and the former repr helper: is byte-exact Python JSON output still needed by any consumer?). The repr helper was removed in `2e7fccd`; `lib/check.xsh` now renders decoded values | Each removal names its consumers or their absence; `make check`, `make accept-close`, `make accept-delegation` |
| FF-3 | P2 | The verification loop: acceptance and test cost against what each check defends | Suite durations before and after, with no defended contract dropped |

### Ranked candidates

Measured 2026-12-17 at `5351b69` on threadripper (Linux x86_64, 32 cores, load average about 20 from other lanes, so wall times are noisy; counts are exact). XSH runtime `a9b1734`. Raw logs and the throwaway shims are under `.work/tmp/` and are not committed. The shims are three-line POSIX `sh` wrappers placed first on `PATH` that append their argv to `$FF0_LOG` and then run the real `ssh` or `docker`; the docker one also keeps the stdin of `docker exec -i ... sh -s` so scripts can be read. `TIMEFORMAT=%R; time (for i in $(seq N); do CMD; done)` gave the wall times (divided by N).

**What could not be measured here.** No SSH session ran against a managed host: `ssh josh@lisa true` fails with host key verification here and this host's sshd refuses connections, and changing `known_hosts` is an owner decision. Session counts therefore come from the argv log of the shim with the remote command run locally (read-only scripts only), and exact round-trip counts of whole CLI flows come from the docker transport against the disposable `make accept-life` container, where one `transport.command`, `upload` or `download` is one process, as one ssh session is over ssh. SSH handshake latency, real archive sizes (this host holds no controller state under `~/.local/state/iac`) and live remote process counts are unmeasured. `make accept-close` (exit 2: the four delegation worktrees are absent and the review digest no longer matches the tree, which predates this slice) and `make accept-delegation` (exit 2: 6 of 29 tests need sibling worktrees at pinned revisions that are absent here) cannot pass from this checkout; the live `accept-*` targets need a reachable host.

#### Baseline

| Measure | Result | Reproduce |
| --- | --- | --- |
| Launcher (`bin/iac` to `xsh-run`) before XSH starts | 20 processes per run: 11 helpers (`ls` x3, `dirname` x2, `uname` x2, `id`, `mkdir`, `cmp`, `find`), 6 shell re-execs and 3 `grep` from this host's `sh` wrapper. Launcher alone: 108 ms via `/bin/sh`, 198 ms via the wrapper, against 4 ms to run a hello-world script on the XSH binary directly | `strace -f -qq -e trace=execve -o OUT sh bin/iac validate`, count successful `execve` before the `usr-xsh/<digest>` exec; time `sh bootstrap/pinned xsh hello.xsh` against the cached binary |
| iac start-up and read-only local commands | 0 subprocesses and 0 SSH sessions after XSH starts for `validate`, `inventory`, `hosts`, `status`, `status --json`, `artifacts`, `project --scope usr`, `render --scope`. Direct XSH wall: `--version` 60 ms, `hosts` 79, `validate` 81, `status` 83 (n=20). Through the launcher 349 to 377 ms (n=10), of which the launcher is 108 of 284 ms (38%) via `/bin/sh` and 198 of 375 ms (53%) via this host's `sh` wrapper. One `validate` opens 40 `.xsh` sources (572,973 bytes) 179 times and issues 1,630 `readlink` and 228 `stat` calls | `strace -f -qq -e trace=execve,open,openat -o OUT sh bin/iac validate`; `xsh bin/iac.xsh -- validate` timed in a loop |
| Inventory parses per command | `validate` 15 TOML opens (15 distinct), `inventory` 12 (12), `hosts` 12 (12), `status` 13 (13), `artifacts` 14 (14): none is read twice. Every command loads hosts, scopes and all 10 service files (`hosts` needs only `hosts.toml`; cost of the other 11 reads is inside its 79 ms against a 60 ms floor). `status --check`: 48 opens of 23 distinct files, each `inventory/workloads/*.toml` read 1 + (its environments) times (`stats` 8, `stuff` 6, `discover` 5); 269 ms against 83 ms for `status` | same `strace` with `status --check --obs DIR` after `observe --out DIR`; per-file count of `open` on `.toml` paths |
| `observe` | Per host 1 session (`guest_ssh` adds a nested ssh: 4 hosts are 4 sessions and 5 ssh processes), hosts one after another: 3.4 s for four hosts and 1.1 s for `--host lisa` with the script run locally. The script runs about 335 processes per host (120 `sha256sum` plus 120 `cut` for 117 files, 18 `docker`) and needs `python3` on the host. No `ControlMaster` in `transport.base()` or in this host's `~/.ssh/config` | `FF0_LOG=LOG PATH=SHIM:$PATH sh bin/iac observe --out .work/tmp/obs` with the ssh shim running the command locally; the script is `observe_linux.SCRIPT` run under `strace -f -e trace=execve` |
| `artifacts --verify`, `accept --scope S` | `artifacts --verify`: 4 sessions, one per artifact. `accept`: observe each scope host, then one session per rendered file (`stat` and `sha256sum`): `edge` 4, `stats` at least 12, `stuff` at least 12, `discover` at least 14 (lower bounds: the emulated target lacks the files, and the run may stop early) | same shim, `sh bin/iac accept --scope edge --obs DIR` |
| `status WORKLOAD:ENV` (docker transport) | 3 round trips (pull target state, observe, probe), 0.45 s wall; `--json` identical. A record with an account or secrets adds a fourth (`lifecycle.prepare`; read from the code, not run) | scratch checkout with a `docker` host naming the `make accept-life` container and a `synth` workload record; `sh bin/iac status synth:disposable --state DIR` under the docker shim |
| `deploy` and `rollback` round trips (same setup, native record, tiny archive) | first deploy 49 (26 `sh -s`, 18 `sh -c` with stdin, 5 `cp`), 1.32 s; **no-op redeploy 28** (17, 8, 3), 0.85 s, run twice with identical counts; upgrade 41 (22, 16, 3), 1.11 s; rollback 25, 0.88 s. A no-op does 68% of an upgrade's calls. The 28: state pull 2, observe 2, lock 2, journal writes 6, archive upload and hash and size and extract 5, manifest upload and verify of the staged and the installed tree 4, release present 1, order 1, release record 1, retained artifact copy and descriptor 2, probe 1, staging removal 1 | `sh bin/iac deploy synth:disposable --artifact OUT --state DIR` three times, shim log counted; the same counts come from `tests/drills/life_native.xsh` steps |
| `make accept-life` | 491 `docker` invocations (449 from the engine: 256 `sh -s`, 155 `sh -c`, 35 `cp`, 3 `cat`; 42 from the drill itself); 21.7 s wall, passes | `make accept-life` with the docker shim first on `PATH` |
| Per transport call | one `fs.tempdir`, two scratch files (stdout, stderr) and one `process.which` per call: 56 files created for the 28 calls of a no-op | `strace -f -e trace=open,openat` of the no-op, files under `TMPDIR` created with `O_CREAT` |
| `make check` | 8.3 to 8.7 s wall (3 runs; about 50 s CPU): prerequisites 1 s, `xsht check` 72 files 1.3 s, `xsht test` 428 tests 7 s wall on 32 cores (62.6 s summed per-test time, 23 files; `test-lifecycle` 89 tests 35.6 s = 57%, `test-container` 6.5 s, `test-workflow` 5.6 s, `test-operate` 3.9 s; 268 tests under 50 ms, 35 over 500 ms), `validate` 0.4 s | `make check`; `sh bootstrap/pinned xsht test --events-jsonl FILE` for per-test times (concurrent, so inflated) |
| Other gates | `make accept-engine` 0.94 s and `make coverage` 0.65 s re-run 35 tests that `make check` already ran (`.github/workflows/check.yml` runs both) | `make accept-engine`, `make coverage` |
| Size | `lib`, `bin`, `tools`: 15,219 lines. Lifecycle engine (`lifecycle`, `container`, `operate`, `backup`, `package`, `records`, `lock`, `stats`, `stamp`, `transport`): 5,770. Observe, plan, apply, identity, accept, render, projection, ownership, ledger status, adapters, artifacts and the close audit: 6,798. Hosted-gate preparation (`workflow`, `prereqs`, `tools/workflow.xsh`): 629. Shared: 1,857. Tests and fakes: 10,933 | `wc -l lib/*.xsh lib/adapters/*.xsh bin/iac.xsh tools/*.xsh` and `tests/` |
| Committed state | 43 ledger resources in 10 service files (509 lines) and 25 workload environments in 9 records (2,139 lines); 26 of the 43 ledger resources name the same host and service or container as a workload environment; 7 carry a `legacy_writer`; `ownership.toml` 105 lines, 6 scopes, 4 booleans each | `rg -c . inventory`; join of `resources` and `environments` by host and name |
| Python artifacts | `pyjson.xsh` 66 lines, `pyrepr.xsh` 16; a second escaper `lifecycle.ascii` with `compact` and `pretty`, a third in `operate.python_json`; 53 `check.python_str` call sites; no non-ASCII byte in any committed `inventory`, `render`, `units`, `trees`, fixture, `lib`, `tools` or `bin` file; the observe script depends on host `python3` | `rg -lP '[^\x00-\x7f]' inventory render units trees tests/fixtures lib tools bin`; `rg -n 'pyjson\|pyrepr\|python_str\|ascii\(' lib` |

**Consumers of the Python-exact output.** Sibling repositories (`stats`, `discover`, `agentctl`, `nanoshop`, `tansu`, `laputa-systems/stuff`, `/home/josh/usr`) call only `iac package`, `deploy`, `rollback`, `status WORKLOAD`, `stats-guest` and `inventory --json`; none runs `observe`, `plan`, `apply`, `accept`, `render` or `project`. `inventory --json` (read with `jaq` by `usr/tailscale/Makefile` and `stuff/Makefile`) is written by `json.encode`, not `pyjson`. The Stats marker body written by `operate.python_json` is decoded as JSON by `stats/cloudflare/src/deployments/service-decode.ts`. Inside iac the byte-exact text is hashed only by `identity.digest_of`, for plan identity, and recomputed by the same code when a plan is applied; the tests assert digest length or equality with a recomputation, never a stored digest. `pyrepr.show` only formats the value in three `unsupported schema` messages, and tests assert the integer case only.

#### Ranked candidates

Highest benefit for lowest regression risk first. Complexity (what stops existing) and cost (measured work removed) stay separate. "Calls" are transport calls: one process, or one ssh session over ssh. Counts are measured unless marked estimate.

| Rank | Candidate | Area | Complexity (stops existing) | Cost (measured work removed) | Regression risk | Consumers and evidence | Confidence | Acceptance check |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | **Landed `19a85e5`: 28 to 14 transport calls per no-op deploy, same `no-op` receipt, no archive upload or copy; the container path is not changed because its no-op is decided by the application's activator comparing the container before and after, so it cannot be known before the stage is handed over.** A no-op deploy decides before it stages: when `current == release`, configuration digests match and the installed tree verifies against the manifest, skip staging, archive upload, extract, staged-tree verify, release record, order, retained-artifact copy and two journal steps | Lifecycle engine (FF-1) | On the no-op path: the staging directory, the archive copy on the target, 3 target-state writes (release record, order, retained artifact and descriptor) and 2 journal steps (`staged`, `installed`) | 28 to 14 calls (-14, 50%) per no-op deploy; the archive is no longer uploaded (522 bytes in the drill; real size unmeasured); 0.85 s wall measured, per-call ssh saving not measurable here | Medium. Must keep the lock, the journal result, the live-tree verification (stale bytes still reinstall) and the probe | `lib/lifecycle.xsh:1979-1986` (`stage`, `install_tree`, `record_order`, `native_record`, `retain_artifact`) run before the no-op test at `:1998`; counts: baseline `deploy` row; every deploy script and operator re-run of `iac deploy` pays it. The container path (`lib/container.xsh:661`) was not measured | High | `make accept-life` no-op step shows 14 or fewer calls and no `cp` of the archive, same `no-op` receipt; `tests/xsh/test-lifecycle.xsh` stale-bytes and journal tests; `make check`, `make accept-engine` |
| 2 | **Landed `787ff35`: `status` 3 to 1 transport calls (native with an account or secrets 4 to 1, measured on the `make accept-life` container; container records 4 to 1, measured through the fake container, because their probe ran twice); text and `--json` come from the same fields, and each part still fails with its own message. A container probe that names `{release}` is refused by the one-call read; no record does.** Read-only target facts in one call: `status WORKLOAD` runs pull-state, observe and probe as one script | Operator reads (FF-1) | Two of three round trips and their call sites for the read path (the four-call case with an account becomes one too) | `status`: 3 to 1 calls (4 to 1 with account or secrets, read from code); `rollback` and `deploy` open with the same pull plus observe | Low. Read-only; failure modes of the three parts must stay distinct | `lib/operate.xsh:635-700`; `lib/lifecycle.xsh:862` (`attach`), `:1102` (`observe`), `:1303` (`probe_error`); `stats`, `tansu` and the other workload docs name `iac status` | High | Same `status` and `status --json` text on the `make accept-life` container, 1 call; `tests/xsh/test-operate.xsh`, `test-status.xsh` |
| 3 | **Landed `bd7fdd4`: escapers 3 to 1 (`pyjson.ascii`; `lifecycle.ascii` and `operate.python_json` removed, `lifecycle.compact`/`pretty` wrap `pyjson`, the marker body uses `pyjson.spaced`); lifecycle -50 lines, operate -17, pyjson +38. Output is byte-identical to Python's `json.dumps` for ASCII and non-ASCII input; the one change is DEL (U+007F) in the `pyjson` callers, now `\u007f` as lifecycle always wrote it (no committed data has DEL).** One ASCII-escaping JSON encoder: `pyjson.ascii`, `lifecycle.ascii` and `operate.python_json` become one function; `pyjson` and `lifecycle.compact`/`pretty` stop being two copies | JSON and Python artifacts (FF-2) | 2 of 3 escapers (about 60 lines), one duplicate `compact`/`pretty` pair, one module boundary; no output change | None at run time (no measured cost); 3 code paths to 1 | Low. Byte output must stay identical for ASCII input (all committed data is) and for non-ASCII input | Consumers listed under the baseline: none outside iac reads these bytes; `lib/pyjson.xsh:48`, `lib/lifecycle.xsh:370-402`, `lib/operate.xsh:331-341`; `tests/xsh/test-discover.xsh:148`, `test-usr.xsh:35` | High | `make check`; a test feeding the same non-ASCII document through each caller and comparing output before and after; `make accept-life` |
| 4 | **Landed `96ac927`: file sessions per accept run 16 to 3 (edge 3 to 0, stats 6 to 2, stuff 4 to 0, discover 3 to 1); a file the fresh host snapshot holds is judged from it with the same messages, every other file of a host is read in one batch session (files outside the observed roots such as `/etc/local.d`, `/etc/stats-edge`, `/opt/discover-workerd` and secret-named files stay live); a stale or missing snapshot falls back to the live batch. Not run against a live host.** `accept` checks each host's rendered files in one session instead of one per file, using the snapshot it just took where it already holds the hash | Scope acceptance (FF-1) | The per-file `probe`/`judge` transport loop (`lib/accept.xsh:57-71`) | At least 42 ssh processes across `edge`, `stats`, `stuff`, `discover` (9 sessions are the observes) to at most 18 sessions, estimate from the host counts | Medium. `accept` is the live-bytes proof; the snapshot excludes `.env` contents and secret files, so those stay a separate check | `lib/accept.xsh:57-71` and `:165-176`; baseline `accept` row; run by `make accept-scope` and the cutover receipts | Medium | Same pass and fail verdicts for a drifted, a missing and a clean file in `tests/xsh/test-accept.xsh`; `make accept-scope SCOPE=edge` on the owner's host |
| 5 | **Landed `be851a3`: `status --check` TOML opens 48 to 23 (each of the 23 distinct files once; stats 8 to 1, stuff 6 to 1), byte-identical output on a fixture snapshot of every host; `workload_environments` and `load_workload` keep their signatures for operate and tests.** Load each workload record once: `workload_environments` and `load_workload` re-read and re-parse the same file for every environment | Ledger check (FF-1) | One redundant parse path | `status --check` and `accept-ledger`: 48 to 23 TOML opens (-25, 52%); the check costs 186 ms of its 269 ms, the removable share is not isolated | Low | `lib/records.xsh:960-985`, `lib/status.xsh:219-230`; baseline parse row; no sibling consumer, run by `make accept-ledger` | Medium | Same `status --check` output on a captured snapshot; opens equal distinct files |
| 6 | **Landed `2e7fccd`: `pyrepr` deleted with all 8 call sites (3 more than listed: discover command, port and schedule messages) moved to `check.repr`; scalar messages are unchanged and only list and object values now print as JSON (the discover port and snapshot-schedule messages); string-schema tests added for the plan file, the identity document and the discover contract.** Remove `pyrepr` and the Python-repr formatting of schema values in messages | Python artifacts (FF-2) | 1 module (16 lines) and its 5 call sites | None at run time | Low. Message text changes only for a non-integer schema value | `lib/plan.xsh:214`, `lib/identity.xsh:185`, `lib/adapters/discover.xsh:313,403,421`; tests assert integer cases only (`test-plan.xsh:507`, `test-discover.xsh:244`) | Medium | `make check`; a test for the message of a string schema |
| 7 | **Landed `ebe5d7b`: the observe script no longer needs `python3`; 350 to 122 processes on this host's 118 files; output byte-identical to the old script on an Alpine 3.21 (BusyBox) and a debian stable-slim (GNU coreutils) container, 19-file and 418-file trees, except the `uptime_seconds` clock line; `SCRIPT_SHA256` updated, `README.md` caveat removed. Defect met and fixed in the rewrite: under `set -e` the old script stopped listing roots after the first root whose `find` failed (an unreadable `/etc/stats` on a non-root run dropped `/etc/unbound/unbound.conf` here), now `find` ends with `|| true`. Not run against a live host.** Observe without `python3` and without a fork pair per file: BusyBox `stat -c` and one `sha256sum` over the file list | Observation (FF-2) | The host `python3` dependency on 4 managed hosts and the Python text embedded in the shell script; the `sha256sum \| cut` pair per file | 335 to about 100 processes per host (estimate, 117 files, not run); `README.md:104` caveat gone | Medium. Snapshot bytes are a contract (`SCRIPT_SHA256` in `tests/xsh/test-observe.xsh:12`, `tests/fixtures/obs/valid.json`); BusyBox and glibc `stat` formats differ | `lib/observe_linux.xsh:9,36`; baseline `observe` row; read by `plan`, `status --check`, `accept` | Medium | Snapshot from a disposable Alpine container equals the current snapshot of the same tree; `tests/xsh/test-observe.xsh` |
| 8 | **Landed: `bootstrap/xsh-run` resynced from usr `1da5985c` (whose warm path runs shell builtins and one `ls`), with `IAC_XSH_CACHE`/`IAC_XSH_ASSET` kept, and `bootstrap/pinned` reads `uname -sm` once. Helpers per start 11 to 4 (`dirname` x2, `uname`, `ls`); launcher above direct XSH about 22 to 16 ms (20 hello-world runs: 0.52-0.57 s to 0.41-0.43 s; direct 0.09 s).** Warm-path launcher with fewer helper processes | Bootstrap (XSH and usr) | 11 helper processes per start (`ls` x3, `cmp`, `find`, `id`, `mkdir`, `dirname` x2, `uname` x2) | 108 ms of a 284 ms local command (38%) via `/bin/sh`; each `make` target and drill step that calls `bin/iac` pays it. Saving unmeasured | Medium. It is the artifact verification of the pinned runtime: stamp, size and digest checks must stay | `bootstrap/xsh-run:43-157` (copy of usr's); `bootstrap/pinned` | Medium | Same pass and fail on a missing, corrupt, symlinked and world-writable cache entry; warm start process count |
| 9 | Deploy reuses the state it pulled in `settle_native` | Lifecycle engine (FF-1) | One duplicate `attach` | 1 of 28 calls per deploy (state pull 2 to 1) | Medium. Settle may change target state between the two pulls, so the second pull may be needed | `lib/lifecycle.xsh:1803` (`settle_native`) and `:1950` (`deploy`) | Low | Journal and settle tests in `test-lifecycle.xsh`; `make accept-life` crash and takeover steps |
| 10 | Derive the ledger entries a workload record already declares (26 of 43) from the record | Duplicated state (FF-2) | Up to 26 ledger entries and their evidence strings; one of two places that name host, service and container | Parse work is small (12 files, no repeat); the saving is state, not time | Medium to high. The ledger carries owner, writer, legacy writer and evidence the record does not | `inventory/services/*.toml` against `inventory/workloads/*.toml`; `lib/status.xsh`, `lib/ownership.xsh` | Low | `make accept-ledger` and `make accept-inventory` verdicts unchanged on a captured snapshot; `make accept-close` |
| 11 | Capability cut, decision:IAC-16/adoption-commands: `plan`, `apply`, `accept`, `render`, `observe` and the adapters (the adoption path) | Adoption machinery (FF-2) | Up to 6,798 lines and the tests and fixtures for them; `apply` accepts only an empty plan | None at run time; no invocation in the scripts and Makefiles of the 10 repositories searched | High. It is the zero-diff proof for production resources and the cutover record | `lib/apply.xsh:1`; baseline consumers paragraph; `make accept-engine`, `accept-scope`, `accept-ledger` | Low | Owner authorization first; then the named acceptance targets retired together with their docs |
| 12 | Capability cut, decision:IAC-17/hosted-checks: hosted-gate preparation (`lib/workflow.xsh`, `tools/workflow.xsh`) | CI (FF-3) | 507 lines and 22 tests | 5.6 s of 62.6 s summed test time (9%), 2 of the 10 slowest tests; hosted CI has not started since the billing refusal (IAC-1) | Medium. It is what `check.yml` calls once billing is restored | `tools/workflow.xsh`, `.github/workflows/check.yml`, `tests/xsh/test-workflow.xsh` | Low | Owner authorization; `make check` without those tests |
| 13 | Verification loop duplicates | Gates (FF-3) | `accept-engine` and `coverage` as separate runs of tests `make check` already runs | 35 tests re-run, about 1.6 s per `make check` plus both in `check.yml`; `test-lifecycle` is 57% of test time and needs per-test attribution before any change | Low for aliasing; unknown for trimming | `Makefile`, `.github/workflows/check.yml`, `docs/` acceptance text | Low | Suite durations before and after, every defended contract still named by an executable check |

**Measured and not worth doing first.** Lazy inventory load for `hosts` (at most 19 ms, inside the 60 ms floor). Observing hosts in parallel (acceleration, 3.4 s to about 1 s; do after candidates 4 and 7 remove work). SSH `ControlMaster` (adds socket state; batching removes the sessions instead). No consumer needs `pyjson`'s exact bytes; dropping non-ASCII escaping would change plan digests only for non-ASCII observations (no committed data has any) and waits for the encoder option below.

**XSH deficiencies met**, rechecked on XSH release `a82cf23f` (2026-12-17): (1) a warm hit reopens and rereads each imported source once per import edge (177 opens of 39 files and 370 `readlink` per `validate`, against 179 and 1,630 on `a9b1734f`): filed as laputa-systems/xsh XSH-527. (2) Fixed upstream: `json.encode(value, ensure_ascii: true, spaced: true)` now writes the ASCII-escaped, spaced form; deleting `pyjson.xsh` waits for a runtime pin bump and a byte comparison of its callers. (3) Not a deficiency: `run.capture --text --timeout=… CMD @argv < $bytes` captures stdout and stderr in memory with no temporary file; `transport.execute` could use it for stderr, but its stdout goes to a file by design and captures are capped at 16 MiB, so measure before changing it. (4) Fixed in usr's `xsh-run` and adopted by candidate 8. On the way, usr's `sh` and `bash` PATH shims were found grepping the 813 KB busybox `/bin/sh` on every call, about 100 ms each; usr `1da5985c` greps only `#!` candidates (50 `sh -c :` runs 5.13 s to 0.21 s).

## Campaign: Cloud engine

**Owner direction, 2026-12-19:** engineering and offline tests may go ahead for every step, in parallel where they do not depend on each other. These still need the owner each time: spending, any change to live resources, and anything that cannot be undone.

### Goal

Boxes is the first milestone, not the goal. The goal is that `iac` makes and changes the fleet's cloud resources itself, with one small XSH module for each provider that other repositories can use. A provider is added when something we run lives there, not before.

At the first milestone, boxes' Google Cloud resources are planned and changed by `iac`, and OpenTofu, its Google provider, `gcloud` and the Python that `gcloud` needs are no longer installed. No resource is recreated on the way. The consumer is boxes' six resources; the reason is owning the tool, not a failing of OpenTofu.

### What the trial showed

- 30 real changes were killed, at each step and while a request was on its way. All were settled. Google's log has one operation for each intended change, and no failed one.
- OpenTofu planned no change after the engine's create and after its update.
- No default is written down by hand. Which fields can change in place still is, for each kind.

### What CE-1 showed

- Five of the six live resources are adopted: network, subnetwork, firewall rule, disk and instance. The sixth, the service account, is CE-3.
- Only reads were sent. Google's log has no new operation, and every field of the live resources is as it was.
- The engine's plan is empty, and so is OpenTofu's.
- No field had to be declared that OpenTofu's configuration does not declare. Details that Google adds inside lists first looked as if they would need it; see [how it works](cloud-engine.md#how-it-works).

### Steps

| Step | Done when |
| --- | --- |
| CE-1 Adopt without changing (done) | The network, subnetwork, firewall rule, instance and disk of boxes are recorded. The engine sends only reads, its plan is empty, and OpenTofu's is too |
| CE-2 Protect and replace (done 2026-12-21) | Nothing is sent that could overwrite a change made since the last read, where Google offers a fingerprint to check. A resource marked as protected cannot be deleted or replaced by any plan. A throwaway instance is replaced, and recovers from being killed at every step. Disks are protected unless declared otherwise. An instance also gets [another boot disk](cloud-engine.md#another-boot-disk), data disks and other Secure Boot settings without being replaced. Eight runs of `cloud_drill.xsh -- .work/drill instance` against Google on 2026-12-20 and 21 killed and settled every kind of change, the boot disk swap included. Each of the first seven, except the fifth, stopped at a fault of the drill or the engine, since fixed; the fifth was stopped at change 94 of 165 when the work was paused. A change that Google had not finished, or whose connection broke, is left for `settle` under the same request ID instead of waiting longer. The eighth, at `9802155` on Threadripper, killed and settled all 165 changes in 75 minutes and left nothing |
| CE-3 Other APIs (done 2026-12-22) | The service account is adopted, and a disk image is uploaded to Cloud Storage and deleted again, which replacing the Ubuntu host needs. Neither of these APIs takes the request ID that Compute does, so recovery there follows from names and preconditions, with a checked model of its own. Shown against Google on 2026-12-20 with `tests/fixtures/cloud/trial-image.toml`: an archive was uploaded and an image made from it, a data disk was attached to an instance, and all of it was deleted again. Google refuses a new instance with IPv6 unless `ipv6AccessConfigs` says `type = "DIRECT_IPV6"`. The service account was adopted on 2026-12-22 |
| CE-4 Sign in without `gcloud` (done) | A token is obtained and renewed by `iac`, and stored only in a private file. Shown on 2026-12-20: after signing in to Google in a browser, the boxes plan was empty with no `gcloud` and no token in the environment |
| CE-5 Switch | Boxes makes one real change through the engine, and OpenTofu agrees. Replacing the Ubuntu host with the Alpine image is the intended change, if CE-2 and CE-3 are done by then; OpenTofu remains the way to do it if they are not. Then boxes removes OpenTofu, its state, `gcloud` and that Python |

CE-5 depends on all of the others.

The live instance and its disk stay protected until a backup of the disk has been restored elsewhere and compared.

### Foundations

These go on beside the steps. Each ends in something that a step uses.

| Foundation | Done when |
| --- | --- |
| Recorded answers as test data (networks and firewall rules done; the other kinds with the CE-2 drill) | A recorder keeps each answer with its request, and replaces project, account, addresses, IDs, links, fingerprints, keys and times with stand-ins that stay the same within a recording. A check refuses to commit a file that still holds one. The engine's tests replay the create, update, delete, failure and lost-answer cases from real answers. It records only what the engine itself sends: no proxy |
| Generated types (done) | [XSH types](cloud-engine.md#types-made-from-googles-description) for the six kinds that the engine can change come from the pinned description, and a change of its revision shows as a diff of those types. A field or value in a declaration that the types do not have is refused when it is read or planned. What only prose says stays written by hand |
| Terraform beside OpenTofu (done for plans) | For the same declarations, the plans of the engine, OpenTofu and Terraform are [compared by machine](cloud-engine.md#compared-with-opentofu-and-terraform), and every difference is explained. `make cloud-compare` does this against a pretended Google only. What applying does is not compared |
| A model of recovery | The order of writing down, sending, asking, recording and giving up is a checked model with crashes, lost requests, lost answers and a forgotten ID. It finds no state in which a change is sent twice or forgotten without a trace. The drill covers each transition of the model. The model is checked; what is left is a drill that waits long enough to abandon a change, and one in which the machine sleeps |
| A second copy of the state (in use) | The state is kept encrypted on a second machine after every change, and the engine goes on from that copy after the first is deleted. `tools/cloud_backup.xsh` [saves and restores](cloud-engine.md#keeping-a-copy-of-the-state) such copies. Its tests restore a deleted state and go on from it, with a pretended Google and a pretended second machine. Since 2026-12-21, `apply`, `settle`, `abandon` and `adopt` save an encrypted copy of boxes' state after every change, to a key that only the owner holds. A copy was restored into an empty directory and planned the same as the state it came from. Since 2026-12-22 they go from Threadripper to m1-max (`~/iac-state/boxes`), while the private key is on sentry, so losing any one machine loses neither the state nor the way to open it. The copies made earlier that day stay on Threadripper. A copy saved there was restored on the Mac and matched |
| Cost policy (done) | Before any kind that costs money can be made: a plan names what it would add, and is refused unless the declaration allows that kind and size. Nothing that costs money is allowed by default |

These rules hold meanwhile:

- **One controller.** Threadripper holds the only state directory for boxes, since 2026-12-21; the Mac's was retired. A second machine may not change cloud resources until there is a reason to let it.
- **Google enforces the limits too, before CE-5.** Today the engine's token may do to Compute Engine whatever the owner may. Before the switch, it acts as an [account of its own](cloud-engine.md#an-account-of-its-own) that has only the permissions that its requests need, limited to the names of boxes' resources where Google's conditions allow that. A request outside the roles is shown to be refused. The roles, a probe that asks Google about them, and `tools/cloud_bootstrap.xsh`, which makes the account and its grants without `gcloud`, are written; the account and its grants were made in the boxes project on 2026-12-20. What is left is to decide how to sign in as that account, to run the probe as it, and to add the names of boxes' resources when the engine may change those. Until then `GOOGLE_OAUTH_ACCESS_TOKEN` stays, for the drill and the recorder only.
- **Every merge has a check on a second machine.** GitHub starts no jobs while its billing is unsettled. Instead, `make xsh-check` runs on Threadripper in a fresh clone of the exact commit, and the pull request names the result.
- **Access grows with the steps.** Signing in asks only for the account's address and Compute Engine. `cloud_login.xsh login ... storage` also asks for `devstorage.read_write`, for archives of images; without that word the sign-in stays as narrow as before. Reading the service account needs `cloud-platform`. It opens everything the owner can do, so `iac` never asks for it: for adopting, the owner gives a token in `GOOGLE_OAUTH_ACCESS_TOKEN`, which is not kept. A plan without it says that the account was not looked at.

### After boxes

Each of these waits for the consumer or finding named here.

| Idea | Starts when |
| --- | --- |
| One writer across machines | A second machine has to change cloud resources |
| Shared HTTP and OAuth modules | Another repository needs one of them |
| A proxy that records other programs' HTTPS | Something has to be recorded that the engine does not send itself |
| Other providers | Something we run lives there |

### Stop

- Adoption needs a hand-written value for a field nobody declares.
- OpenTofu and the engine disagree, and the engine is wrong for a reason that would come back with each new kind.
- A step would put the live instance or its disk at risk.

### Needs the owner

- The engine's account and its roles were made with `cloud_bootstrap.xsh` on 2026-12-20. Signing in as it is decided: impersonation, with `roles/iam.serviceAccountTokenCreator` granted to the owner on that account only. Granting that needs the owner's access for one `cloud_bootstrap.xsh` run.
- The key of the state's copies is kept only on the Mac until the owner stores it elsewhere too.
- The state's copies need a second machine again: since the move they sit on Threadripper beside the state. Recommendation: the Mac, which holds the key, pulls `~/iac-state/boxes` from Threadripper.
- The Ubuntu host becomes Alpine with the same instance, internal address and ID by getting another boot disk, which the drill has shown on a throwaway instance. It goes back by attaching the old disk, which that plan does not delete. An external address stays only if it is reserved. Approved 2026-12-21; the Ubuntu disk is deleted only after Alpine is qualified and a rollback has been shown.
- CE-5 ends a working setup; approved 2026-12-21 together with BOX-3.

## Campaign: Infrastructure adoption

### Goal and state

Make `joshuarli/iac` the authoritative source for deployed infrastructure: host and VM inventory, service placement and environment values, shared ingress, DNS, tunnels and tailnet policy, selected artifacts, deployment and recovery orchestration, and backup schedules. Application repositories keep their software, build, schemas, runtime contract and atomic activation code. Adopt the Stats, Stuff, Discover and usr deployment surfaces without changing production behavior, and inventory every other live workload with an evidence status.

The operator surface is `iac inventory`, `status`, `validate`, `observe`, `observe --check`, `plan`, `apply`, `artifacts --verify`, `recover` and `hosts`, each with human output and stable JSON. A skill may explain or invoke these commands; no operational behavior may depend on a harness or an agent session.

State: complete. IAC-1 through IAC-15 are accepted: the repository has the validated inventory, read-only host snapshots, the resource ledger, selected artifact digests, the plan and apply engine, the edge, stats, stuff, discover and tailnet renderers, inventory-scope coverage, the local recovery drill, delegation proofs for the four sibling entry points, scoped production cutover receipts for edge, stats, stuff and discover, the static close audit, the final report, CLI and tests. The owner still merges the four local delegation branches and runs one deployment per scope; STUF-147 remains the live cutover outside this campaign.

### Decisions

#### Owner-decided (2026-11-30)

1. **Production reach: scoped cutover.** Production `apply` is authorized per scope only when that scope's plan is empty and its rollback drill (IAC-12) passed. A non-empty change set parks the scope; it is a discrepancy to record and fix in the renderer, not to apply. No artifact upgrade, storage change, credential rotation, unit change, ingress reload or service restart is part of adoption. The first real deployment through iac is a normal operation after cutover, not an adoption step.
2. **Push authority: iac only.** Accepted commits go to `joshuarli/iac` `origin/master`. Changes in stats, stuff, discover and usr stay on local `iac/delegate-<scope>` branches for the owner to review and merge. No push, pull request, merge or default-branch change in a sibling repository.
3. **Secret inspection: names only.** Read-only observation may run `doas -n` and extract variable names from root-only env files. Values never leave their host and never appear in a snapshot, receipt, log, fixture or commit. A canary test proves redaction.
4. **Recovery proof: local scratch.** Stateless reconstruction runs in a local container or VM. The stateful drill uses a scratch Stuff store copy and synthetic objects. Live R2/store backup and restore need production credentials and stay an owner runbook.

#### Prescribed

5. **Stack and schema.** Python 3.12 or newer standard library, pinned at the fleet's 3.15 for production; TOML through `tomllib`, tests through `unittest`. `jaq` 3.0 or newer is the one external test tool, pinned at 3.2.0. No third-party runtime dependency beyond that. The `make` targets are thin POSIX `sh`; `make check-prereqs` rejects a missing or older interpreter or `jaq` with one diagnostic. Inventory and observation documents carry `schema = 1`; a reader rejects an unknown version. The floor follows the code, the 3.15 pin follows fleet-owned CPython, and a measured need or a second platform reopens it.
6. **No xinfra dependency in v1.** xinfra is vendored in `laputa-systems/laputa` and has no released pin. Adoption invokes each application's existing activation program. Host provisioning enters scope only with a pinned xinfra release.
7. **iac never reimplements activation.** Each application keeps its atomic install, swap, drain, rollback and reverse-handoff code. iac selects the artifact and environment values, invokes the application's command with an explicit identity, verifies the result, and records the receipt. This preserves the activation code rather than replacing it. A convenience build may run only against an explicitly selected revision and must record the artifact; `apply` never fetches source or rebuilds from a checkout.
8. **Desired, observed and applied are separate.** Desired state is committed under `inventory/`. Observation snapshots live under `.work/obs/`. Receipts live under `~/.local/state/iac/` and record the iac revision, scope, selected artifact, configuration identity, affected resources, expected and observed state, verification result, and the `no-change` outcome. Neither observations nor receipts are committed. Operational state, its locks and its recovery are documented in `docs/recovery.md`. `iac validate`, the unit tests and a plan against a captured observation run from the iac checkout alone; no sibling checkout is required.
9. **One host authority.** `inventory/hosts.toml` is canonical. `iac hosts --json` is the consumer interface and reads local files, so diagnostics need no network. The tailnet policy is rendered from iac, `usr` consumes the rendered policy, and `stats/deploy/hosts.json` becomes a projection. No third host list is created. Each host record carries its kind, management state, transport, init, elevation, tailnet address, usr provisioner profile and the pinned usr revision; the provisioner implementation stays in usr with its committed-history ownership mechanism, and iac does not move a file the provisioner manages.
10. **Zero-diff acceptance.** Files and units must match byte-for-byte. Artifacts must match by digest, and by source revision when one is recorded. Discover matches its identity contract: worker name, Durable Object class and namespace key, R2 bucket, assets, `SPACE_NAME`, mounts, user and ports. A no-op apply leaves every process matched by committed unit facts and every service start time unchanged. An unknown observation is not a no-op; it blocks the empty-plan claim until it is resolved or recorded as a scope exception.
11. **Unknown live facts stay unknown.** An observed artifact may carry `source_revision = null` and `provenance = observed`. A revision is never inferred from HEAD, a tag or a version string. Stats' live agent revision is currently unknown; Discover's live releases predate HEAD.
12. **Scope isolation and plan identity.** Each resource belongs to exactly one scope in `inventory/scopes.toml`. A plan records the iac revision, selected artifact, scope, and the expected observed identities and digests; it is rejected when the live observation changed. Production mutation concurrency is one, and the lock is per scope.
13. **Legacy writers are explicit.** Until the owner merges a delegation branch, the old path is recorded as `legacy_writer` with the item that removes it. `iac validate --strict` fails on an active resource with no owner or with two unqualified writers.
14. **No ingress reload and no store write.** Adoption never reloads Caddy and never writes the Stuff store. The edge is already installed and byte-identical; a route change is a separate deployment. Cloudflare identities are preserved as they are: the `stuff-failover` Worker and its routes, removed on 2026-12-23, are not recreated.
15. **Pre-existing red is recorded, not fixed.** A defect that blocks a slice is fixed in its own commit with a regression test. Everything else is a baseline entry.
16. **Upgrade and rollout ordering has one owner.** `fleet/upgrades.toml` and `repomod upgrades` remain the authority for dependency and rollout order. iac refers to their stable repository, component, service and artifact identities and does not copy versions, digests or edges. A rollout relationship that exists only in iac is recorded in `upgrades.toml` through the stuff branch; iac never keeps a second editable graph.
17. **Application invariants survive adoption.** Stats keeps receiver-before-producer compatibility, SQLite durability, storage configuration, host enrollment and token rotation through `deploy/add-host.sh`; iac owns the host record and selection. Stuff keeps the single publisher, WAL, leases, fencing, authority record, replica ordering, storage identities and the rule that retained Engine depots are not rollback writers. Discover keeps one writable container per mode and never runs two writers against one state. Application rollback and state rollback stay separate; no stale writer is restarted and no old database is restored automatically. agentctl's deployed protocol is recorded, not changed; personal tool sync in usr never determines a production pin.
18. **The CLI is the only operational interface.** Skills and docs may explain and invoke `iac`; they may not hold operational logic or state. No behavior depends on Pi, Claude Code, Codex, OpenCode, another harness, or an agent session.
19. **The service record is complete.** Each record carries source repository and application identity; environment and placement; artifact digest and source revision; runtime and tool pins; entrypoint and configuration inputs; listeners, hostnames and authentication boundary; persistent storage and namespace identities; secret references; readiness and functional probes; backup and restore requirements; rollout and writer constraints; state and evidence status. A missing required field fails validation; an unknown value is recorded as unknown, not defaulted.

#### Delegated

- CLI spelling and JSON field names, until a consumer depends on them.
- Grouping of inventory files per scope and the internal renderer layout, as long as rendered bytes match.
- Verbatim file copies versus parameterized templates per unit.
- Local drill mechanism: a ctrs container or a QEMU Alpine VM under `.work/`.
- Lane order inside a workstream. Three attempts per slice, then park with the cause and retry condition.

### Baseline

Recorded 2026-11-30; the executor rechecks each value in IAC-1 and records the new reading in **Status**.

| Fact | Value |
| --- | --- |
| Repository heads | iac `8f859ba` (init), IAC-1 `548548e`, IAC-2 `f3202b0`, IAC-3 `a5f1244`, IAC-4 `2f6ccb3`, IAC-5 `74f2f22`, IAC-6 `cd66345`, IAC-7 `0f2f7b4`, IAC-8 `ddd2a6d`, IAC-9 `5929ede`, IAC-10 `6dd081f`, IAC-11 `af3103b`, IAC-12 `ff54a20`, IAC-13 `9c43b2b`, IAC-14 `6994c2e`, IAC-15 `3f9ad16`; stats `9b7256fdabf9` with `iac/delegate-stats` `62065ad0c3c4`; stuff `origin/main` `c4920fbd0223`, local `stuf-147` `7a8739a6039` and `iac/delegate-stuff` `78df635ec1df`; discover `354b4e57ea25` with `iac/delegate-discover` `7ed4cb2b9d35`; usr `origin/main` `56c84e6bbc2b` with `iac/delegate-usr` `083fd14a29f5`; nanoshop local `stuf-147-ingress` `334ea66`, deployed live on lisa |
| Working trees | stats clean; stuff clean on local `stuf-147` (ahead nine commits, not pushed, includes another session's roadmap commit); discover untracked `handoff.md` (owner work, preserve); usr clean; nanoshop clean on local `stuf-147-ingress` (ahead one, not pushed); delegation branches clean in their sibling worktrees |
| Live access | `ssh josh@lisa`, `ssh josh@threadripper`; `ssh -F ~/.config/stuff/primary/ssh_config stuff-primary`; stats guest through `stats/deploy/native/guest-ssh.sh` |
| Lisa services | `stuff-caddy`, `stuff-dns`, `stuff-identity`, `stuff-tunnel`, `stuff-store`, `stuff-reader-tunnel`, `stuff-store-tunnel`, `stuff-replica-sync`, `stats-direct-proxy`, `stats-live-tunnel`, `tansu`, `tansu-http-redirect`, `agent-mail-hub`; containers `nanoshop-native`, `agentctl-workerd`, `discover-production-workerd`, `discover-preview-workerd`, `discover-wine-workerd` |
| Threadripper services | `stats`, `stats-observer`, `openorange-rollout-watchdog`, `stats-recovery-vm`, `stats-recovery-vm-watchdog`, `stuff-primary-vm`, `stuff-primary-vm-watchdog`, `agentctl-node` |
| Edge parity | `/etc/stuff-native/edge/{Caddyfile,Corefile}` match Stuff at `0e85c0237137`; the installed `stuff-{caddy,dns,identity,tunnel}` units match `ff0be942801a`, while Stuff HEAD changed only their first-line comments in `266fb0c81e8`. IAC-6 must render the installed bytes and record the comment drift; no unit is updated to HEAD during adoption. |
| Stuff identity | release `native-db5c4ad01313`, source `bb011147f1a99281dedbddc2c0217ef6482f1c50`, artifact `db5c4ad013138adb4bb666884f63c68a3f6eac518b66bb21a7a331b29552f8b6`; authority `native`, generation 2, changed 2026-11-26T05:14:02Z |
| Discover releases | production `784137fa5640`, preview `2d5966d44f45`, wine `5cdec3e4639a`; Wine predates `activate.mjs`, so its first deployment through that script is unverified |
| Stats agent | `/usr/local/bin/stats` sha256 `6f485d4b0bc3140b00735a470a8b597b7b10b565bc356c077d1cfaab2b76a7e3`; source revision unknown |
| Host lists | `usr/tailscale/policy.json` names `sentry`, `lisa`, `threadripper`, `m1-max`; `stats/deploy/hosts.json` names `threadripper`, `lisa`, `stats-recovery-vm`, `stuff-primary`. Neither is complete. |
| Artifacts | 2026-11-30: four Stats binaries (lisa/threadripper `6f48…`, stuff-primary/guest `b866…`, source revision unknown), the active Stuff release `native-db5c4ad01313` (`db5c…`, source `bb011147…`, verified), and the three Discover release trees (production `485b…`, preview `a505…`, wine `8cb2…`, source unknown). Unknown revisions stay `unverified`. |
| Observation | 2026-11-30: lisa 44 services, 133 files, 9 secret files, 11 containers; threadripper 35/126/2/1; stuff-primary 34/118/5/1; stats-recovery-vm 30/92/1/0. Threadripper containers include transient source-mounted build containers, which the ledger ignores. Secret files record path, mode, owner, group and variable names only; snapshots are mode 0600 under `.work/obs/`. |
| STUF-147 cutover | 2026-11-30 19:57 UTC: guest `stuff-primary` store moved to `/var/lib/stuff-native` (ext4 label `stuff-data` on `/dev/vdb`), service/container `stuff-store`, network `stuff-native`/`stuff0` at `172.29.80.0/24`, cgroup `stuff.slice`, admin `/run/stuff-native/store-admin`. 247,536 data files, 86 version files, 2 IAM files and the publisher state hashes are unchanged; readers, publisher and replica sync report healthy. Source is local `stuf-147` `482b2999c1c`. At 20:36 UTC the installed reader/publisher unit was corrected from `after oo-store` to `after stuff-store`, and `/etc/conf.d/oo-ingress` moved to the rollback directory. At 20:51:38 UTC the canary published `stuf147-canary:canary` as generation `6ca93ff7dbb4aa6731e85f97` (manifest `sha256:82bf5f49…`); the replica sync copied 27 metadata objects and 2 blobs and moved the pointer to that generation (manual run 20:56:30–21:02:20; the scheduled run began 21:00:33). The publish took 26m36s and uploaded 29 objects/6.8 MB because the local state rebuild fsyncs all 89k objects; record it as a performance defect. The guest rebooted at 21:12:20 UTC and was back at 21:12:52; `stuff-store` started before the publisher and both readers, the store has the same 247,662 data files and identical IAM hashes, and reader and publisher `/healthz` are `ok` with authority `native`. The header and identity rename source is committed on local `stuf-147` (`48a4bfee2ff`, `642ad08d17f`, `674c2a60c79`, then docs-only `7a8739a6039`). The dual-accept app artifact `237163a97708` was built at `48a4bfee2ff`; the final artifact was rebuilt at `7a8739a6039` as `f4debb887dec853d50230df5fb5c8f5dff3cc71a311762077dd14aa4973ea9eb`, replacing the stale `9391d5e9cb36` built before the docs commit. Identity images `:2` and `:3` are the same new-only image; `:1` is old-only, so the edge Caddyfile and identity unit switch together. The shared Nanoshop route reads the same ingress header, so local `nanoshop` `stuf-147-ingress` `334ea66` adds dual acceptance, rejects a request that presents both names with different values, and is now deployed live on lisa (`shop-admin /admin` returns 200 through the current old header). Deployment remains held until the post-reboot window ends 2026-12-01T21:12:43Z; old-state removal and rollback-set deletion remain. |
| Known red | stats is `exempt-ci` and its roadmap records `7065c9e` as last accepted while HEAD is `9b7256fdabf9`; stuff CI was repaired on 2026-11-30 and its pushed tree is clean at `0e85c0237137`, while the local `stuf-147` migration branch is unpushed; discover's untracked handoff reports its gate on `73e7f607` timed out under host load and Wine is undeployed; usr USR-117 keeps `sync hosts` out of `make test`; STUF-147 canary, replica copy, guest reboot, the header/identity rename source and the Nanoshop dual-acceptance deployment are done; it still needs the 24-hour window ending 2026-12-01T21:12:43Z, the Stuff dual and final release deployments with the edge and identity switch, acceptance, and old-state removal |
| Host risk | Threadripper shows `jbd2_log_wait_commit` stalls on the shared NVMe; do not run heavy IO or drills there. The 2026-11-27 recovery-VM disk deletion and empty rebuild have no completed boot rehearsal. |
| Loop | `make check`: 11.4s (223 tests, 41 resources, 8 artifacts); `make accept-observe`: 2.0s (4 snapshots); `make accept-ledger`: 2.2s; `make accept-inventory`: 2.2s; `make accept-artifacts`: 4.3s; `make accept-engine`: 0.8s; `make accept-scope SCOPE=edge`: 1.9s; `make accept-scope SCOPE=stats`: 5.9s; `make accept-scope SCOPE=discover`: 4.3s; `make accept-scope SCOPE=stuff`: 15.0s; `make accept-scope SCOPE=usr`: 0.1s; `make accept-drill`: 13.8s warm, 76.2s cold; `make accept-delegation`: 2.4s; `make accept-cutover SCOPE=edge`: 2.0s; `SCOPE=stats`: 7.0s; `SCOPE=stuff`: 5.3s; `SCOPE=discover`: 2.0s; `SCOPE=usr`: 0.2s; `make accept-close`: 0.2s. Budgets: check under 60 seconds, observe, ledger, scope, cutover and close under 5 minutes, drill under 15 minutes. |

### Acceptance

| ID | Command | Pass | Fail |
| --- | --- | --- | --- |
| IAC-1 | `make check` | Unit tests and fixture validation pass; every invalid fixture is rejected where it is wrong | A malformed reference, scope or artifact is accepted; an accepted inventory is rejected |
| IAC-2 | `make accept-observe` | Four snapshots validate against the observation schema and contain no secret value | A snapshot is incomplete, carries a value, or a command writes outside `.work/` |
| IAC-3 | `make accept-ledger` | Every live unit and container has one owner, one writer, one state and evidence; later scope items enrich the same entries | An active resource is unowned, doubly written, or a legacy writer lacks its removal item |
| IAC-4 | `make accept-artifacts` | Stats, Stuff and Discover identities match the live digests; unknown provenance stays `unverified` | A digest is wrong, a revision is invented, or an unverified record is promoted |
| IAC-5 | `make accept-engine` | Scope isolation, stale-plan rejection, locking and empty no-op plans pass on fixtures | A plan crosses scopes, a stale plan applies, or two applies overlap |
| IAC-6 | `make accept-scope SCOPE=edge` | Six rendered files match lisa byte-for-byte; each negative fixture fails | A byte differs, a unit is missing, or the plan is non-empty |
| IAC-7 | `make accept-scope SCOPE=stats` | Empty plan on four hosts; agent digest, guest release, guest data directory, unit bytes, observer targets and fresh receipt unchanged; one representative authenticated operation from `deploy/deployed-smoke.sh` passes | A non-empty plan, a changed digest, a restart, a missing receipt, or a failed authenticated operation |
| IAC-8 | `make accept-scope SCOPE=stuff` | Empty plan; reader `/healthz` `ok`; publisher authority `native`; tunnel, DNS records and publication host unchanged; each registry serves its `current` pointer and one full-body blob digest; a long download completes; artifact digest unchanged | A non-empty plan, a reader withdrawal, a store write, a byte mismatch, an identity change, a truncated download, or a Caddy reload |
| IAC-9 | `make accept-scope SCOPE=discover` | Three live releases match; identity contract holds; replacement-host drill serves a read | A name, DO/R2 identity, `SPACE_NAME`, mount or port differs; the drill needs an undocumented file |
| IAC-10 | `make accept-scope SCOPE=usr` | Rendered policy and setup config are byte-identical; exported hosts match `usr` | A host disappears, a policy byte differs, or an installer path moves |
| IAC-11 | `make accept-inventory` | Every remaining live workload has owner, writer, state and evidence; agentctl's deployed protocol is recorded | A live workload is missing or marked active without evidence |
| IAC-12 | `make accept-drill` | Discover and a scratch store reconstruct from documented inputs; every adopted scope's rollback runs; no self-dependent recovery; application and state rollback are separate | A live credential, an undocumented file, or the restored service is required |
| IAC-13 | `make accept-delegation` | Each former command fails closed without iac and delegates with the expected schema; the app still builds, tests and packages without iac | A sibling checkout or network fallback is used; a command silently succeeds without iac; packaging needs iac |
| IAC-14 | `make accept-cutover SCOPE=<scope>` | For edge, stats, stuff and discover: empty change set, unchanged processes matched by committed unit facts and start times, no-change receipt from a pushed revision, legacy writer recorded. usr has no production apply. | Any change, restart, reload, missing receipt, or an unrecorded legacy writer |
| IAC-15 | `make accept-close` | No unrecorded second writer, clean duplicate-path audit, historical instructions marked, final report names the ownership boundary, repositories and resources migrated, operator commands with examples, verification and recovery evidence, remaining blockers and changed procedures, and a dated review bound to the implementation digest with no open P1 or P2 | A legacy path is unrecorded, a stale instruction claims current operations, the report misses a required section, or a P1/P2 is open |

Parity is checked in this order, per scope:

| Scope | Reference behavior | Read-only probe | Must not change |
| --- | --- | --- | --- |
| Edge | All routed hostnames reach their current upstreams; tailnet DNS answers; identity fails closed | `curl` each host through lisa; `dig` the tailnet names; read `stuff-identity` health | Caddyfile, Corefile, unit bytes, container image tags, no reload |
| Stats | Agent receipt advances; direct proxy answers; recovery VM is healthy; observer targets resolve | `curl /api/v1/hosts`; guest `/health`; observer status | Agent digest, unit bytes, guest release, SQLite layout, receipt path |
| Stuff | Readers answer `ok`; publisher authority is `native`; each registry serves its `current` pointer and a known blob digest; store paths exist | `/healthz` on `stuff` and `stuff-publish`; `/identity`; `current` and one blob per registry | Artifact digest, unit bytes, conf.d values, store paths, authority generation, no withdrawal or reload |
| Discover | Three modes serve their releases; DO/R2/assets/`SPACE_NAME` identities match; a read succeeds | `/healthz` and `/identity`; one read per mode; `docker inspect` mounts | Release selection, identity contract, mounts, user, ports, `/state` |
| usr | Tailnet policy and setup route are the committed bytes; `sync hosts` lists the same hosts | Render diff; `iac hosts --json`; `sh sync hosts plan` on a scratch home | Policy bytes, setup config, installer paths |

### Needs environment

- **Tailscale policy apply.** The owner runs `make -C tailscale apply` from `~/usr` with `TS_API_KEY` from vault after the rendered policy branch is merged.
- **Live stateful restore.** A real R2/store restore uses production credentials and stays an owner runbook; the campaign proves the local scratch path only.
- **Recovery-VM boot rehearsal.** The owner reboots or provisions a disposable VM with the recovery disk; the campaign must not reboot production.
- **Sibling merges.** The four delegation branches are merged and pushed under the owner's authorization; their heads are in **Status**. One deployment through iac per scope remains.
- **First real deployment.** After cutover, the owner runs one artifact-changing deployment through iac per scope; that is normal operations, not adoption.

### Execution boundary and non-goals

Authorized effects:

- Read-only SSH and HTTPS observation of lisa, threadripper, `stuff-primary`, `stats-recovery-vm` and tailnet endpoints.
- `doas -n` reads, including names-only extraction from root-only env files.
- Local commits in iac and pushes to `joshuarli/iac` `origin/master`.
- The owner-authorized merge of the four `iac/delegate-<scope>` branches to their default branches; no further sibling pushes without new consent.
- Scoped production `iac apply` only for an empty plan whose rollback drill passed; no change, restart or reload.
- Local containers or VMs under `.work/`.

Forbidden effects:

- Artifact, runtime, storage, schema or credential changes; Caddy reloads; store writes; publication-authority handoffs.
- Further sibling pushes, merges or pull requests without explicit owner consent for that post.
- Reading secret values or putting them in output, snapshots, receipts, fixtures or commits.
- Touching other agents' dirty trees, processes or checkouts, including the stuff working tree, discover's `handoff.md`, and the host load described in discover's handoff.
- Heavy IO on threadripper.
- Deleting a sibling's old config before the owner merges the delegation branch and confirms one deployment through iac.

Contract changes to surface:

- `iac` becomes authoritative for hosts, placement, environment values, units, shared edge, release selection and rollout/recovery orchestration.
- stats keeps build, telemetry, SQLite durability, app semantics and receipts; `deploy/hosts.json` and the selection half of `deploy-host.sh` and `deploy/native/deploy.sh` become projections or delegates.
- stuff keeps registries, publisher, publication semantics, store implementation, reader control and the drain/rollout primitives; iac owns the shared edge, store/reader units, environment values and the selection that drives them.
- discover keeps the worker build, DO/R2/assets contract, `/healthz`, backup/fence/restore and the local runtime; environment values, activation inputs and placement move.
- usr keeps `sync`, installers, the Alpine provisioner and the setup payload; the deployed tailnet policy and setup-worker placement move.
- `fleet/catalog.toml` gains iac; iac gains one hosted workflow that runs `make check`.

Non-goals:

- Migrating nanoshop, agentctl, tansu or agent-mail-hub deployment configuration; they are inventory-only.
- Moving the Alpine provisioner, registry implementation, publisher semantics or application builds.
- Retiring OpenOrange-era units, images or archives.
- Performance work, a new configuration language, or a second host inventory.

### Reference

- Hosts and transports: `stats/deploy/hosts.json`, `stats/deploy/deploy-host.sh:43`, `stats/deploy/deploy-host.sh:132`, `stats/deploy/native/guest-ssh.sh`.
- Shared edge: `laputa-systems/stuff/deploy/native/edge/README.md`, `Caddyfile`, `Corefile`, `caddy.openrc`, `dns.openrc`, `identity.openrc`, `tunnel.openrc`, `build-images.sh`.
- Stuff store and readers: `laputa-systems/stuff/docs/native-host.md:12`, `:63`, `:90`, `:110`, `:136`, `:152`; `deploy/native/*.openrc`; `deploy/native/rollout-reader.sh:10`; `crates/stuff-worker/cloudflare.config.ts:4`.
- Stats: `stats/deploy/native/deploy.sh:35`, `:47`, `:64`; `stats/deploy/native/*.openrc`; `stats/deploy/observer/`; `stats/agent/contrib/openrc/stats`; `stats/docs/operations.md` (storage, recovery, roster).
- Discover: `discover/deploy/workerd/deploy.sh:12`; `activate.mjs:8`, `:54`, `:86`, `:101`; `generate.mts:10`, `:28`; `serve-config.mjs`; `discover/apps/artists/cloudflare/cloudflare.config.ts`.
- usr: `usr/tailscale/policy.json:2`; `usr/tailscale/Makefile`; `usr/tools/sync/fleet.py:28`, `:69`; `usr/host/setup-deploy:12`; `usr/host/workers/setup/worker.config.json`; `usr/host/alpine/provision.py:201`.
- Upgrade planning, not duplicated: `laputa-systems/stuff/fleet/upgrades.toml`, `laputa-systems/stuff/docs/upgrades.md:3`, `laputa-systems/stuff/repomod/upgrades/manifest.py:139`.

## Campaign: Deployment ownership

### Goal and state

Make the stated ownership executable. The adoption campaign proved inventory, byte parity, no-op cutovers and application-owned activation. It did not prove that `iac` selects what the ordinary application command installs: the merged wrappers only confirm that the scope and host exist, then the application still builds, selects and stages its own artifact. Several acceptance gates can also pass on synthetic or stale evidence. This campaign corrects those gates, then demonstrates one complete artifact-changing deployment and recovery through `iac` before the other scopes transfer.

State: closed at OWN-9. IAC-1 through IAC-15 are accepted. The four delegation branches are merged. Discover's disposable exercise and the later Stats receiver production exercise are recorded; remaining adoption and implementation work moves to LIFE.

### Decisions

1. **Integrity failure is a failure.** A corrupted artifact, a digest mismatch or an unreadable required input can never become a successful synthetic reconstruction. Input states stay distinct: real artifact verified, synthetic fixture exercised, missing input, invalid artifact, operation not exercised. Only the first satisfies a real reconstruction gate. Expected and observed digests are separate fields.
2. **A historical acceptance is not executable evidence.** The `DRILL = "passed (IAC-12)"` constant and `ADOPTED` scope membership may label the IAC-14 cutover as historical. An executable recovery prerequisite must bind the artifact, configuration, scope, implementation revision, exercise mode, results and coverage omissions; a mismatch or missing evidence fails.
3. **Plans bind the facts that matter.** A plan identity covers relevant desired inventory, rendered configuration, selected artifact digests, implementation identity, observed runtime/configuration facts and an explicit freshness bound. `stale` evaluates the selected revision and current inputs, not the old plan's own revision. Offline snapshot evaluation and live verification are named separately. `iac apply` stays unable to mutate production until these guarantees hold.
4. **Coverage and reads are explicit.** A `/home` mount never by itself makes a container disposable build infrastructure. Exclusions are label-driven and printed. Live SQLite schedule reads include committed WAL or fail unknown; they never use `immutable=1` to skip committed state.
5. **Effects match command names.** Ordinary observe, check and accept are read-only. A drill that creates a container or writes on a host has its own command and an explicit target; it is not an invisible part of acceptance.
6. **One complete path before reuse.** Choose Discover preview or an equivalent disposable instance. `iac` resolves the immutable artifact, environment configuration, target and expected current state, invokes the application's existing activator with those inputs, verifies the installed artifact/configuration and behavior, and records provenance. The application keeps build, packaging, schema, protocol semantics and atomic activation/drain/rollback.
7. **Recovery is proven on the real application.** Synthetic fixtures stay fast tests, not recovery proof. The selected path starts the exact artifact with synthetic credentials, creates state through the application, captures a supported backup/export, attempts an invalid candidate through the real activator, verifies the real rollback, and proves authenticated reads, writes and restart persistence while the restored service is unavailable.
8. **States are explicit.** Inventory, parity, delegation and exercised ownership are separate states. A no-op or process-continuity receipt advances only the facts it proves. A legacy writer is removed only after a deployment through `iac` on that scope.
9. **Verification is reproducible.** A clean checkout declares or bootstraps the Python and `jaq` prerequisites, runs the cross-repository contract against known integration revisions, and does not silently skip required checks because a local sibling worktree is absent. A hosted check workflow runs the same gate.

### Sequence

| ID | Slice | Owned files | Prerequisites | Acceptance |
| --- | --- | --- | --- | --- |
| OWN-1 | Recovery integrity | [historical recover.py](https://github.com/joshuarli/iac/blob/5c2a2838362c7886363f2e0ce027ad6d19c5368f/tools/iac/recover.py), `tests/drills/`, `docs/recovery.md` | IAC-15 | `make accept-drill` fails a complete-looking Discover tree with wrong bytes; result fields separate expected/observed digests and the five input states; synthetic success cannot satisfy the real gate |
| OWN-2 | Drill evidence binding | [historical cutover.py](https://github.com/joshuarli/iac/blob/5c2a2838362c7886363f2e0ce027ad6d19c5368f/tools/iac/cutover.py), [historical recover.py](https://github.com/joshuarli/iac/blob/5c2a2838362c7886363f2e0ce027ad6d19c5368f/tools/iac/recover.py), tests, `docs/cutover.md` | OWN-1 | A cutover prerequisite consumes recovery evidence bound to artifact, config, scope, implementation, mode, results and omissions; the constant is gone or strictly historical; mismatched evidence fails |
| OWN-3 | Plan binding | [historical plan.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/plan.py), [historical apply.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/apply.py), [historical cutover.py](https://github.com/joshuarli/iac/blob/5c2a2838362c7886363f2e0ce027ad6d19c5368f/tools/iac/cutover.py), tests, `docs/cutover.md` | OWN-2 | A stopped service still named in the snapshot, a changed image, config hash, transport, artifact or implementation, an unrelated revision and an expired observation each fail; accept, plan and cutover share one success contract |
| OWN-4 | Coverage, WAL and effects | [historical status.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/status.py), [historical discover.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tools/iac/adapters/discover.py), tests, `docs/recovery.md` | OWN-3 | A persistent `/home`-mounted unrecorded container fails coverage and every exclusion is printed; a WAL-only schedule change is observed; `accept-scope SCOPE=discover` creates and writes nothing; the drill has its own command and target |
| OWN-5 | Reproducible verification | `Makefile`, [historical test_delegation.py](https://github.com/joshuarli/iac/blob/1d09dc57420127d4974a912dc275febbd359459e/tests/test_delegation.py), `.github/workflows/check.yml`, `README.md`, `AGENTS.md` | OWN-4 | A clean checkout with the declared Python/jaq runs `make check`, `accept-delegation` and the close audit; sibling contracts use known revisions or artifacts; required checks do not skip; the hosted workflow runs the same gate and reports the interpreter/tool versions |
| OWN-6 | First deployment ownership | [historical ownership.py](https://github.com/joshuarli/iac/blob/31b19d0e73e783273fff0db9242ac0a77519b499/tools/iac/ownership.py), `inventory/`, `render/`, tests, `docs/ownership.md`, a discover-preview branch | OWN-5 | One artifact-changing deployment resolves the immutable artifact and environment, selects the target, invokes the application activator, verifies installed bytes/behavior and records the result; production mutation stays disabled outside the disposable target |
| OWN-7 | Real recovery | same path, `docs/ownership.md`, recovery tests | OWN-6 | The exact artifact creates state through the application, a supported backup/export is captured, an invalid candidate is rejected by the real activator, the real rollback runs, and reads/writes/restart persist while the restored service is unavailable |
| OWN-8 | Transition accuracy | `inventory/`, `docs/cutover.md`, `docs/report.md`, sibling docs, `accept-close` | OWN-7 | Status distinguishes inventoried, parity, delegation and exercised ownership; a no-op receipt advances only its facts; every ordinary deploy entry point is audited; usr exports a versioned canonical projection; legacy writers are removed only after their deployment |
| OWN-9 | Close | `docs/report.md`, `accept-close`, roadmap | OWN-8 | The report states what each success means, the demonstrated deployment and recovery, scopes on iac's selection/execution path, integrated vs prepared changes, inventory-only resources, access blockers and clean-checkout/hosted results |

### Baseline

Review of `dffa3a3` and the current deployment paths, reproduced in local fixtures:

| Finding | Current behavior | Required |
| --- | --- | --- |
| Corrupted Discover artifact | Digest mismatch becomes unavailable input; synthetic fixture returns `ok: true`; the cached directory is later reported available; expected digest is shown as observed identity | Integrity failure fails; expected and observed digests separate; synthetic exercise cannot satisfy real reconstruction |
| Cutover drill evidence | `DRILL = "passed (IAC-12)"` and `ADOPTED` membership | Evidence bound to artifact/config/scope/implementation/mode/results/omissions, or a strict historical label |
| Plan binding | Name presence only; `stale` rebuilds with the old revision; raw apply reads saved snapshots | Desired inputs, artifact, rendered bytes, implementation identity, observed facts and freshness are bound; stopped/image/config/transport/artifact/revision changes fail |
| `/home` coverage | Any container with a `/home` mount is treated as a build container | Explicit labels or narrow exemptions; every exclusion printed; a persistent unrecorded `/home` container fails |
| Discover SQLite | `immutable=1` ignores a committed WAL schedule change | Include WAL or fail unknown; regression with checkpointed then WAL-only change |
| Discover acceptance | `verify()` creates a directory and container on Lisa | Read-only acceptance; drill has its own command and target |
| Reproducibility | 17 tests need `jaq`; malformed-TOML diagnostic uses Python 3.12-incompatible attributes; 7 sibling checks skip | Declare/bootstrap Python and jaq; support the declared floor; pinned sibling integration; hosted gate |

### Needs environment

- **Disposable Discover preview.** A local container or VM under `.work/` that can run the real artifact and its activator; no production artifact change until OWN-6 proves the path.
- **Python and jaq.** The declared minimum interpreter and a pinned `jaq` on the clean-checkout runner and the hosted workflow.
- **Hosted workflow.** `.github/workflows/check.yml` exists and its steps ran locally. The first hosted jobs were refused before start by Actions billing; later runs reached the pinned sibling checkout and failed there because `joshuarli/discover` is private and the workflow has no credential for it. Give the workflow a credential that can read that repository, or make it public, then rerun. The local gate passes.
- **Owner credentials.** The usr policy apply remains owner-run; the campaign prepares their canonical inputs.
- **Sibling push authority.** The four delegation branches are merged. Further sibling changes require explicit owner consent for that post.

### Execution boundary and non-goals

Authorized effects: read-only observation; local commits and pushes to `joshuarli/iac` `origin/master`; local containers or VMs under `.work/`; the merged sibling default branches; a disposable Discover preview deployment.

Forbidden: production artifact, runtime, storage, schema, credential, ingress or service changes while OWN-1 through OWN-5 are incomplete; STUF-147 changes mixed into this campaign; heavy IO on threadripper; secret values in output, snapshots, receipts, fixtures or commits.

Non-goals: new scopes before one path is proven; a new configuration language; reimplementing application activation; retiring inventory-only services.

## Campaign: Fleet deployment lifecycle consolidation (LIFE)

### Goal and state

The owner closed LIFE with handoffs on 2026-12-13. See the [close report](report.md) for the outcome and remaining work. The plan below records the original 2026-12-12 scope and acceptance criteria.

Make `iac` the sole authority and ordinary operator entry point for the deployment lifecycle of every managed workload, host/VM resource and shared infrastructure component, including those currently inventory-only. A successful migration must remove complexity from the fleet, not merely relocate a wrapper or add another ownership ledger.

Tansu is the first complete native-service vertical slice, not the scope limit. Its Makefile hardcodes `josh@lisa` and Stats deployment inputs; `deploy/deploy.sh`, `deploy/install.sh` and `deploy/deploy-state.sh` total about 869 lines (baseline to refresh). It has two services with `scope = "inventory"`, `writer = "tansu:deploy"` and `apply = false`. The then-current [ownership.py](https://github.com/joshuarli/iac/blob/31b19d0e73e783273fff0db9242ac0a77519b499/tools/iac/ownership.py) was about 1,400 lines, but its deployment schema and execution were Discover-disposable-specific. The Stats receiver has a separately exercised production path. Reuse the proven mechanisms, generalize them, and retire these special cases rather than building another engine alongside them.

### Decisions and ownership boundary

These decisions supersede the adoption-only zero-diff execution limit as an architectural restriction, the blanket prohibition on reimplementing generic activation in IAC decision 7 / OWN decision 6, and the inventory-only/non-goal exclusions in earlier campaigns. They do not grant production mutation or sibling push permission. Preserve historical acceptance records; do not mark a scope migrated on the strength of an old receipt.

1. **One lifecycle owner.** IaC owns desired deployment state, target selection, artifact selection and provenance, environment values and secret references, transport and elevation, preflight, staging, unit/config rendering, installation of standard resources, activation coordination, service start/stop/restart/reload, readiness and functional probes, rollout and rollback decisions, deployment locks, release retention and garbage collection, receipts and Stats deployment markers, drift detection, scheduled backup and restore orchestration, decommission and reconstruction. IaC selects the pinned host/VM provisioner and owns its invocation and desired inputs; do not duplicate the provisioner's implementation or personal workstation provisioning. Infrastructure values must not live in application Makefiles, scripts, package manifests, CI variables or editable duplicate inventories.
2. **Application contract, not application orchestration.** Applications own source, local development, build/test/package, portable immutable artifacts, runtime/config schema, data formats and migrations, application semantics of health/backup/restore and genuinely application-specific transitions (e.g. drain, fencing or schema compatibility). A narrowly scoped local activator/hook may remain only for a documented invariant the shared primitive cannot express; its inputs are explicit, typed, versioned and target-local. It cannot choose production hosts, credentials, artifacts, ingress, SSH transport, rollout or recovery policy or run a second deployment controller. Generic atomic file installation, release symlink switching, OpenRC service management and rollback machinery belong in IaC. Preserve externally supported application packaging/self-hosting independent of this private fleet.
3. **Minimal typed model and one engine.** Extend the current TOML inventory and Python stdlib tooling rather than adding a language, framework, database, daemon or parallel control plane. Separate deployment identity, portable artifact descriptor, desired environment and observed state. Use a small closed set of composable primitives justified by the workload census: immutable native executable/release tree, container/workerd, managed configuration/unit/ingress and VM/host/provider resources. Reuse transport, digest and identity verification, locking, receipts, probes, and existing safe plan machinery. Runtime/provider-specific backends (OpenRC, Docker/workerd, SSH/guest transport, Cloudflare, Tailscale, provisioner) implement mechanisms, not application identity; prefer data over per-repository adapters, ad hoc shell, inheritance and arbitrary templating. Extract shared code from the existing engine incrementally and delete superseded code as each caller moves. No runtime dependencies beyond current pins without a measured, documented need.
4. **Small operator surface.** Target UX: `iac deploy tansu`, `iac deploy tansu --artifact PATH` (or explicit selected revision/digest), `iac status tansu`, `iac rollback tansu [RELEASE]`, and consistent check/plan/apply, restart, backup/restore/recover and retirement operations for supported targets. Exact spelling may reuse existing commands; retain compatibility only as thin delegates to the same engine. An application convenience target may build/package then call IaC in one line (or depend on a build target); it must not pass production host/secret settings or implement lifecycle logic. All ordinary deploy entry points, including CI, use the same contract and fail closed without IaC. A clean app checkout builds/tests/packages without IaC; a clean IaC checkout can plan/check and operate a published artifact without a sibling checkout. A convenience build uses an explicitly selected clean revision; apply never silently rebuilds/fetches source or substitutes HEAD. Preserve the fleet's existing upgrade dependency authority in Stuff; no second editable graph.
5. **Effect safety without bureaucracy.** Adoption starts with read-only discovery, exact live parity and explicit unknowns. A normal authorized deployment can change the artifact/config; no-op adoption is not the end goal. Bind plans to target, desired and observed identities, source/digest, implementation, freshness and effects. Re-observe before mutation, lock on the target or shared writer/volume domain across controllers, prevent concurrent writes and stale rollback, stage/verify before activation, keep last-known-good, verify installed bytes plus release-aware readiness and functional behavior. Reconcile on interruption and never auto-restore persistent data as a binary rollback. Unknown preconditions, stale facts, unverified artifact, ambiguous ownership or unavailable credential fail closed. A no-op repeat must not restart, rewrite, reload or emit a new activation event. Keep apply/check/observe read-only where advertised; use explicit effectful commands for drills and cutovers. Retain bounded timeouts and nonzero failure status without masking the primary failure.
6. **Secrets and telemetry.** Store references only; preserve current secret boundaries, identities and permissions. Resolve secrets at the authorized execution site without plaintext appearing in arguments, committed files, logs, snapshots, receipts or fixtures. Centralize Stats marker emission in IaC with a durable outbox/receipt, activation identity, idempotent retry and distinct activation vs telemetry status; Stats outages must not undo a healthy application or lead to duplicate markers. Application telemetry producers remain application code. Avoid a circular dependency: deploying/recovering Stats or another control-plane dependency must work while it is unavailable.
7. **Recovery and state.** Preserve all persistent paths, auth identities, credentials, ports, hostnames, DNS routes, mounts, schema and writer fencing through migration. Backups, restore inputs, schedules and retention are declared centrally; actual backup/export/restore semantics remain with the application/provider. Test recovery from verified real artifacts and disposable synthetic state, including failed activation, previous release, restart and functional persistence. No production destructive restore, schema downgrade, storage move, credential rotation, public exposure or unrelated infrastructure change as part of parity. Retention must protect active/previous releases and recovery inputs.
8. **Completion is per operation, not a scope checkbox.** Every resource and entry point has one writer, a migration item and evidence. Reuse inventory/ownership/receipt machinery; extend it only enough to prove per-resource and per-operation transfer. Do not equate host/scope preflight, a no-op receipt, a single Stats receiver deployment, a fixture or a disposable exercise with production ownership of other resources. An unavailable production gate remains visibly open with the exact missing authority/access/evidence and independent work proceeds. No permanent inventory-only class for active managed deployments; exclusions must be specific non-managed/ephemeral resources with reasons.
9. **Optimize net fleet complexity.** Measure baseline and final code/commands/config authorities per repository and across IaC plus consumers (separate tests/docs from runtime implementation; include CI and scripts). Prefer deletion and reuse to wrappers, new adapters, duplicate generated files or status documents. Each migration removes the superseded writer and its deployment-only dependencies, obsolete environment knobs and docs after verified transfer, not by hiding them. Keep minimal aliases only for real UX needs. Target Tansu: no fleet orchestration scripts in the app, no production variables in its Makefile, deploy/status/rollback aliases at most thin delegates, and a substantial reduction in combined production lifecycle code as the second consumer migrates. Any remaining bespoke code must be traced to a concrete invariant and test; justify any net increase by a demonstrated safety or capability gap, not abstraction for its own sake.

### Steering (2026-12-12 owner review)

LIFE-3 is reopened: the engine shipped with defects that would propagate to every workload. Correctness, convergence and net fleet simplification come before further backend expansion. In order:

1. **Harden the engine.** Atomic `current` symlink replacement; rollback on every failure after the first target mutation (partial config writes, failed activation, failed post-activation verification), with interrupted rollback resumable from the journal; rollback and recovery bound to the verified artifact and config identities recorded for the retained release; container post-activation failure reactivates the retained previous release. Collision-free run identities with cross-controller exclusion proven for concurrent invocations in the same second. Plans bind the observed state (current release, config digests, container identity) and are re-checked under the target lock; timestamp-only freshness is removed.
2. **Restore lost contracts.** Tansu readiness checks `/api/v2/health` for `ok` and the expected release. Audit every migrated workload against its original lifecycle contract; a parity no-op is not deployment evidence.
3. **Stats markers in the real CLI.** Durable per-activation identities (A→B→A is three activations), pending events survive later deployments, and deploy/recovery never depends on Stats availability.
4. **Converge.** One engine: fold or delete `ownership.py`, `ownership_recovery.py`, `recover.py` and the Stats-specific deploy path as their callers move. Measure combined fleet runtime LOC, not only IaC's.
5. **Operator surface.** `iac deploy <workload>`, `iac status <workload>`, `iac rollback <workload> [RELEASE]`; artifact, environment and retained release resolve from canonical records, with explicit overrides; the same operations for native and container workloads.
6. **Finish transfers** (Discover, Nanoshop, Agentctl, Mail Hub), then Stats, Stuff, edge, host/VM and provider ownership. Prepare independent migrations in parallel; one blocked authorization or protocol dependency does not stall unrelated work.
7. **Reconcile docs** (README, AGENTS, ownership states, CLI help) with the architecture; classify transient build containers explicitly instead of by name.

Close needs every managed writer transferred, obsolete paths removed, real lifecycle evidence, and a demonstrably simpler combined fleet.

### Sequence

LIFE-1 precedes shared contract work. LIFE-2 and LIFE-3 may split into disjoint schema/artifact and transport/lifecycle worktrees after an agreed interface; serialize integration. LIFE-4 (Tansu) and LIFE-5 (second consumer) prove generality before expanding backends. After the shared core is stable, application preparation lanes may run concurrently in separate repos/worktrees with disjoint inventory slices and tests; integration of shared engine/schema and any mutation sharing a host, ingress, writer, volume or dependency remains serialized. Production order follows actual dependency/fencing constraints and approved windows, not an artificial global queue. Keep the Stats/Stuff/STUF-147 dependency boundary intact; refresh their facts rather than replaying historical commands.

| ID | Slice | Owned surface | Prerequisites | Acceptance |
| --- | --- | --- | --- | --- |
| LIFE-1 | Complete census and baseline | `inventory/`, existing status/coverage, fleet catalog, sibling Makefiles/scripts/CI/docs | OWN-9 | Read-only live inventory plus repository/CI search enumerates every active managed resource, deploy/rollback/restart/recover/backup/provision/config writer, implicit host/secret/route authority and dependency; maps each to primitive and migration lane, including unlisted workloads; records pinned revisions, baseline LOC/entry-point counts and gaps; unknowns block only affected lane |
| LIFE-2 | Canonical deploy and artifact contract | `inventory/deployments/`, artifacts, schema/validator, plan/identity, CLI, tests | LIFE-1 | Typed workload/environment/target IDs and portable artifact descriptors support at least native and container cases without Discover-specific required fields; old descriptors are migrated or explicitly versioned; validate malformed/ambiguous/unsafe inputs, stale plans and digest/target substitution before contact; no duplicate inventory or second engine |
| LIFE-3 | Shared lifecycle and native/config primitives | existing ownership, transport, locking, apply/recover, render, receipt/Stats modules, tests | LIFE-2 interface | One implementation stages/verifies, installs standard release trees/units, applies config safely, coordinates lifecycle/probes/rollback/retention, journals interrupted runs and emits deduped markers; target-side mutual exclusion, same-release no-op, invalid archive, stale observation, failed health, network loss, crash/retry, telemetry outage and rollback failure tested on disposable Alpine/OpenRC; existing Discover and Stats tests remain green |
| LIFE-4 | Tansu end-to-end | `inventory/services/tansu.toml`, native records/units/config; `joshuarli/tansu` build/package, deploy scripts, Makefile, CI, docs | LIFE-2, LIFE-3 | Capture both native units, release, redirect, state, ingress and auth identities; prove parity, verified artifact deploy/upgrade/no-op/rollback/backup-recovery in a disposable Alpine instance using actual binary and synthetic vault/passkey data; preserve release-aware health and marker retries; prepare an authorized normal production deploy with rollback evidence; delete app's generic `deploy.sh`/`deploy-state.sh`/`install.sh` machinery (retain only justified portable app contract), no host/Stats knobs in app Makefile; both service writers transferred after evidence |
| LIFE-5 | Prove native reuse | Agent Mail Hub and any other native service discovered in LIFE-1 | LIFE-4 disposable proof | Migrate a second real native workload using the same engine/schema, not copied orchestration or a new per-app backend; exercise health, restart, rollback and persistent-state protection; measure deletion and resolve any overfit before expanding |
| LIFE-6 | Converge container/workerd/release primitives | existing Discover ownership implementation, container backend, Nanoshop, Agentctl, Discover production/preview/wine and all discovered variants | LIFE-3, LIFE-4 disposable proof, LIFE-5 design review | Extract/reuse generic verification/transport/receipt/lifecycle; app hooks limited to actual identity/data/writer semantics; test immutable image/tree identity, mounts/DO/R2/namespace/ports, stateful rollback and recovery; no special disposable-only engine or direct native deploy bypass remains after authorized transfer; preview and each production target evidenced individually |
| LIFE-7 | Stats all operations | Stats agents on every host, receiver, observer, guest/recovery VM, ingress/egress, tunnels, watchdogs, enrollment and config/credential-reference lifecycle | LIFE-3, LIFE-5 | Use common entry point/engine, retain guest transport and receiver-before-producer compatibility; fold existing stats-deploy/guest paths into shared machinery or thin compatibility delegates; preserve Dec 3 placement and existing receipts; separately verify each agent/receiver/observer/recovery operation, marker outage and independent bootstrap; remove direct writers only after scoped proof |
| LIFE-8 | Stuff and shared edge | store, replicas/readers/publisher, native instances, registry, routes, DNS, identity, tunnels, shared ingress and retired OpenOrange resources | LIFE-3, LIFE-6 backend where applicable | Reuse engine, preserve WAL/lease/fencing/single publisher and authority, stable DNS/routes/identity/buckets and read failover; validate config before reload, test bounded health and rollback; approved cutovers separate from STUF-147; retire old units/watchdogs/archives only after liveness audit and explicit retirement authorization |
| LIFE-9 | Host/VM and provider control | managed hosts and guests, usr host setup/provisioning interfaces, tailnet policy, setup Worker, Cloudflare/provider resources, backup scheduling; other LIFE-1 lanes | LIFE-2, LIFE-3; existing provider pins/authority | IaC is sole desired-state and invocation owner; reuse pinned existing provisioner/provider mechanisms (xinfra only if released/pinned and justified), no duplicate host map or imperative consumer path; disposable reconstruction and provider dry-run/fixture plus authorized real operation evidence; secrets and control-plane recovery stay independent |
| LIFE-10 | Exhaustive cutover, cleanup and regression gate | all managed deployment records, sibling repos/CI/docs, CLI, existing coverage/close tests | LIFE-4 through LIFE-9, all LIFE-1 lanes | Each migrated operation has recorded verified real target exercise and recovery evidence appropriate to its risk; ordinary paths invoke IaC and old writers are removed, not merely marked delegated; test bypasses and undiscovered workloads fail CI; reconcile stale READMEs, AGENTS, runbooks and compatibility commands; no new app-specific deploy controller |
| LIFE-11 | Close | existing roadmap/report, tests, clean checkout and hosted workflow | LIFE-10 | Fleet acceptance below passes, independent review finds no P1/P2, report actual net runtime LOC/commands/authorities removed, remaining application contracts and evidence; any unexercised/blocked operation keeps campaign open, not deferred to Later |

If LIFE-1 finds a workload not named in LIFE-4 through LIFE-9, add it to the appropriate lane or one explicit new slice in this sequence. No residual catch-all inventory scope may silently count as migrated. A new backend requires two concrete use cases or an unavoidable provider contract; keep workload-specific exceptions narrow.

### Fleet acceptance

- From a clean IaC checkout, select an immutable published artifact and manage any enrolled workload by stable ID without a sibling checkout, manual host selection or service-specific environment exports. Build/test/package remains independent in application repositories; ordinary CI deploys and any retained convenience aliases delegate to IaC.
- For each applicable primitive, prove first install, exact no-op, upgrade, failed preflight with no write, wrong bytes rejected, failed activation/health and rollback, restart, interruption/retry, concurrent controller rejection, independent backup/reconstruction and safe retention. Use real binaries/images and synthetic disposable data; synthetic-only results are not production proof. Actual stateful operations get workload-specific functional probes. Use existing fast fixture tests plus narrow real drills.
- For each managed live resource, prove live parity then an authorized normal lifecycle mutation (not a no-op) through IaC, verify post-state and rollback/recovery path using suitable real/disposable evidence without deliberately disrupting production. Configuration/provider/VM resources have equivalent effect and recovery evidence, not a fictitious binary deploy. Record per-resource/operation evidence and no-op vs exercise distinctions. A migration cannot remove a legacy writer before the corresponding verified cutover; remove it promptly afterwards.
- Central validation and hosted CI reject unowned/dual writers, hardcoded fleet placement/secret material, direct remote lifecycle operations outside narrow audited app contracts, bypassed deploy aliases/workflows, unpinned/missing sibling evidence and unknown active workloads. Use the existing catalog, coverage and close machinery, not a separate manually curated list that misses new entry points; include negative fixtures. Fix private sibling checkout access or record the exact blocker and keep the hosted gate open; never turn required checks into silent skips.
- Preserve existing operational availability, state, authentication, ingress and dependency invariants. Refresh historical ownership documentation against actual facts, including Stats on Threadripper. No duplicated lifecycle engine, no application-specific orchestration merely moved into IaC, no unbounded adapter proliferation. Compare final combined runtime LOC and operator steps with LIFE-1; review surviving exceptions and delete obsolete helpers, flags, scripts, docs and dependencies.
- `make check`, existing relevant acceptance commands and the consolidated fleet gate run from a clean checkout with pinned prerequisites. Keep test budgets from Charter; no production contact from ordinary tests. No fake green close, and no unresolved managed writer hidden in Later.

### Execution boundary

The owner requested fleet-wide consolidation, not a production outage, credential change, destructive restore or storage relocation. Inherit IaC master push permission and read-only observation/local disposable work from Charter; prepare sibling changes in isolated local worktrees, with build/test and integration evidence, and request the specific missing sibling push/merge grant or production operation/window only when required. This roadmap is not itself permission to mutate production or change provider accounts. Authorized normal deployments may have a non-empty bounded plan after verification; adoption-only no-op remains mandatory before the first transfer. Record a concrete blocker and continue other unblocked slices rather than asking for broad authority or closing the campaign prematurely. Preserve other agents' trees and processes, avoid heavy IO on Threadripper until its risk is re-evaluated, and do not touch STUF-147 or another campaign's state outside its own authority. No secret values in output or history.

## Campaign: XSH port

### Goal and state

Port iac from Python to XSH without changing its command-line contract: every command, flag, output, exit status, receipt, state file and target script stays as it is, so the siblings that call `bin/iac package` and `bin/iac deploy` need no change. When the campaign closes, no Python remains in iac and `make check` runs only XSH.

Done on 2026-12-13. Runtime: 15,122 lines of XSH (`bin/iac.xsh`, `lib/`, `tools/*.xsh`) against 10,378 lines of Python before; tests: 10,873 lines. Before deletion, parity held on 170 command lines and 19 workflow cases, `make accept-life` passed on both engines, and a run crashed by either engine was settled by the other (`rolled-back`, lock free). The close record is in [the report](report.md#review).

### Decisions

- Runtime: XSH and xsht release `a9b1734f`, pinned per target in `bootstrap/xsh.lock` and `bootstrap/xsht.lock` and fetched and verified by `bootstrap/xsh-run` (from usr's bootstrap, sharing its digest-keyed cache). `bootstrap/pinned xsh|xsht` picks the target.
- Layout: `bin/iac.xsh` is the entry; modules live in `lib/` (`xsht-config.ini` `module_path`); native tests in `tests/xsh/`.
- Migration: `bin/iac` was a POSIX sh launcher that sent ported commands to XSH and the rest to Python. Each slice moved a command group, proved byte parity with `make parity` ([historical parity.txt](https://github.com/joshuarli/iac/blob/9262cab7d4879d8ecc4a0c7a89916e7567f16e17/tests/parity.txt)), ported its tests to native XSH tests, and landed green. Python stayed the reference until XSH-7 deleted it.
- Parity exceptions, recorded as they arise: `--version` reads the revision from Git at run time instead of the generated `_version.py`; a TOML or JSON syntax error's detail text is XSH's; unknown keys are reported in sorted order; `built_at` accepts the ISO forms the tooling writes rather than every form `datetime.fromisoformat` reads; `package` writes the same descriptor (files, modes, links, tree digest) but its tar bytes come from `archive.create`, so the archive digest of a tree differs from Python's while staying reproducible.
- Further accepted differences from the Python behaviour: run ids end in `000` microseconds (the XSH clock has millisecond precision); SIGTERM during an operation exits 130 rather than 143; abbreviated long options are not accepted; plans record `tools_sha256` over the XSH sources, so plans written by Python are stale; some OS, network, JSON and TOML error texts are XSH's; Discover's Ctrl-C notice before the drill's remote trap is gone.
- XSH defects met on the way are filed in laputa-systems/xsh and worked around in place: #191 (a `is Map[Any]` type pattern keeps a TOML table's record form), #194 (a script cannot `use` a module of its own name; entry scripts use `use lib.NAME` with `.` on `module_path`), #212 (`time.now` milliseconds against `time.format` nanoseconds), #213 (a held `fs.lock` is only a generic error; the lock code matches its text).

### Sequence

| ID | Slice | Owned files | Acceptance |
| --- | --- | --- | --- |
| XSH-1 | Runtime pins, launcher, `inventory`, `hosts`, help and usage | `bootstrap/`, `bin/`, `lib/{check,inventory,options}.xsh`, `tests/xsh/test-inventory.xsh`, `tests/parity.*`, `Makefile` | `make check`, `make parity` |
| XSH-2 | Workload records, artifacts, ownership and transient records; `validate`, `artifacts` | `lib/{records,artifacts,ownership}.xsh` | `make parity` over `validate` and `artifacts` (JSON and text), ported record tests |
| XSH-3 | Transport and packaging; `package`, `artifacts --verify`, `stats-guest` | `lib/{transport,package}.xsh` | `make parity` over package fixtures (reproducible archives), transport tests against a local target |
| XSH-4 | The lifecycle engine; `deploy`, `rollback`, `settle`, `status WORKLOAD`, `backup`, `restore` | `lib/{lifecycle,operate}.xsh`, `tests/drills/` | ported engine tests, `make accept-life` on XSH, read-only `iac status` parity on every deployed target |
| XSH-5 | Scope machinery; `observe`, `status`, `plan`, `apply`, `render`, `accept`, `project` and the adapters | `lib/{observe,status,plan,apply,lock,identity,accept,projection}.xsh`, `lib/adapters/` | `make parity` over the read-only commands, `make accept-scope` for edge, stats and stuff |
| XSH-6 | Close audit, delegation, workflow, prerequisites, Discover drill, `deploy-units` | `lib/{close,workflow,prereqs}.xsh`, `tools/deploy-units.sh` | `make accept-close`, `make accept-delegation` |
| XSH-7 | Delete Python; docs | `tools/iac/`, `tests/*.py`, docs | `make check` with no Python; `git ls-files '*.py'` is empty |

All seven slices landed: XSH-1 `1559a35` and earlier, XSH-2 `440e178`, XSH-3 `3f190a9`/`0e0adbc`, XSH-4 merge `9262cab`, XSH-5 merge `e487151`, XSH-6 `e89dfd9` (workflow, prerequisites), `3479a31`/`68f5784` (close audit), `09cf2f9` (delegation, `deploy-units` tests), `7d401d1` (Discover drill), XSH-7 `0dbfe73`..`6a6f835`.

## Later

No deferred managed deployment migrations: LIFE owns the complete census and closure. Reconsider new provisioner implementations or unrelated infrastructure changes only after the corresponding LIFE contracts are established.

P2, smolrunners on Threadripper (laputa-systems/stuff#342): an IaC-managed disposable deployment of the niceforge `smolrunners/` runner. It waits for the descriptor shape and Threadripper unit and state facts from the CI-independence campaign, and targets the workload contract in [docs/ownership.md](ownership.md).
