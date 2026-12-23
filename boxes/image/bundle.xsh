##! What of this repository goes onto the host: boxes as committed, with the pinned programs it runs there.

use disk_archive

## The archive's name. Its members belong below the root directory of a machine.
export const BUNDLE = "boxes.tar"
const HOME = "opt/boxes"
const LAUNCHER = "usr/local/bin/boxes"
const SOURCES = ["bin/boxes", "boxes/boxes.xsh", "boxes/lib", "boxes/templates", "boxes/xsht-config.ini"]
const SINGLE_PROGRAMS = ["xsh", "ssh", "tmux"]
# Tailscale's SSH server reads none of sshd's settings, so the data directory is set here.
const LAUNCH = r"""#!/bin/sh
export BOXES_DATA="${BOXES_DATA:-/var/lib/boxes}"
exec /opt/boxes/bin/boxes "$@"
"""

## Pack the boxes of the checkout that holds `root`, its boxes directory, into `directory` and return the commit. The programs in its .tools must be this machine's.
export proc pack(root: Path, directory: Path) -> Result[Str, Error] {
  let checkout = root.parent()
  let git = root / ".tools/bin/git"
  if (run.text $git -C $checkout status --porcelain -- @SOURCES) != "" { return Err(disk_archive.ImageError.Failed(f"commit the changes to {SOURCES.join(", ")} first: the image names the commit it holds")) }
  let commit = (run.text $git -C $checkout rev-parse HEAD).trim()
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
  let launcher = tree / LAUNCHER
  launcher.parent().mkdir(parents: true)?
  launcher.write(LAUNCH)?
  launcher.chmod(0o755)?
  run $tar --owner=0 --group=0 --numeric-owner --mode=go-w -C $tree -cf (directory / BUNDLE) $HOME $LAUNCHER
  Ok(commit)
}
