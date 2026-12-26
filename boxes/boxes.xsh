##! boxes: personal remote development environments.

use containers
use doctor
use engine
use limits
use options
use receipts
use release
use remote
use templates

const SCHEMA = 1
# The status env, nohup and container runtimes use for their own failure, as opposed to the command's.
const EXEC_FAILED = 125
# What the host's own admission returns when a full budget refuses work that may fit later.
const NO_ROOM = 75

# What ssh itself returns when it fails.
const SSH_FAILED = 255

const POLL = 200ms
const CHUNK = 65536
# The reader, such as head, has seen enough. 141 is what a shell reports for a program that SIGPIPE ended.
const EPIPE = 32
const READER_GONE = 141

# Line ends, and the sequences that make a terminal do something.
const UNPRINTABLE = rx"[\x00-\x1f\x7f]+"

type Listing = {schema: Int, environments: List[engine.Environment]}
type SnapshotListing = {schema: Int, snapshots: List[engine.Snapshot]}
type Reachable = {state: engine.EnvironmentState, address: Str}
type JobListing = {schema: Int, jobs: List[engine.Job]}
type ReceiptListing = {schema: Int, configured: Bool, problem: Str, receipts: List[receipts.Count]}

let invocation = options.parse_invocation(args, env.get_or("BOXES_HOST", "")?)
# What the host is given. It is recorded under an ID that also depends on the command.
let operation = if invocation.operation == "" { engine.new_id()? } else { invocation.operation }
let transport = options.transport(invocation.request)

proc tools_root() [fs, process, error] -> Result[Path, Error] {
  Ok(process.script_path()?.resolve()?.parent())
}

proc data_directory() [env, error] -> Result[engine.DataDirectory, Error] {
  let configured = env.get_or("BOXES_DATA", "")?
  if configured != "" {
    if !configured.starts_with("/") { return Err(engine.LifecycleError.Refused("BOXES_DATA must be an absolute path")) }
    return Ok(engine.DataDirectory(path: Path(configured), explicit: true))
  }
  let home = env.get_or("HOME", "")?
  let data_home = env.get_or("XDG_DATA_HOME", if home == "" { "" } else { f"{home}/.local/share" })?
  if !data_home.starts_with("/") { return Err(engine.LifecycleError.Refused("set HOME or BOXES_DATA to an absolute path")) }
  Ok(engine.DataDirectory(path: Path(data_home) / "boxes", explicit: false))
}

proc programs() -> Result[engine.Programs, Error] {
  Ok(engine.programs_in(tools_root()? / ".tools/bin"))
}

proc recorded_id() -> Result[Str, Error] {
  engine.operation_id(operation, invocation.words)
}

proc proceed(step: Str) -> Result[Unit, Error] {
  Ok()
}

proc pinned_ssh() -> Result[Path, Error] {
  Ok(tools_root()? / ".tools/bin/ssh")
}

proc run_doctor(as_json: Bool) -> Result[Int, Error] {
  let report = doctor.examine(pinned_ssh()?, invocation.host, f"boxes {release.VERSION}")
  if as_json {
    print (json.encode(report)?)
  } else {
    print (doctor.render(report))
  }
  Ok(if report.ok { 0 } else { 1 })
}

proc run_new(selected: options.NewOptions) -> Result[Int, Error] {
  if selected.snapshot != "" {
    engine.restore(data_directory()?, selected.name, selected.snapshot, selected.full_copy, programs()?, recorded_id()?, proceed)?
    return Ok(0)
  }
  let chosen = templates.load(tools_root()? / "templates", selected.template)?
  engine.create(data_directory()?, selected.name, chosen, programs()?, recorded_id()?, proceed)?
  Ok(0)
}

proc run_list(as_json: Bool) -> Result[Int, Error] {
  let found = engine.environments(data_directory()?)?
  if as_json {
    print (json.encode(Listing(schema: SCHEMA, environments: found))?)
    return Ok(0)
  }
  for item in found {
    let unfinished = if item.operation == "" { "" } else { f"  ({item.operation})" }
    print f"{item.name}  {item.state}  {item.isolation}{unfinished}"
  }
  Ok(0)
}

proc run_inspect(selected: options.InspectOptions) -> Result[Int, Error] {
  let found = engine.environment(data_directory()?, selected.name)?
  let address = engine.address(programs()?, found)
  if selected.json {
    print (json.encode({...found, address: address, schema: SCHEMA})?)
    return Ok(0)
  }
  print f"name       {found.name}"
  print f"id         {found.id}"
  print f"isolation  {found.isolation}"
  print f"state      {found.state}"
  print f"template   {found.template}"
  print f"created    {found.created}"
  print f"workspace  {found.workspace}"
  if address != "" { print f"address    {address}" }
  if found.operation != "" { print f"unfinished {found.operation}" }
  Ok(0)
}

# Replaces this process, so it returns only when the command could not be started.
proc start(argv: List[Str]) -> Int {
  match unix.exec(process.command_argv(argv[0], argv)) {
    Ok(_) => 0
    Err(failure) => {
      eprint f"boxes: exec: {argv[0]}: {failure.message}"
      if failure is NotFound { 127 } else { 126 }
    }
  }
}

proc run_exec(selected: options.ExecOptions) -> Result[Int, Error] {
  let using = programs()?
  let data = data_directory()?
  let found = engine.running_environment(data, using, selected.name)?
  let limited = limits.any(selected.bounds)
  if found.isolation == templates.Container {
    if limited { return Ok(start(engine.limited_command(data, using, found, selected.bounds, selected.argv)?)) }
    let terminal = unix.isatty(0) and unix.isatty(1) and unix.isatty(2)
    return Ok(start(containers.command(using.ctrs, found.id, found.name, terminal, selected.argv)))
  }
  cd (Path(found.workspace)) {
    env ({BOXES_ENVIRONMENT: selected.name}) { if limited { limits.run_limited(selected.bounds, selected.argv)? } else { start(selected.argv) } }?
  }
}

proc run_detach(selected: options.ExecOptions) -> Result[Int, Error] {
  let number = engine.start_job(data_directory()?, programs()?, selected.name, selected.argv, recorded_id()?)?
  print f"{number}"
  Ok(0)
}

proc run_jobs_list(selected: options.InspectOptions) -> Result[Int, Error] {
  let found = engine.jobs(data_directory()?, programs()?, selected.name)?
  if selected.json {
    print (json.encode(JobListing(schema: SCHEMA, jobs: found))?)
    return Ok(0)
  }
  for item in found {
    let ended = if item.status == null { "" } else { f" {item.status}" }
    print f"{item.job}  {item.state}{ended}  {UNPRINTABLE.replace(item.command.join(" "), with: " ")}"
  }
  Ok(0)
}

# Wait before looking again. Returns false if nobody is there any more, since a lost connection sends no signal. Then
# nobody reads the output, or the input has ended that another machine's boxes holds open; see remote.hold_input.
proc pause() -> Result[Bool, Error] {
  let input = if invocation.client == "" { [] } else { [{fd: 0, events: ["readable"]}] }
  Ok(unix.poll_fds([{fd: 1, events: []}] + input, timeout: POLL)?.is_empty())
}

proc copy_new(fd: Int) -> Result[Unit, Error] {
  while true {
    let piece = unix.read_fd(fd, CHUNK)?
    if piece.len() == 0 { break }
    io.write_stdout_bytes(piece)?
  }
  io.flush_stdout()
}

proc run_logs(selected: options.LogsOptions) -> Result[Int, Error] {
  let data = data_directory()?
  let using = programs()?
  var found = engine.job(data, using, selected.name, selected.job)?
  let log_file = engine.job_log(data, selected.name, selected.job)?
  while selected.follow and found.state == engine.Running and !log_file.exists()? {
    if !pause()? { return Ok(READER_GONE) }
    found = engine.job(data, using, selected.name, selected.job)?
  }
  if !log_file.exists()? { return Ok(0) }
  let fd = unix.open_fd(log_file)?
  defer unix.close_fd(fd)
  copy_new(fd)?
  while selected.follow and found.state == engine.Running {
    if !pause()? { return Ok(READER_GONE) }
    # Ask before copying, so that what the job wrote last is not missed.
    found = engine.job(data, using, selected.name, selected.job)?
    copy_new(fd)?
  }
  Ok(0)
}

proc run_wait(selected: options.JobOptions) -> Result[Int, Error] {
  let data = data_directory()?
  let using = programs()?
  var found = engine.job(data, using, selected.name, selected.job)?
  while found.state == engine.Running {
    if !pause()? { return Ok(READER_GONE) }
    found = engine.job(data, using, selected.name, selected.job)?
  }
  let status = found.status
  if status == null {
    eprint f"boxes: job {selected.job} of {selected.name} was {found.state}; its status is not known"
    return Ok(EXEC_FAILED)
  }
  Ok(status)
}

proc run_kill(selected: options.JobOptions) -> Result[Int, Error] {
  engine.kill_job(data_directory()?, programs()?, selected.name, selected.job)?
  Ok(0)
}

proc run_connect(name: Str) -> Result[Int, Error] {
  let data = data_directory()?
  let using = programs()?
  let found = engine.running_environment(data, using, name)?
  (data.path / "tmux").mkdir(parents: true)?
  # tmux itself runs outside the container, so every window that it opens must be told to go in.
  let inside = if found.isolation == templates.Container {
    let shell = (containers.shell(using.ctrs, found.id, name) |> map { |word| shlex.quote(word) }).join(" ")
    ["start-server", ";", "set-option", "-g", "default-shell", "/bin/sh", ";", "set-option", "-g", "default-command", shell, ";"]
  } else { [] }
  # tmux refuses to start a session inside another one that it can see.
  let argv = ["env", "-u", "TMUX", "-u", "TMUX_PANE", using.tmux.display(), "-S", engine.session_socket(data, found.id).display()]
    + inside + ["new-session", "-A", "-s", name]
  cd (Path(found.workspace)) {
    env ({BOXES_ENVIRONMENT: name}) { start(argv) }?
  }
}

proc run_stop(name: Str) -> Result[Int, Error] {
  engine.stop(data_directory()?, name, programs()?, recorded_id()?, proceed)?
  Ok(0)
}

proc run_start(name: Str) -> Result[Int, Error] {
  engine.start(data_directory()?, name, programs()?)?
  Ok(0)
}

proc run_remove(selected: options.RemoveOptions) -> Result[Int, Error] {
  engine.remove(data_directory()?, selected.name, selected.discard, programs()?, recorded_id()?, proceed)?
  Ok(0)
}

proc run_fork(selected: options.ForkOptions) -> Result[Int, Error] {
  let wanted = if selected.count == 0 { engine.Named(selected.new_name) } else { engine.Numbered(selected.count) }
  for name in engine.fork(data_directory()?, selected.name, wanted, selected.full_copy, programs()?, recorded_id()?, proceed)? { print (name) }
  Ok(0)
}

proc run_snapshot_save(selected: options.SaveOptions) -> Result[Int, Error] {
  engine.save(data_directory()?, selected.name, selected.snapshot, selected.full_copy, programs()?, recorded_id()?, proceed)?
  Ok(0)
}

proc run_snapshot_list(as_json: Bool) -> Result[Int, Error] {
  let found = engine.snapshots(data_directory()?)?
  if as_json {
    print (json.encode(SnapshotListing(schema: SCHEMA, snapshots: found))?)
    return Ok(0)
  }
  for item in found {
    let unfinished = if item.operation == "" { "" } else { f"  ({item.operation})" }
    print f"{item.name}  {item.environment}  {item.created}{unfinished}"
  }
  Ok(0)
}

proc run_snapshot_remove(name: Str) -> Result[Int, Error] {
  engine.forget(data_directory()?, name, programs()?, recorded_id()?, proceed)?
  Ok(0)
}

proc run_receipts_list(as_json: Bool) -> Result[Int, Error] {
  let data = data_directory()?
  let found = engine.receipt_counts(data)?
  var configured = false
  var problem = ""
  match receipts.load(data.path) {
    Ok(config) => { configured = config != null }
    Err(failure) => { problem = failure.message }
  }
  if as_json {
    print (json.encode(ReceiptListing(schema: SCHEMA, configured:, problem:, receipts: found))?)
    return Ok(0)
  }
  if problem != "" { eprint f"boxes: stats.json does not work: {problem}" }
  for item in found { print f"{item.state}  {item.receipts}{if item.answer == "" { "" } else { f"  {item.answer}" }}" }
  Ok(0)
}

proc run_receipts_send() -> Result[Int, Error] {
  let left = engine.send_receipts(data_directory()?)?
  if left == "" { return Ok(0) }
  eprint f"boxes: some receipts were not sent: {left}"
  Ok(1)
}

proc run_forward(selected: options.ForwardOptions) -> Result[Int, Error] {
  let answer = remote.call(pinned_ssh()?, invocation.host, ["--client", release.VERSION, "inspect", selected.name, "--json"])?
  if answer.status != 0 { return Ok(relay(answer)) }
  let found = json.decode(answer.stdout)?.require(Reachable)?
  if found.state != engine.Active {
    return Err(engine.LifecycleError.Refused(f"{selected.name} is stopped; run: boxes --host {invocation.host} start {selected.name}"))
  }
  if found.address == "" {
    return Err(engine.LifecycleError.Refused(f"{selected.name} has no running container: start a server in it first, or see why {invocation.host}'s ctrs does not answer"))
  }
  eprint f"boxes: 127.0.0.1:{selected.local_port} reaches port {selected.remote_port} of {invocation.host}; Ctrl-C ends it"
  Ok(start(remote.tunnel(pinned_ssh()?, invocation.host, selected.local_port, found.address, selected.remote_port)))
}

# lib/ of the repository is no part of boxes, so this is another program.
proc run_lease() -> Result[Int, Error] {
  let root = tools_root()?.parent()
  let tool = root / "tools/compute.xsh"
  if !tool.exists() { return Err(engine.LifecycleError.Refused("this host has only boxes; machines are leased from a checkout of the whole repository, so choose its host with --host")) }
  Ok(start([(tools_root()? / ".tools/bin/xsh").display(), tool.display(), "--", @invocation.words]))
}

proc relay(answer: remote.Answer) -> Int {
  io.write_stdout(answer.stdout)
  io.write_stderr(answer.stderr)
  answer.status
}

pure repeated_by_hand() -> Str {
  (["boxes", "--host", invocation.host, "--operation", operation] + invocation.words |> map { |word| shlex.quote(word) }).join(" ")
}

# Run the command on the host that the invocation names.
proc run_there() -> Result[Int, Error] {
  if transport == options.Attached {
    if invocation.request is options.JobsLogs(_) {
      remote.hold_input()?
      return Ok(start(remote.attached(pinned_ssh()?, invocation.host, ["--client", release.VERSION] + invocation.words, false)))
    }
    return Ok(start(remote.attached(pinned_ssh()?, invocation.host, ["--client", release.VERSION] + invocation.words, unix.isatty(0) and unix.isatty(1))))
  }
  let words = ["--client", release.VERSION] + (if transport == options.Recorded { ["--operation", operation] } else { [] }) + invocation.words
  match remote.call(pinned_ssh()?, invocation.host, words) {
    Ok(answer) => Ok(relay(answer))
    Err(failure) => {
      eprint f"boxes: {failure.message}"
      if failure is remote.RemoteError.Lost and transport == options.Recorded {
        eprint f"boxes: the host may still have finished. To learn the result, or to try again without acting twice, run:"
        eprint f"  {repeated_by_hand()}"
      }
      Ok(SSH_FAILED)
    }
  }
}

proc finish(outcome: Result[Int, Error], failure_status: Int) -> Result[Int, Error] {
  match outcome {
    Ok(status) => Ok(status)
    Err(failure) => {
      eprint f"boxes: {failure.message}"
      Ok(if failure is containers.ContainerError.NoRoom { NO_ROOM } else { failure_status })
    }
  }
}

on SIGINT [io] {
  eprint "boxes: interrupted"
  if invocation.host != "" and transport == options.Recorded {
    eprint "boxes: the host may still finish. To learn the result, or to try again without acting twice, run:"
    eprint f"  {repeated_by_hand()}"
  }
  exit 130
}

on SIGTERM [io] {
  eprint "boxes: terminated"
  exit 143
}

if invocation.client not in ["", release.VERSION] {
  eprint f"boxes: this machine has boxes {release.VERSION}, and the command came from {invocation.client}. In the older checkout, run: git pull && make -C boxes setup"
  exit EXEC_FAILED
}

if invocation.request is options.Connect(_) and !unix.isatty(0) {
  eprint "boxes: connect needs a terminal"
  exit 1
}

if invocation.host != "" and transport != options.Stays { exit finish(run_there(), SSH_FAILED)? }

match invocation.request {
  options.Help => print (options.reference())
  options.CommandHelp(name) => print (options.command_help(name))
  options.Version => {
    print f"boxes {release.VERSION}"
    if unix.isatty(1) { print (options.FOOTER) }
  }
  options.Misuse(message) => {
    eprint f"boxes: {message}"
    eprint "Run 'boxes -h' for usage."
    exit 2
  }
  options.New(selected) => { exit finish(run_new(selected), 1)? }
  options.List(as_json) => { exit finish(run_list(as_json), 1)? }
  options.Inspect(selected) => { exit finish(run_inspect(selected), 1)? }
  options.Exec(selected) => {
    match run_exec(selected) {
      Err(failure) if failure.errno == EPIPE => { exit READER_GONE }
      outcome => { exit finish(outcome, EXEC_FAILED)? }
    }
  }
  options.Detach(selected) => { exit finish(run_detach(selected), EXEC_FAILED)? }
  options.JobsList(selected) => { exit finish(run_jobs_list(selected), 1)? }
  options.JobsLogs(selected) => {
    match run_logs(selected) {
      Err(failure) if failure.errno == EPIPE => { exit READER_GONE }
      outcome => { exit finish(outcome, 1)? }
    }
  }
  options.JobsWait(selected) => { exit finish(run_wait(selected), EXEC_FAILED)? }
  options.JobsKill(selected) => { exit finish(run_kill(selected), 1)? }
  options.Connect(name) => { exit finish(run_connect(name), 1)? }
  options.Stop(name) => { exit finish(run_stop(name), 1)? }
  options.Start(name) => { exit finish(run_start(name), 1)? }
  options.Remove(selected) => { exit finish(run_remove(selected), 1)? }
  options.Fork(selected) => { exit finish(run_fork(selected), 1)? }
  options.SnapshotSave(selected) => { exit finish(run_snapshot_save(selected), 1)? }
  options.SnapshotList(as_json) => { exit finish(run_snapshot_list(as_json), 1)? }
  options.SnapshotRemove(name) => { exit finish(run_snapshot_remove(name), 1)? }
  options.Forward(selected) => { exit finish(run_forward(selected), 1)? }
  options.ReceiptsList(as_json) => { exit finish(run_receipts_list(as_json), 1)? }
  options.Lease(_) => { exit finish(run_lease(), 1)? }
  options.ReceiptsSend => { exit finish(run_receipts_send(), 1)? }
  options.Doctor(as_json) => { exit finish(run_doctor(as_json), 1)? }
}
