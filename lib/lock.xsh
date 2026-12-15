##! One lock file per scope under the state directory, held while a plan is applied.

use files

## Why a scope's lock could not be taken.
export error LockError = Held(message: Str) | Failed(message: Str, cause: Error)

## A lock held on one scope; release it, or leave the scope that took it.
export type ScopeLock = {scope: Str, path: Path, handle: FsLock}

## The lock file of a scope below a state directory.
export pure path_of(state: Path, scope: Str) -> Path {
  fp"{state}/locks/{scope}.lock"
}

## The refusal for a scope whose lock another apply or plan holds.
export pure held(scope: Str) -> LockError {
  LockError.Held(f"{scope}: another apply or plan holds this scope's lock")
}

# Make the lock file private if it is new, unless a symbolic link stands in its place.
proc created(target: Path) [fs, error] -> Result[Unit, Error] {
  files.private_directory(target.parent())?
  files.prepare_lock(target)
}

# Record the owner of a held lock in its file.
proc recorded(target: Path) [fs, process, error] -> Result[Unit, Error] {
  target.write(f"{process.current_pid()?}\n", mode: 0o600)
}

## Take the scope's lock without waiting, and record this process's id in the lock file.
export proc acquire(state: Path, scope: Str) [fs, process, error] -> Result[ScopeLock, LockError] {
  let target = path_of(state, scope)
  guard let _ = created(target) else { |failure|
    return Err(LockError.Failed(failure.message, cause: failure))
  }
  match fs.lock(target, nonblocking: true) {
    Ok(handle) => {
      guard let _ = recorded(target) else { |failure|
        let _ = fs.unlock(handle)
        return Err(LockError.Failed(failure.message, cause: failure))
      }
      Ok(ScopeLock(scope:, path: target, handle:))
    }
    Err(is WouldBlock) => Err(held(scope))
    Err(failure) => Err(LockError.Failed(failure.message, cause: failure))
  }
}

## Release a lock taken by `acquire`.
export proc release(lock: ScopeLock) [fs, error] -> Result[Unit, Error] {
  fs.unlock(lock.handle)
}
