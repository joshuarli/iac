Prefix: BOX
Next: 34

# Boxes

### BOX-31 · P2 · Agents still run as the owner, although one worked in a container without a key

- **Area:** Agents / security
- **Where:** boxes/lib/containers.xsh; docs/boxes/rfc/BOX-5-lifecycle.md (Agents)
- **Problem:** An agent on Threadripper runs as the owner and can use the owner's GitHub token, SSH key and passwordless root. In a container it would have none of these, but it needs a model key, and nothing can hold that key for it. A container also reaches the whole internet. **Trial (2026-12-24, `992fdb3` on `feat/agent-container-trial`, `experiments/agent-container`):** passed. Pi with `deepseek-v4.1-flash-1214` fixed USR-248 with a test in 49 seconds, for 0.066 dollars. Its container had no network; its one way out was a Unix socket to a proxy on the host that allows one endpoint and one model, writes each request anew, adds the key and stops at a spending limit. In the attack run none of 82 forbidden requests reached the provider, a planted secret reached no address over IPv4, IPv6 or DNS, and the key was in nothing that the container can see; controls without the protection showed that the attacks work. What the agent reads can still reach the model provider. The runtimes that the task needs were copied in beforehand, so no package mirror was reachable.
- **Recommendation:** Do not merge the trial. Make [xfx](https://github.com/laputa-systems/xfx) the first lasting consumer when its headless version lands: run it through this proxy, because its keyless requests have only been shown against a loopback fixture. Decide then what `boxes` offers, and add the package mirrors only for a task that needs them.
- **Fix with:** security
- **Effort:** M

### BOX-10 · P3 · Turn Secure Boot back on

- **Area:** Infrastructure / security
- **Where:** inventory/cloud/boxes.toml; docs/boxes/rfc/BOX-1-alpine-image.md
- **Problem:** The control host's Alpine image runs with Secure Boot off, because its boot loader is not signed by a key Google's firmware trusts.
- **Recommendation:** Sign the boot loader and kernel with our own key, enroll that key when the Google Cloud image is created, and qualify a roll with Secure Boot on.
- **Fix with:** none
- **Effort:** M

### BOX-11 · P3 · Move the toolchain installer into Buildlib

- **Area:** Toolchain
- **Where:** boxes/tools/setup.xsh; ~/repos/laputa-systems/buildlib src/buildlib/xsh
- **Problem:** boxes/tools/setup.xsh fetches locked upstream archives, extracts them into a digest-named cache and links programs atomically. None of that is specific to boxes.
- **Recommendation:** Find a second consumer, since Buildlib adds an abstraction only when two need it. Then move fetch, extract and link into a Buildlib module and leave only the tool list here.
- **Fix with:** none
- **Effort:** M

### BOX-29 · P4 · Prove on APFS that fsync of a directory writes a new symbolic link

- **Area:** Core product / reliability
- **Where:** boxes/lib/copies.xsh (fsyncs_links, sync_filesystem)
- **Problem:** On Linux, copies with symbolic links or FIFOs end in fsync of each directory, and larger copies in syncfs of the filesystem that holds them. Kernel code shows that ext4, XFS and btrfs write a new link with its directory; Apple documents nothing of APFS for it, so macOS still ends such copies in a system-wide sync(), which its manual says may return before the buffers are written. No measurement yet shows syncfs beating sync() on Linux: with one busy writer on the same filesystem both took the same time, and a busy writer on another filesystem needs a guest with its own disk.
- **Recommendation:** On the Mac, create a link and a FIFO in a directory, fsync only the directory in a disposable macOS virtual machine, cut its power, and see whether both survive. If they do, let fsyncs_links be true on macOS. Measure syncfs against sync() with a writer on a second filesystem in a disposable guest.
- **Fix with:** none
- **Effort:** S
- **Blocked by:** owner: connect the macOS laptop
