Prefix: IAC
Next: 8

# TODO

See the [roadmap](docs/roadmap.md) to resume work. [Boxes tickets](TODO-boxes.md) keep their original IDs. Run `todo --file TODO-boxes.md check` to validate them.

### IAC-7 · P1 · Remove the control host's external IPv4 address

- **Area:** Boxes / budget
- **Where:** inventory/cloud/boxes.toml; boxes/runbook/README.md
- **Problem:** The address costs about $3.72 a month from credits. January's allowance is charged from the first of the month.
- **Recommendation:** Follow the steps in [the prepared change](https://github.com/joshuarli/iac/pull/83), and merge it only after the plan is applied.
- **Blocked by:** owner: decision:IAC-7/ipv4
- **Acceptance:** A fresh plan shows no change, and the host answers over the tailnet after one restart.
- **Fix with:** none
- **Effort:** S

### IAC-1 · P2 · Authenticate private sibling checkout in CI

- **Area:** CI / delegation acceptance
- **Where:** .github/workflows/check.yml; lib/workflow.xsh; tests/fixtures/delegation/integration.toml
- **Problem:** The hosted workflow sets `IAC_HOSTED_PUBLIC_ONLY=1` and skips the private Discover checkout, so hosted CI does not currently prove the full four-sibling delegation comparison. Local `make accept-delegation` still requires the pinned Discover revision and an authenticated checkout. Hosted jobs now run; passing the public-only gate does not prove the private comparison.
- **Recommendation:** Choose and provision the owning read credential or make a policy decision to change discover's visibility, then wire the sibling fetch to that decision without exposing the secret. Until then do not merge pull requests whose CI evidence depends on the delegation sibling checkout.
- **Blocked by:** owner: decision:IAC-1/sibling-access
- **Fix with:** root-cause
- **Effort:** M

### IAC-2 · P2 · Move the Stuff native instances onto the engine

- **Area:** Stuff / edge workloads
- **Where:** inventory/workloads/stuff.toml; inventory/workloads/edge.toml; inventory/services/{stuff,edge}.toml; lib/adapters/{stuff,edge}.xsh
- **Problem:** The publisher and both readers on stuff-primary retain their legacy release writer. The shared edge now uses Threadripper's Caddy and identity services.
- **Recommendation:** After STUF-147, add the native workload with reader drain and the existing restart budget. Verify the live release before dropping the three legacy records.
- **Fix with:** reference-parity
- **Effort:** L

### IAC-6 · P3 · The identity log on Threadripper grows without a limit

- **Area:** Host services
- **Where:** units/stats/stats-edge-identity.openrc; /var/log/stats-edge/identity.log
- **Problem:** The log is not rotated. On 2026-12-24 it held 339 MB. Caddy rolls its own logs by size under `/var/lib/stats-edge/data/logs`.
- **Recommendation:** Give the identity service a bounded log.
- **Fix with:** none
- **Effort:** S

### IAC-4 · P4 · Provider configuration stays read-only

- **Area:** Cloudflare
- **Where:** inventory/shared/cloudflare.toml; lib/adapters/stuff.xsh
- **Problem:** On 2026-12-13 the owner decided that iac keeps verifying the Cloudflare zone, tunnel, DNS records and publication host read-only and does not own them. This ticket records the boundary so a later campaign does not treat it as unfinished.
- **Recommendation:** Revisit only with an explicit owner grant and a token supplied as a file reference.
- **Fix with:** none
- **Effort:** S

### IAC-5 · P4 · Nothing reports a service that was restarted by hand from an admitted leaf

- **Area:** Host services
- **Where:** lib/observe.xsh; inventory/services/
- **Problem:** `agent-admit` runs its command at `oom_score_adj` 500 and children inherit it, so a service restarted from such a leaf is the first the host kills. That kept the Stats observer down on 2026-12-22. iac clears the score before it starts or restarts a service, but a restart typed by hand in a leaf still raises it and nothing reports it.
- **Recommendation:** Report a managed service whose main process has a raised score, where the observer already reads the service. Drop this ticket if hand restarts stop.
- **Fix with:** none
- **Effort:** S
