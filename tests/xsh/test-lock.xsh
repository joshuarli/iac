use lock

pure message_of(result: Result[lock.ScopeLock, lock.LockError]) -> Str {
  match result {
    Ok(_) => ""
    Err(lock.LockError.Held {message, ..}) => "held: " + message
    Err(failure) => "failed: " + failure.message
  }
}

test exclusive_scope { |ctx|
  let state = test.temp_dir(ctx)?
  let first = match lock.acquire(state, "core") {
    Ok(found) => found
    Err(failure) => {
      assert false, failure.message
      return
    }
  }
  let owner = first.path.read_text()?
  let second = message_of(lock.acquire(state, "core"))
  assert second == "held: core: another apply or plan holds this scope's lock", second
  assert first.path.read_text()? == owner
  lock.release(first)?
  let again = lock.acquire(state, "core")?
  lock.release(again)?
  let file = fp"{state}/locks/core.lock"
  assert file.metadata()?.mode % 512 == 0o600, "lock file is private"
  assert fp"{state}/locks".metadata()?.mode % 512 == 0o700, "lock directory is private"
}

test owner_is_recorded { |ctx|
  let state = test.temp_dir(ctx)?
  let held = lock.acquire(state, "core")?
  let text = fp"{state}/locks/core.lock".read_text()?
  assert text.ends_with("\n") and text.trim().parse_int() is Ok(_), f"lock file holds a process id: {text}"
  lock.release(held)?
}

test symlink_refused { |ctx|
  let state = test.temp_dir(ctx)?
  fp"{state}/locks".mkdir(parents: true)?
  fp"{state}/locks/core.lock".symlink(to: fp"{state}/target")?
  let refused = message_of(lock.acquire(state, "core"))
  assert refused.starts_with("failed: "), refused
  assert !(fp"{state}/target".exists() ?? false), "the link target was not created"
}

test invalid_lock_is_not_contention { |ctx|
  let state = test.temp_dir(ctx)?
  lock.path_of(state, "core").mkdir(parents: true)?
  let refused = message_of(lock.acquire(state, "core"))
  assert refused.starts_with("failed: "), refused
}

test different_scopes { |ctx|
  let state = test.temp_dir(ctx)?
  let core = lock.acquire(state, "core")?
  let other = lock.acquire(state, "other")?
  lock.release(other)?
  lock.release(core)?
}
