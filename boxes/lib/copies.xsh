##! Copy a directory of files, and tell whether it changed meanwhile.

## A directory that cannot be copied.
export error CopyError = Failed

## One file or directory, described by facts of which at least one differs after any change to it.
export type Entry = {path: Path, kind: Str, mode: Int, size: Int, inode: Int, modified_ns: Int, changed_ns: Int}

const WORKERS = 8

## Everything in a directory, itself included, each directory before its contents.
export proc listing(root: Path) -> Result[List[Entry], Error] {
  let found = fs.walk(root, gitignore: false, hidden: true, stat: false)? |> par-map(jobs: WORKERS) { |entry|
    let facts = fs.stat(entry.path, follow_symlinks: false)?
    Entry(path: entry.path, kind: facts.kind, mode: facts.mode % 4096, size: facts.size, inode: facts.ino, modified_ns: facts.mtime_ns, changed_ns: facts.ctime_ns)
  }
  Ok(found |> sort-by .path |> collect())
}

pure counterpart(root: Path, dest: Path, path: Path) -> Path {
  if path == root { dest } else { dest / path.relative_to(root) }
}

proc copy_entry(entry: Entry, to: Path, full: Bool) -> Result[Unit, Error] {
  match entry.kind {
    "file" => {
      match fs.copy_file(entry.path, to, reflink: if full { "auto" } else { "always" }, overwrite: false, mode: 0o600) {
        Ok(_) => {}
        Err(failure) if full => { return Err(failure) }
        Err(failure) => { return Err(CopyError.Failed(f"{entry.path} could not be cloned: {failure.message}. If this filesystem cannot clone, pass --full-copy to copy every byte")) }
      }
      to.chmod(entry.mode)?
    }
    "symlink" => { fs.symlink(entry.path.readlink()?, to)? }
    "fifo" => {
      fs.mkfifo(to, 0o600)?
      to.chmod(entry.mode)?
    }
    # A socket is useful only to the process that listens on it.
    "socket" => { return Ok() }
    else => { return Err(CopyError.Failed(f"{entry.path} is a {entry.kind}, which cannot be copied")) }
  }
  fs.set_times(to, mtime_ns: entry.modified_ns)
}

proc on_linux() -> Result[Bool, Error] {
  Ok(system.uname()?.sysname == "Linux")
}

## Write to the disk everything pending in the filesystem that holds `path`, so as to wait for no other. Only
## Linux can name one filesystem; elsewhere it writes them all.
export proc sync_filesystem(path: Path) -> Result[Unit, Error] {
  if on_linux()? { fs.sync_path(path, mode: "filesystem") } else { fs.sync() }
}

## Whether the fsync of a directory writes a new symbolic link or FIFO in it to the disk on this host. Neither can
## be opened to fsync it: a symbolic link is followed, and may dangle. On Linux, the fsync of a directory makes
## ext4 commit its journal, XFS force its log up to the directory's last change, which one transaction made
## together with the link, and btrfs log the inodes of the directory's new entries, with the target of a link.
## Apple documents nothing of APFS for this, so macOS keeps the system-wide sync until a test on APFS shows
## otherwise.
export proc fsyncs_links() -> Result[Bool, Error] { on_linux() }

## Whether `fsync` can write a copy of these to the disk. It opens each file and directory, which needs the
## owner's permission to read, and leaves a symbolic link or FIFO to the fsync of its directory, which only
## `links` trusts. A socket is not copied.
export pure can_fsync(entries: List[Entry], links: Bool) -> Bool {
  [
    entry for entry in entries
    if match entry.kind {
      "file" | "dir" => entry.mode / 256 % 2 == 0
      "symlink" | "fifo" => !links
      "socket" => false
      else => true
    }
  ].is_empty()
}

## Write to the disk what `copy` made at `dest` of what `listing` found in `root`, given `can_fsync`.
export proc fsync(root: Path, entries: List[Entry], dest: Path) -> Result[Unit, Error] {
  let _ = [entry for entry in entries if entry.kind in ["file", "dir"]] |> par-map(jobs: WORKERS) { |entry|
    fs.fsync(counterpart(root, dest, entry.path))?
    true
  } |> count()
  Ok()
}

## Copy what `listing` found in `root` to `dest`, which must not exist. Clones each file, so that a copy
## takes no space until it is changed; `full` copies the data of a file that cannot be cloned.
## Keeps permissions and modification times, but not hard links or extended attributes.
export proc copy(root: Path, entries: List[Entry], dest: Path, full: Bool) -> Result[Unit, Error] {
  let directories = [entry for entry in entries if entry.kind == "dir"]
  for entry in directories {
    let to = counterpart(root, dest, entry.path)
    to.mkdir()?
    to.chmod(0o700)?
  }
  let _ = [entry for entry in entries if entry.kind != "dir"] |> par-map(jobs: WORKERS) { |entry|
    copy_entry(entry, counterpart(root, dest, entry.path), full)?
    true
  } |> count()
  # Last and from the bottom up, because a directory may forbid adding to it and adding changes its time.
  var i = directories.len()
  while i > 0 {
    i -= 1
    let entry = directories[i]
    let to = counterpart(root, dest, entry.path)
    to.chmod(entry.mode)?
    fs.set_times(to, mtime_ns: entry.modified_ns)?
  }
  Ok()
}
