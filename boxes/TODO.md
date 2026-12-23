Prefix: BOX
Next: 30

# TODO

### BOX-10 · P3 · Turn Secure Boot back on

- **Area:** Infrastructure / security
- **Where:** IaC `inventory/cloud/boxes.toml`; docs/rfc/BOX-1-alpine-image.md
- **Problem:** The first Alpine image may need Secure Boot off, because its boot loader is not signed by a key Google's firmware trusts.
- **Recommendation:** Sign the boot loader and kernel with our own key, enroll that key when the Google Cloud image is created, and qualify a roll with Secure Boot on. Close this unused if the first image boots with it on.
- **Fix with:** none
- **Effort:** M
- **Blocked by:** none

### BOX-11 · P3 · Move the toolchain installer into Buildlib

- **Area:** Toolchain
- **Where:** tools/setup.xsh; ~/repos/laputa-systems/buildlib src/buildlib/xsh
- **Problem:** tools/setup.xsh fetches locked upstream archives, extracts them into a digest-named cache and links programs atomically. None of that is specific to boxes.
- **Recommendation:** Find a second consumer, since Buildlib adds an abstraction only when two need it. Then move fetch, extract and link into a Buildlib module and leave only the tool list here.
- **Fix with:** none
- **Effort:** M

### BOX-28 · P3 · Qualify swarm on a Linux host with real boxes

- **Area:** Core product / agents
- **Where:** ~/usr tools/swarm; docs/swarm.md
- **Problem:** usr's swarm and its attack test have run only on a Mac, with a copy of boxes adapted to the Mac's engine and a scripted model. Nothing has run on Linux, with unmodified boxes, or with a real model. ctrs release 93944248 (bounded output, agent protocol 14) is qualified in an isolated namespace and ready to install, with the usr pin in usr #276 (CI green, held until the install). Installing it restarts Threadripper's whole container engine, which also runs production containers (stats-edge, stuff-tunnel, stuff-dns and the Discover and Nanoshop services). niceforge-local-amd64 held the install before; it is stopped since 2026-12-22 and no longer does.
- **Recommendation:** Approved by the owner on 2026-12-21: real-model spend for this qualification, and deploying ctrs at or after e29b67a8 (bounded output) to Threadripper first. Deploy ctrs, then run `sh tools/swarm/tests/test.sh attacks HOST` and one six-lane real-model swarm against container environments on Threadripper, measuring wall time, the engine's memory and each lane's outcome. For the install, agree a time with the owner because public services stop briefly, follow the OpenRC upgrade in ctrs docs/install.md, check that every production container is back, then merge usr #276.
- **Fix with:** none
- **Effort:** S
- **Blocked by:** owner: a time for the container engine restart

### BOX-29 · P4 · Prove on APFS that fsync of a directory writes a new symbolic link

- **Area:** Core product / reliability
- **Where:** lib/copies.xsh (fsyncs_links, sync_filesystem)
- **Problem:** On Linux, copies with symbolic links or FIFOs end in fsync of each directory, and larger copies in syncfs of the filesystem that holds them. Kernel code shows that ext4, XFS and btrfs write a new link with its directory; Apple documents nothing of APFS for it, so macOS still ends such copies in a system-wide sync(), which its manual says may return before the buffers are written. No measurement yet shows syncfs beating sync() on Linux: with one busy writer on the same filesystem both took the same time, and a busy writer on another filesystem needs a guest with its own disk.
- **Recommendation:** On the Mac, create a link and a FIFO in a directory, fsync only the directory in a disposable macOS virtual machine, cut its power, and see whether both survive. If they do, let fsyncs_links be true on macOS. Measure syncfs against sync() with a writer on a second filesystem in a disposable guest.
- **Fix with:** none
- **Effort:** S
- **Blocked by:** owner: connect the macOS laptop
