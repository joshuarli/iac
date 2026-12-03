Prefix: IAC
Next: 2

# TODO

Open work and the resume point: [docs/roadmap.md](docs/roadmap.md).
### IAC-1 · P2 · Authenticate private sibling checkout in CI

- **Area:** CI / delegation acceptance
- **Where:** .github/workflows/check.yml; tools/iac/workflow.py; tests/fixtures/delegation/integration.toml
- **Problem:** Both gate jobs fail before the acceptance checks because the pinned joshuarli/discover revision cannot be fetched. discover is private, while the workflow creates anonymous HTTPS remotes and actions/checkout persists no credential. Local authenticated fetches of all four pinned sibling revisions succeed, so the failure is missing cross-repository read authorization rather than a missing revision or the repomod diff.
- **Recommendation:** Choose and provision the owning read credential or make a policy decision to change discover's visibility, then wire the sibling fetch to that decision without exposing the secret. Until then do not merge pull requests whose CI evidence depends on the delegation sibling checkout.
- **Fix with:** root-cause
- **Effort:** M

