# Runbook

## Change the Google Cloud resources

IaC owns the resources of boxes in `inventory/cloud/boxes.toml` since 2026-12-22. Change them with its cloud engine, from the root of this repository. [cloud-engine.md](../../docs/cloud-engine.md) describes the commands, the state and its backups. The engine acts as `iac-engine`; [Signing in](../../docs/cloud-engine.md#signing-in) says how to sign in again if that is needed.

For example, this plan changes nothing:

```sh
sh bootstrap/pinned xsh tools/cloud.xsh -- plan inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes
```

The state is in `~/.local/state/iac/cloud/boxes` on Threadripper. An encrypted copy is saved in `~/iac-state/boxes` after every change.

## Reach the VM

```sh
ssh josh@boxes
```

The VM is reached over Tailscale only; nothing is open to the internet. A new or renamed node must also be signed for Tailnet Lock: `tailscale lock` on the VM prints the command, which runs on Threadripper. The node's Tailscale key expires on 2027-06-20 unless expiry is turned off for it in the Tailscale admin console.

If Tailscale no longer reaches the VM, open SSH to the internet for as long as the repair takes. In `inventory/cloud/boxes.toml`, put back the `boxes-ssh` firewall rule and the instance's `boxes-ssh` tag as they were at commit `45cc24b`, then plan and apply. The VM still accepts the private half of `boxes/image/boxes.pub` (`~/.ssh/boxes` on Threadripper) at its public address:

```sh
ssh -i ~/.ssh/boxes josh@2600:1900:4040:16d::
```

## Update boxes on the running host

The host runs the boxes of its image, from `/opt/boxes`, and refuses a client of another version. A new version does not need a new image: its own tree goes beside the old one, and `/usr/local/bin/boxes`, the script that starts boxes, is replaced by one rename. A command that runs meanwhile, and every running job, keeps the tree it started with. A new image later brings its own `/opt/boxes`.

On Threadripper, in a clean checkout of the commit to install, run `make -C boxes setup bundle`. It prints the SHA-256 and the path of the bundle, whose name has the commit. Copy it and the script for the way back:

```sh
scp ~/alpine/bundles/boxes-COMMIT.tar boxes/image/downgrade.xsh josh@boxes:
```

On the host, with the SHA-256 that was printed:

```sh
set -eu
commit=COMMIT sha256=SHA256
printf '%s  boxes-%s.tar\n' "$sha256" "$commit" | sha256sum -c
doas mkdir "/opt/boxes-$commit"
doas tar -x -f "boxes-$commit.tar" -C "/opt/boxes-$commit" --strip-components 2 opt/boxes
"/opt/boxes-$commit/bin/boxes" --version
sed "s|^exec .*/bin/boxes |exec /opt/boxes-$commit/bin/boxes |" /usr/local/bin/boxes | doas tee /usr/local/bin/boxes.next >/dev/null
doas chmod 755 /usr/local/bin/boxes.next
doas cp -p /usr/local/bin/boxes /usr/local/bin/boxes.previous
doas mv /usr/local/bin/boxes.next /usr/local/bin/boxes
doas tar -x -f "boxes-$commit.tar" -C / etc/periodic/hourly/boxes-receipts
boxes --version && boxes ls
```

Update the clients to the same commit at the same time.

**The way back.** `doas mv /usr/local/bin/boxes.previous /usr/local/bin/boxes` is enough as long as the new version has changed nothing. Its first change upgrades the record in `state.sqlite`, which the old version then refuses. From 0.5.0 to 0.4.0, take the record back first, while no boxes command runs. Only the receipts for Stats are lost:

```sh
rm -f /var/lib/boxes/stats.json
/opt/boxes-COMMIT/boxes/.tools/bin/xsh downgrade.xsh -- /var/lib/boxes
doas mv /usr/local/bin/boxes.previous /usr/local/bin/boxes
boxes --version && boxes ls
```

Without `stats.json`, a job that the new version started does not run it again when it ends.

## Report to Stats

Boxes reports finished changes and jobs once the data directory holds a `stats.json`, closed to other users. `host` is the ID under which Stats has registered this machine, and the service must list it. The token can also be in the file itself, as `token`:

```json
{"endpoint": "https://stats.17166969.xyz", "service": "boxes", "host": "h_...", "token_file": "/home/josh/.config/boxes/stats-token"}
```

`boxes receipts ls` says if the file does not work, and what became of the receipts. Every hour the host's crond runs `/etc/periodic/hourly/boxes-receipts`, which sends what is left as `josh` and does nothing without a `stats.json`. To stop reporting, delete `stats.json`.

## First steps after a new data disk

The empty mount point `/var/lib/boxes` on the boot disk is immutable, so nothing can be written there by mistake. The data disk is found by its label, `boxes-data`.

Format the disk only if it is blank:

```sh
doas blkid /dev/disk/by-id/google-boxes-data
```

If that prints nothing, the disk is blank:

```sh
doas mkfs.xfs -L boxes-data /dev/disk/by-id/google-boxes-data
```

Then mount it, give it to `josh` and add the marker file:

```sh
doas mount /var/lib/boxes
doas chown josh:josh /var/lib/boxes
touch /var/lib/boxes/.boxes-data
```

## The Ubuntu disk's backup

The Ubuntu boot disk was deleted on 2026-12-22. Its contents were backed up on 2026-12-21, following the [image design](../../docs/boxes/rfc/BOX-1-alpine-image.md).

The disk held almost nothing of its own:

- `/home/ubuntu` was 28 KB, `/root` 20 KB and `/etc` 6.1 MB, with no modified configuration files from packages.
- There was no service data, `/srv` and `/opt` were empty, and the only crontab was the packaged `e2scrub_all`.
- Its 53 manually installed packages are the Ubuntu server set plus `tailscale`.
- The only state of note is Tailscale's node identity in `/var/lib/tailscale`. The Alpine host enrolls afresh.

The archive is `threadripper:backups/boxes-ubuntu/ubuntu-disk-2026-12-21.tar.age`, 3.6 MB, with SHA-256 `416773f5eb5637b0bae53f9eba958b7f0c4d0d2b6dbe7f8cbcc3edbf564ed942`.

- **Contents:** `/home`, `/root`, `/etc`, `/var/lib/tailscale`, `/var/spool/cron`, `/usr/local` and `/var/lib/cloud`, with numeric owners. Beside them are the lists of manual packages, package selections, snaps and enabled units, and `manifest.sha256`, which the host computed over every file.
- **Encryption:** it is encrypted to the iac state-backup key, because it holds credentials such as `/etc/shadow` and the Tailscale node key.
- **Check:** the copy fetched back from Threadripper was decrypted into an empty directory, and all 924 files matched the manifest.

To restore it, run this in an empty directory:

```sh
scp threadripper:backups/boxes-ubuntu/ubuntu-disk-2026-12-21.tar.age .
rage -d -i ~/.config/iac/state-backup.key ubuntu-disk-2026-12-21.tar.age | tar -xpf -
shasum -a 256 -c manifest.sha256
```

There is one copy.

## Costs

Apart from the external IPv4 address, which costs about $3.72 a month from credits and can be [taken away](../../docs/cloud-engine.md#an-external-ipv4-address), the resources fit Google's Always Free allowance: one `e2-micro` in an eligible US region, 30 GB of standard disk and 1 GB of outbound traffic a month. That is not a billing guarantee. The disks use all 30 GB of it. Snapshots, extra disks, stored images and further traffic can all cost money. Set a budget alert; it warns but does not cap spending. What the cloud engine itself makes has to fit [a monthly budget](../../docs/cloud-engine.md#the-budget), from which this address is subtracted first.

## Update a pinned tool

The paths below are relative to `boxes/`.

- **XSH:** change `bootstrap/xsh.lock` and `bootstrap/xsht.lock` at the root of the repository, which `iac` and boxes share. Copy the rows of `xsh.lock` to the start of `bootstrap/buildlib-tasks.lock`; a test compares them.
- **Buildlib:** copy `bootstrap/buildlib-tasks` from the Buildlib commit and take the `archive` and `module` rows of the lock from that commit's release notes.
- **Other upstream tools:** change the version, URL, size and SHA-256 in `sources.lock.json`. Take the digest from the publisher where one is published.
- **Stats producer:** copy `packages/xsh-producer/stats_producer.xsh` from a commit on Stats' `master` to `lib/`, and write that commit and the file's SHA-256 to `lib/stats_producer.lock`; a test compares them.

Then run `make -C boxes setup check`.
