Prefix: IAC
Next: 6

# TODO

Open work and the resume point: [docs/roadmap.md](docs/roadmap.md).
### IAC-1 · P2 · Authenticate private sibling checkout in CI

- **Area:** CI / delegation acceptance
- **Where:** .github/workflows/check.yml; lib/workflow.xsh; tests/fixtures/delegation/integration.toml
- **Problem:** The hosted workflow sets `IAC_HOSTED_PUBLIC_ONLY=1` and skips the private Discover checkout, so hosted CI does not currently prove the full four-sibling delegation comparison. Local `make accept-delegation` still requires the pinned Discover revision and an authenticated checkout. Hosted jobs also remain blocked by GitHub's account payment or spending limit, which only the owner can fix.
- **Recommendation:** Choose and provision the owning read credential or make a policy decision to change discover's visibility, then wire the sibling fetch to that decision without exposing the secret. Until then do not merge pull requests whose CI evidence depends on the delegation sibling checkout.
- **Fix with:** root-cause
- **Effort:** M

### IAC-2 · P2 · Move the Stuff native instances onto the engine

- **Area:** Stuff / edge workloads
- **Where:** inventory/workloads/stuff.toml; inventory/workloads/edge.toml; inventory/services/{stuff,edge}.toml; lib/adapters/{stuff,edge}.xsh
- **Problem:** The publisher and both readers on stuff-primary retain their legacy release writer. The shared edge now uses Threadripper's Caddy and identity services. Replica sync runs from its selected release.
- **Recommendation:** After STUF-147, add the native workload with reader drain and the existing restart budget. Verify the live release before dropping the three legacy records.
- **Fix with:** reference-parity
- **Effort:** L

### IAC-5 · P3 · A service that iac restarts from an admitted leaf stays marked as the first to kill

- **Area:** Host services
- **Where:** service restarts in lib/adapters.xsh and lib/adapters/ (seen on `stats-observer`, threadripper)
- **Problem:** `agent-admit` runs its command at `oom_score_adj` 500, and children inherit it. The Stats observer and its supervisor were running at 500, most likely because they were restarted from such a leaf. On 2026-12-22 the host's low-memory guard therefore killed the observer repeatedly and then its supervisor, and the service stayed down as `unsupervised` until it was restarted by hand from a normal shell, which gave it 0.
- **Recommendation:** Make a restart through iac start the service at `oom_score_adj` 0 whatever the caller has, or refuse when the caller's value is not 0. Add a check that reports a managed service with a raised value.
- **Fix with:** root-cause
- **Effort:** S

### IAC-4 · P4 · Provider configuration stays read-only

- **Area:** Cloudflare
- **Where:** inventory/shared/cloudflare.toml; lib/adapters/stuff.xsh
- **Problem:** On 2026-12-13 the owner decided that iac keeps verifying the Cloudflare zone, Worker routes, tunnel and buckets read-only and does not own them. This ticket records the boundary so a later campaign does not treat it as unfinished.
- **Recommendation:** Revisit only with an explicit owner grant and a token supplied as a file reference.
- **Fix with:** none
- **Effort:** S

