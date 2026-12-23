##! What boxes tells Stats about finished operations and jobs.
##!
##! A receipt is one Stats event, written in the transaction that makes an end visible and sent later, outside every
##! transaction. Without a `stats.json` in the data directory there are no receipts and nothing is sent. An event says what
##! kind of thing ended, how, when and after how long. It never holds a name, a path, a command, output or a variable.

use release
use stats_producer

const CONFIGURATION = "stats.json"
# An event is far smaller, so this and MOST_RECEIPTS also bound the bytes.
const MOST_EVENT_BYTES = 1024
const MOST_RECEIPTS = 5000
# Stats refuses an event that ended longer ago, and one that took longer than a day.
const KEEP_MS = 604800000
const LONGEST_MS = 86400000
const MOST_PER_PASS = 1280
const ANSWER_LIMIT = 5s

## Where a receipt stands. Every state but `Pending` is final.
export enum State: Str { Pending = "pending", Acknowledged = "acknowledged", Rejected = "rejected", Expired = "expired" }

## How something ended. The text is a stable code.
export enum Ending { Succeeded, Failed(Str), Cancelled(Str), Lost }

## Something that ended. `record` is the durable ID of its own record on this machine. A time is null if nothing recorded it.
export type Finished = {record: Str, name: Str, ending: Ending, started_ms: Int?, ended_ms: Int?, work: Map[Int]}

## How many receipts are in a state for the same reason. `answer` is the last code that explains it, or empty.
export type Count = {state: State, answer: Str, receipts: Int}

## Start an immediate transaction, waiting for other commands.
export type Begin = proc(db: SqliteDb) -> Result[Unit, Error]

pure outcome_of(ending: Ending) -> Str {
  match ending {
    Succeeded => "ok"
    Failed(_) => "failed"
    Cancelled(_) => "cancelled"
    Lost => "lost"
  }
}

pure code_of(ending: Ending) -> Str? {
  match ending {
    Succeeded => null
    Failed(code) | Cancelled(code) => code
    Lost => "lost"
  }
}

# How long it took, or null when the recorded times cannot say.
pure elapsed(finished: Finished, now: Int) -> Int? {
  let started = finished.started_ms
  let ended = finished.ended_ms
  if started == null or ended == null { return null }
  # The clock went back in between.
  if ended < started or ended > now { return null }
  ended - started
}

## The Stats operation for something that ended. An unknown duration is 0 with `duration_unknown`.
export pure operation(config: stats_producer.Config, finished: Finished, now: Int) -> stats_producer.Operation {
  let took = elapsed(finished, now)
  let known = took != null and took <= LONGEST_MS
  var work = finished.work
  if !known { work["duration_unknown"] = 1 }
  if took != null and !known { work["elapsed_ms"] = took }
  let ended = finished.ended_ms ?? now
  stats_producer.Operation(
    id: stats_producer.event_id(config, finished.record), ended_ms: if ended > now { now } else { ended }, name: finished.name,
    outcome: outcome_of(finished.ending), duration_ms: if known { took ?? 0 } else { 0 }, work:, release: release.VERSION,
    error_code: code_of(finished.ending),
  )
}

## The file that turns receipts on. Containers mount only directories below `environments`, so they cannot read it.
export pure configuration_file(data: Path) -> Path {
  data / CONFIGURATION
}

## The Stats configuration, or null without one.
export proc load(data: Path) -> Result[stats_producer.Config?, Error] {
  stats_producer.load(configuration_file(data))
}

## The Stats configuration, or null if there is none that works. A command that only writes receipts must not fail for
## want of one; `load` says what is wrong.
export proc configuration(data: Path) -> stats_producer.Config? {
  load(data) ?? null
}

proc count_more(db: SqliteDb, state: State, answer: Str, number: Int) -> Result[Unit, Error] {
  let _ = db.execute(
    "INSERT INTO receipt_totals (state, answer, receipts) VALUES (?, ?, ?) ON CONFLICT DO UPDATE SET receipts = receipts + excluded.receipts",
    [f"{state}", answer, number],
  )?
  Ok()
}

# Delete the receipts that a condition selects, but keep counting them.
proc forget(db: SqliteDb, condition: Str, bound: Int) -> Result[Unit, Error] {
  let _ = db.execute(f"INSERT INTO receipt_totals (state, answer, receipts) SELECT state, answer, COUNT(*) FROM receipts WHERE {condition} GROUP BY state, answer ON CONFLICT DO UPDATE SET receipts = receipts + excluded.receipts", [bound])?
  let _ = db.execute(f"DELETE FROM receipts WHERE {condition}", [bound])?
  Ok()
}

# Make room: the oldest finished receipts go first, then the oldest pending ones, which expire.
proc limit_rows(db: SqliteDb) -> Result[Unit, Error] {
  while true {
    let excess = db.query("SELECT COUNT(*) FROM receipts")?.rows[0][0].require(Int)? - MOST_RECEIPTS
    if excess <= 0 { return Ok() }
    let oldest = "rowid IN (SELECT rowid FROM receipts WHERE state != 'pending' ORDER BY created_ms, rowid LIMIT ?)"
    let finished = db.query("SELECT COUNT(*) FROM receipts WHERE state != 'pending'")?.rows[0][0].require(Int)?
    if finished == 0 {
      let _ = db.execute(
        "UPDATE receipts SET state = 'expired', answer = 'overflow' WHERE rowid IN (SELECT rowid FROM receipts ORDER BY created_ms, rowid LIMIT ?)",
        [excess],
      )?
    }
    forget(db, oldest, excess)?
  }
  Ok()
}

## Write the receipt of something that ended. Runs inside the transaction that makes the end visible. The same record
## gives the same receipt, however often it is written.
export proc add(db: SqliteDb, config: stats_producer.Config, finished: Finished) -> Result[Unit, Error] {
  let now = time.now()
  let described = operation(config, finished, now)
  match stats_producer.build(config, described, now) {
    Ok(event) if event.json.byte_len() <= MOST_EVENT_BYTES => {
      let _ = db.execute(
        "INSERT OR IGNORE INTO receipts (event_id, event, ended_ms, created_ms) VALUES (?, ?, ?, ?)",
        [event.id, event.json, described.ended_ms, now],
      )?
      limit_rows(db)
    }
    Ok(_) => count_more(db, Rejected, "too_large", 1)
    Err(stats_producer.EventError.Refused {code, ..}) => count_more(db, if code == "expired_event" { Expired } else { Rejected }, code, 1)
    Err(failure) => Err(failure)
  }
}

## How many receipts there have been, by state and reason. Changes nothing.
export proc counts(db: SqliteDb) -> Result[List[Count], Error] {
  let rows = db.query(r"""SELECT state, answer, SUM(receipts) FROM (
    SELECT state, answer, receipts FROM receipt_totals UNION ALL SELECT state, answer, COUNT(*) FROM receipts GROUP BY state, answer
  ) GROUP BY state, answer ORDER BY state, answer""")?.rows
  Ok([Count(state: row[0].require(State)?, answer: row[1].require(Str)?, receipts: row[2].require(Int)?) for row in rows])
}

## Whether a receipt waits to be sent.
export proc any_pending(db: SqliteDb) -> Result[Bool, Error] {
  Ok(!db.query("SELECT 1 FROM receipts WHERE state = 'pending' LIMIT 1")?.rows.is_empty())
}

proc expire(db: SqliteDb, begin: Begin) -> Result[Unit, Error] {
  let oldest = time.now() - KEEP_MS
  begin(db)?
  let _ = db.execute("UPDATE receipts SET state = 'expired', answer = 'age' WHERE state = 'pending' AND ended_ms <= ?", [oldest])?
  forget(db, "state != 'pending' AND created_ms <= ?", oldest)?
  db.commit()
  Ok()
}

# Store the answer to one request. Another command may have settled a receipt meanwhile, and that stands.
proc settle(db: SqliteDb, begin: Begin, ids: List[Str], state: State, answer: Str) -> Result[Unit, Error] {
  begin(db)?
  let _ = db.execute(
    "UPDATE receipts SET state = ?, answer = ?, attempts = attempts + 1 WHERE state = 'pending' AND event_id IN (SELECT value FROM json_each(?))",
    [f"{state}", answer, json.encode(ids)?],
  )?
  db.commit()
  Ok()
}

## Send pending receipts, oldest first, until `deadline_ns` on the monotonic clock. Returns why some were left, or an empty
## text. Call it in no transaction, and in one process at a time.
export proc deliver(db: SqliteDb, config: stats_producer.Config, begin: Begin, deadline_ns: Int) -> Result[Str, Error] {
  expire(db, begin)?
  var events: Map[stats_producer.Event] = {}
  var ordered: List[stats_producer.Event] = []
  for row in db.query("SELECT event_id, event FROM receipts WHERE state = 'pending' ORDER BY created_ms, rowid LIMIT ?", [MOST_PER_PASS])?.rows {
    let event = stats_producer.Event(id: row[0].require(Str)?, json: row[1].require(Str)?)
    events[event.id] = event
    ordered += [event]
  }
  var left = ""
  var waiting = stats_producer.batches(ordered)?
  while !waiting.is_empty() {
    if time.monotonic()? >= deadline_ns { return Ok("out_of_time") }
    let batch = waiting[0]
    waiting = waiting[1..]
    match stats_producer.send(config, batch, deadline: ANSWER_LIMIT) {
      stats_producer.Acknowledged(_) => settle(db, begin, batch.ids, Acknowledged, "")?
      stats_producer.Conflict(refusal) | stats_producer.Refused(refusal) => {
        if refusal.id == null {
          # Stats does not say which event it refused, so halve the batch until it is alone.
          let middle = batch.ids.len() / 2
          for half in [batch.ids[..middle], batch.ids[middle..]] {
            waiting = stats_producer.batches([events[id] for id in half])? + waiting
          }
        } else if refusal.code == "future_event" {
          # Accepted once the clocks agree.
          settle(db, begin, batch.ids, Pending, refusal.code)?
          left = refusal.code
        } else {
          settle(db, begin, batch.ids, if refusal.code == "expired_event" { Expired } else { Rejected }, refusal.code)?
        }
      }
      stats_producer.RateLimited => {
        settle(db, begin, batch.ids, Pending, "rate_limited")?
        return Ok("rate_limited")
      }
      stats_producer.Misconfigured(code) | stats_producer.Uncertain(code) => {
        settle(db, begin, batch.ids, Pending, code)?
        return Ok(code)
      }
    }
  }
  Ok(left)
}
