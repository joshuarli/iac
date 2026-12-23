##! Run boxes on another machine over SSH.
##!
##! The host's own checkout does the work and keeps every record. The personal ssh_config is not read, so what
##! happens does not depend on the machine it is run from.

## A host that could not be used. `Unreachable` means that it did nothing, `Lost` that it may have carried out the command.
export error RemoteError = Unreachable | Lost

## What boxes printed on the host, and its exit status.
export type Answer = {status: Int, stdout: Str, stderr: Str}

const OPTIONS = ["-F", "none", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3"]
const RETRY_AFTER = [1s, 4s]
# A connection that worked for this long is not part of a series of failures.
const STEADY_MS = 60000

# Without BOXES_HOST, so that a host never passes the command on.
const FIND = r"""unset BOXES_HOST
PATH=$HOME/.local/bin:/usr/local/bin:$PATH
boxes=$(command -v boxes) || boxes=$HOME/repos/iac/bin/boxes
[ -x "$boxes" ] || boxes=$HOME/repos/boxes/bin/boxes
[ -x "$boxes" ] || { echo "boxes: not installed here: clone iac to ~/repos/iac and run make -C ~/repos/iac/boxes setup" >&2; exit 125; }
"""
# ssh prints this on this machine once it is logged in and before it sends the command. Without it, the host cannot
# have done anything.
const CONNECTED = "boxes connected"
const BEGAN = "boxes began\n"
const ENDED = "\nboxes ended "

# With exec, because a login shell that stayed in between could keep the terminal's signals from the command.
pure remote_command(script: Str, words: List[Str]) -> Str {
  "exec " + (["sh", "-c", script, "boxes"] + words |> map { |word| shlex.quote(word) }).join(" ")
}

## Give this process, and the ssh that it starts, an input that stays open and silent. On the host it ends only when
## the connection does, which is how a command that waits there learns that nobody is waiting here: Tailscale's SSH
## server keeps the command's output open.
export proc hold_input() -> Result[Unit, Error] {
  tempdir dir {
    let pipe = dir / "input"
    fs.mkfifo(pipe, 0o600)?
    # Open for reading and writing, so it has a writer for as long as ssh has it.
    let fd = unix.open_fd(pipe, write: true)?
    unix.set_fd_flags(fd, [])?
    unix.dup_fd(fd, 0)?
    unix.close_fd(fd)?
  }
  Ok()
}

# The complete answer, or null when the connection ended before it arrived.
pure complete(out: Str, errors: Str) -> Answer? {
  let parts = out.split(BEGAN)
  # Without its last newline, the status itself may be cut.
  if parts.len() < 2 or !out.ends_with("\n") { return null }
  let body = parts[1..].join(BEGAN).split(ENDED)
  if body.len() < 2 { return null }
  match body[-1].trim().parse_int() {
    Ok(status) => Answer(status:, stdout: body[..-1].join(ENDED), stderr: errors)
    Err(_) => null
  }
}

## Run a command on a host and return its whole answer. Repeats it when the connection is lost, so the command
## must be one that changes nothing or carries an operation ID.
export proc call(ssh: Path, host: Str, words: List[Str]) -> Result[Answer, Error] {
  hold_input()?
  let command = remote_command("echo 'boxes began'\n(" + FIND + r"""exec "$boxes" "$@")
printf '\nboxes ended %s\n' "$?" """, words)
  let local_command = f"LocalCommand=echo {CONNECTED}"
  var failures = 0
  var reached = false
  while true {
    let began = time.now()
    let out = run.capture --text $ssh @OPTIONS -o PermitLocalCommand=yes -o $local_command -T -- $host $command
    let answer = complete(out.stdout, out.stderr)
    if answer != null { return Ok(answer) }
    reached = reached or CONNECTED in out.stdout
    if !reached { return Err(RemoteError.Unreachable(f"{host}: {out.stderr.trim()}")) }
    if time.now() - began > STEADY_MS { failures = 0 }
    if failures == RETRY_AFTER.len() { return Err(RemoteError.Lost(f"lost the connection to {host}: {out.stderr.trim()}")) }
    time.sleep(RETRY_AFTER[failures])?
    failures += 1
  }
  Err(RemoteError.Lost(host))
}

## The ssh command line that runs a command on a host with this terminal's input and output.
export pure attached(ssh: Path, host: Str, words: List[Str], terminal: Bool) -> List[Str] {
  [ssh.display()] + OPTIONS + [if terminal { "-t" } else { "-T" }, "--", host, remote_command(FIND + r"""exec "$boxes" "$@" """, words)]
}

## The ssh command line that makes a port at an address that the host can reach available on this machine, for this machine only.
export pure tunnel(ssh: Path, host: Str, local_port: Int, address: Str, remote_port: Int) -> List[Str] {
  [ssh.display()] + OPTIONS + ["-o", "ExitOnForwardFailure=yes", "-N", "-L", f"127.0.0.1:{local_port}:{address}:{remote_port}", "--", host]
}
