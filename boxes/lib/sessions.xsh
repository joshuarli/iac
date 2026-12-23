##! Programs that outlive the command that started them.
##!
##! Each job and each environment's interactive session has a tmux server of its own, found by its socket.
##! A job therefore gets the environment of the command that started it, and one that fails takes no other
##! with it. The server exits with its last program, so an idle environment costs nothing.

const POLL = 50ms
const CLOSE_LIMIT_MS = 10000
const CONNECT_LIMIT = 2s
# ECONNREFUSED on macOS and on Linux: the socket file outlived its server.
const REFUSED = [61, 111]

# The program of a job's session. A signal sent to the whole group must not end this shell, which still has
# to record the status. Ignoring it would make the command ignore it too, so it is caught.
const JOB_SCRIPT = r"""directory=$1
shift
unset TMUX TMUX_PANE
trap : HUP INT TERM
"$@" >"$directory/log" 2>&1 </dev/null
status=$?
echo "$status" >"$directory/status.new" && /bin/mv "$directory/status.new" "$directory/status"
"""

error SessionError = Failed

# tmux takes a word that ends in a semicolon as the end of its own command.
pure tmux_word(word: Str) -> Str {
  if word.ends_with(";") { word.byte_slice(0, length: word.byte_len() - 1) + "\\;" } else { word }
}

## Start a command in the current directory and environment. Its output goes to `log` in the directory and,
## when it ends, its exit status to `status`.
export proc start(tmux: Path, socket: Path, directory: Path, argv: List[Str]) -> Result[Unit, Error] {
  let words = [tmux_word(word) for word in ["/bin/sh", "-c", JOB_SCRIPT, "boxes-job", directory.display()] + argv]
  let out = run.capture --text $tmux -S $socket -f /dev/null new-session -d -- @words
  if !out.status.ok { return Err(SessionError.Failed(f"tmux did not start: {out.stderr.trim()}")) }
  Ok()
}

## Whether a server listens at this socket. It does so for as long as its program runs. Starts nothing.
export proc alive(socket: Path) -> Result[Bool, Error] {
  match unix.connect_stream(socket, timeout: CONNECT_LIMIT) {
    Ok(connection) => {
      unix.close_fd(connection)?
      Ok(true)
    }
    Err(is NotFound) => Ok(false)
    Err(failure) => if (failure.errno ?? 0) in REFUSED { Ok(false) } else { Err(failure) }
  }
}

# The process groups running at this socket. A job's group is the one its first shell leads.
proc groups_at(tmux: Path, socket: Path) -> Result[List[Int], Error] {
  if !alive(socket)? { return Ok([]) }
  let out = run.capture --text $tmux -S $socket list-panes -a -F "#{pane_pid}"
  Ok([line.parse_int()? for line in out.stdout.lines()])
}

# Signal a group and say whether it was there. Signal 0 only asks.
proc reached(group: Int, signal: Str) -> Bool {
  match process.kill_group(group, signal) {
    Ok(_) => true
    Err(_) => false
  }
}

## End jobs: TERM, then KILL for any process of theirs still running after the grace period.
export proc end_jobs(tmux: Path, sockets: List[Path], grace_ms: Int) -> Result[Unit, Error] {
  var left: List[Int] = []
  for socket in sockets { left += groups_at(tmux, socket)? }
  left = [group for group in left if reached(group, "TERM")]
  let deadline = time.now() + grace_ms
  # Wait for the groups, not the servers: a background process can outlive its job's command.
  while !left.is_empty() and time.now() < deadline {
    time.sleep(POLL)?
    left = [group for group in left if reached(group, "0")]
  }
  for group in left { let _ = reached(group, "KILL") }
  for socket in sockets { close(tmux, socket)? }
  Ok()
}

## Wait until the programs at these sockets have ended, but no longer than this.
export proc ended(sockets: List[Path], limit_ms: Int) -> Result[Unit, Error] {
  let deadline = time.now() + limit_ms
  for socket in sockets {
    while alive(socket)? and time.now() < deadline { time.sleep(POLL)? }
  }
  Ok()
}

## Hang up on everything at this socket, as closing a terminal does, and wait for the server to end.
export proc close(tmux: Path, socket: Path) -> Result[Unit, Error] {
  let deadline = time.now() + CLOSE_LIMIT_MS
  while alive(socket)? {
    if time.now() > deadline { return Err(SessionError.Failed(f"tmux did not end at {socket}; end that process, then repeat the command")) }
    let _ = run.capture --text $tmux -S $socket kill-server
    time.sleep(POLL)?
  }
  Ok()
}
