##! Path resolution, private directories and atomic file writes.

const HEX = "0123456789abcdef"

pure hex(data: Bytes) -> Str {
  var out = ""
  for index in range(data.len()) {
    let value = data.byte_at(index) ?? 0
    out += HEX.byte_slice(value / 16, length: 1) + HEX.byte_slice(value % 16, length: 1)
  }
  out
}

## Resolve a path through symbolic links as far as it exists and append the rest lexically.
export proc resolve(given: Path) [fs, error] -> Result[Path, Error] {
  var current = if given.display().starts_with("/") { given.normalize() } else { fp"{fs.cwd()?}/{given}".normalize() }
  var tail: List[Str] = []
  while current.resolve() is Err(_) and current.parent() != current {
    tail = [current.name()] + tail
    current = current.parent()
  }
  var found = current.resolve() ?? current
  for part in tail {
    found = fp"{found}/{part}"
  }
  Ok(found.normalize())
}

## Whether a path lies strictly below a directory, both already resolved.
export pure below(child: Path, directory: Path) -> Bool {
  child != directory and child.starts_with(directory)
}

## Create a directory and its parents; a directory made here is private (mode 0700), an existing one is left as it is.
export proc private_directory(directory: Path) [fs, error] -> Result[Unit, Error] {
  if directory.is_dir() ?? false {
    return Ok()
  }
  directory.mkdir(parents: true)?
  directory.chmod(0o700)?
  Ok()
}

## Create a private lock file when absent. Refuse links and non-regular files.
export proc prepare_lock(target: Path) [fs, error] -> Result[Unit, Error] {
  match fs.stat(target) {
    Ok(info) => {
      if info.kind != "file" {
        fail f"{target}: expected a regular lock file"
      }
      Ok()
    }
    Err(is NotFound) => {
      let staged = fs.temp_sibling(target)?
      staged.write("", mode: 0o600)?
      if let Err(error) = fs.rename_noreplace(staged, target) {
        staged.remove()?
        guard let winner = fs.stat(target) else {
          return Err(error)
        }
        if winner.kind != "file" {
          return Err(error)
        }
      }
      Ok()
    }
    Err(error) => Err(error)
  }
}

## Write `data` to `directory/name` through a synced temporary file (mode 0600) and an atomic rename.
export proc write_atomic(directory: Path, name: Str, data: Str) [env, fs, process, error] -> Result[Path, Error] {
  private_directory(directory)?
  let pid = process.current_pid()?
  let token = hex(random.bytes(8)?)
  let temporary = fp"{directory}/.{name}.{pid}.{token}.tmp"
  let target = fp"{directory}/{name}"
  let published = try {
    temporary.write(data, mode: 0o600)?
    fs.fsync(temporary)?
    temporary.rename(to: target, overwrite: true)?
    fs.fsync(directory)?
  }
  if published is Err(_) {
    let _ = temporary.remove()
    published?
  }
  Ok(target)
}
