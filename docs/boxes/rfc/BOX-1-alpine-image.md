# BOX-1: Build the control host's Alpine image

Status: accepted

## Summary

Build our own Alpine Linux disk image on Threadripper, test that it boots, and import it into Google Cloud as the control host's boot image. Google's Ubuntu image goes away. Workspaces move to a separate disk so that a new image never touches them.

## Motivation

The owner wants full control of the host's operating system: Alpine on musl, set up the way `usr` sets up every other Alpine server. IaC also manages only OpenRC hosts today, so Alpine removes the need for a systemd adapter.

The image must be built away from the host. The `usr` provisioner downloads from GitHub, and the host, which had only IPv6 until 2026-12-23, could not reach GitHub.

## Design

### Who builds what

`usr` and the fleet's shared VM tooling own everything reusable. Boxes owns only the Google Cloud adaptation.

| Step | Owner |
| --- | --- |
| Start, watch and stop the build's virtual machine | Buildlib's `vm.xsh` module, in progress in the [fleet virtualization campaign](https://github.com/laputa-systems/stuff/blob/main/docs/vm-foundation.md) |
| Install Alpine and provision a server disk | A `usr` command, extracted from its [Alpine VM test](https://github.com/joshuarli/usr/blob/main/host/alpine/tests/vm.sh) |
| Choose the host's packages and services | A minimal `control-plane` profile in `usr` |
| Adapt, seal, export, test and roll | `boxes/image/` in this repository |

The `control-plane` profile contains OpenSSH, tmux, Tailscale, Git, the fleet's certificates and tuning, and nothing to compile with or run containers. The 1 GiB host does not build.

### Steps

1. **Install and provision** under KVM on Threadripper, which has IPv4: the checksummed Alpine ISO, an XFS root with reflink, `linux-stable`, then the `control-plane` profile at a recorded `usr` commit.
2. **Adapt to Google Cloud.** Console on `ttyS0`. Storage and network drivers for virtio-scsi and virtio-net in the initramfs. IPv4 from DHCP and IPv6 from DHCPv6. The root filesystem grows on first boot.
3. **Seal.** Remove everything that must be unique or secret: SSH host keys, the GitHub key the provisioner creates, the machine ID, Tailscale state, passwords, logs and package caches. First boot regenerates the host keys. A check mounts the finished image read-only and fails if any of these remain.
4. **Export** `disk.raw` in a gzipped GNU tar, with a manifest recording the `usr` commit, ISO digest, package lock digest and image digest.
5. **Test** the exported file, as described under [Qualification](#qualification).
6. **Roll** by uploading the archive, creating an image and replacing the instance from one reviewed plan. Google can also stop an instance, detach its boot disk, attach another and start it. If a trial on a throwaway instance shows that this works, roll that way: the instance keeps its identity and addresses, and the old disk stays whole, so going back is attaching it again.

### Pinned packages

Alpine edge changes daily, so two builds from the same commit could differ. The image therefore installs from a lock:

- `image/packages.lock` lists every installed package, including dependencies, with its version and SHA-256.
- The packages themselves are kept on Threadripper, because edge deletes old versions. Builds install only from that copy.
- Updating is a separate command that resolves the current edge, writes a new lock and shows the difference.

The same lock gives the same packages. It does not promise a byte-identical disk image.

### Access

The image authorizes the public key in `image/boxes.pub`. After first boot, connect over public IPv6, run `doas tailscale up --ssh`, then close public SSH. No Tailscale key is stored in the image, in instance metadata or in the cloud engine's state.

### Disks

Split the 30 GB free allowance into a 10 GB boot disk, replaced with each image, and a 20 GB data disk that is kept.

- **The data disk cannot be deleted by a plan.** It is its own protected disk in IaC, and it is attached, not created, by the instance.
- **A missing data disk stops Boxes.** The data directory must contain Boxes' marker file, as the [lifecycle design](BOX-5-lifecycle.md#where-state-lives) requires. The empty mount point on the boot disk is also made immutable, so nothing can write there by mistake.

### Secure Boot

Secure Boot is on today, and Alpine's boot loader is not signed by a key Google's firmware trusts by default. It may be turned off to qualify the image. The virtual TPM and integrity monitoring stay on. BOX-10 tracks turning Secure Boot back on with our own key.

### Image storage

Threadripper keeps every verified archive with its manifest. The uploaded archive and the Google Cloud image are deleted once the new instance passes its checks, because stored images are billed. Rolling back means uploading the previous archive again, or attaching the old boot disk if the roll kept it.

## Before the Ubuntu disk is deleted

1. List what is on it: home directories, `/etc` changes, service data, cron jobs and installed packages.
2. Copy the parts worth keeping to Threadripper, and record SHA-256 digests on both sides.
3. Restore that copy into an empty directory and compare the digests.
4. Show the owner the list and the result. Only the owner approves deleting the disk.

## Qualification

Boot the exported file in QEMU with virtio-scsi, 1 GiB of memory and internet access over IPv6 only. Require:

- SSH, the `usr` verification for the profile, tmux and a clean second boot;
- a refusal from `boxes` when the data disk is absent;
- a real request, not only a DNS lookup, to each service below.

| Service | IPv6 address published on 2026-12-19 |
| --- | --- |
| Tailscale: control, packages | Yes |
| Alpine packages, the fleet mirror and registry | Yes |
| Anthropic, OpenAI, OpenRouter, OpenCode and Gemini APIs | Yes |
| npm, PyPI, crates.io, Go proxy, Docker Hub | Yes |
| GitHub, its API and downloads, `ghcr.io` | **No** |

Published addresses do not prove that the service works over IPv6. An agent that needs GitHub needs IPv4, which the host has [since 2026-12-23](../architecture.md#the-hosts-internet-access).

## Alternatives considered

- **Install Alpine over the running Ubuntu.** No upload, but not repeatable, not testable before it runs, and a mistake leaves the host unreachable.
- **Provision a stock Alpine cloud image at first boot.** Fails because the host cannot reach GitHub, unless it pays for an IPv4 address.
- **Keep Ubuntu and add systemd support to IaC.** Leaves one host unlike all the others, permanently.

## Decision

Accepted by the owner on 2026-12-19: our own Alpine image; reusable building in `usr` or shared VM tooling; a minimal `control-plane` profile; Secure Boot off only for qualification; verified images on Threadripper and temporary ones in Google Cloud; pinned packages; a verified backup before replacement; a protected data disk; and IPv6-only qualification.
