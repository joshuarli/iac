##! What of this repository goes onto a machine: boxes on the control host, and the program `worker` on a leased one, as committed and with the pinned
##! programs they run there.

use disk_archive

## The archive's name. Its members belong below the root directory of a machine.
export const BUNDLE = "boxes.tar"
const HOME = "opt/boxes"
const LAUNCHER = "usr/local/bin/boxes"
## Alpine's crond already runs what is in this directory every hour, as root.
export const HOURLY = "etc/periodic/hourly/boxes-receipts"
const SOURCES = ["bin/boxes", "boxes/boxes.xsh", "boxes/lib", "boxes/templates", "boxes/xsht-config.ini"]
const WORKER = "boxes/image/worker"
const SINGLE_PROGRAMS = ["xsh", "ssh", "tmux"]
# Tailscale's SSH server reads none of sshd's settings, so the data directory is set here.
const LAUNCH = r"""#!/bin/sh
export BOXES_DATA="${BOXES_DATA:-/var/lib/boxes}"
exec /opt/boxes/bin/boxes "$@"
"""
const SEND = r"""#!/bin/sh
[ ! -e /var/lib/boxes/stats.json ] || exec su josh -c 'exec /usr/local/bin/boxes receipts send'
"""

# The committed files of a checkout and the commit that has them.
proc committed(root: Path, sources: List[Str]) -> Result[Str, Error] {
  let checkout = root.parent()
  let git = root / ".tools/bin/git"
  if (run.text $git -C $checkout status --porcelain -- @sources) != "" { return Err(disk_archive.ImageError.Failed(f"commit the changes to {sources.join(", ")} first: the image names the commit it holds")) }
  Ok((run.text $git -C $checkout rev-parse HEAD).trim())
}

## Pack the files of a leased machine, like `pack`.
export proc pack_worker(root: Path, directory: Path) -> Result[Str, Error] {
  let commit = committed(root, [WORKER])?
  let tree = directory / "bundle"
  tree.mkdir()?
  let sources = directory / "sources.tar"
  run (root / ".tools/bin/git") -C (root.parent()) -c tar.umask=0022 archive --output $sources f"{commit}:{WORKER}"
  let tar = disk_archive.gnu_tar()?
  run $tar -C $tree -xf $sources
  (root / ".tools/bin/xsh").resolve()?.copy(to: tree / "opt/worker/xsh")?
  run $tar --owner=0 --group=0 --numeric-owner --mode=go-w -C $tree -cf (directory / BUNDLE) etc opt usr
  Ok(commit)
}

## Pack the boxes of the checkout that holds `root`, its boxes directory, into `directory` and return the commit. The programs in its .tools must be this machine's.
export proc pack(root: Path, directory: Path) -> Result[Str, Error] {
  let checkout = root.parent()
  let git = root / ".tools/bin/git"
  let commit = committed(root, SOURCES)?
  let tree = directory / "bundle"
  let home = tree / HOME
  let programs = home / "boxes/.tools/bin"
  programs.mkdir(parents: true)?
  let sources = directory / "sources.tar"
  run $git -C $checkout -c tar.umask=0022 archive --output $sources $commit -- @SOURCES
  let tar = disk_archive.gnu_tar()?
  run $tar -C $home -xf $sources
  for name in SINGLE_PROGRAMS { (root / ".tools/bin" / name).resolve()?.copy(to: programs / name)? }
  # Git finds its other programs beside its own directory.
  run cp -R -P (git.resolve()?.parent().parent()) (home / "boxes/.tools/git")
  fs.symlink(p"../git/bin/git", programs / "git")?
  for script in [{path: tree / LAUNCHER, text: LAUNCH}, {path: tree / HOURLY, text: SEND}] {
    script.path.parent().mkdir(parents: true)?
    script.path.write(script.text)?
    script.path.chmod(0o755)?
  }
  run $tar --owner=0 --group=0 --numeric-owner --mode=go-w -C $tree -cf (directory / BUNDLE) $HOME $LAUNCHER $HOURLY
  Ok(commit)
}
