# Recovery and state

`iac` separates desired state, observations and applied results:

| Fact | Location | Lifetime |
| --- | --- | --- |
| Desired state | `inventory/`, `units/`, `render/` | committed |
| Observation snapshots | `.work/obs/` | disposable |
| Rendered scope output | `.work/render/<scope>/` | disposable |
| Plans | `.work/plans/` | disposable |
| Apply receipts and scope locks | `~/.local/state/iac/` | operator state |
| Lifecycle journal, release records, activations and markers, retained artifacts | `<root>/deploy/state/` on each target | target state, cached by each controller |
| Lifecycle receipts, run claims, backups | `~/.local/state/iac/lifecycle/` | operator state |
| Artifact store | `~/.local/state/iac/artifacts/` | controller cache |

Nothing under `.work/` is a durable handoff; it may be deleted at any time.

## Controller-independent recovery

Every lifecycle fact a later operation needs lives on the target it describes,
under `<root>/deploy/state/` (`<install_root>` for a container): the latest
run's `journal.json`, `activations.json` with each Stats marker's state,
`releases/<release>.json` for every verified release, and
`artifacts/<release>/` holding the descriptor and archive of each retained
release, pruned with it. Files are written with `umask 077` through a
temporary file and a rename. A journal step reaches the target before the
controller's copy, and a step the target cannot record fails before the run
mutates anything.

Each operation reconciles the controller's cache with the target first: the
target's journal, release records and activations win, and records only the
controller holds are pushed. `iac status` reads without pushing. So any
controller with a checkout, the inventory's SSH access and nothing else can:

- report the live release, the rollback target and pending markers
  (`iac status WORKLOAD`);
- roll back to a verified release another controller deployed
  (`iac rollback WORKLOAD --yes`);
- deliver Stats markers another controller left pending, on its next run;
- deploy the selected artifact without a local copy: deploy fetches the
  retained descriptor and archive from the target and verifies both against the
  committed selection before use;
- settle a run another controller left interrupted with
  `iac settle WORKLOAD --takeover RUN --yes` once that controller is known to be
  gone (see Interrupted runs in [ownership.md](ownership.md)).

Backups stay controller-local under `lifecycle/backups/`; a copy kept only on
the target it backs up would not survive that target's loss.

`make accept-life` proves each of these from an empty state directory against a
disposable Alpine/OpenRC target.

## Application state

Application-state recovery runs through `iac backup` and `iac restore`,
declared per workload in `[environments.backup]` (`path`, `export`, `restore`,
`timeout`, and optionally `settle` and `keep`). [docs/ownership.md](ownership.md) is the reference for both
commands, the lock and interrupt behavior, and the workloads that do not yet
declare a backup.

## Recovery rules

- **Application rollback and state rollback stay separate.** A release, unit or
  configuration is restored by selecting previous bytes or a previous artifact
  (`iac rollback`). Persistent data is restored from a verified backup copy
  (`iac restore`) or by reverting a state pointer. Neither step silently
  restores the other.
- **Recovery never depends on the service it restores.** Inputs for the previous
  release, previous configuration and data snapshot come from the repository, a
  retained release record, or a local copy. A recovery path that calls the live
  service being restored is a defect.

## Scope recovery paths

| Scope | Application rollback | State recovery | Owner-run boundary |
| --- | --- | --- | --- |
| edge | `iac rollback edge:dns` and `iac rollback edge:tunnel` restore the previous `Corefile` and units; restore the previous `Caddyfile` and the Caddy and identity units by hand, and do not reload Caddy on a failed activation. | None. The edge is stateless for adoption; Caddy's TLS data is not part of this path. | A route change or ingress reload is a separate deployment. |
| stats | `iac rollback stats:agent-HOST` reactivates the previous agent release; restore the previous `stats_release` in `/etc/conf.d/stats-node.main` and restart the guest receiver. | Restore `stats.sqlite` and its observation directories from a backup. The release selection is not changed. | Token rotation, receiver-before-producer ordering and guest rebuilds stay in the Stats runbooks. |
| stuff | Set `stuff_release` and `stuff_source_commit` to the previous artifact, then use `rollout-reader.sh`: check the other reader, withdraw, drain, restart, restore. `iac rollback stuff:ENV` restores the previous host units of the tunnels, guest store, VM and watchdog. | Restore the store data, versions and IAM directories from a snapshot. | A real store or R2 restore needs production credentials and is an owner runbook. A writer handoff after a native mutation is a fenced reverse handoff, not a reader rollback. |
| discover | `iac rollback discover:production` or `iac rollback discover:wine` reactivates the previous native release. | `iac restore discover:ENV DIGEST` loads a backup of the database and images; `iac settle discover:ENV` then removes the state that it replaced. | Rotating credentials and environment values stay in the Discover runbook. |
| usr | Restore the previous `tailscale/policy.json` bytes. | None. The live policy is applied by its owner. | `make -C tailscale apply` needs the owner's Tailscale credentials. |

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
- Tailscale policy apply.
- The `setup.sh` redirect: a rule in the `17166969.xyz` zone's
  `http_request_dynamic_redirect` ruleset sends `/setup.sh` with a 302 to
  `https://raw.githubusercontent.com/joshuarli/usr/main/host/setup.sh`.
- Credential rotation and any change to the single-writer or authority record.
