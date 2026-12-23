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
# Once it has, and if Stats is configured, a process in a session of its own sends the receipt, so nothing that waits for the
# job or ends it waits for that too.
const JOB_SCRIPT = r"""directory=$1 boxes_command=$2 boxes_data=$3 boxes_stats=$4
shift 4
unset TMUX TMUX_PANE
trap : HUP INT TERM
"$@" >"$directory/log" 2>&1 </dev/null
status=$?
echo "$status" >"$directory/status.new" && /bin/mv "$directory/status.new" "$directory/status"
[ -n "$boxes_command" ] && [ -e "$boxes_stats" ] && cd / || exit 0
unset BOXES_HOST
export BOXES_DATA="$boxes_data"
# This shell is about to exit, and the hangup that follows could reach the process before it has left this session.
trap '' HUP
if command -v setsid >/dev/null; then set -- setsid "$boxes_command"; else set -m; set -- "$boxes_command"; fi
"$@" receipts send </dev/null >/dev/null 2>&1 &
"""

## What sends a job's receipt: the boxes command, its data directory, and the file without which there is nothing to send.
export type Reporter = {boxes: Path, data: Path, configuration: Path}

error SessionError = Failed

# tmux takes a word that ends in a semicolon as the end of its own command.
pure tmux_word(word: Str) -> Str {
  if word.ends_with(";") { word.byte_slice(0, length: word.byte_len() - 1) + "\\;" } else { word }
}

## Start a command in the current directory and environment. Its output goes to `log` in the directory and,
## when it ends, its exit status to `status`.
export proc start(tmux: Path, socket: Path, directory: Path, argv: List[Str], reporter: Reporter? = null) -> Result[Unit, Error] {
  let reporting = if reporter == null { ["", "", ""] } else { [reporter.boxes.display(), reporter.data.display(), reporter.configuration.display()] }
  let words = [tmux_word(word) for word in ["/bin/sh", "-c", JOB_SCRIPT, "boxes-job", directory.display()] + reporting + argv]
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
