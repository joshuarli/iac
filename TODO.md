Prefix: IAC
Next: 5

# TODO

Open work and the resume point: [docs/roadmap.md](docs/roadmap.md).
### IAC-1 · P2 · Authenticate private sibling checkout in CI

- **Area:** CI / delegation acceptance
- **Where:** .github/workflows/check.yml; lib/workflow.xsh; tests/fixtures/delegation/integration.toml
- **Problem:** The hosted workflow sets `IAC_HOSTED_PUBLIC_ONLY=1` and skips the private Discover checkout, so hosted CI does not currently prove the full four-sibling delegation comparison. Local `make accept-delegation` still requires the pinned Discover revision and an authenticated checkout. Hosted jobs also remain blocked by GitHub's account payment or spending limit, which only the owner can fix.
- **Recommendation:** Choose and provision the owning read credential or make a policy decision to change discover's visibility, then wire the sibling fetch to that decision without exposing the secret. Until then do not merge pull requests whose CI evidence depends on the delegation sibling checkout.
- **Fix with:** root-cause
- **Effort:** M

### IAC-2 · P2 · Move the Stuff native instances and edge Caddy and identity onto the engine

- **Area:** Stuff / edge workloads
- **Where:** inventory/workloads/stuff.toml; inventory/workloads/edge.toml; inventory/services/{stuff,edge}.toml; lib/adapters/{stuff,edge}.xsh
- **Problem:** Seven resources still record a legacy writer: the Stuff native publisher and readers A and B on stuff-primary (`make worker-deploy`), plus the edge `stuff-caddy` service, `stuff-edge` container, and `stuff-identity` service and container on Lisa (`stuff:deploy/native/edge`). The owner has sequenced this cutover after STUF-147.
- **Recommendation:** After STUF-147 lands, add `stuff:native` (restart command with the reader drain, up to 900 s) and `edge:{caddy,identity}` environments from the live bytes, deploy them, drop the legacy writers and the adapters' rendered copies, and install the replica-sync scripts from a release instead of by hand.
- **Fix with:** reference-parity
- **Effort:** L

### IAC-3 · P3 · Deploy the smolrunners pilot

- **Area:** smolrunners workload
- **Where:** inventory/workloads/smolrunners.toml; inventory/services/inventory.toml
- **Problem:** The Linux-local pilot depended on glibc guest tooling. The remote pilot uses the controller on Threadripper and a pre-provisioned Mac. The App and TLS files are in place. Preserve session exclusivity and single-slot admission at cutover.
- **Recommendation:** Follow the [worker activation](render/smolrunners/README.md), verify one real job, cancellation, disconnect and reconciliation. Require operational health, exact registration cleanup and one execution. Keep independent monitoring and telemetry through fleet migration.
- **Fix with:** none
- **Effort:** S

### IAC-4 · P4 · Provider configuration stays read-only

- **Area:** Cloudflare
- **Where:** inventory/shared/cloudflare.toml; lib/adapters/stuff.xsh
- **Problem:** On 2026-12-13 the owner decided that iac keeps verifying the Cloudflare zone, Worker routes, tunnel and buckets read-only and does not own them. This ticket records the boundary so a later campaign does not treat it as unfinished.
- **Recommendation:** Revisit only with an explicit owner grant and a token supplied as a file reference.
- **Fix with:** none
- **Effort:** S

