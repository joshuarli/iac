use engine
use sessions
use support

proc make(dir: Path) -> Result[Path, Error] {
  let data = support.data_directory(dir)?
  let _ = support.succeed(data, ["new", "box", "--template", "native"])?
  Ok(data)
}

proc detach(data: Path, argv: List[Str]) -> Result[Str, Error] {
  Ok(support.succeed(data, ["exec", "--detach", "box", "--"] + argv)?.trim())
}

# Start a job and wait until it runs, so that ending it has a status to record.
proc detach_and_wait(data: Path, argv: List[Str]) -> Result[Str, Error] {
  let number = detach(data, argv)?
  let id = support.names(data / "environments")?[0]
  support.appears(data / "environments" / id / "jobs" / number / "log")?
  Ok(number)
}

test a_job_keeps_its_output_and_status {
  tempdir dir {
    let data = make(dir)?
    assert support.succeed(data, ["jobs", "ls", "box"])? == ""
    assert detach(data, ["sh", "-c", "cat; echo out; echo err >&2; exit 7"])? == "1"
    assert support.boxes(data, ["jobs", "wait", "box", "1"])?.code == 7
    assert support.succeed(data, ["jobs", "logs", "box", "1"])? == "out\nerr\n"
    assert support.succeed(data, ["jobs", "ls", "box"])?.starts_with("1  exited 7  sh -c ")
    # A job is one line, whatever its command contains.
    assert detach(data, ["true", "a\nb\u{1b}[2J"])? == "2"
    assert support.boxes(data, ["jobs", "wait", "box", "2"])?.code == 0
    assert support.succeed(data, ["jobs", "ls", "box"])?.lines()[1] == "2  exited 0  true a b [2J"
    assert "has no job 3" in support.boxes(data, ["jobs", "logs", "box", "3"])?.stderr
  }
}

test a_job_gets_its_exact_arguments_and_the_callers_environment {
  tempdir dir {
    let data = make(dir)?
    let number = env ({BOXES_TEST_VALUE: "a b;"}) { detach(data, ["printf", "%s|", ";", "a;", "b\\;", "#{pid}", "-x", ""])? }?
    let _ = support.succeed(data, ["jobs", "wait", "box", number])?
    assert support.succeed(data, ["jobs", "logs", "box", number])? == ";|a;|b\\;|#{pid}|-x||"
    let second = env ({BOXES_TEST_VALUE: "a b;"}) { detach(data, ["sh", "-c", r"""echo "$BOXES_TEST_VALUE $BOXES_ENVIRONMENT ${TMUX-none}"; pwd -P"""])? }?
    let _ = support.succeed(data, ["jobs", "wait", "box", second])?
    let workspace = support.succeed(data, ["exec", "box", "--", "pwd", "-P"])?
    assert support.succeed(data, ["jobs", "logs", "box", second])? == f"a b; box none\n{workspace}"
  }
}

test following_a_log_ends_with_the_job {
  tempdir dir {
    let data = make(dir)?
    let number = detach(data, ["sh", "-c", "echo one; sleep 0.5; echo two"])?
    assert support.succeed(data, ["jobs", "logs", "box", number, "-f"])? == "one\ntwo\n"
  }
}

test following_a_log_ends_when_nobody_reads_it {
  tempdir dir {
    let data = make(dir)?
    let number = detach(data, ["sh", "-c", "echo ready; sleep 300"])?
    let entry = fs.cwd()?.parent() / "bin/boxes"
    let began = time.now()
    let first = env ({BOXES_DATA: data}) { run.text sh -c r""""$0" jobs logs box "$1" -f | head -n 1""" $entry $number }?
    assert first == "ready\n" and time.now() - began < 10000
    let _ = support.succeed(data, ["stop", "box"])?
  }
}

test a_terminated_command_reports_the_signal {
  tempdir dir {
    let data = make(dir)?
    let number = detach(data, ["sh", "-c", "echo ready; sleep 300"])?
    let script = r""""$0" jobs logs box "$1" -f >"$2" & p=$!; while [ ! -s "$2" ]; do sleep 0.05; done; kill -TERM $p; wait $p"""
    let entry = fs.cwd()?.parent() / "bin/boxes"
    let out = env ({BOXES_DATA: data}) { run.capture --text sh -c $script $entry $number (dir / "log") }?
    assert out.status.exit_code()? == 143 and out.stderr == "boxes: terminated\n"
    assert support.succeed(data, ["jobs", "ls", "box"])?.starts_with("1  running")
    let _ = support.succeed(data, ["stop", "box"])?
  }
}

test kill_ends_the_whole_job_and_says_so {
  tempdir dir {
    let data = make(dir)?
    let number = detach(data, ["sh", "-c", "sleep 300 & echo $! >child; wait"])?
    let child = Path(support.succeed(data, ["exec", "box", "--", "pwd", "-P"])?.trim()) / "child"
    support.appears(child)?
    time.sleep(50ms)?
    let _ = support.succeed(data, ["jobs", "kill", "box", number])?
    assert support.succeed(data, ["jobs", "ls", "box"])?.starts_with("1  killed 143  ")
    support.disappears(child)?
    let _ = support.succeed(data, ["jobs", "kill", "box", number])?
    let ended = detach(data, ["true"])?
    assert support.boxes(data, ["jobs", "wait", "box", ended])?.code == 0
    assert "is not running" in support.boxes(data, ["jobs", "kill", "box", ended])?.stderr
  }
}

test kill_waits_for_a_job_that_is_still_starting {
  tempdir dir {
    let data = make(dir)?
    let number = detach_and_wait(data, ["sleep", "300"])?
    let id = support.names(data / "environments")?[0]
    let starting = fs.lock(data / "environments" / id / "jobs" / number / "lock")?
    let entry = fs.cwd()?.parent() / "bin/boxes"
    env ({BOXES_DATA: data}) { run sh -c r""""$0" jobs kill box 1 >"$1" 2>&1 & """ $entry (dir / "kill") }?
    time.sleep(400ms)?
    assert support.succeed(data, ["jobs", "ls", "box"])? == "1  running  sleep 300\n"
    fs.unlock(starting)?
    assert support.boxes(data, ["jobs", "wait", "box", number])?.code == 143
    assert support.succeed(data, ["jobs", "ls", "box"])? == "1  killed 143  sleep 300\n" and (dir / "kill").read_text()? == ""
  }
}

test a_job_that_ignores_term_is_killed_after_the_grace_period {
  tempdir dir {
    let tmux = fs.cwd()? / ".tools/bin/tmux"
    let socket = dir / "s"
    sessions.start(tmux, socket, dir, ["sh", "-c", f"trap '' TERM; touch {dir}/ready; while :; do sleep 0.1; done"])?
    support.appears(dir / "ready")?
    let began = time.now()
    sessions.end_jobs(tmux, [socket], 300)?
    assert time.now() - began >= 300 and !sessions.alive(socket)?
  }
}

test a_background_process_that_outlives_its_job_is_killed_too {
  tempdir dir {
    let tmux = fs.cwd()? / ".tools/bin/tmux"
    let stubborn = f"trap '' TERM HUP; echo $$ >{dir}/pid; while :; do sleep 0.1; done"
    sessions.start(tmux, dir / "s", dir, ["sh", "-c", "sh -c \"$1\" & wait", "sh", stubborn])?
    support.appears(dir / "pid")?
    # The job's shell has this long to record its status.
    sessions.end_jobs(tmux, [dir / "s"], 3000)?
    assert (dir / "status").read_text()? == "143\n"
    support.disappears(dir / "pid")?
  }
}

test a_job_whose_end_was_not_recorded_is_lost {
  tempdir dir {
    let data = make(dir)?
    let number = detach(data, ["sh", "-c", "kill -KILL $PPID"])?
    let ended = support.boxes(data, ["jobs", "wait", "box", number])?
    assert ended.code == 125 and "was lost" in ended.stderr
    let listed = support.succeed(data, ["jobs", "ls", "box", "--json"])?
    assert "\"state\":\"lost\"" in listed and "\"status\":null" in listed
  }
}

test simultaneous_jobs_get_their_own_numbers {
  tempdir dir {
    let data = make(dir)?
    let numbers = range(6) |> par-map(jobs: 6) { |i| detach(data, ["sh", "-c", f"echo {i}"])? }
    assert (numbers |> sort()) == ["1", "2", "3", "4", "5", "6"]
    for number in numbers { assert support.boxes(data, ["jobs", "wait", "box", number])?.code == 0 }
  }
}

test a_stopped_environment_runs_nothing_until_started {
  tempdir dir {
    let data = make(dir)?
    let _ = detach_and_wait(data, ["sleep", "300"])?
    let _ = support.succeed(data, ["stop", "box"])?
    assert support.succeed(data, ["ls"])? == "box  stopped  native\n"
    assert support.succeed(data, ["jobs", "ls", "box"])? == "1  killed 143  sleep 300\n"
    for argv in [["exec", "box", "--", "true"], ["exec", "--detach", "box", "--", "true"]] {
      let refused = support.boxes(data, argv)?
      assert refused.code == 125 and "boxes start box" in refused.stderr
    }
    let _ = support.succeed(data, ["stop", "box"])?
    let _ = support.succeed(data, ["start", "box"])?
    let _ = support.succeed(data, ["exec", "box", "--", "true"])?
    assert detach(data, ["true"])? == "2"
  }
}

test a_killed_stop_is_finished_by_the_next_change {
  for step in ["recorded", "processes", "committed"] {
    for next in ["stop", "start"] {
      tempdir dir {
        let data = make(dir)?
        let _ = detach_and_wait(data, ["sleep", "300"])?
        support.killed_after("stop", data, step)?
        let _ = support.succeed(data, [next, "box"])?
        assert support.succeed(data, ["ls"])? == (if next == "stop" { "box  stopped  native\n" } else { "box  running  native\n" })
        assert support.succeed(data, ["jobs", "ls", "box"])? == "1  killed 143  sleep 300\n"
      }
    }
  }
}

test rm_refuses_a_running_job_unless_told_to_end_it {
  tempdir dir {
    let data = make(dir)?
    let _ = detach(data, ["sh", "-c", f"echo $$ >{dir}/pid; exec sleep 300"])?
    support.appears(dir / "pid")?
    assert "job 1 is running" in support.boxes(data, ["rm", "box"])?.stderr
    support.killed_after("rm", data, "recorded")?
    let _ = support.succeed(data, ["rm", "box"])?
    assert support.names(data / "environments")? == [] and support.names(data / "tmux")? == []
    support.disappears(dir / "pid")?
  }
}

test a_session_survives_a_lost_connection {
  tempdir dir {
    let data = make(dir)?
    assert "needs a terminal" in support.boxes(data, ["connect", "box"])?.stderr
    let root = fs.cwd()?
    let tmux = root / ".tools/bin/tmux"
    let terminal = dir / "t"
    let entry = root.parent() / "bin/boxes"
    # Another tmux provides the terminal, which also proves that connect works from inside one.
    env ({BOXES_DATA: data, HOME: dir, XDG_CONFIG_HOME: dir}) { run $tmux -S $terminal -f /dev/null new-session -d -- $entry connect box }?
    var open = false
    for _i in range(200) {
      # The socket answers before the session exists, and a connection lost by then leaves none.
      open = (run.status $tmux -S (data / "tmux" / support.names(data / "environments")?[0]) has-session).ok
      if open { break }
      time.sleep(50ms)?
    }
    assert open
    run $tmux -S $terminal kill-server
    assert "its session is open" in support.boxes(data, ["rm", "box"])?.stderr
    let _ = support.succeed(data, ["stop", "box"])?
    let _ = support.succeed(data, ["rm", "box"])?
  }
}

test a_database_from_before_jobs_is_upgraded {
  tempdir dir {
    let data = make(dir)?
    with db = sqlite.open(data / "state.sqlite")? {
      for statement in [
        "DROP TABLE jobs", "DROP TABLE snapshots", "DROP TABLE claims", "DROP TABLE operations", "DROP TABLE receipts", "DROP TABLE receipt_totals",
        "CREATE TABLE operations (id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('new', 'rm')), name TEXT NOT NULL, environment_id TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')), started_ms INTEGER NOT NULL, finished_ms INTEGER)",
        "CREATE UNIQUE INDEX one_open_operation ON operations (name) WHERE result IS NULL",
        "INSERT INTO operations VALUES ('a', 'new', 'box', 'b', 'done', 1, 2)",
        "INSERT INTO operations SELECT 'c', 'rm', name, id, NULL, 1, NULL FROM environments",
        "PRAGMA user_version = 1",
      ] { let _ = db.execute(statement)? }
    }?
    let before = (data / "state.sqlite").read_bytes()?
    assert support.succeed(data, ["jobs", "ls", "box"])? == "" and support.succeed(data, ["snapshot", "ls"])? == ""
    assert support.succeed(data, ["ls"])? == "box  running  native  (rm interrupted)\n"
    assert (data / "state.sqlite").read_bytes()? == before
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let number = detach(data, ["true"])?
    assert support.boxes(data, ["jobs", "wait", "box", number])?.code == 0
    let _ = support.succeed(data, ["stop", "box"])?
  }
}
