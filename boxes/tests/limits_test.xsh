use support

proc make(dir: Path) -> Result[Path, Error] {
  let data = support.data_directory(dir)?
  let _ = support.succeed(data, ["new", "box", "--template", "native"])?
  Ok(data)
}

pure repeated(text: Str, times: Int) -> Str {
  [text for _i in range(times)].join("")
}

proc workspace(data: Path) -> Result[Path, Error] {
  Ok(Path(support.succeed(data, ["exec", "box", "--", "pwd", "-P"])?.trim()))
}

test a_limited_command_keeps_its_status_arguments_input_and_streams {
  tempdir dir {
    let data = make(dir)?
    let out = support.boxes(data, ["exec", "--timeout", "60", "--max-output", "100", "box", "--", "sh", "-c", "echo \"$1|$BOXES_ENVIRONMENT\"; echo err >&2; exit 7", "sh", "a  b"])?
    assert out.code == 7 and out.stdout == "a  b|box\n" and out.stderr == "err\n"
    let entry = fs.cwd()?.parent() / "bin/boxes"
    let counted = env ({BOXES_DATA: data}) { run.text sh -c r"""printf 'a\nb\n' | "$0" exec --timeout 60 box -- grep -c .""" $entry }?
    assert counted == "2\n"
    let missing = support.boxes(data, ["exec", "--timeout", "60", "box", "--", "no-such-program"])?
    assert missing.code == 127 and "boxes: exec: no-such-program" in missing.stderr
  }
}

test the_time_limit_ends_the_command_and_what_it_started {
  tempdir dir {
    let data = make(dir)?
    let began = time.monotonic()?
    let out = support.boxes(data, ["exec", "--timeout", "1", "box", "--", "sh", "-c", "sleep 300 & echo $! >child; echo started; sleep 300"])?
    assert out.code == 124 and out.stdout == "started\n" and out.stderr == "boxes: ended by --timeout 1\n"
    assert time.monotonic()? - began < 20000000000
    support.disappears(workspace(data)? / "child")?
  }
}

test output_beyond_the_limit_ends_the_command_and_is_not_passed_on {
  tempdir dir {
    let data = make(dir)?
    let exact = support.boxes(data, ["exec", "--max-output", "1000", "box", "--", "sh", "-c", "head -c 1000 /dev/zero | tr '\\0' a"])?
    assert exact.code == 0 and exact.stdout == repeated("a", 1000) and exact.stderr == ""
    let over = support.boxes(data, ["exec", "--max-output", "1000", "box", "--", "sh", "-c", "echo $$ >writer; head -c 1001 /dev/zero | tr '\\0' a; sleep 300"])?
    assert over.code == 123 and over.stdout == repeated("a", 1000) and over.stderr == "boxes: ended by --max-output 1000\n"
    support.disappears(workspace(data)? / "writer")?
    let errors = support.boxes(data, ["exec", "--max-output", "10", "box", "--", "sh", "-c", "echo out; head -c 100000 /dev/zero | tr '\\0' e >&2; sleep 300"])?
    assert errors.code == 123 and errors.stdout == "out\n" and errors.stderr == repeated("e", 10) + "boxes: ended by --max-output 10\n"
  }
}

test what_the_command_leaves_running_ends_with_it {
  tempdir dir {
    let data = make(dir)?
    let began = time.monotonic()?
    let out = support.boxes(data, ["exec", "--max-output", "100", "box", "--", "sh", "-c", "sleep 300 & echo $! >child; (sleep 301 &) ; echo done"])?
    assert out.code == 0 and out.stdout == "done\n"
    assert time.monotonic()? - began < 20000000000
    support.disappears(workspace(data)? / "child")?
  }
}

# A command that sh starts in the background ignores SIGINT, so interrupting the command alone would leave it.
test an_interrupted_command_ends_what_it_started {
  tempdir dir {
    let data = make(dir)?
    let place = workspace(data)?
    let entry = (fs.cwd()?.parent() / "bin/boxes").display()
    let code = env ({BOXES_DATA: data}) {
      let started = spawn process.command_argv(entry, [entry, "exec", "--timeout", "60", "box", "--", "sh", "-c", "sleep 300 & echo $! >child; sleep 300"], stdout: dir / "out", stderr: dir / "errors")?
      support.appears(place / "child")?
      process.kill(started.pid, "INT")?
      let ended = process.wait_timeout([started], 30s)?
      if let found = ended { found.status.shell_code()? } else { -1 }
    }?
    assert code == 130
    support.disappears(place / "child")?
  }
}

# Like env -i setsid: the process leaves the command's group and session, and keeps none of its variables.
test a_process_in_a_session_of_its_own_without_variables_ends_while_its_parent_runs {
  tempdir dir {
    let data = make(dir)?
    let helper = dir / "apart.xsh"
    helper.write(r"""let child = spawn process.command_argv("/bin/sleep", ["/bin/sleep", "300"], new_session: true)?
Path(args[0]).write(f"{child.pid} {process.session_id(child.pid)?} {env.get("BOXES_ENVIRONMENT") ?? "none"}")?
let _ = process.wait_timeout([child], 600s)?
""")?
    let xsh = (fs.cwd()? / ".tools/bin/xsh").resolve()?
    let out = support.boxes(data, ["exec", "--timeout", "2", "box", "--", "sh", "-c", "env -i \"$0\" \"$1\" \"$PWD/apart\" & sleep 300", xsh.display(), helper.display()])?
    assert out.code == 124
    let seen = (workspace(data)? / "apart").read_text()?.split(" ")
    assert seen[0] == seen[1] and seen[2] == "none"
    (dir / "child").write(seen[0])?
    support.disappears(dir / "child")?
  }
}
