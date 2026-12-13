# Recovery and state

`iac` separates desired state, observations and applied results:

| Fact | Location | Lifetime |
| --- | --- | --- |
| Desired state | `inventory/`, `units/`, `render/` | committed |
| Observation snapshots | `.work/obs/` | disposable |
| Rendered scope output | `.work/render/<scope>/` | disposable |
| Plans | `.work/plans/` | disposable |
| Apply receipts and scope locks | `~/.local/state/iac/` | operator state |
| Lifecycle journals, release records, backups | `~/.local/state/iac/lifecycle/` | operator state |

Nothing under `.work/` is a durable handoff; it may be deleted at any time.

## Application state

Application-state recovery runs through `iac backup` and `iac restore`,
declared per workload in `[environments.backup]` (`path`, `export`, `restore`,
`timeout`). [docs/ownership.md](ownership.md) is the reference for both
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
| stuff | Set `stuff_release` and `stuff_source_commit` to the previous artifact, then use `rollout-reader.sh`: check the other reader, withdraw, drain, restart, restore. `iac rollback stuff:ENV` restores the previous host units of the tunnels, replica sync, guest store, VM and watchdog. | Restore the store data, versions and IAM directories from a snapshot. | A real store or R2 restore needs production credentials and is an owner runbook. A writer handoff after a native mutation is a fenced reverse handoff, not a reader rollback. |
| discover | Restore the previous workerd container against the same state after a failed activation. | Restore the Durable Object state directory from a snapshot, or revert `SPACE_NAME` to select a retained space. | Restoring into a `replacement-` space, rotating credentials and `OPERATOR_BOOTSTRAP_SHA256` stay in the Discover runbook. |
| usr | Restore the previous `tailscale/policy.json` and `host/workers/setup/worker.config.json` bytes. | None. The live policy and setup Worker are applied by their owners. | `make -C tailscale apply` and `sh host/setup-deploy` need the owner's Tailscale and Cloudflare credentials. |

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
