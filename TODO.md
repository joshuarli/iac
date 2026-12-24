Prefix: IAC
Next: 6

# TODO

Open work and the resume point: [docs/roadmap.md](docs/roadmap.md). `BOX-` tickets are about [boxes](boxes/README.md) and kept their numbers when it moved here; the next one is BOX-33.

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
- **Problem:** The publisher and both readers on stuff-primary retain their legacy release writer. The shared edge now uses Threadripper's Caddy and identity services.
- **Recommendation:** After STUF-147, add the native workload with reader drain and the existing restart budget. Verify the live release before dropping the three legacy records.
- **Fix with:** reference-parity
- **Effort:** L

### IAC-5 · P4 · Nothing reports a service that was restarted by hand from an admitted leaf

- **Area:** Host services
- **Where:** lib/observe.xsh; inventory/services/
- **Problem:** `agent-admit` runs its command at `oom_score_adj` 500 and children inherit it, so a service restarted from such a leaf is the first the host kills. That kept the Stats observer down on 2026-12-22. iac clears the score before it starts or restarts a service, but a restart typed by hand in a leaf still raises it and nothing reports it.
- **Recommendation:** Report a managed service whose main process has a raised score, where the observer already reads the service. Drop this ticket if hand restarts stop.
- **Fix with:** none
- **Effort:** S

### IAC-4 · P4 · Provider configuration stays read-only

- **Area:** Cloudflare
- **Where:** inventory/shared/cloudflare.toml; lib/adapters/stuff.xsh
- **Problem:** On 2026-12-13 the owner decided that iac keeps verifying the Cloudflare zone, tunnel, DNS records and publication host read-only and does not own them. This ticket records the boundary so a later campaign does not treat it as unfinished.
- **Recommendation:** Revisit only with an explicit owner grant and a token supplied as a file reference.
- **Fix with:** none
- **Effort:** S

### BOX-31 · P2 · No agent can run inside a container, because its model key would have to be there

- **Area:** Agents / security
- **Where:** boxes/lib/containers.xsh; docs/boxes/rfc/BOX-5-lifecycle.md (Agents)
- **Problem:** An agent on Threadripper runs as the owner and can use the owner's GitHub token, SSH key and passwordless root. In a container it would have none of these, but it needs a model key, and nothing can hold that key for it. A container also reaches the whole internet.
- **Recommendation:** Try it once before building anything lasting. Run one real coding task with the agent inside a container whose network reaches only a small reverse proxy on the host, and through it the model provider and our package mirrors. The agent uses the proxy as its base URL with a dummy key, and the proxy adds the real one, so no HTTPS is intercepted. It passes if the task finishes, a planted fake secret cannot be sent to any other address over IPv4, IPv6 or DNS, and the real key is in no file, environment or process that the container can see. What the agent reads can still reach the model provider. Nono's published security advisories are a list of bypasses to test. The owner approved one paid run on 2026-12-24, capped at 1 US dollar, which the proxy enforces.
- **Fix with:** security
- **Effort:** M

### BOX-32 · P3 · A full host refuses to delete a container environment

- **Area:** Core product / reliability
- **Where:** boxes/lib/containers.xsh (`boxes-check-ID`); boxes/lib/engine.xsh (`unsaved`)
- **Problem:** `rm` looks for unsaved work in a container with the environment's whole budget. On 2026-12-24 Threadripper had less than 4 GB left to admit, so `rm` of an empty environment that had never run exited 75 and deleted nothing. The user can then not clean up at the moment room is needed.
- **Recommendation:** Give the check a small budget of its own that is enough for `git status` on the largest workspace in use, and measure it. An environment whose workspace is empty needs no container at all.
- **Fix with:** none
- **Effort:** S

### BOX-10 · P3 · Turn Secure Boot back on

- **Area:** Infrastructure / security
- **Where:** inventory/cloud/boxes.toml; docs/boxes/rfc/BOX-1-alpine-image.md
- **Problem:** The control host's Alpine image runs with Secure Boot off, because its boot loader is not signed by a key Google's firmware trusts.
- **Recommendation:** Sign the boot loader and kernel with our own key, enroll that key when the Google Cloud image is created, and qualify a roll with Secure Boot on.
- **Fix with:** none
- **Effort:** M
- **Blocked by:** none

### BOX-11 · P3 · Move the toolchain installer into Buildlib

- **Area:** Toolchain
- **Where:** boxes/tools/setup.xsh; ~/repos/laputa-systems/buildlib src/buildlib/xsh
- **Problem:** boxes/tools/setup.xsh fetches locked upstream archives, extracts them into a digest-named cache and links programs atomically. None of that is specific to boxes.
- **Recommendation:** Find a second consumer, since Buildlib adds an abstraction only when two need it. Then move fetch, extract and link into a Buildlib module and leave only the tool list here.
- **Fix with:** none
- **Effort:** M

### BOX-28 · P3 · Qualify swarm on a Linux host with real boxes

- **Area:** Core product / agents
- **Where:** ~/usr tools/swarm; docs/swarm.md
- **Problem:** usr's swarm and its attack test have run only on a Mac, with a copy of boxes adapted to the Mac's engine and a scripted model. Nothing has run on Linux, with unmodified boxes, or with a real model. ctrs release 93944248 (bounded output, agent protocol 14) is qualified in an isolated namespace and ready to install, with the usr pin in usr #276 (merged on 2026-12-22). Installing it restarts Threadripper's whole container engine, which also runs production containers (stats-edge, stuff-tunnel, stuff-dns and the Discover and Nanoshop services). niceforge-local-amd64 held the install before; it is stopped since 2026-12-22 and no longer does.
- **Recommendation:** Approved by the owner on 2026-12-21: real-model spend for this qualification, and deploying ctrs at or after e29b67a8 (bounded output) to Threadripper first. Deploy ctrs, then run `sh tools/swarm/tests/test.sh attacks HOST` and one six-lane real-model swarm against container environments on Threadripper, measuring wall time, the engine's memory and each lane's outcome. For the install, agree a time with the owner because public services stop briefly, follow the OpenRC upgrade in ctrs docs/install.md, and check that every production container is back.
- **Fix with:** none
- **Effort:** S
- **Blocked by:** owner: a time for the container engine restart

### BOX-29 · P4 · Prove on APFS that fsync of a directory writes a new symbolic link

- **Area:** Core product / reliability
- **Where:** boxes/lib/copies.xsh (fsyncs_links, sync_filesystem)
- **Problem:** On Linux, copies with symbolic links or FIFOs end in fsync of each directory, and larger copies in syncfs of the filesystem that holds them. Kernel code shows that ext4, XFS and btrfs write a new link with its directory; Apple documents nothing of APFS for it, so macOS still ends such copies in a system-wide sync(), which its manual says may return before the buffers are written. No measurement yet shows syncfs beating sync() on Linux: with one busy writer on the same filesystem both took the same time, and a busy writer on another filesystem needs a guest with its own disk.
- **Recommendation:** On the Mac, create a link and a FIFO in a directory, fsync only the directory in a disposable macOS virtual machine, cut its power, and see whether both survive. If they do, let fsyncs_links be true on macOS. Measure syncfs against sync() with a writer on a second filesystem in a disposable guest.
- **Fix with:** none
- **Effort:** S
- **Blocked by:** owner: connect the macOS laptop
