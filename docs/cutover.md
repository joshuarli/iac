# Cutover and delegation

Application repositories keep their build, test, packaging and atomic activation code. This document covers the one thing they now delegate: choosing the host and proving that `iac` describes it. The delegation changes live on local `iac/delegate-<scope>` branches; the owner merges them. Until a branch is merged, the previous command remains the recorded legacy writer for its scope.

## Delegation contract

Every former deploy or select entry point resolves `iac` the same way:

1. `IAC_ROOT` set: use `$IAC_ROOT/bin/iac`. If it is not executable, fail; do not try `PATH`.
2. Otherwise: use `command -v iac`. If it is absent, fail.
3. Run `iac inventory --json`. A non-zero exit fails.
4. Require `schema == 1`.
5. Require the named scope, and the named host when the command selects one, in that scope's host list.

The check runs before any remote command, artifact install, local mutation or upload. There is no sibling-checkout fallback, no relative-path lookup and no network call in the check itself. Diagnostics name the missing scope or host and the resolution that failed.

The checked inventory is the only host authority. `stats/deploy/hosts.json` keeps the build target and is compared with `iac`'s `stats` scope host list, so it is a projection rather than a second authority.

## Per-application boundary

| Application | Entry point | `iac` query | Taken from `iac` | Stays in the application |
| --- | --- | --- | --- | --- |
| stats | `deploy/deploy-host.sh` | scope `stats`, host argument | transport, ssh, `ssh_config`/`ssh_host`, init, elevate, placement | agent build and version, artifact path, install, swap, drain, rollback, receipt wait |
| stuff | `make worker-deploy` (also `make deploy`) | scope `stuff` | scope presence | worker build, tests, bundle, release staging, native activation |
| discover | `make cloud-deploy`, `make cloud-preview` (also `make deploy`) | scope `discover`, host `lisa` | host and scope presence | workerd build, release generation, activation, identity contract |
| usr | `make -C tailscale apply`, `sh host/setup-deploy` | scope `usr` | scope presence | policy bytes, setup payload staging, `cf deploy`, installers |

`make check`, `make test`, `make agent-build`, `make worker-bundle`, `make cloud-build` and the usr `check` target do not consult `iac`.

## Verification

`make accept-delegation` runs `tests/test_delegation.py`: disposable fixture commands and a fake `iac` shim prove `IAC_ROOT` resolution, `PATH` resolution, `IAC_ROOT` precedence, fail-closed with no `iac`, fail-closed on a set-but-invalid `IAC_ROOT`, schema and host/scope mismatch, and application build/test/package independence. It contacts no host and reads no credential.

The same module compares the fixture contract with a delegation worktree when one is present. Worktrees are found under `IAC_SIBLINGS` (default `~/repos`) at `<repo>/.work/wt/iac-13-<scope>`; set `IAC_SIBLINGS=` to skip that comparison. When present, it checks the accepted block or make recipe verbatim, runs the stats script against a fake `ssh`, and dry-runs each application's build, test and packaging targets with a poisoned `iac` first on `PATH`.

After the owner merges a branch and confirms one deployment, IAC-14 records the cutover and IAC-15 removes the legacy-writer entries.
