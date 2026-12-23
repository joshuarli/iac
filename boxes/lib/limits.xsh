##! Limits on how long a command runs and how much it writes, and running a command under them on this machine.
##!
##! The command leads a session of its own. When it exits, or a limit ends it, everything in its process group or its
##! session ends too, and so does every process below this one. A process that starts a session of its own and whose
##! parent has already exited is none of these, so it goes on running: nothing on this machine records where it came from.

## How many seconds a command may run, and how many bytes it may write to its output and to its errors each. null is no limit.
export type Limits = {seconds: Int?, bytes: Int?}

## How a command that its time limit ended exits, as with timeout(1).
export const TIMED_OUT = 124
## How a command that wrote more than its limit exits.
export const TOO_MUCH = 123

## How a command that ran under limits ended: by itself, with its status, or by one of its limits.
export enum Ending { Exited(Int), TimedOut, Overflowed }

const CHUNK = 65536
# How often to look whether the command has exited while something holds its output open.
const LOOK = 100ms
# How long the rest of the output may take to arrive once nothing writes it any more.
const SETTLE = 100ms
# How often to look for what is left, since each look can find processes that the one before started.
const ROUNDS = 100
# How far up to follow parents. A chain of processes is never this long.
const DEPTH = 64

# One of the command's streams: where it is read, where it goes, and how much of it has gone there.
type Pipe = {fd: Int, to: Int, seen: Int}
# A pipe after a read: null once it ended, and whether it went over the limit.
type Read = {pipe: Pipe?, over: Bool}
# What the pipes had ready within a wait: those still open, whether any was ready, and whether one went over the limit.
type Passed = {open: List[Pipe], moved: Bool, over: Bool}
# The pipes still open when the command ended, and how it ended.
type Watched = {pipes: List[Pipe], ending: Ending}

## Whether there is any limit.
export pure any(limits: Limits) -> Bool {
  limits.seconds != null or limits.bytes != null
}

## The exit status that reports an ending.
export pure status(ending: Ending) -> Int {
  match ending {
    Exited(code) => code
    TimedOut => TIMED_OUT
    Overflowed => TOO_MUCH
  }
}

## What boxes says about an ending, or an empty text when the command ended by itself.
export pure reason(limits: Limits, ending: Ending) -> Str {
  match ending {
    Exited(_) => ""
    TimedOut => f"boxes: ended by --timeout {limits.seconds ?? 0}"
    Overflowed => f"boxes: ended by --max-output {limits.bytes ?? 0}"
  }
}

proc write_all(fd: Int, data: Bytes) -> Result[Unit, Error] {
  var rest = data
  while rest.len() > 0 {
    let written = unix.write_fd(fd, rest)?
    rest = rest.slice(written, rest.len() - written)
  }
  Ok()
}

# Pass on what a pipe has ready, or note its end. It never reads more than one byte beyond the limit.
proc pass(pipe: Pipe, bytes: Int) -> Result[Read, Error] {
  let room = if bytes > 0 { bytes + 1 - pipe.seen } else { CHUNK }
  let piece = unix.read_fd(pipe.fd, if room < CHUNK { room } else { CHUNK })?
  if piece.len() == 0 { return Ok(Read(pipe: null, over: false)) }
  if bytes > 0 and pipe.seen + piece.len() > bytes {
    write_all(pipe.to, piece.slice(0, bytes - pipe.seen))?
    return Ok(Read(pipe: null, over: true))
  }
  write_all(pipe.to, piece)?
  Ok(Read(pipe: Pipe(fd: pipe.fd, to: pipe.to, seen: pipe.seen + piece.len()), over: false))
}

proc pass_ready(pipes: List[Pipe], bytes: Int, patience: Duration) -> Result[Passed, Error] {
  let ready = [entry.fd for entry in unix.poll_fds([{fd: pipe.fd, events: ["readable"]} for pipe in pipes], timeout: patience)?]
  var open: List[Pipe] = []
  for pipe in pipes {
    if pipe.fd not in ready {
      open += [pipe]
      continue
    }
    let passed = pass(pipe, bytes)?
    if passed.over { return Ok(Passed(open: [], moved: true, over: true)) }
    if let kept = passed.pipe { open += [kept] }
  }
  Ok(Passed(open:, moved: !ready.is_empty(), over: false))
}

# Pass on output until the command exits or a limit ends it.
proc watch(child: ProcessHandle, pipes: List[Pipe], limits: Limits) -> Result[Watched, Error] {
  let seconds = limits.seconds ?? 0
  let bytes = limits.bytes ?? 0
  let deadline = time.monotonic()? + seconds * 1000000000
  var open = pipes
  while true {
    if seconds > 0 and time.monotonic()? >= deadline { return Ok(Watched(pipes: open, ending: TimedOut)) }
    if !open.is_empty() {
      let passed = pass_ready(open, bytes, LOOK)?
      if passed.over { return Ok(Watched(pipes: [], ending: Overflowed)) }
      open = passed.open
    }
    let exited = process.wait_timeout([child], if open.is_empty() { LOOK } else { 0ms })?
    if let found = exited { return Ok(Watched(pipes: open, ending: Exited(found.status.shell_code()?))) }
  }
  Ok(Watched(pipes: open, ending: TimedOut))
}

# The processes that belong to a command: those in its group or its session, and those below this process.
proc left_by(leader: Int) -> Result[List[Int], Error] {
  let me = process.current_pid()?
  let user = unix.id()?.uid
  # A process that has exited but was not collected yet cannot be ended again.
  let seen = process.list()? |> where { |found| found.uid == user and found.pid != me and !found.status.starts_with("Z") } |> collect()
  var parents: Map[Int] = {}
  for found in seen { parents[f"{found.pid}"] = found.parent_pid }
  var left: List[Int] = []
  for found in seen {
    var above = found.parent_pid
    var depth = 0
    while above > 1 and above != me and depth < DEPTH {
      above = parents.get(f"{above}") ?? 0
      depth += 1
    }
    let group = found.pgrp ?? process.group_id(found.pid) ?? 0
    let session = found.session ?? process.session_id(found.pid) ?? 0
    if above == me or group == leader or session == leader { left += [found.pid] }
  }
  Ok(left)
}

# End everything that belongs to a command.
proc end_all(leader: Int) -> Result[Unit, Error] {
  for _round in range(ROUNDS) {
    let left = left_by(leader)?
    if left.is_empty() { return Ok() }
    for pid in left { let _ = process.kill(pid, "KILL") }
  }
  Ok()
}

proc supervise(place: Path, limits: Limits, argv: List[Str]) -> Result[Int, Error] {
  for name in ["out", "errors"] { fs.mkfifo(place / name, 0o600)? }
  # Opened first, so that the command does not wait for a reader.
  let out = unix.open_fd(place / "out", nonblock: true)?
  defer unix.close_fd(out)
  let errors = unix.open_fd(place / "errors", nonblock: true)?
  defer unix.close_fd(errors)
  let plan = process.command_argv(argv[0], argv, stdout: place / "out", stderr: place / "errors", new_session: true)
  let child = match spawn plan {
    Ok(handle) => handle
    Err(failure) => {
      eprint f"boxes: exec: {argv[0]}: {failure.message}"
      return Ok(if failure is NotFound { 127 } else { 126 })
    }
  }
  let leader = child.pid
  errdefer { let _ = end_all(leader) }
  let watched = watch(child, [Pipe(fd: out, to: 1, seen: 0), Pipe(fd: errors, to: 2, seen: 0)], limits)
  end_all(leader)?
  let found = watched?
  var ending = found.ending
  var open = found.pipes
  # What it wrote before it ended is still to be passed on. A process that escaped can hold the output open, so a pause ends it.
  while !open.is_empty() {
    let passed = pass_ready(open, limits.bytes ?? 0, SETTLE)?
    if passed.over { ending = Overflowed }
    open = if passed.moved { passed.open } else { [] }
  }
  let said = reason(limits, ending)
  if said != "" { eprint (said) }
  Ok(status(ending))
}

## Run a command in the current directory and environment under limits. Returns its exit status, or the status of the
## limit that ended it.
export proc run_limited(limits: Limits, argv: List[Str]) -> Result[Int, Error] {
  tempdir place { supervise(place, limits, argv)? }
}
