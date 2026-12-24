##! Environments and the operations that change them, kept in one data directory.
##!
##! A change records an open operation before it touches a file and closes it in the transaction that
##! makes the change visible. The operation's file lock is held throughout, so an open operation whose
##! lock is free belongs to a dead process, and the next change to that environment settles it.

use containers
use copies
use limits
use receipts
use saved
use sessions
use stats_producer
use templates

const DATABASE = "state.sqlite"
const MARKER = ".boxes-data"
const KEEP_OPERATIONS_MS = 2592000000
const MOST_ENTRIES_TO_FSYNC = 64
# How long to wait for other commands to write the record. One write can take seconds on a busy disk.
const RECORD_LIMIT_MS = 60000
# How long a job has to end by itself once asked.
const GRACE_MS = 10000
# How long one command may go on sending receipts.
const SENDING_LIMIT_NS = 30000000000

# Each entry takes the database from the version of its index to the next.
const MIGRATIONS: List[List[Str]] = [[
  """CREATE TABLE environments (
    id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, isolation TEXT NOT NULL, state TEXT NOT NULL,
    template TEXT NOT NULL, template_body TEXT NOT NULL, created_ms INTEGER NOT NULL)""",
  """CREATE TABLE operations (
    id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('new', 'rm')), name TEXT NOT NULL,
    environment_id TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')),
    started_ms INTEGER NOT NULL, finished_ms INTEGER)""",
  "CREATE UNIQUE INDEX one_open_operation ON operations (name) WHERE result IS NULL",
], [
  "ALTER TABLE operations RENAME TO old_operations",
  """CREATE TABLE operations (
    id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('new', 'rm', 'stop')), name TEXT NOT NULL,
    environment_id TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')),
    started_ms INTEGER NOT NULL, finished_ms INTEGER)""",
  "INSERT INTO operations SELECT * FROM old_operations",
  "DROP TABLE old_operations",
  "CREATE UNIQUE INDEX one_open_operation ON operations (name) WHERE result IS NULL",
  """CREATE TABLE jobs (
    environment_id TEXT NOT NULL REFERENCES environments (id), number INTEGER NOT NULL, command TEXT NOT NULL,
    killed INTEGER NOT NULL DEFAULT 0 CHECK (killed IN (0, 1)), started_ms INTEGER NOT NULL,
    PRIMARY KEY (environment_id, number))""",
], [
  """CREATE TABLE snapshots (
    id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, environment TEXT NOT NULL, isolation TEXT NOT NULL,
    template TEXT NOT NULL, template_body TEXT NOT NULL, created_ms INTEGER NOT NULL)""",
  "ALTER TABLE operations RENAME TO old_operations",
  """CREATE TABLE operations (
    id TEXT PRIMARY KEY, kind TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')),
    started_ms INTEGER NOT NULL, finished_ms INTEGER)""",
  "INSERT INTO operations SELECT id, kind, result, started_ms, finished_ms FROM old_operations",
  """CREATE TABLE claims (
    subject TEXT NOT NULL CHECK (subject IN ('environment', 'snapshot')), name TEXT NOT NULL, id TEXT NOT NULL,
    operation_id TEXT NOT NULL REFERENCES operations (id), PRIMARY KEY (subject, name))""",
  "INSERT INTO claims SELECT 'environment', name, environment_id, id FROM old_operations WHERE result IS NULL",
  "DROP TABLE old_operations",
], [
  "ALTER TABLE operations ADD COLUMN made TEXT NOT NULL DEFAULT ''",
], [
  """CREATE TABLE receipts (
    event_id TEXT PRIMARY KEY, event TEXT NOT NULL, ended_ms INTEGER NOT NULL, created_ms INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0, answer TEXT NOT NULL DEFAULT '',
    state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'acknowledged', 'rejected', 'expired')))""",
  """CREATE TABLE receipt_totals (
    state TEXT NOT NULL CHECK (state IN ('acknowledged', 'rejected', 'expired')), answer TEXT NOT NULL,
    receipts INTEGER NOT NULL, PRIMARY KEY (state, answer))""",
  "ALTER TABLE jobs ADD COLUMN state TEXT CHECK (state IN ('exited', 'killed', 'lost'))",
  "ALTER TABLE jobs ADD COLUMN status INTEGER",
  "ALTER TABLE jobs ADD COLUMN ended_ms INTEGER",
]]

## A request that cannot be carried out as things stand.
export error LifecycleError = Refused

## Where environments live. An explicitly configured directory is never created.
export type DataDirectory = {path: Path, explicit: Bool}

## Whether an environment accepts commands.
export enum EnvironmentState: Str { Active = "running", Stopped = "stopped" }

## One environment. `operation` names an unfinished change and is empty otherwise.
export type Environment = {name: Str, id: Str, isolation: templates.Isolation, state: EnvironmentState, template: Str, created: Str, workspace: Str, operation: Str}

## One snapshot. `environment` names its source, which may be gone. `operation` names an unfinished change and is empty otherwise.
export type Snapshot = {name: Str, id: Str, environment: Str, isolation: templates.Isolation, template: Str, created: Str, operation: Str}

## The environments a fork makes: one with a chosen name, or several named after the source and numbered.
export enum Forks { Named(Str), Numbered(Int) }

## How a job stands. `Lost` means that nothing recorded how it ended, for example because the machine stopped.
export enum JobState: Str { Running = "running", Exited = "exited", Killed = "killed", Lost = "lost" }

## One detached command. `status` is null until it ends, and stays null if that was never recorded.
export type Job = {job: Int, state: JobState, status: Int?, command: List[Str], started: Str}

## The programs a change may need. `boxes` is this checkout's own command.
export type Programs = {git: Path, tmux: Path, ctrs: Path, boxes: Path}

## The programs that `make setup` links into a checkout's `boxes/.tools/bin`. There is no ctrs where it cannot run.
export pure programs_in(bin: Path) -> Programs {
  Programs(git: bin / "git", tmux: bin / "tmux", ctrs: bin / "ctrs", boxes: bin.parent().parent().parent() / "bin/boxes")
}

## Called after each step of a change, so a test can stop the process there.
export type AfterStep = proc(step: Str) -> Result[Unit, Error]

enum Kind: Str { New = "new", Restore = "new --snapshot", Remove = "rm", Stop = "stop", Fork = "fork", Save = "snapshot save", Forget = "snapshot rm", Detach = "exec --detach" }
enum Outcome: Str { Done = "done", Undone = "undone" }
enum Subject: Str { Environments = "environment", Snapshots = "snapshot" }

# Who closes an operation: the process that began it, or a later one that found it dead and cannot know when it died.
enum Closing { ByItself(receipts.Ending), ByAnother }

# A name that an operation is making or changing. No other operation can claim it meanwhile.
type Claim = {subject: Subject, name: Str, id: Str}
type Operation = {id: Str, kind: Kind, claims: List[Claim]}

# What new environments and snapshots take from a template, an environment or a snapshot.
type Origin = {id: Str, isolation: templates.Isolation, template: Str, template_body: Str}
type Source = {subject: Subject, name: Str}

type Standing = {state: JobState, status: Int?}
type EndedJob = {environment: Str, number: Int, started_ms: Int, isolation: templates.Isolation, stands: Standing}
enum Basis { Blank(Origin), CopyOf(Source) }

pure text_cell(cell: Any) -> Result[Str, Error] {
  match cell {
    text is Str => Ok(text)
    else => Err(LifecycleError.Refused("the state database holds an unexpected value"))
  }
}

pure integer_cell(cell: Any) -> Result[Int, Error] {
  match cell {
    number is Int => Ok(number)
    else => Err(LifecycleError.Refused("the state database holds an unexpected value"))
  }
}

## A new ID for an environment, a snapshot or an operation.
# XSH seeds `random.bytes` from the clock alone, so two processes that start together can draw the same bytes.
export proc new_id() -> Result[Str, Error] {
  let here = bytes.from_text(f"{process.current_pid()?} {time.now()}")
  Ok(hash.sha256(bytes.concat([random.bytes(32)?, here])).hex()[0..16])
}

## The ID under which a command is recorded when the caller chose `given`. It depends on the whole command, so
## another command with the same `given` is not mistaken for a repetition.
export pure operation_id(given: Str, words: List[Str]) -> Result[Str, Error] {
  Ok(hash.sha256(bytes.from_text(json.encode([given] + words)?)).hex()[0..16])
}

proc check_marker(data: DataDirectory) [fs, error] -> Result[Unit, Error] {
  if !(data.path / MARKER).exists()? {
    return Err(LifecycleError.Refused(f"{data.path} is not a boxes data directory: its disk may not be mounted. To start a new one there, create {data.path}/{MARKER}"))
  }
  Ok()
}

proc schema_version(db: SqliteDb) [fs, error] -> Result[Int, Error] {
  let version = integer_cell(db.query("PRAGMA user_version")?.rows[0][0])?
  if version > MIGRATIONS.len() {
    return Err(LifecycleError.Refused("the state database was written by a newer boxes; update this checkout"))
  }
  Ok(version)
}

# Runs inside the caller's transaction, so a killed upgrade leaves the old version.
proc migrate(db: SqliteDb) [fs, error] -> Result[Unit, Error] {
  let version = schema_version(db)?
  if version == MIGRATIONS.len() { return Ok() }
  for step in MIGRATIONS[version..] {
    for statement in step { let _ = db.execute(statement)? }
  }
  let _ = db.execute(f"PRAGMA user_version = {MIGRATIONS.len()}")?
  Ok()
}

# Start a change of the record. Each try waits 5 s, and a signal takes effect between two tries.
proc begin(db: SqliteDb) -> Result[Unit, Error] {
  let deadline = time.now() + RECORD_LIMIT_MS
  while true {
    match db.begin(mode: .Immediate) {
      Err(.Busy {..}) if time.now() < deadline => {}
      outcome => { return outcome }
    }
  }
  Ok()
}

# In write-ahead log mode a reader and the writer do not wait for each other, so a command that is slowed in a commit does
# not make the others fail. SQLite keeps the mode in the file, but only a connection that is alone can change it.
proc use_wal(db: SqliteDb) -> Result[Unit, Error] {
  let deadline = time.now() + RECORD_LIMIT_MS
  while true {
    match db.query("PRAGMA journal_mode = WAL") {
      Err(.Busy {..}) => {}
      Err(other) => { return Err(other) }
      Ok(result) => {
        if text_cell(result.rows[0][0])? == "wal" { return Ok() }
        time.sleep(50ms)?
      }
    }
    if time.now() >= deadline { return Err(LifecycleError.Refused("another command keeps the state database from switching to write-ahead logging; try again when it ends")) }
  }
  Ok()
}

# Only an upgrade needs the write lock, for which every other command would wait.
proc upgrade(db: SqliteDb) -> Result[Unit, Error] {
  use_wal(db)?
  if schema_version(db)? == MIGRATIONS.len() { return Ok() }
  begin(db)?
  migrate(db)?
  db.commit()
  Ok()
}

pure missing(subject: Subject, name: Str) -> Error {
  LifecycleError.Refused(f"there is no {subject} {name}; see: boxes {if subject == Snapshots { "snapshot " } else { "" }}ls")
}

pure changing(subject: Subject, name: Str) -> Error {
  let described = if subject == Snapshots { f"snapshot {name}" } else { name }
  LifecycleError.Refused(f"another command is changing {described}; try again when it ends")
}

proc prepare(data: DataDirectory) [fs, time, error] -> Result[Unit, Error] {
  if !data.explicit {
    data.path.mkdir(parents: true)?
    data.path.chmod(0o700)?
    (data.path / MARKER).write("")?
  }
  check_marker(data)?
  (data.path / "environments").mkdir(parents: true)?
  (data.path / "locks").mkdir(parents: true)?
  (data.path / "tmux").mkdir(parents: true)?
  with db = sqlite.open(data.path / DATABASE)? { upgrade(db)? }?
  Ok()
}

proc has_database(data: DataDirectory) -> Result[Bool, Error] {
  check_marker(data)? when data.explicit
  (data.path / DATABASE).exists()
}

# Open the database to read it. An older one is upgraded in a transaction that closing it rolls back.
proc open_to_read(data: DataDirectory) -> Result[SqliteDb, Error] {
  let db = sqlite.open(data.path / DATABASE, mode: .ReadWrite)?
  if schema_version(db)? < MIGRATIONS.len() {
    begin(db)?
    migrate(db)?
  }
  Ok(db)
}

# Open the database to change something that must already be in it.
proc open_existing(data: DataDirectory, subject: Subject, name: Str) -> Result[SqliteDb, Error] {
  if !has_database(data)? { return Err(missing(subject, name)) }
  let db = sqlite.open(data.path / DATABASE, mode: .ReadWrite)?
  upgrade(db)?
  Ok(db)
}

proc open_operation(db: SqliteDb, id: Str) -> Result[Operation?, Error] {
  let rows = db.query("SELECT kind FROM operations WHERE id = ? AND result IS NULL", [id])?.rows
  if rows.is_empty() { return Ok(null) }
  let claimed = db.query("SELECT subject, name, id FROM claims WHERE operation_id = ? ORDER BY subject, name", [id])?.rows
  let claims = [Claim(subject: row[0].require(Subject)?, name: text_cell(row[1])?, id: text_cell(row[2])?) for row in claimed]
  Ok(Operation(id:, kind: rows[0][0].require(Kind)?, claims:))
}

proc operation_on(db: SqliteDb, subject: Subject, name: Str) -> Result[Operation?, Error] {
  let rows = db.query("SELECT operation_id FROM claims WHERE subject = ? AND name = ?", [f"{subject}", name])?.rows
  if rows.is_empty() { return Ok(null) }
  open_operation(db, text_cell(rows[0][0])?)
}

pure event_name(kind: Kind) -> Str {
  match kind {
    New => "boxes.env.create"
    Restore => "boxes.snapshot.restore"
    Remove => "boxes.env.remove"
    Stop => "boxes.env.stop"
    Fork => "boxes.env.fork"
    Save => "boxes.snapshot.save"
    Forget => "boxes.snapshot.remove"
    Detach => "boxes.job.detach"
  }
}

# An operation that was undone can be repeated under its ID, which is another attempt, so its start is part of the record's ID.
proc add_receipt(db: SqliteDb, data: DataDirectory, operation: Operation, closing: Closing, ended_ms: Int) -> Result[Unit, Error] {
  let config = receipts.configuration(data.path)
  if config == null { return Ok() }
  let began = integer_cell(db.query("SELECT started_ms FROM operations WHERE id = ?", [operation.id])?.rows[0][0])?
  var ending = receipts.Failed("interrupted")
  var started_ms: Int? = null
  if let ByItself(own) = closing {
    ending = own
    started_ms = began
  }
  let work: Map[Int] = if operation.kind == Fork { {copies: operation.claims.len()} } else { {} }
  receipts.add(db, config, receipts.Finished(record: f"operation {operation.id} {began}", name: event_name(operation.kind), ending:, started_ms:, ended_ms:, work:))
}

proc finish(db: SqliteDb, data: DataDirectory, operation: Operation, outcome: Outcome, closing: Closing) -> Result[Unit, Error] {
  let now = time.now()
  # Reporting never makes a command fail.
  let _ = add_receipt(db, data, operation, closing, now)
  let _ = db.execute("DELETE FROM claims WHERE operation_id = ?", [operation.id])?
  let made = [claim.name for claim in operation.claims].join("\n")
  let _ = db.execute("UPDATE operations SET result = ?, made = ?, finished_ms = ? WHERE id = ?", [f"{outcome}", made, now, operation.id])?
  let _ = db.execute("DELETE FROM operations WHERE finished_ms < ?", [now - KEEP_OPERATIONS_MS])?
  Ok()
}

# The sockets of an environment, and the lock files that tmux keeps beside them while it starts.
proc tmux_files(data: DataDirectory, id: Str) -> Result[List[Path], Error] {
  let directory = data.path / "tmux"
  if !directory.exists()? { return Ok([]) }
  Ok([entry.path for entry in fs.children(directory)? if entry.path.name().starts_with(id)])
}

pure job_directory(data: DataDirectory, id: Str, number: Int) -> Path {
  data.path / "environments" / id / f"jobs/{number}"
}

pure job_socket(data: DataDirectory, id: Str, number: Int) -> Path {
  data.path / f"tmux/{id}-{number}"
}

# Another command may have recorded a job and be about to start it. It holds the job's lock until it has.
proc wait_until_started(directory: Path) -> Result[Unit, Error] {
  fs.unlock(fs.lock(directory / "lock")?)
}

# Held while an environment's container is started or removed. The file exists once there has been one.
pure container_lock(data: DataDirectory, id: Str) -> Path {
  data.path / "environments" / id / "container.lock"
}

proc end_jobs(data: DataDirectory, programs: Programs, id: Str, sockets: List[Path]) -> Result[Unit, Error] {
  if container_lock(data, id).exists()? {
    # Ending the program outside would leave the job running inside.
    let active = [socket for socket in sockets if sessions.alive(socket)?]
    containers.end_jobs(programs.ctrs, id, [socket.name().split("-")[1].parse_int()? for socket in active], active, GRACE_MS)?
  }
  sessions.end_jobs(programs.tmux, sockets, GRACE_MS)
}

# End everything Boxes started in an environment. Call it only under an open operation, which keeps new jobs out.
proc end_processes(db: SqliteDb, data: DataDirectory, programs: Programs, id: Str) -> Result[Unit, Error] {
  let jobs_root = data.path / "environments" / id / "jobs"
  if jobs_root.exists()? {
    for entry in fs.children(jobs_root)? { wait_until_started(entry.path)? }
  }
  let session = session_socket(data, id)
  end_jobs(data, programs, id, [found for found in tmux_files(data, id)? if found != session and !found.name().ends_with(".lock")])?
  sessions.close(programs.tmux, session)?
  report_ended_jobs(db, data, id)?
  let lock = container_lock(data, id)
  if !lock.exists()? { return Ok() }
  let held = fs.lock(lock)?
  containers.remove(programs.ctrs, id)?
  fs.unlock(held)
}

pure directory_of(data: DataDirectory, subject: Subject, id: Str) -> Path {
  data.path / (if subject == Snapshots { "snapshots" } else { "environments" }) / id
}

proc delete_files(db: SqliteDb, data: DataDirectory, programs: Programs, claim: Claim) -> Result[Unit, Error] {
  if !regex.compile("^[0-9a-f]{16}$")?.matches(claim.id) {
    return Err(LifecycleError.Refused("the state database holds an unexpected value"))
  }
  if claim.subject == Environments {
    end_processes(db, data, programs, claim.id)?
    for found in tmux_files(data, claim.id)? { found.remove(missing_ok: true)? }
  }
  let directory = directory_of(data, claim.subject, claim.id)
  if !directory.exists()? { return Ok() }
  # Package caches, such as Go's, contain directories that their owner cannot write to.
  run chmod -R u+rwx $directory
  directory.remove()?
  Ok()
}

proc finish_stop(db: SqliteDb, data: DataDirectory, operation: Operation, closing: Closing) -> Result[Unit, Error] {
  begin(db)?
  for claim in operation.claims {
    let _ = db.execute("UPDATE environments SET state = 'stopped' WHERE id = ?", [claim.id])?
  }
  finish(db, data, operation, Done, closing)?
  db.commit()
  Ok()
}

proc finish_removal(db: SqliteDb, data: DataDirectory, operation: Operation, closing: Closing) -> Result[Unit, Error] {
  begin(db)?
  for claim in operation.claims {
    let _ = db.execute("DELETE FROM jobs WHERE environment_id = ?", [claim.id])?
    let _ = db.execute(f"DELETE FROM {claim.subject}s WHERE id = ?", [claim.id])?
  }
  finish(db, data, operation, Done, closing)?
  db.commit()
  Ok()
}

proc undo(db: SqliteDb, data: DataDirectory, programs: Programs, operation: Operation, closing: Closing) -> Result[Unit, Error] {
  for claim in operation.claims { delete_files(db, data, programs, claim)? }
  begin(db)?
  finish(db, data, operation, Undone, closing)?
  db.commit()
  Ok()
}

proc lock_file(data: DataDirectory, operation: Str) -> Path {
  data.path / "locks" / operation
}

# Delete the lock of an operation that has ended. One that was undone can be recorded again, with a new lock in the same
# place, but only in an immediate transaction.
proc remove_lock(db: SqliteDb, data: DataDirectory, operation: Str) -> Result[Unit, Error] {
  let lock = lock_file(data, operation)
  # What was refused is still in its transaction.
  if db.in_transaction()? { return lock.remove(missing_ok: true) }
  # The command has ended already, so do not wait. The next change deletes a file that is left.
  let limit = integer_cell(db.query("PRAGMA busy_timeout")?.rows[0][0])?
  let _ = db.query("PRAGMA busy_timeout = 0")?
  let begun = db.begin(mode: .Immediate)
  let _ = db.query(f"PRAGMA busy_timeout = {limit}")?
  match begun {
    Err(.Busy {..}) => { return Ok() }
    outcome => outcome?
  }
  if open_operation(db, operation)? == null { lock.remove(missing_ok: true)? }
  db.rollback()
  Ok()
}

proc is_held(lock: Path) [fs, error] -> Result[Bool, Error] {
  if !lock.exists()? { return Ok(false) }
  match fs.lock(lock, shared: true, nonblocking: true) {
    Ok(_) => Ok(false)
    Err(is WouldBlock) => Ok(true)
    Err(failure) => Err(failure)
  }
}

# Finish or undo an operation that a dead process left. Returns false when its process still runs.
proc settle_operation(db: SqliteDb, data: DataDirectory, programs: Programs, found: Operation) -> Result[Bool, Error] {
  let lock = lock_file(data, found.id)
  match fs.lock(lock, nonblocking: true) {
    Err(is WouldBlock) => Ok(false)
    Err(failure) => Err(failure)
    Ok(_) => {
      defer remove_lock(db, data, found.id)
      if open_operation(db, found.id)? == null { return Ok(true) }
      match found.kind {
        New | Restore | Fork | Save => { undo(db, data, programs, found, ByAnother)? }
        Remove | Forget => {
          for claim in found.claims { delete_files(db, data, programs, claim)? }
          finish_removal(db, data, found, ByAnother)?
        }
        Stop => {
          for claim in found.claims { end_processes(db, data, programs, claim.id)? }
          finish_stop(db, data, found, ByAnother)?
        }
        # Recorded as done from the start, so it is never found open.
        Detach => {}
      }
      Ok(true)
    }
  }
}

# What an operation made if it was carried out before, or null if it has yet to be. A client repeats a command with
# the same operation ID when it lost the answer, so the first one may still be running: wait for it.
proc carried_out(db: SqliteDb, data: DataDirectory, programs: Programs, id: Str) -> Result[Str?, Error] {
  while true {
    let rows = db.query("SELECT result, made FROM operations WHERE id = ?", [id])?.rows
    if rows.is_empty() { return Ok(null) }
    if rows[0][0] == null {
      fs.unlock(fs.lock(lock_file(data, id))?)?
      let found = open_operation(db, id)?
      if found != null { let _ = settle_operation(db, data, programs, found)? }
      continue
    }
    if rows[0][0].require(Outcome)? == Done { return Ok(text_cell(rows[0][1])?) }
    let _ = db.execute("DELETE FROM operations WHERE id = ? AND result = 'undone'", [id])?
  }
  Ok(null)
}

# Whether the same operation was recorded since `carried_out` looked. Ends the caller's transaction if so, because
# the caller must start again without holding the database that the other one needs.
proc overtaken(db: SqliteDb, id: Str) -> Result[Bool, Error] {
  if db.query("SELECT 1 FROM operations WHERE id = ?", [id])?.rows.is_empty() { return Ok(false) }
  db.rollback()
  Ok(true)
}

# Settle what a dead process left for this name. Returns the kind of operation settled. A command waits for the
# operation `id`, its own: an earlier attempt can record it after `carried_out` looked.
proc settle(db: SqliteDb, data: DataDirectory, programs: Programs, id: Str, subject: Subject, name: Str) -> Result[Kind?, Error] {
  let found = operation_on(db, subject, name)?
  if found == null { return Ok(null) }
  if found.id == id {
    let _ = carried_out(db, data, programs, id)?
    return Ok(found.kind)
  }
  if !settle_operation(db, data, programs, found)? { return Err(changing(subject, name)) }
  Ok(found.kind)
}

# Delete what dead processes were making. Nobody may ever ask for those names again, so the next command that
# makes something does this for all of them.
proc undo_abandoned(db: SqliteDb, data: DataDirectory, programs: Programs) -> Result[Unit, Error] {
  for row in db.query("SELECT id FROM operations WHERE result IS NULL")?.rows {
    let found = open_operation(db, text_cell(row[0])?)?
    if found != null and found.kind in [New, Restore, Fork, Save] { let _ = settle_operation(db, data, programs, found)? }
  }
  Ok()
}

proc record(db: SqliteDb, operation: Operation) -> Result[Unit, Error] {
  let _ = db.execute("INSERT INTO operations (id, kind, started_ms) VALUES (?, ?, ?)", [operation.id, f"{operation.kind}", time.now()])?
  for claim in operation.claims {
    match db.execute("INSERT INTO claims (subject, name, id, operation_id) VALUES (?, ?, ?, ?)", [f"{claim.subject}", claim.name, claim.id, operation.id]) {
      Ok(_) => {}
      Err(.Constraint {..}) => { return Err(changing(claim.subject, claim.name)) }
      Err(failure) => { return Err(failure) }
    }
  }
  Ok()
}

# A process killed between recording its result and deleting its lock leaves the empty file. Locks for new
# operations are made only inside an immediate transaction, so one without an open operation is such a file.
proc delete_stale_locks(db: SqliteDb, data: DataDirectory) [fs, error] -> Result[Unit, Error] {
  let open = [text_cell(row[0])? for row in db.query("SELECT id FROM operations WHERE result IS NULL")?.rows]
  for entry in fs.children(data.path / "locks")? {
    if entry.path.name() not in open { entry.path.remove(missing_ok: true)? }
  }
  Ok()
}

proc id_of(db: SqliteDb, subject: Subject, name: Str) -> Result[Str?, Error] {
  let rows = db.query(f"SELECT id FROM {subject}s WHERE name = ?", [name])?.rows
  if rows.is_empty() { return Ok(null) }
  Ok(text_cell(rows[0][0])?)
}

# The source of a copy, if nothing is changing it or running in it.
proc copyable(db: SqliteDb, data: DataDirectory, programs: Programs, source: Source) -> Result[Origin, Error] {
  let rows = db.query(f"SELECT id, isolation, template, template_body FROM {source.subject}s WHERE name = ?", [source.name])?.rows
  if rows.is_empty() { return Err(missing(source.subject, source.name)) }
  if operation_on(db, source.subject, source.name)? != null { return Err(changing(source.subject, source.name)) }
  let id = text_cell(rows[0][0])?
  if source.subject == Environments {
    let active = still_active(db, data, programs, id)?
    if active != null {
      return Err(LifecycleError.Refused(f"{source.name} cannot be copied: {active}. Run boxes stop {source.name} first"))
    }
  }
  Ok(Origin(id:, isolation: rows[0][1].require(templates.Isolation)?, template: text_cell(rows[0][2])?, template_body: text_cell(rows[0][3])?))
}

proc numbered_names(db: SqliteDb, base: Str, number: Int) -> Result[List[Str], Error] {
  let taken = [text_cell(row[0])? for row in db.query("SELECT name FROM environments UNION SELECT name FROM claims WHERE subject = 'environment'")?.rows]
  var names: List[Str] = []
  var i = 0
  while names.len() < number {
    i += 1
    if f"{base}-{i}" not in taken { names += [f"{base}-{i}"] }
  }
  Ok(names)
}

# Whether an attempt still has the names that it recorded.
proc has_claims(db: SqliteDb, operation: Operation) -> Result[Bool, Error] {
  Ok(!db.query("SELECT 1 FROM claims WHERE operation_id = ? AND id = ?", [operation.id, operation.claims[0].id])?.rows.is_empty())
}

# Copy a source's files for every claim, and refuse if they changed before the last copy was complete.
proc copy_files(data: DataDirectory, source: Source, origin: Origin, claims: List[Claim], full: Bool) -> Result[Unit, Error] {
  let from = directory_of(data, source.subject, origin.id) / "workspace"
  let before = copies.listing(from)?
  var outcome: Result[Unit, Error] = Ok()
  for claim in claims {
    let directory = directory_of(data, claim.subject, claim.id)
    directory.mkdir(parents: true)?
    outcome = copies.copy(from, before, directory / "workspace", full)
    if outcome is Err(_) { break }
  }
  # A file that vanished makes copying fail too. Say why.
  match copies.listing(from) {
    Ok(after) if after == before => {}
    else => { return Err(LifecycleError.Refused(f"{source.name} was not copied: its files changed meanwhile. Wait until nothing writes to them, then try again")) }
  }
  outcome?
  # A copy may soon be the only one, so it must be on the disk before the record says that it exists.
  flush_copies(data, from, before, claims)
}

# A system-wide sync also waits for what every other program has yet to write, which can take minutes. An fsync of
# each entry does not, but costs more than one sync when there are many.
proc flush_copies(data: DataDirectory, from: Path, entries: List[copies.Entry], claims: List[Claim]) -> Result[Unit, Error] {
  if entries.len() * claims.len() > MOST_ENTRIES_TO_FSYNC or !copies.can_fsync(entries, links: copies.fsyncs_links()?) {
    return copies.sync_filesystem(data.path)
  }
  for claim in claims {
    let directory = directory_of(data, claim.subject, claim.id)
    copies.fsync(from, entries, directory / "workspace")?
    fs.fsync(directory)?
    fs.fsync(directory.parent())?
  }
  # The first snapshot makes the directory that holds them all.
  fs.fsync(data.path)
}

pure base_name(basis: Basis) -> Str {
  match basis {
    Blank(_) => ""
    CopyOf(source) => source.name
  }
}

proc complete(db: SqliteDb, data: DataDirectory, programs: Programs, operation: Operation, basis: Basis, origin: Origin, full: Bool, after: AfterStep) -> Result[Unit, Error] {
  match basis {
    Blank(_) => { for claim in operation.claims { (directory_of(data, claim.subject, claim.id) / "workspace").mkdir(parents: true)? } }
    CopyOf(source) => { copy_files(data, source, origin, operation.claims, full)? }
  }
  after("files")?
  begin(db)?
  if !has_claims(db, operation)? {
    db.rollback()
    for claim in operation.claims { delete_files(db, data, programs, claim)? }
    return Err(LifecycleError.Refused("another command undid this one while it ran; run it again"))
  }
  if let CopyOf(source) = basis {
    if copyable(db, data, programs, source)?.id != origin.id {
      return Err(LifecycleError.Refused(f"another command replaced {source.name}"))
    }
  }
  for claim in operation.claims {
    let _ = match claim.subject {
      Environments => db.execute(
        "INSERT INTO environments (id, name, isolation, state, template, template_body, created_ms) VALUES (?, ?, ?, 'running', ?, ?, ?)",
        [claim.id, claim.name, f"{origin.isolation}", origin.template, origin.template_body, time.now()],
      )?
      Snapshots => db.execute(
        "INSERT INTO snapshots (id, name, environment, isolation, template, template_body, created_ms) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [claim.id, claim.name, base_name(basis), f"{origin.isolation}", origin.template, origin.template_body, time.now()],
      )?
    }
  }
  finish(db, data, operation, Done, ByItself(receipts.Succeeded))?
  after("uncommitted")?
  db.commit()
  Ok()
}

# Runs when making something fails or is interrupted, which can also happen just after it was recorded.
proc undo_unrecorded(db: SqliteDb, data: DataDirectory, programs: Programs, operation: Operation, ending: receipts.Ending) -> Result[Unit, Error] {
  if db.in_transaction() { db.rollback() }
  if has_claims(db, operation)? { undo(db, data, programs, operation, ByItself(ending))? }
  Ok()
}

# Refuse a template that needs stronger isolation than this host has. Nothing weaker ever replaces it.
proc check_isolation(template: Str, isolation: templates.Isolation, programs: Programs) -> Result[Unit, Error] {
  let refusal = f"template {template} requires {isolation} isolation, which this host cannot provide"
  match isolation {
    templates.Native => Ok()
    templates.Container => {
      match containers.available(programs.ctrs) {
        Ok(_) => Ok()
        Err(failure) => Err(LifecycleError.Refused(f"{refusal}: {failure.message}"))
      }
    }
    templates.Vm => Err(LifecycleError.Refused(refusal))
  }
}

# Make environments or a snapshot as one operation: all of them appear, or none. Returns their names.
proc make(
  db: SqliteDb, data: DataDirectory, programs: Programs, id: Str, kind: Kind, wanted: Forks, basis: Basis, full: Bool, after: AfterStep,
) -> Result[List[Str], Error] {
  let before = carried_out(db, data, programs, id)?
  if before != null { return Ok(before.lines()) }
  let subject = if kind == Save { Snapshots } else { Environments }
  undo_abandoned(db, data, programs)?
  if let Named(name) = wanted { let _ = settle(db, data, programs, id, subject, name)? }
  if let CopyOf(source) = basis { let _ = settle(db, data, programs, id, source.subject, source.name)? }
  let lock = lock_file(data, id)
  begin(db)?
  if overtaken(db, id)? { return make(db, data, programs, id, kind, wanted, basis, full, after) }
  delete_stale_locks(db, data)?
  let held = fs.lock(lock)?
  defer remove_lock(db, data, id)
  let origin = match basis {
    Blank(given) => given
    CopyOf(source) => copyable(db, data, programs, source)?
  }
  check_isolation(origin.template, origin.isolation, programs)? when subject == Environments
  let names = match wanted {
    Named(name) => [name]
    Numbered(number) => numbered_names(db, base_name(basis), number)?
  }
  for name in names {
    if !templates.valid_name(name) {
      return Err(LifecycleError.Refused(f"{name} is not a valid name: use 1 to 40 lowercase letters, digits and hyphens, starting with a letter or digit"))
    }
    if id_of(db, subject, name)? != null {
      return Err(LifecycleError.Refused(f"{if subject == Snapshots { "snapshot " } else { "" }}{name} already exists"))
    }
  }
  let operation = Operation(id:, kind:, claims: [Claim(subject:, name:, id: new_id()?) for name in names])
  # A signal leaves here without an error of its own.
  var ending = receipts.Cancelled("interrupted")
  errdefer undo_unrecorded(db, data, programs, operation, ending)
  record(db, operation)?
  db.commit()
  after("recorded")?
  if let Err(failure) = complete(db, data, programs, operation, basis, origin, full, after) {
    ending = receipts.Failed("undone")
    return Err(failure)
  }
  after("committed")?
  fs.unlock(held)?
  Ok(names)
}

## Make an environment. The database row is what makes it exist.
export proc create(data: DataDirectory, name: Str, chosen: templates.Template, programs: Programs, id: Str, after: AfterStep) -> Result[Unit, Error] {
  check_isolation(chosen.name, chosen.isolation, programs)?
  if let made_from = chosen.container { containers.fetch(programs.ctrs, made_from.image)? }
  let origin = Origin(id: "", isolation: chosen.isolation, template: chosen.name, template_body: chosen.body)
  prepare(data)?
  with db = sqlite.open(data.path / DATABASE)? {
    let _ = make(db, data, programs, id, New, Named(name), Blank(origin), false, after)?
  }?
  Ok()
}

## Make an environment whose files, template and isolation come from a snapshot.
export proc restore(data: DataDirectory, name: Str, snapshot: Str, full: Bool, programs: Programs, id: Str, after: AfterStep) -> Result[Unit, Error] {
  with db = open_existing(data, Snapshots, snapshot)? {
    let _ = make(db, data, programs, id, Restore, Named(name), CopyOf(Source(subject: Snapshots, name: snapshot)), full, after)?
  }?
  Ok()
}

## Copy an environment to new ones and return their names. All of them appear, or none.
export proc fork(data: DataDirectory, name: Str, wanted: Forks, full: Bool, programs: Programs, id: Str, after: AfterStep) -> Result[List[Str], Error] {
  var names: List[Str] = []
  with db = open_existing(data, Environments, name)? {
    names = make(db, data, programs, id, Fork, wanted, CopyOf(Source(subject: Environments, name:)), full, after)?
  }?
  Ok(names)
}

## Save a copy of an environment's files that outlives it.
export proc save(data: DataDirectory, name: Str, snapshot: Str, full: Bool, programs: Programs, id: Str, after: AfterStep) -> Result[Unit, Error] {
  with db = open_existing(data, Environments, name)? {
    let _ = make(db, data, programs, id, Save, Named(snapshot), CopyOf(Source(subject: Environments, name:)), full, after)?
  }?
  Ok()
}

## Delete a snapshot and its files.
export proc forget(data: DataDirectory, name: Str, programs: Programs, id: Str, after: AfterStep) -> Result[Unit, Error] {
  with db = open_existing(data, Snapshots, name)? {
    if carried_out(db, data, programs, id)? != null { return Ok() }
    # Whatever gets this name from now on is not what the caller meant.
    let snapshot_id = id_of(db, Snapshots, name)?
    if settle(db, data, programs, id, Snapshots, name)? == Forget { return Ok() }
    if snapshot_id == null {
      if carried_out(db, data, programs, id)? != null { return Ok() }
      return Err(missing(Snapshots, name))
    }
    let lock = lock_file(data, id)
    begin(db)?
    if overtaken(db, id)? { return forget(data, name, programs, id, after) }
    delete_stale_locks(db, data)?
    let held = fs.lock(lock)?
    defer remove_lock(db, data, id)
    if id_of(db, Snapshots, name)? != snapshot_id {
      return Err(LifecycleError.Refused(f"another command removed snapshot {name}"))
    }
    let operation = Operation(id:, kind: Forget, claims: [Claim(subject: Snapshots, name:, id: snapshot_id)])
    record(db, operation)?
    db.commit()
    after("recorded")?
    for claim in operation.claims { delete_files(db, data, programs, claim)? }
    after("files")?
    finish_removal(db, data, operation, ByItself(receipts.Succeeded))?
    after("committed")?
    fs.unlock(held)?
  }?
  Ok()
}

# What the container of an environment is made from, or null if it does not run in one.
proc container_of(db: SqliteDb, id: Str) -> Result[templates.ContainerSource?, Error] {
  let rows = db.query("SELECT template, template_body FROM environments WHERE id = ?", [id])?.rows
  if rows.is_empty() { return Err(LifecycleError.Refused("another command removed the environment")) }
  let template = templates.parse_kept(text_cell(rows[0][0])?, text_cell(rows[0][1])?)?
  Ok(template.container)
}

# Why removing an environment could lose work, or null.
proc unsaved(db: SqliteDb, data: DataDirectory, programs: Programs, id: Str) -> Result[Str?, Error] {
  let workspace = directory_of(data, Environments, id) / "workspace"
  let made_from = container_of(db, id)?
  if made_from == null { return saved.unsaved([programs.git.display(), "-C", workspace.display()], workspace) }
  if !saved.needs_git(workspace)? { return saved.unsaved_files(workspace) }
  let check = containers.open_check(programs.ctrs, made_from, workspace, programs.git)?
  defer containers.discard(programs.ctrs, check)
  saved.unsaved(containers.git_command(programs.ctrs, check), workspace)
}

## Remove an environment. Refuses when that could lose work, unless `discard` is set.
export proc remove(data: DataDirectory, name: Str, discard: Bool, programs: Programs, id: Str, after: AfterStep) -> Result[Unit, Error] {
  with db = open_existing(data, Environments, name)? {
    if carried_out(db, data, programs, id)? != null { return Ok() }
    # Whatever gets this name from now on is not what the caller meant.
    let environment_id = id_of(db, Environments, name)?
    if settle(db, data, programs, id, Environments, name)? == Remove { return Ok() }
    if environment_id == null {
      if carried_out(db, data, programs, id)? != null { return Ok() }
      return Err(missing(Environments, name))
    }
    if !discard {
      let checked = unsaved(db, data, programs, environment_id)
      # The files may have been vanishing under another command meanwhile. Then nothing was learned.
      if settle(db, data, programs, id, Environments, name)? == Remove { return Ok() }
      if id_of(db, Environments, name)? != environment_id {
        if carried_out(db, data, programs, id)? != null { return Ok() }
        return Err(LifecycleError.Refused(f"another command removed {name}"))
      }
      let reason = checked?
      if reason != null {
        return Err(LifecycleError.Refused(f"{name} was not removed: {reason}. Save the work, or pass --discard to lose it"))
      }
    }
    let operation = Operation(id:, kind: Remove, claims: [Claim(subject: Environments, name:, id: environment_id)])
    let lock = lock_file(data, operation.id)
    begin(db)?
    if overtaken(db, id)? { return remove(data, name, discard, programs, id, after) }
    delete_stale_locks(db, data)?
    let held = fs.lock(lock)?
    defer remove_lock(db, data, id)
    if id_of(db, Environments, name)? != environment_id {
      return Err(LifecycleError.Refused(f"another command removed {name}"))
    }
    if !discard {
      let active = still_active(db, data, programs, environment_id)?
      if active != null {
        return Err(LifecycleError.Refused(f"{name} was not removed: {active}. Run boxes stop {name} first, or pass --discard to end it"))
      }
    }
    record(db, operation)?
    if discard and receipts.configuration(data.path) != null { mark_running_killed(db, data, environment_id)? }
    db.commit()
    after("recorded")?
    for claim in operation.claims { delete_files(db, data, programs, claim)? }
    after("files")?
    finish_removal(db, data, operation, ByItself(receipts.Succeeded))?
    after("committed")?
    fs.unlock(held)?
  }?
  Ok()
}

## End an environment's jobs and its session, and refuse new ones until it is started again.
export proc stop(data: DataDirectory, name: Str, programs: Programs, id: Str, after: AfterStep) -> Result[Unit, Error] {
  with db = open_existing(data, Environments, name)? {
    if carried_out(db, data, programs, id)? != null { return Ok() }
    let environment_id = id_of(db, Environments, name)?
    let settled = settle(db, data, programs, id, Environments, name)?
    if environment_id == null or settled == Remove { return Err(missing(Environments, name)) }
    let operation = Operation(id:, kind: Stop, claims: [Claim(subject: Environments, name:, id: environment_id)])
    let lock = lock_file(data, operation.id)
    begin(db)?
    if overtaken(db, id)? { return stop(data, name, programs, id, after) }
    delete_stale_locks(db, data)?
    let held = fs.lock(lock)?
    defer remove_lock(db, data, id)
    if id_of(db, Environments, name)? != environment_id {
      return Err(LifecycleError.Refused(f"another command removed {name}"))
    }
    record(db, operation)?
    mark_running_killed(db, data, environment_id)?
    db.commit()
    after("recorded")?
    end_processes(db, data, programs, environment_id)?
    after("processes")?
    finish_stop(db, data, operation, ByItself(receipts.Succeeded))?
    after("committed")?
    fs.unlock(held)?
  }?
  Ok()
}

proc report_start(db: SqliteDb, data: DataDirectory, started_ms: Int) -> Result[Unit, Error] {
  let config = receipts.configuration(data.path)
  if config == null { return Ok() }
  receipts.add(db, config, receipts.Finished(record: f"start {new_id()?}", name: "boxes.env.start", ending: receipts.Succeeded, started_ms:, ended_ms: time.now(), work: {}))
}

## Let an environment run commands again. Starts none.
export proc start(data: DataDirectory, name: Str, programs: Programs) -> Result[Unit, Error] {
  let started_ms = time.now()
  with db = open_existing(data, Environments, name)? {
    let _ = settle(db, data, programs, "", Environments, name)?
    begin(db)?
    let found = usable(db, data, name, true)?
    let _ = db.execute("UPDATE environments SET state = 'running' WHERE name = ?", [name])?
    # A repetition finds it running and changes nothing, so the receipt needs no other record.
    if found.state == Stopped { let _ = report_start(db, data, started_ms) }
    db.commit()
  }?
  Ok()
}

# What still runs in an environment, or null.
proc still_active(db: SqliteDb, data: DataDirectory, programs: Programs, id: Str) -> Result[Str?, Error] {
  for job in jobs_of(db, data, id)? {
    if job.state == Running { return Ok(f"job {job.job} is running") }
  }
  if sessions.alive(session_socket(data, id))? { return Ok("its session is open") }
  if container_lock(data, id).exists()? and containers.busy(programs.ctrs, id)? { return Ok("a command is running in it") }
  Ok(null)
}

## Every environment, by name. Changes nothing.
export proc environments(data: DataDirectory) -> Result[List[Environment], Error] {
  if !has_database(data)? { return Ok([]) }
  var found: List[Environment] = []
  with db = open_to_read(data)? { found = listed(db, data)? }?
  Ok(found)
}

## Every snapshot, by name. Changes nothing.
export proc snapshots(data: DataDirectory) -> Result[List[Snapshot], Error] {
  if !has_database(data)? { return Ok([]) }
  var found: List[Snapshot] = []
  with db = open_to_read(data)? {
    for row in db.query("SELECT name, id, environment, isolation, template, created_ms FROM snapshots ORDER BY name")?.rows {
      let name = text_cell(row[0])?
      found += [Snapshot(
        name:, id: text_cell(row[1])?, environment: text_cell(row[2])?, isolation: row[3].require(templates.Isolation)?, template: text_cell(row[4])?,
        created: moment(integer_cell(row[5])?)?, operation: unfinished(db, data, Snapshots, name)?,
      )]
    }
  }?
  Ok(found)
}

proc moment(at_ms: Int) -> Result[Str, Error] {
  time.format_ms(at_ms, "%Y-%m-%dT%H:%M:%SZ", utc: true)
}

# Describe the open operation on a name, or return an empty text.
proc unfinished(db: SqliteDb, data: DataDirectory, subject: Subject, name: Str) -> Result[Str, Error] {
  let found = operation_on(db, subject, name)?
  if found == null { return Ok("") }
  Ok(if is_held(lock_file(data, found.id))? { f"{found.kind} in progress" } else { f"{found.kind} interrupted" })
}

proc listed(db: SqliteDb, data: DataDirectory) -> Result[List[Environment], Error] {
  var found: List[Environment] = []
  for row in db.query("SELECT name, id, isolation, state, template, created_ms FROM environments ORDER BY name")?.rows {
    let name = text_cell(row[0])?
    let id = text_cell(row[1])?
    found += [Environment(
      name:, id:, isolation: row[2].require(templates.Isolation)?, state: row[3].require(EnvironmentState)?, template: text_cell(row[4])?,
      created: moment(integer_cell(row[5])?)?, workspace: (directory_of(data, Environments, id) / "workspace").display(),
      operation: unfinished(db, data, Environments, name)?,
    )]
  }
  Ok(found)
}

pure named(all: List[Environment], name: Str) -> Result[Environment, Error] {
  for found in all { if found.name == name { return Ok(found) } }
  Err(missing(Environments, name))
}

## One environment by name. Changes nothing.
export proc environment(data: DataDirectory, name: Str) -> Result[Environment, Error] {
  named(environments(data)?, name)
}

pure ready(found: Environment, stopped_too: Bool) -> Result[Environment, Error] {
  if found.operation != "" {
    return Err(LifecycleError.Refused(f"{found.name} has an unfinished change ({found.operation}); repeat that command first"))
  }
  if found.state == Stopped and !stopped_too {
    return Err(LifecycleError.Refused(f"{found.name} is stopped; run: boxes start {found.name}"))
  }
  Ok(found)
}

proc usable(db: SqliteDb, data: DataDirectory, name: Str, stopped_too: Bool) -> Result[Environment, Error] {
  ready(named(listed(db, data)?, name)?, stopped_too)
}

## An environment to run a command in, with its container started if it has one. Refuses an environment that is stopped
## or being changed.
export proc running_environment(data: DataDirectory, programs: Programs, name: Str) -> Result[Environment, Error] {
  let seen = ready(environment(data, name)?, false)?
  if seen.isolation != templates.Container { return Ok(seen) }
  let held = fs.lock(container_lock(data, seen.id))?
  # `stop` and `rm` record themselves before they wait for this lock, so ask again.
  let found = ready(environment(data, name)?, false)?
  if found.id != seen.id { return Err(LifecycleError.Refused(f"another command replaced {name}")) }
  with db = open_to_read(data)? {
    let made_from = container_of(db, found.id)?
    if made_from != null { containers.start(programs.ctrs, found.id, name, made_from, directory_of(data, Environments, found.id))? }
  }?
  fs.unlock(held)?
  Ok(found)
}

## The command that runs `argv` under limits in an environment's container, which runs. See containers.limited.
export proc limited_command(data: DataDirectory, programs: Programs, found: Environment, bounds: limits.Limits, argv: List[Str]) -> Result[List[Str], Error] {
  var made_from: templates.ContainerSource? = null
  with db = open_to_read(data)? { made_from = container_of(db, found.id)? }?
  if let chosen = made_from { return containers.limited(programs.ctrs, found.id, found.name, chosen.image, Path(found.workspace), bounds, argv) }
  Err(LifecycleError.Refused(f"{found.name} does not run in a container"))
}

## Where the ports of an environment can be reached on this machine, or an empty text if nowhere. Starts nothing.
export proc address(programs: Programs, found: Environment) -> Str {
  if found.isolation != templates.Container { return "127.0.0.1" }
  # An engine that is down runs no container either.
  match containers.address(programs.ctrs, found.id) {
    Ok(text) => text
    Err(_) => ""
  }
}

## The socket of an environment's interactive session.
export pure session_socket(data: DataDirectory, id: Str) -> Path {
  data.path / "tmux" / id
}

proc recorded_status(directory: Path) -> Result[Int?, Error] {
  let recorded = directory / "status"
  if !recorded.exists()? { return Ok(null) }
  Ok(recorded.read_text()?.trim().parse_int()?)
}

# How a job stands by its files and its session. Changes nothing.
proc standing(data: DataDirectory, id: Str, number: Int, killed: Bool) -> Result[Standing, Error] {
  let directory = job_directory(data, id, number)
  # Ask in this order: a job records its status before its session ends.
  let active = is_held(directory / "lock")? or sessions.alive(job_socket(data, id, number))?
  let status = recorded_status(directory)?
  let state = if status != null {
    if killed { Killed } else { Exited }
  } else if active { Running } else if killed { Killed } else { Lost }
  Ok(Standing(state:, status:))
}

proc jobs_of(db: SqliteDb, data: DataDirectory, id: Str) -> Result[List[Job], Error] {
  let rows = db.query("SELECT number, command, killed, started_ms, state, status FROM jobs WHERE environment_id = ? ORDER BY number", [id])?.rows
  var found: List[Job] = []
  for row in rows {
    let number = integer_cell(row[0])?
    let stands = if row[4] == null {
      standing(data, id, number, integer_cell(row[2])? == 1)?
    } else {
      Standing(state: row[4].require(JobState)?, status: row[5].require(Int?)?)
    }
    found += [Job(
      job: number, state: stands.state, status: stands.status, command: json.decode(text_cell(row[1])?)?.require(List[Str])?,
      started: moment(integer_cell(row[3])?)?,
    )]
  }
  Ok(found)
}

proc mark_killed(db: SqliteDb, id: Str, number: Int) -> Result[Unit, Error] {
  let _ = db.execute("UPDATE jobs SET killed = 1 WHERE environment_id = ? AND number = ? AND state IS NULL", [id, number])?
  Ok()
}

proc mark_running_killed(db: SqliteDb, data: DataDirectory, id: Str) -> Result[Unit, Error] {
  for job in jobs_of(db, data, id)? {
    if job.state == Running { mark_killed(db, id, job.job)? }
  }
  Ok()
}

# The jobs that have ended but have no record of it, of one environment or, with an empty ID, of all.
proc unrecorded_ends(db: SqliteDb, data: DataDirectory, id: Str) -> Result[List[EndedJob], Error] {
  let rows = db.query(
    "SELECT environment_id, number, killed, started_ms, isolation FROM jobs JOIN environments ON id = environment_id WHERE jobs.state IS NULL AND ? IN ('', id)",
    [id],
  )?.rows
  var found: List[EndedJob] = []
  for row in rows {
    let environment = text_cell(row[0])?
    let number = integer_cell(row[1])?
    let stands = standing(data, environment, number, integer_cell(row[2])? == 1)?
    if stands.state != Running {
      found += [EndedJob(environment:, number:, started_ms: integer_cell(row[3])?, isolation: row[4].require(templates.Isolation)?, stands:)]
    }
  }
  Ok(found)
}

pure job_ending(stands: Standing) -> receipts.Ending {
  match stands.state {
    Killed => receipts.Cancelled("killed")
    Exited => if stands.status == 0 { receipts.Succeeded } else { receipts.Failed("exit_nonzero") }
    else => receipts.Lost
  }
}

# Record the ends that `unrecorded_ends` finds, each in one transaction with its receipt. Call it in no transaction.
proc record_ends(db: SqliteDb, data: DataDirectory, config: stats_producer.Config, id: Str) -> Result[Unit, Error] {
  if unrecorded_ends(db, data, id)?.is_empty() { return Ok() }
  begin(db)?
  # Look again: a job may have been marked as killed since.
  for job in unrecorded_ends(db, data, id)? {
    let status = job.stands.status
    var ended_ms: Int? = null
    if status != null {
      let recorded_ms = fs.stat(job_directory(data, job.environment, job.number) / "status")?.mtime_ns / 1000000
      ended_ms = recorded_ms
      let _ = db.execute("UPDATE jobs SET status = ?, ended_ms = ? WHERE environment_id = ? AND number = ?", [status, recorded_ms, job.environment, job.number])?
    }
    receipts.add(db, config, receipts.Finished(
      record: f"job {job.environment} {job.number}", name: if job.isolation == templates.Container { "boxes.job.container" } else { "boxes.job.native" },
      ending: job_ending(job.stands), started_ms: job.started_ms, ended_ms:, work: {},
    ))?
    let _ = db.execute("UPDATE jobs SET state = ? WHERE environment_id = ? AND number = ?", [f"{job.stands.state}", job.environment, job.number])?
  }
  db.commit()
  Ok()
}

# The same for a command that has another purpose, which reporting must not make fail.
proc report_ended_jobs(db: SqliteDb, data: DataDirectory, id: Str) -> Result[Unit, Error] {
  let config = receipts.configuration(data.path)
  if config == null { return Ok() }
  if record_ends(db, data, config, id) is Err(_) and db.in_transaction()? { db.rollback()? }
  Ok()
}

## Every job of an environment, oldest first. Changes nothing.
export proc jobs(data: DataDirectory, programs: Programs, name: Str) -> Result[List[Job], Error] {
  let id = environment(data, name)?.id
  var found: List[Job] = []
  with db = open_to_read(data)? { found = jobs_of(db, data, id)? }?
  Ok(found)
}

## One job by number. Changes nothing.
export proc job(data: DataDirectory, programs: Programs, name: Str, number: Int) -> Result[Job, Error] {
  for found in jobs(data, programs, name)? { if found.job == number { return Ok(found) } }
  Err(LifecycleError.Refused(f"{name} has no job {number}; see: boxes jobs ls {name}"))
}

## Where a job's output is collected.
export proc job_log(data: DataDirectory, name: Str, number: Int) -> Result[Path, Error] {
  Ok(job_directory(data, environment(data, name)?.id, number) / "log")
}

proc begin_job(data: DataDirectory, programs: Programs, found: Environment, number: Int, argv: List[Str]) -> Result[Unit, Error] {
  let words = if found.isolation == templates.Container { containers.job(programs.ctrs, found.id, found.name, number, argv) } else { argv }
  let reporter = sessions.Reporter(boxes: programs.boxes, data: data.path, configuration: receipts.configuration_file(data.path))
  cd (Path(found.workspace)) {
    env ({BOXES_ENVIRONMENT: found.name}) { sessions.start(programs.tmux, job_socket(data, found.id, number), job_directory(data, found.id, number), words, reporter: reporter)? }?
  }
}

## Start a command that keeps running after this one ends, and return its number.
export proc start_job(data: DataDirectory, programs: Programs, name: Str, argv: List[Str], id: Str) -> Result[Int, Error] {
  var number = 0
  with db = open_existing(data, Environments, name)? {
    let before = carried_out(db, data, programs, id)?
    if before != null {
      let environment_id = id_of(db, Environments, name)?
      if environment_id != null {
        # The environment may have been replaced since by one without this job.
        let directory = job_directory(data, environment_id, before.parse_int()?)
        wait_until_started(directory)? when directory.exists()?
      }
      # Its record is gone if the job could not be started after all.
      if carried_out(db, data, programs, id)? != null { return before.parse_int() }
    }
    let _ = running_environment(data, programs, name)?
    begin(db)?
    if overtaken(db, id)? { return start_job(data, programs, name, argv, id) }
    let found = usable(db, data, name, false)?
    number = integer_cell(db.query("SELECT COALESCE(MAX(number), 0) + 1 FROM jobs WHERE environment_id = ?", [found.id])?.rows[0][0])?
    let directory = job_directory(data, found.id, number)
    directory.mkdir(parents: true)?
    (data.path / "tmux").mkdir(parents: true)?
    # Held until tmux runs the job. Whoever finds the record sooner sees a running job, not a lost one.
    let starting = fs.lock(directory / "lock")?
    let _ = db.execute(
      "INSERT INTO jobs (environment_id, number, command, started_ms) VALUES (?, ?, ?, ?)",
      [found.id, number, json.encode(argv)?, time.now()],
    )?
    let _ = db.execute(
      "INSERT INTO operations (id, kind, result, made, started_ms, finished_ms) VALUES (?, ?, 'done', ?, ?, ?)",
      [id, f"{Detach}", f"{number}", time.now(), time.now()],
    )?
    db.commit()
    if let Err(failure) = begin_job(data, programs, found, number, argv) {
      begin(db)?
      let _ = db.execute("DELETE FROM jobs WHERE environment_id = ? AND number = ?", [found.id, number])?
      let _ = db.execute("DELETE FROM operations WHERE id = ?", [id])?
      db.commit()
      return Err(failure)
    }
    fs.unlock(starting)?
  }?
  Ok(number)
}

## End a running job. Succeeds if it was already ended this way.
export proc kill_job(data: DataDirectory, programs: Programs, name: Str, number: Int) -> Result[Unit, Error] {
  let id = environment(data, name)?.id
  let found = job(data, programs, name, number)?
  if found.state == Killed { return Ok() }
  if found.state != Running { return Err(LifecycleError.Refused(f"job {number} of {name} is not running")) }
  wait_until_started(job_directory(data, id, number))?
  with db = open_existing(data, Environments, name)? {
    mark_killed(db, id, number)?
    end_jobs(data, programs, id, [job_socket(data, id, number)])?
    report_ended_jobs(db, data, id)?
  }?
  Ok()
}

## The receipts there have been, by state and reason. Changes nothing.
export proc receipt_counts(data: DataDirectory) -> Result[List[receipts.Count], Error] {
  if !has_database(data)? { return Ok([]) }
  var found: List[receipts.Count] = []
  with db = open_to_read(data)? { found = receipts.counts(db)? }?
  Ok(found)
}

## Record the end of every job that has ended, and send the receipts to Stats. Returns why some are left, or an empty text.
## Holds no transaction or lock that another command waits for while it sends.
export proc send_receipts(data: DataDirectory) -> Result[Str, Error] {
  let stored = has_database(data)?
  let config = receipts.load(data.path)?
  if config == null { return Err(LifecycleError.Refused(f"nothing is reported to Stats without {receipts.configuration_file(data.path)}")) }
  if !stored { return Ok("") }
  let deadline_ns = time.monotonic()? + SENDING_LIMIT_NS
  var left = ""
  with db = sqlite.open(data.path / DATABASE, mode: .ReadWrite)? {
    upgrade(db)?
    var more = true
    while more and left == "" {
      match fs.lock(data.path / "stats.lock", nonblocking: true) {
        # That command looks for more after it lets go of the lock, so it finds what this one would have sent.
        Err(is WouldBlock) => { more = false }
        Err(failure) => { return Err(failure) }
        Ok(sending) => {
          record_ends(db, data, config, "")?
          left = receipts.deliver(db, config, begin, deadline_ns)?
          fs.unlock(sending)?
          more = receipts.any_pending(db)? or !unrecorded_ends(db, data, "")?.is_empty()
        }
      }
    }
  }?
  Ok(left)
}
