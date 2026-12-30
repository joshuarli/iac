use engine
use support

const ID = "0123456789abcdef"

proc once(data: Path, id: Str, argv: List[Str]) -> Result[Str, Error] {
  let first = support.succeed(data, ["--operation", id] + argv)?
  let second = support.succeed(data, ["--operation", id] + argv)?
  if first != second { test.fail(f"{argv.join(" ")} printed {first} and then {second}") }
  Ok(first)
}

test repeating_an_operation_returns_its_result_and_acts_once {
  tempdir dir {
    let data = support.data_directory(dir)?
    let full = support.copy_flags(dir)?
    let _ = once(data, "a000000000000001", ["new", "box", "--template", "native"])?
    assert once(data, "a000000000000002", ["fork", "box", "--count", "11"] + full)?.lines()[-1] == "box-11"
    assert support.names(data / "environments")?.len() == 12
    let _ = once(data, "a000000000000003", ["snapshot", "save", "box", "--name", "s"] + full)?
    let _ = once(data, "a000000000000004", ["new", "copy", "--snapshot", "s"] + full)?
    let _ = once(data, "a000000000000005", ["snapshot", "rm", "s"])?
    assert once(data, "a000000000000006", ["exec", "--detach", "box", "--", "sleep", "300"])? == "1\n"
    assert support.succeed(data, ["jobs", "ls", "box"])?.lines().len() == 1
    let _ = once(data, "a000000000000007", ["stop", "box"])?
    let _ = once(data, "a000000000000008", ["rm", "box"])?
    assert support.names(data / "locks")? == []
    # An ID used by mistake for another command does not make that command do nothing.
    let _ = support.succeed(data, ["--operation", "a000000000000008", "rm", "copy"])?
    assert "copy" not in support.succeed(data, ["ls"])?
  }
}

test a_killed_operation_is_carried_out_by_repeating_it {
  for step in ["recorded", "files", "uncommitted", "committed"] {
    tempdir dir {
      let data = support.data_directory(dir)?
      let _ = support.succeed(data, ["new", "box", "--template", "native"])?
      let command = ["fork", "box", "--count", "6"] + support.copy_flags(dir)?
      support.signalled_after("fork", data, step, "KILL", engine.operation_id(ID, command)?)?
      let repeated = support.succeed(data, ["--operation", ID] + command)?
      assert repeated.lines().len() == 6 and support.names(data / "environments")?.len() == 7
    }
  }
  for step in ["recorded", "files", "committed"] {
    tempdir dir {
      let data = support.data_directory(dir)?
      let _ = support.succeed(data, ["new", "box", "--template", "native"])?
      support.signalled_after("rm", data, step, "KILL", engine.operation_id(ID, ["rm", "box"])?)?
      let _ = support.succeed(data, ["--operation", ID, "rm", "box"])?
      assert support.names(data / "environments")? == []
    }
  }
}

test simultaneous_repetitions_act_once {
  tempdir dir {
    let data = support.data_directory(dir)?
    let full = support.copy_flags(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let forks = range(6) |> par-map(jobs: 6) { |_i| support.succeed(data, ["--operation", "b000000000000001", "fork", "box", "--count", "2"] + full)? }
    assert forks == ["box-1\nbox-2\n" for _i in range(6)]
    let jobs = range(6) |> par-map(jobs: 6) { |_i| support.succeed(data, ["--operation", "b000000000000002", "exec", "--detach", "box", "--", "true"])? }
    assert jobs == ["1\n" for _i in range(6)]
    let removals = range(6) |> par-map(jobs: 6) { |_i| support.boxes(data, ["--operation", "b000000000000003", "rm", "box-1"])?.code }
    assert removals == [0 for _i in range(6)]
    # A command that finds the record busy at its end leaves its lock for the next change to delete.
    let _ = support.succeed(data, ["rm", "box-2"])?
    assert support.names(data / "environments")?.len() == 1 and support.names(data / "locks")? == []
  }
}

test a_repetition_that_overtakes_the_first_attempt_gets_its_result {
  tempdir dir {
    let data = support.data_directory(dir)?
    let copied = support.client(dir)?
    # Slow, so that both attempts are past looking for an earlier one before either records itself.
    let git = copied / "boxes/.tools/bin/git"
    git.remove()?
    git.write("#!/bin/sh\nsleep 0.3\n")?
    git.chmod(0o755)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let _ = support.succeed(data, ["exec", "box", "--", "mkdir", ".git"])?
    let entry = copied / "bin/boxes"
    let codes = env ({BOXES_DATA: data}) {
      range(3) |> par-map(jobs: 3) { |_i|
        let out = run.capture --text $entry --operation $ID rm box
        out.status.exit_code()?
      }
    }?
    assert codes == [0, 0, 0] and support.names(data / "environments")? == []
  }
}

# Repeat the operation while the first one is between two steps, as a client does that lost the connection.
proc repeat_meanwhile(step: Str) -> Result[Unit, Error] {
  if step == "files" {
    let entry = fs.cwd()?.parent() / "bin/boxes"
    let out = Path(env.get("BOXES_DATA")?).parent() / "repeated"
    run sh -c r"""(: >"$2.part"; "$0" --operation "$1" fork box --count 2 >>"$2.part"; mv "$2.part" "$2") >/dev/null 2>&1 & """ $entry $ID $out
    support.appears(Path(f"{out}.part"))?
    time.sleep(500ms)?
    if out.exists()? { test.fail("the repeated command did not wait") }
  }
  Ok()
}

test repeating_a_running_operation_waits_for_its_result {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let root = fs.cwd()?
    let programs = engine.programs_in(root / ".tools/bin")
    let directory = engine.DataDirectory(path: data, explicit: true)
    let names = env ({BOXES_DATA: data}) { engine.fork(directory, "box", engine.Numbered(2), true, programs, engine.operation_id(ID, ["fork", "box", "--count", "2"])?, repeat_meanwhile)? }?
    support.appears(dir / "repeated")?
    assert names == ["box-1", "box-2"] and (dir / "repeated").read_text()? == "box-1\nbox-2\n"
    assert support.names(data / "environments")?.len() == 3
  }
}

proc no_step(step: Str) -> Result[Unit, Error] {
  Ok()
}

proc directory(data: Path) -> engine.DataDirectory {
  engine.DataDirectory(path: data, explicit: true)
}

test rm_leaves_an_environment_that_got_the_name_while_it_checked {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let _ = support.succeed(data, ["exec", "box", "--", "mkdir", ".git"])?
    let programs = engine.programs_in(fs.cwd()? / ".tools/bin")
    let git = dir / "git"
    git.write(f"#!/bin/sh\nboxes='{fs.cwd()?.parent()}/bin/boxes'\n" + r"""[ -e "$0.ran" ] || { : >"$0.ran"; "$boxes" rm box --discard && "$boxes" new box --template native; } >/dev/null
exit 1
""")?
    git.chmod(0o755)?
    let outcome = env ({BOXES_DATA: data}) { engine.remove(directory(data), "box", false, {...programs, git: git}, engine.new_id()?, no_step) }?
    match outcome {
      Err(failure) => { assert failure.message == "another command removed box" }
      Ok(_) => { test.fail("the other environment was removed") }
    }
    assert support.succeed(data, ["ls"])? == "box  running  native\n" and support.names(data / "locks")? == []
  }
}

# As another command does that takes this one for dead.
proc undo_meanwhile(step: Str) -> Result[Unit, Error] {
  if step == "files" {
    with db = sqlite.open(Path(env.get("BOXES_DATA")?) / "state.sqlite", mode: .ReadWrite)? {
      let _ = db.execute("DELETE FROM claims")?
      let _ = db.execute("UPDATE operations SET result = 'undone', made = '', finished_ms = 1")?
    }?
  }
  Ok()
}

test an_operation_that_was_undone_while_it_ran_does_not_succeed {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let programs = engine.programs_in(fs.cwd()? / ".tools/bin")
    let outcome = env ({BOXES_DATA: data}) { engine.fork(directory(data), "box", engine.Numbered(2), true, programs, engine.new_id()?, undo_meanwhile) }?
    match outcome {
      Err(failure) => { assert "another command undid this one" in failure.message }
      Ok(_) => { test.fail("the fork was recorded") }
    }
    assert support.succeed(data, ["ls"])? == "box  running  native\n"
    assert support.names(data / "environments")?.len() == 1 and support.names(data / "locks")? == []
  }
}

test a_job_that_could_not_be_started_is_started_by_repeating_the_command {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let programs = engine.programs_in(fs.cwd()? / ".tools/bin")
    let tmux = dir / "tmux"
    tmux.write("#!/bin/sh\nexit 1\n")?
    tmux.chmod(0o755)?
    let argv = ["echo", "ran"]
    assert engine.start_job(directory(data), {...programs, tmux: tmux}, "box", argv, ID) is Err(_)
    assert support.succeed(data, ["jobs", "ls", "box"])? == ""
    assert engine.start_job(directory(data), programs, "box", argv, ID)? == 1
    assert support.boxes(data, ["jobs", "wait", "box", "1"])?.code == 0
    assert support.succeed(data, ["jobs", "logs", "box", "1"])? == "ran\n"
  }
}

test repeating_a_detached_job_after_its_environment_was_replaced_starts_nothing {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let detach = ["--operation", ID, "exec", "--detach", "box", "--", "true"]
    assert support.succeed(data, detach)? == "1\n"
    let _ = support.boxes(data, ["jobs", "wait", "box", "1"])?
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    assert support.succeed(data, detach)? == "1\n"
    assert support.succeed(data, ["jobs", "ls", "box"])? == ""
  }
}
