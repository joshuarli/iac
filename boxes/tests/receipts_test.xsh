use engine
use receipts
use support

const HOST = "h_0123456789abcdef0123456789abcdef"
const TOKEN = "synthetic-token"
const DAY_MS = 86400000

# A receipt as recorded. `code` and `work` are empty when the event has none.
type Row = {operation: Str, outcome: Str, code: Str, took: Int, work: Str, state: Str, answer: Str, attempts: Int}

proc rows(data: Path) -> Result[List[Row], Error] {
  var found: List[Row] = []
  with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
    for row in db.query(r"""SELECT json_extract(event, '$.operation'), json_extract(event, '$.outcome'), COALESCE(json_extract(event, '$.error.code'), ''),
      json_extract(event, '$.durationMs'), json_extract(event, '$.work'), state, answer, attempts FROM receipts ORDER BY rowid""")?.rows {
      found += [Row(
        operation: row[0].require(Str)?, outcome: row[1].require(Str)?, code: row[2].require(Str)?, took: row[3].require(Int)?,
        work: row[4].require(Str)?, state: row[5].require(Str)?, answer: row[6].require(Str)?, attempts: row[7].require(Int)?,
      )]
    }
  }?
  Ok(found)
}

proc change(data: Path, statement: Str) -> Result[Unit, Error] {
  with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? { let _ = db.execute(statement)? }?
  Ok()
}

# What each receipt says, without what depends on time.
proc said(data: Path) -> Result[List[Str], Error] {
  Ok([f"{row.operation} {row.outcome} {row.code} {row.work}" for row in rows(data)?])
}

proc configure(data: Path, port: Str) -> Result[Unit, Error] {
  let token = data.parent() / "token"
  token.write(TOKEN)?
  token.chmod(0o600)?
  let file = data / "stats.json"
  file.write(json.encode({endpoint: f"http://127.0.0.1:{port}", service: "boxes", host: HOST, token_file: token.display()})?)?
  file.chmod(0o600)
}

# A data directory that reports to a port where nothing listens.
proc reporting(dir: Path) -> Result[Path, Error] {
  let data = support.data_directory(dir)?
  configure(data, "1")?
  Ok(data)
}

# Start the pretended receiver. The caller must write `dir/stop` in the end.
proc receive(dir: Path, data: Path) -> Result[Unit, Error] {
  let xsh = fs.cwd()? / ".tools/bin/xsh"
  run sh -c r""""$0" tools/fake_stats.xsh -- "$1" </dev/null >"$1/errors" 2>&1 &""" $xsh $dir
  support.appears(dir / "port")?
  configure(data, (dir / "port").read_text()?)
}

proc stored(dir: Path) -> Result[Int, Error] {
  Ok(support.names(dir / "stored")?.len())
}

proc counted(data: Path) -> Result[Str, Error] {
  Ok(support.succeed(data, ["receipts", "ls"])?.lines().join(", "))
}

proc eventually(data: Path, expected: Str) -> Result[Unit, Error] {
  for _i in range(200) {
    if counted(data)? == expected { return Ok() }
    time.sleep(50ms)?
  }
  test.fail(f"expected {expected}, found {counted(data)?}")
  Ok()
}

# Wait until the sender that the first job started has found no receiver and let go of the lock.
proc job_gave_up_sending(data: Path) -> Result[Unit, Error] {
  eventually(data, "pending  2  connect")?
  fs.unlock(fs.lock(data / "stats.lock")?)
}

# Run a job to its end and return its environment's ID.
proc finished_job(data: Path, argv: List[Str]) -> Result[Str, Error] {
  let _ = support.succeed(data, ["new", "box", "--template", "native"])?
  let _ = support.succeed(data, ["exec", "--detach", "box", "--"] + argv)?
  let _ = support.boxes(data, ["jobs", "wait", "box", "1"])?
  Ok(support.names(data / "environments")?[0])
}

test the_stats_producer_is_the_pinned_copy {
  let pin = p"lib/stats_producer.lock".read_text()?.fields()
  assert pin.len() == 2 and rx"^[0-9a-f]{40}$".matches(pin[0])
  assert hash.sha256(p"lib/stats_producer.xsh")?.hex() == pin[1], "copy lib/stats_producer.xsh from Stats again"
}

test without_a_configuration_nothing_is_written_or_sent {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = finished_job(data, ["true"])?
    let _ = support.succeed(data, ["stop", "box"])?
    let refused = support.boxes(data, ["receipts", "send"])?
    assert refused.code == 1 and "nothing is reported to Stats without" in refused.stderr
    assert rows(data)? == [] and counted(data)? == "" and !(data / "stats.lock").exists()?
    assert support.succeed(data, ["receipts", "ls", "--json"])? == "{\"configured\":false,\"problem\":\"\",\"receipts\":[],\"schema\":1}\n"
    with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? { assert db.query("SELECT 1 FROM jobs WHERE state IS NOT NULL")?.rows.is_empty() }?
  }
}

test a_job_reports_its_own_end_once {
  tempdir dir {
    let data = support.data_directory(dir)?
    receive(dir, data)?
    defer (dir / "stop").write("")
    # The host's own choice of another machine is not for the job's shell to follow.
    let _ = env ({BOXES_HOST: ""}) { finished_job(data, ["sh", "-c", "sleep 0.3; exit 3"])? }?
    eventually(data, "acknowledged  2")?
    let job = rows(data)?[1]
    assert job.operation == "boxes.job.native" and job.outcome == "failed" and job.code == "exit_nonzero" and job.work == "{}"
    assert job.took >= 300 and job.took < 60000
    # As if boxes had died between the delivery and storing the answer.
    change(data, "UPDATE receipts SET state = 'pending'")?
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  2" and stored(dir)? == 2
    assert (dir / "errors").read_text()? == ""
  }
}

test every_change_is_reported_once_however_often_it_is_repeated {
  tempdir dir {
    let data = reporting(dir)?
    let full = support.copy_flags(dir)?
    let changes = [
      ["new", "box", "--template", "native"], ["fork", "box", "--count", "3"] + full, ["snapshot", "save", "box", "--name", "s"] + full,
      ["new", "copy", "--snapshot", "s"] + full, ["snapshot", "rm", "s"], ["stop", "box"], ["rm", "copy"],
    ]
    for argv in changes {
      for _i in range(2) { let _ = support.succeed(data, ["--operation", "a000000000000001"] + argv)? }
    }
    for _i in range(2) { let _ = support.succeed(data, ["start", "box"])? }
    assert said(data)? == [
      "boxes.env.create ok  {}", "boxes.env.fork ok  {\"copies\":3}", "boxes.snapshot.save ok  {}", "boxes.snapshot.restore ok  {}",
      "boxes.snapshot.remove ok  {}", "boxes.env.stop ok  {}", "boxes.env.remove ok  {}", "boxes.env.start ok  {}",
    ]
    # A command that refuses changes nothing, so nothing has ended.
    assert support.boxes(data, ["new", "box", "--template", "native"])?.code == 1 and rows(data)?.len() == changes.len() + 1
  }
}

test a_change_that_did_not_finish_says_how {
  tempdir dir {
    let data = reporting(dir)?
    support.killed_after("new", data, "files")?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    support.signalled_after("fork", data, "files", "INT", engine.new_id()?)?
    let copying = support.boxes(data, ["fork", "box", "--count", "1", "--full-copy"])?
    assert copying.code == 0
    support.killed_after("stop", data, "recorded")?
    let _ = support.succeed(data, ["start", "box"])?
    assert said(data)? == [
      "boxes.env.create failed interrupted {\"duration_unknown\":1}", "boxes.env.create ok  {}",
      "boxes.env.fork cancelled interrupted {\"copies\":6}", "boxes.env.fork ok  {\"copies\":1}",
      "boxes.env.stop failed interrupted {\"duration_unknown\":1}", "boxes.env.start ok  {}",
    ]
  }
}

proc no_step(step: Str) -> Result[Unit, Error] {
  Ok()
}

proc fail_at_files(step: Str) -> Result[Unit, Error] {
  if step == "files" { return Err(engine.LifecycleError.Refused("no space")) }
  Ok()
}

test an_undone_attempt_and_its_repetition_are_two_operations {
  tempdir dir {
    let data = reporting(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let programs = engine.programs_in(fs.cwd()? / ".tools/bin")
    let directory = engine.DataDirectory(path: data, explicit: true)
    let id = engine.new_id()?
    assert engine.fork(directory, "box", engine.Numbered(2), true, programs, id, fail_at_files) is Err(_)
    let _ = engine.fork(directory, "box", engine.Numbered(2), true, programs, id, no_step)?
    assert said(data)?[1..] == ["boxes.env.fork failed undone {\"copies\":2}", "boxes.env.fork ok  {\"copies\":2}"]
  }
}

test jobs_say_how_they_ended {
  tempdir dir {
    let data = reporting(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    for argv in [["true"], ["sh", "-c", "exit 124"], ["sh", "-c", "kill -KILL $PPID"], ["sleep", "300"], ["sleep", "300"]] {
      let _ = support.succeed(data, ["exec", "--detach", "box", "--"] + argv)?
    }
    for number in ["1", "2", "3"] { let _ = support.boxes(data, ["jobs", "wait", "box", number])? }
    let id = support.names(data / "environments")?[0]
    for number in ["4", "5"] { support.appears(data / "environments" / id / "jobs" / number / "log")? }
    let _ = support.succeed(data, ["jobs", "kill", "box", "4"])?
    let listed = support.succeed(data, ["jobs", "ls", "box"])?
    # What still runs is ended here, and must be reported before the record of it goes.
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    assert listed.lines()[..4] == ["1  exited 0  true", "2  exited 124  sh -c exit 124", "3  lost  sh -c kill -KILL $PPID", "4  killed 143  sleep 300"]
    assert ([line for line in said(data)? if "job" in line] |> sort()) == [
      "boxes.job.native cancelled killed {}", "boxes.job.native cancelled killed {}", "boxes.job.native failed exit_nonzero {}",
      "boxes.job.native lost lost {\"duration_unknown\":1}", "boxes.job.native ok  {}",
    ]
  }
}

test a_job_in_a_container_is_reported_as_such_and_cannot_read_the_configuration {
  tempdir dir {
    let copied = support.with_engine(dir)?
    let data = reporting(dir)?
    for argv in [["new", "box", "--template", "container"], ["exec", "--detach", "box", "--", "true"], ["jobs", "wait", "box", "1"], ["stop", "box"]] {
      let out = support.boxes_of(copied, data, argv)?
      assert out.code == 0, out.stderr
    }
    assert "boxes.job.container ok  {}" in said(data)?
    let id = support.names(data / "environments")?[0]
    var mounted = 0
    for line in (dir / "engine/calls").read_text()?.lines() {
      let words = line.split(" ")
      for i in range(words.len()) {
        if words[i] != "--volume" or !words[i + 1].starts_with(data.display()) { continue }
        mounted += 1
        assert words[i + 1].starts_with(f"{data}/environments/{id}/"), words[i + 1]
      }
    }
    assert mounted > 0
  }
}

test copies_hold_no_configuration {
  tempdir dir {
    let data = reporting(dir)?
    let full = support.copy_flags(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let _ = support.succeed(data, ["fork", "box", "--count", "1"] + full)?
    let _ = support.succeed(data, ["snapshot", "save", "box", "--name", "s"] + full)?
    let _ = support.succeed(data, ["new", "again", "--snapshot", "s"] + full)?
    let holding = [entry.path.display() for entry in fs.walk(data)? if entry.path.name() in ["stats.json", "token"]]
    assert holding == [(data / "stats.json").display()]
  }
}

test nothing_that_names_the_work_is_ever_in_a_receipt {
  tempdir dir {
    let data = support.data_directory(dir)?
    receive(dir, data)?
    defer (dir / "stop").write("")
    let full = support.copy_flags(dir)?
    env ({ZEBRAVARIABLE: "zebravalue"}) {
      let _ = support.succeed(data, ["new", "zebraenv", "--template", "native"])?
      let _ = support.succeed(data, ["exec", "--detach", "zebraenv", "--", "sh", "-c", "echo zebraoutput; : zebracommand; exit 9"])?
      let _ = support.boxes(data, ["jobs", "wait", "zebraenv", "1"])?
      let _ = support.succeed(data, ["snapshot", "save", "zebraenv", "--name", "zebrasnapshot"] + full)?
      let _ = support.succeed(data, ["fork", "zebraenv", "--name", "zebrafork"] + full)?
      let _ = support.succeed(data, ["rm", "zebrafork"])?
      support.killed_after("new", data, "files")?
      let _ = support.succeed(data, ["new", "zebraagain", "--snapshot", "zebrasnapshot"] + full)?
      let _ = support.succeed(data, ["receipts", "send"])?
    }?
    var written = (dir / "requests").read_text()?
    var found = 0
    with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
      for row in db.query("SELECT event_id || event || answer FROM receipts")?.rows {
        written += row[0].require(Str)?
        found += 1
      }
    }?
    assert found == 7 and stored(dir)? == 7
    let id = support.names(data / "environments")?[0]
    for secret in ["zebra", "ZEBRA", data.display(), dir.name(), "workspace", "native\"", id, TOKEN, "/"] {
      # The one place for the word is the kind of job.
      let text = written.replace("boxes.job.native", with: "")
      assert secret not in text, f"a receipt holds {secret}"
    }
  }
}

test a_job_that_ended_while_nothing_could_report_it_is_found_later {
  tempdir dir {
    let data = support.data_directory(dir)?
    let id = finished_job(data, ["sh", "-c", "sleep 0.2"])?
    # The machine stopped during this one: its record says that it runs, but nothing does.
    change(data, f"INSERT INTO jobs (environment_id, number, command, started_ms) VALUES ('{id}', 2, '[\"make\"]', {time.now() - 5000})")?
    receive(dir, data)?
    defer (dir / "stop").write("")
    let before = support.succeed(data, ["jobs", "ls", "box"])?
    assert rows(data)? == [], "listing jobs must change nothing"
    let _ = support.succeed(data, ["receipts", "send"])?
    let _ = support.succeed(data, ["receipts", "send"])?
    assert support.succeed(data, ["jobs", "ls", "box"])? == before and "2  lost  make" in before
    let found = rows(data)?
    assert [f"{row.outcome} {row.work} {row.attempts}" for row in found] == ["ok {} 1", "lost {\"duration_unknown\":1} 1"]
    assert found[0].took >= 200 and found[0].took < 60000 and found[1].took == 0 and stored(dir)? == 2
  }
}

test a_receiver_that_is_down_changes_nothing_but_what_is_pending {
  tempdir dir {
    let data = reporting(dir)?
    let _ = finished_job(data, ["sh", "-c", "echo out; exit 7"])?
    assert support.boxes(data, ["jobs", "wait", "box", "1"])?.code == 7 and support.succeed(data, ["jobs", "logs", "box", "1"])? == "out\n"
    # The job sends too, and a command that finds another one sending leaves it to that one.
    job_gave_up_sending(data)?
    let failed = support.boxes(data, ["receipts", "send"])?
    assert failed.code == 1 and failed.stdout == "" and failed.stderr == "boxes: some receipts were not sent: connect\n"
    assert counted(data)? == "pending  2  connect"
    receive(dir, data)?
    defer (dir / "stop").write("")
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  2" and stored(dir)? == 2
  }
}

test an_answer_that_never_came_is_asked_for_again {
  tempdir dir {
    let data = reporting(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    receive(dir, data)?
    defer (dir / "stop").write("")
    for planned in ["lose", "503", "429", "401"] {
      (dir / "plan").write(f"{planned}\n")?
      assert support.boxes(data, ["receipts", "send"])?.code == 1 and rows(data)?[0].state == "pending"
    }
    assert counted(data)? == "pending  1  planned" and rows(data)?[0].attempts == 4
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  1" and stored(dir)? == 1
  }
}

test simultaneous_sends_deliver_everything_once {
  tempdir dir {
    let data = reporting(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    receive(dir, data)?
    defer (dir / "stop").write("")
    let numbers = range(6) |> par-map(jobs: 6) { |_i| support.succeed(data, ["exec", "--detach", "box", "--", "true"])?.trim() }
    for number in numbers { let _ = support.succeed(data, ["jobs", "wait", "box", number])? }
    let codes = range(4) |> par-map(jobs: 4) { |_i| support.boxes(data, ["receipts", "send"])?.code }
    assert codes == [0, 0, 0, 0]
    eventually(data, "acknowledged  7")?
    assert stored(dir)? == 7
    # Each event was in one request, so no two commands sent at once.
    assert (dir / "requests").read_text()?.split("\"eventId\"").len() == 8
  }
}

# Copies of the only receipt, each with an ID and an end of its own.
proc multiply(data: Path, number: Int, ended_ms: Int) -> Result[Unit, Error] {
  change(data, f"""WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {number})
    INSERT INTO receipts (event_id, event, ended_ms, created_ms)
    SELECT 'copy' || i, json_set(event, '$.eventId', 'copy' || i, '$.atMs', {ended_ms}, '$.durationMs', i), {ended_ms}, created_ms - 1000000 + i FROM receipts, n""")
}

test one_bad_event_does_not_keep_the_others_back {
  tempdir dir {
    let data = reporting(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    multiply(data, 200, time.now())?
    receive(dir, data)?
    defer (dir / "stop").write("")
    (dir / "refuse").write("\"copy77\"")?
    (dir / "code").write("invalid_work")?
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  200, rejected  1  invalid_work" and stored(dir)? == 200
    # The clocks will agree again, so this one is only late.
    let _ = support.succeed(data, ["stop", "box"])?
    (dir / "refuse").write("boxes.env.stop")?
    (dir / "code").write("future_event")?
    assert support.boxes(data, ["receipts", "send"])?.stderr == "boxes: some receipts were not sent: future_event\n"
    (dir / "refuse").remove()?
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  201, rejected  1  invalid_work"
    # The same ID with other content.
    change(data, "UPDATE receipts SET state = 'pending', event = json_set(event, '$.durationMs', 12345) WHERE event_id = 'copy5'")?
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  200, rejected  1  event_conflict, rejected  1  invalid_work"
  }
}

test receipts_are_bounded_and_every_loss_is_counted {
  tempdir dir {
    let data = reporting(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    multiply(data, 4999, time.now())?
    let _ = support.succeed(data, ["stop", "box"])?
    assert counted(data)? == "expired  1  overflow, pending  5000"
    # Those that Stats has make room first.
    change(data, "UPDATE receipts SET state = 'acknowledged' WHERE event_id IN ('copy4000', 'copy4001')")?
    let _ = support.succeed(data, ["start", "box"])?
    let _ = support.succeed(data, ["stop", "box"])?
    assert counted(data)? == "acknowledged  2, expired  1  overflow, pending  5000"
    let _ = support.succeed(data, ["start", "box"])?
    assert counted(data)? == "acknowledged  2, expired  2  overflow, pending  5000"
  }
}

test receipts_older_than_a_week_expire_unsent {
  tempdir dir {
    let data = reporting(dir)?
    let id = finished_job(data, ["true"])?
    job_gave_up_sending(data)?
    change(data, "DELETE FROM receipts")?
    # Found only now, as after a long time without a configuration.
    change(data, "UPDATE jobs SET state = NULL, started_ms = started_ms - 864000000")?
    run touch -d "@${time.now() / 1000 - 691200}" (data / "environments" / id / "jobs/1/status")
    let _ = support.succeed(data, ["stop", "box"])?
    multiply(data, 1, time.now() - 7 * DAY_MS)?
    receive(dir, data)?
    defer (dir / "stop").write("")
    let _ = support.succeed(data, ["receipts", "send"])?
    assert counted(data)? == "acknowledged  1, expired  1  age, expired  1  expired_event" and stored(dir)? == 1
  }
}

test a_clock_that_went_back_gives_no_duration {
  tempdir dir {
    for shift in [["started_ms + 3600000", "0"], ["started_ms", "3600"]] {
      let data = dir / f"data{shift[1]}"
      data.mkdir()?
      (data / ".boxes-data").write("")?
      let id = finished_job(data, ["true"])?
      change(data, f"UPDATE jobs SET started_ms = {shift[0]}")?
      if shift[1] != "0" { run touch -d "@${time.now() / 1000 + 3600}" (data / "environments" / id / "jobs/1/status") }
      configure(data, "1")?
      let _ = support.boxes(data, ["receipts", "send"])?
      let found = rows(data)?
      assert found.len() == 1 and found[0].outcome == "ok" and found[0].took == 0 and found[0].work == "{\"duration_unknown\":1}"
      with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
        assert db.query("SELECT json_extract(event, '$.atMs') FROM receipts")?.rows[0][0].require(Int)? <= time.now()
      }?
    }
  }
}

test a_job_that_took_longer_than_stats_can_store_says_how_long {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = finished_job(data, ["true"])?
    change(data, f"UPDATE jobs SET started_ms = started_ms - {2 * DAY_MS}")?
    configure(data, "1")?
    let _ = support.boxes(data, ["receipts", "send"])?
    let found = rows(data)?[0]
    assert found.took == 0 and found.work.starts_with("{\"duration_unknown\":1,\"elapsed_ms\":17280"), found.work
  }
}

test a_configuration_that_does_not_work_fails_no_other_command {
  tempdir dir {
    let data = reporting(dir)?
    (data / "stats.json").chmod(0o644)?
    let _ = finished_job(data, ["true"])?
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    assert rows(data)? == []
    let listed = support.boxes(data, ["receipts", "ls"])?
    assert listed.code == 0 and "must belong to this user" in listed.stderr
    assert support.boxes(data, ["receipts", "send"])?.code == 1
  }
}

# The names of the columns of jobs, and of every other table and index.
proc shape(data: Path) -> Result[List[Str], Error] {
  var found: List[Str] = []
  with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
    for row in db.query("SELECT name FROM pragma_table_info('jobs') UNION ALL SELECT name FROM sqlite_master ORDER BY name")?.rows { found += [row[0].require(Str)?] }
  }?
  Ok(found)
}

test the_way_back_to_the_older_record_loses_only_receipts {
  tempdir dir {
    let data = reporting(dir)?
    let full = support.copy_flags(dir)?
    let _ = finished_job(data, ["sh", "-c", "exit 4"])?
    let _ = support.succeed(data, ["stop", "box"])?
    let _ = support.succeed(data, ["snapshot", "save", "box", "--name", "saved"] + full)?
    support.killed_after("restore", data, "recorded")?
    let before = [support.succeed(data, argv)? for argv in [["ls"], ["jobs", "ls", "box"], ["snapshot", "ls"]]]
    let xsh = fs.cwd()? / ".tools/bin/xsh"
    let refused = run.capture --text $xsh image/downgrade.xsh -- $data
    assert !refused.status.ok and "stats.json first" in refused.stderr
    (data / "stats.json").remove()?
    run $xsh image/downgrade.xsh -- $data
    let old = shape(data)?
    assert "killed" in old
    for name in ["receipts", "receipt_totals", "state", "status", "ended_ms"] { assert name not in old, name }
    # What an older boxes can read, this one can upgrade again.
    assert [support.succeed(data, argv)? for argv in [["ls"], ["jobs", "ls", "box"], ["snapshot", "ls"]]] == before
    let _ = support.succeed(data, ["start", "box"])?
    assert shape(data)? != old
  }
}

test an_older_boxes_refuses_a_newer_record {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    change(data, "PRAGMA user_version = 99")?
    for argv in [["ls"], ["stop", "box"], ["receipts", "ls"]] {
      assert "written by a newer boxes" in support.boxes(data, argv)?.stderr
    }
  }
}
