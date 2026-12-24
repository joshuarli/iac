use containers
use remote
use support

type Reachable = {address: Str}
type Ending = {body: Str, expected: Int}
type Checkout = {root: Path, data: Path, engine: Path}

proc setup(dir: Path) -> Result[Checkout, Error] {
  Ok(Checkout(root: support.with_engine(dir)?, data: support.data_directory(dir)?, engine: dir / "engine"))
}

proc boxes(at: Checkout, argv: List[Str]) -> Result[support.Outcome, Error] {
  support.boxes_of(at.root, at.data, argv)
}

proc succeed(at: Checkout, argv: List[Str]) -> Result[Str, Error] {
  let out = boxes(at, argv)?
  if out.code != 0 { test.fail(f"boxes {argv.join(" ")} exited {out.code}: {out.stderr}") }
  Ok(out.stdout)
}

proc make(dir: Path) -> Result[Checkout, Error] {
  let at = setup(dir)?
  let _ = succeed(at, ["new", "box", "--template", "container"])?
  Ok(at)
}

# How many containers run, without the one that each environment's container shares its budget with.
proc containers_up(at: Checkout) -> Result[Int, Error] {
  let up = support.names(at.engine / "up")?
  let budgets = [name.replace("boxes-budget-", with: "boxes-") for name in up if name.starts_with("boxes-budget-")]
  assert budgets == [name for name in up if regex.compile("^boxes-[0-9a-f]{16}$")?.matches(name)]
  Ok(up.len() - budgets.len())
}

proc calls(at: Checkout, verb: Str) -> Result[Int, Error] {
  Ok((at.engine / "calls").read_text()?.lines() |> where { |line| line.starts_with(verb) } |> count())
}

test a_host_without_an_engine_refuses_the_template {
  tempdir dir {
    let at = setup(dir)?
    (at.engine / "down").write("")?
    let down = boxes(at, ["new", "box", "--template", "container"])?
    assert down.code == 1 and "requires container isolation, which this host cannot provide: ctrs version: cannot connect" in down.stderr
    (at.root / "boxes/.tools/bin/ctrs").remove()?
    let missing = boxes(at, ["new", "box", "--template", "container"])?
    assert missing.code == 1 and "requires container isolation, which this host cannot provide: there is no " in missing.stderr
    assert succeed(at, ["ls"])? == ""
  }
}

test the_image_is_downloaded_once_and_the_container_started_when_needed {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["new", "other", "--template", "container"])?
    assert calls(at, "pull")? == 1
    let _ = succeed(at, ["ls"])?
    let _ = succeed(at, ["jobs", "ls", "box"])?
    assert json.decode(succeed(at, ["inspect", "box", "--json"])?)?.require(Reachable)?.address == ""
    assert containers_up(at)? == 0
    for _i in range(2) { let _ = succeed(at, ["exec", "box", "--", "true"])? }
    assert calls(at, "run --detach --init")? == 1 and calls(at, "run")? == 2 and containers_up(at)? == 1
    assert "isolation  container" in succeed(at, ["inspect", "box"])? and "address    172.17.0.9" in succeed(at, ["inspect", "box"])?
  }
}

# An image cannot know who will use it, and programs such as ssh refuse a user without a name.
test the_owner_has_a_name_inside {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "true"])?
    let started = [line for line in (at.engine / "calls").read_text()?.lines() if line.starts_with("run --detach --init")][0]
    let mounted = [word.split(":")[0] for word in started.split(" ") if word.ends_with(":/etc/passwd:ro") or word.ends_with(":/etc/group:ro")]
    let uid = (run.text id -u)?.trim()
    let gid = (run.text id -g)?.trim()
    assert f"boxes:x:{uid}:{gid}:" in Path(mounted[0]).read_text()?
    assert f"boxes:x:{gid}:" in Path(mounted[1]).read_text()?
  }
}

test exec_returns_the_commands_status_or_125 {
  tempdir dir {
    let at = make(dir)?
    assert boxes(at, ["exec", "box", "--", "sh", "-c", "exit 7"])?.code == 7
    let _ = succeed(at, ["exec", "box", "--", "sh", "-c", "echo $BOXES_ENVIRONMENT >made"])?
    assert succeed(at, ["exec", "box", "--", "cat", "made"])? == "box\n"
    (at.engine / "down").write("")?
    let failed = boxes(at, ["exec", "box", "--", "true"])?
    assert failed.code == 125 and "cannot connect" in failed.stderr
  }
}

test a_job_runs_inside_and_killing_it_ends_it_there {
  tempdir dir {
    let at = make(dir)?
    assert succeed(at, ["exec", "--detach", "box", "--", "sh", "-c", "echo out; exit 7"])? == "1\n"
    assert boxes(at, ["jobs", "wait", "box", "1"])?.code == 7
    assert succeed(at, ["jobs", "logs", "box", "1"])? == "out\n"
    assert "1  exited 7  sh -c echo out" in succeed(at, ["jobs", "ls", "box"])?
    let _ = succeed(at, ["exec", "--detach", "box", "--", "sh", "-c", "sleep 300 & echo $! >child; wait"])?
    let workspace = Path(succeed(at, ["exec", "box", "--", "pwd", "-P"])?.trim())
    support.appears(workspace / "child")?
    let _ = succeed(at, ["jobs", "kill", "box", "2"])?
    assert "2  killed 143  " in succeed(at, ["jobs", "ls", "box"])?
    support.disappears(workspace / "child")?
    assert containers_up(at)? == 1
  }
}

# Like Docker's client, ctrs exits 0 when a signal ends it.
test a_command_whose_client_was_interrupted_did_not_succeed {
  tempdir dir {
    let client = dir / "ctrs"
    for ending in [Ending(body: "exit 0", expected: 0), Ending(body: "exit 10", expected: 10), Ending(body: "kill -TERM $PPID; exit 0", expected: 143), Ending(body: "kill -INT $PPID; exit 0", expected: 130)] {
      client.write(f"#!/bin/sh\n{ending.body}\n")?
      client.chmod(0o755)?
      for argv in [containers.job(client, "0123456789abcdef", "box", 1, ["true"]), containers.command(client, "0123456789abcdef", "box", false, ["true"])] {
        let out = run.capture --text @argv
        assert out.status.exit_code()? == ending.expected
      }
    }
  }
}

test stop_ends_everything_in_the_container {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "--detach", "box", "--", "sleep", "300"])?
    let _ = succeed(at, ["exec", "box", "--", "touch", "kept"])?
    let _ = succeed(at, ["stop", "box"])?
    assert containers_up(at)? == 0
    assert "1  killed" in succeed(at, ["jobs", "ls", "box"])?
    assert boxes(at, ["exec", "box", "--", "true"])?.code == 125 and containers_up(at)? == 0
    let _ = succeed(at, ["start", "box"])?
    assert containers_up(at)? == 0
    assert succeed(at, ["exec", "box", "--", "ls"])? == "kept\n" and containers_up(at)? == 1
  }
}

test an_interrupted_exec_reports_the_signal_and_passes_input {
  tempdir dir {
    let at = make(dir)?
    let entry = at.root / "bin/boxes"
    let script = r""""$0" exec box -- sh -c 'echo ready; sleep 300' >"$1" </dev/null & p=$!; while [ ! -s "$1" ]; do sleep 0.05; done; kill -TERM $p; wait $p"""
    let out = env ({BOXES_DATA: at.data}) { run.capture --text sh -c $script $entry (dir / "out") }?
    assert out.status.exit_code()? == 143
    let counted = env ({BOXES_DATA: at.data}) { run.text sh -c r"""printf 'a\nb\n' | "$0" exec box -- grep -c .""" $entry }?
    assert counted == "2\n"
    let _ = succeed(at, ["stop", "box"])?
  }
}

# A command goes on running when the client that started it disappears.
test work_in_the_container_prevents_copying_and_removal {
  tempdir dir {
    let at = make(dir)?
    let flags = support.copy_flags(dir)?
    let entry = at.root / "bin/boxes"
    env ({BOXES_DATA: at.data}) { run sh -c r""""$0" exec box -- sh -c 'echo $$; exec sleep 300' >"$1" 2>/dev/null </dev/null & p=$!; while [ ! -s "$1" ]; do sleep 0.05; done; kill -KILL $p""" $entry (dir / "left") }?
    assert "box was not removed: a command is running in it. Run boxes stop box first" in boxes(at, ["rm", "box"])?.stderr
    assert "box cannot be copied: a command is running in it" in boxes(at, ["fork", "box", "--name", "two"] + flags)?.stderr
    let _ = succeed(at, ["stop", "box"])?
    support.disappears(dir / "left")?
    let _ = succeed(at, ["rm", "box"])?
  }
}

test rm_runs_git_in_a_container_too {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "git", "init", "-q"])?
    let _ = succeed(at, ["exec", "box", "--", "touch", "new"])?
    assert "it has uncommitted changes" in boxes(at, ["rm", "box"])?.stderr
    assert "/opt/boxes-git/bin/git -C /workspace" in (at.engine / "calls").read_text()?
    # Only the environment's own container is left.
    assert containers_up(at)? == 1
    let _ = succeed(at, ["exec", "box", "--", "rm", "new"])?
    let _ = succeed(at, ["rm", "box"])?
    assert containers_up(at)? == 0 and support.names(at.data / "environments")?.is_empty()
  }
}

# Git records where its untracked cache was made, and a container sees a workspace at another path than this machine does.
test rm_is_quiet_about_an_untracked_cache_made_elsewhere_and_keeps_it {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "sh", "-c", "git init -q moved && git -C moved update-index --force-untracked-cache && mv moved/.git . && rmdir moved && touch new"])?
    let index = Path(succeed(at, ["exec", "box", "--", "pwd", "-P"])?.trim()) / ".git/index"
    let recorded = index.read_bytes()?
    assert boxes(at, ["rm", "box"])?.stderr == "boxes: box was not removed: it has uncommitted changes. Save the work, or pass --discard to lose it\n"
    assert index.read_bytes()? == recorded
    index.write("broken")?
    let failed = boxes(at, ["rm", "box"])?
    assert failed.code == 1 and "index file smaller than expected" in failed.stderr
  }
}

test a_copy_has_a_container_of_its_own {
  tempdir dir {
    let at = make(dir)?
    let flags = support.copy_flags(dir)?
    let _ = succeed(at, ["exec", "box", "--", "touch", "shared"])?
    let _ = succeed(at, ["fork", "box", "--name", "two"] + flags)?
    let _ = succeed(at, ["snapshot", "save", "box", "--name", "saved"] + flags)?
    let _ = succeed(at, ["exec", "two", "--", "touch", "own"])?
    assert containers_up(at)? == 2
    assert succeed(at, ["exec", "box", "--", "ls"])? == "shared\n"
    assert succeed(at, ["exec", "two", "--", "ls"])? == "own\nshared\n"
    assert "two  running  container" in succeed(at, ["ls"])?
    (at.engine / "down").write("")?
    let refused = boxes(at, ["new", "three", "--snapshot", "saved"] + flags)?
    assert refused.code == 1 and "requires container isolation, which this host cannot provide" in refused.stderr
  }
}

test a_removal_that_the_engine_interrupted_is_finished_later {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "touch", "work"])?
    (at.engine / "down").write("")?
    assert boxes(at, ["rm", "box", "--discard"])?.code == 1
    assert "box  running  container  (rm interrupted)" in succeed(at, ["ls"])?
    assert containers_up(at)? == 1
    (at.engine / "down").remove()?
    let _ = succeed(at, ["rm", "box", "--discard"])?
    assert containers_up(at)? == 0 and support.names(at.data / "environments")?.is_empty() and succeed(at, ["ls"])? == ""
  }
}

# The owner's own tmux configuration applies, and tmux runs on this machine.
test every_window_of_a_session_is_in_the_container {
  tempdir dir {
    let at = make(dir)?
    (dir / ".tmux.conf").write(f"set -g default-command 'touch {dir}/outside; sleep 5'\n")?
    let tmux = at.root / "boxes/.tools/bin/tmux"
    let terminal = dir / "t"
    let entry = at.root / "bin/boxes"
    env ({BOXES_DATA: at.data, HOME: dir, XDG_CONFIG_HOME: dir}) { run $tmux -S $terminal -f /dev/null new-session -d -- $entry connect box }?
    let session = at.data / "tmux" / support.names(at.data / "environments")?[0]
    for opened in [1, 2] {
      for _i in range(200) {
        if calls(at, "exec --interactive --tty")? == opened { break }
        time.sleep(50ms)?
      }
      assert calls(at, "exec --interactive --tty")? == opened
      if opened == 1 { run $tmux -S $session new-window }
    }
    assert !(dir / "outside").exists()?
    run $tmux -S $terminal kill-server
    let _ = succeed(at, ["stop", "box"])?
  }
}

test simultaneous_removals_all_report_success {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "git", "init", "-q"])?
    let statuses = range(6) |> par-map(jobs: 6) { |_i| boxes(at, ["--operation", "b000000000000001", "rm", "box"])?.code }
    assert statuses == [0 for _i in range(6)]
    assert support.names(at.data / "environments")?.is_empty() and support.names(at.data / "locks")?.is_empty()
    assert containers_up(at)? == 0
  }
}

test a_command_with_limits_runs_in_a_container_of_its_own_beside_the_environments {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "touch", "shared"])?
    let out = boxes(at, ["exec", "--timeout", "60", "--max-output", "100", "box", "--", "sh", "-c", "ls; echo \"$1|$BOXES_ENVIRONMENT\"; echo err >&2; exit 7", "sh", "a  b"])?
    assert out.code == 7 and out.stdout == "shared\na  b|box\n" and out.stderr == "err\n"
    let id = support.names(at.data / "environments")?[0]
    let started = [line for line in (at.engine / "calls").read_text()?.lines() if line.starts_with("run --rm ")][0]
    assert started.starts_with(f"run --rm --interactive --name boxes-{id}-")
    assert f"--network container:boxes-{id} --user 0:0 --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add KILL --security-opt no-new-privileges --volumes-from boxes-{id} " in started
    let environment = [line for line in (at.engine / "calls").read_text()?.lines() if line.starts_with("run --detach --init")][0]
    assert " --volume /tmp " in environment
    assert containers_up(at)? == 1
  }
}

test everything_in_an_environment_shares_one_budget {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "--timeout", "60", "box", "--", "true"])?
    let id = support.names(at.data / "environments")?[0]
    let runs = [line for line in (at.engine / "calls").read_text()?.lines() if line.starts_with("run ")]
    let group = (at.engine / f"up/boxes-{id}/group").read_text()?.trim()
    assert runs.len() == 3 and regex.compile("^boxes/[0-9]{64}$")?.matches(group)
    assert runs[0].starts_with(f"run --detach --name boxes-budget-{id} --cgroup-parent boxes --memory 4g --memory-swap 4g --cpus 4 --user 0:0 --cap-drop ALL ")
    for line in [runs[1], runs[2]] { assert f" --cgroup-parent {group} " in line and " --memory " not in line }
  }
}

test nothing_starts_without_its_budget {
  tempdir dir {
    let at = make(dir)?
    (at.engine / "unready").write("")?
    let failed = boxes(at, ["exec", "box", "--", "true"])?
    assert failed.code == 125 and "the environment's limits could not be set up: mkdir: denied" in failed.stderr
    assert containers_up(at)? == 0
    (at.engine / "unready").remove()?
    let _ = succeed(at, ["exec", "box", "--", "true"])?
    let id = support.names(at.data / "environments")?[0]
    (at.engine / f"up/boxes-{id}/group").write("\n")?
    let older = boxes(at, ["exec", "--timeout", "60", "box", "--", "true"])?
    assert older.code == 125 and "was started without a memory limit; run boxes stop and boxes start first" in older.stderr
  }
}

proc checks(at: Checkout) -> Result[List[Str], Error] {
  Ok([line for line in (at.engine / "calls").read_text()?.lines() if line.starts_with("run --detach --name boxes-check-")])
}

test the_check_for_unsaved_work_has_a_small_limit_of_its_own {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "git", "init", "-q"])?
    let _ = succeed(at, ["rm", "box"])?
    assert checks(at)?.len() == 1 and " --cgroup-parent boxes --memory 256m --memory-swap 256m --cpus 4 --rm --network none " in checks(at)?[0]
  }
}

test a_workspace_without_a_checkout_needs_no_container {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "touch", "new"])?
    assert "box was not removed: it has files that are not in a Git checkout" in boxes(at, ["rm", "box"])?.stderr
    let _ = succeed(at, ["exec", "box", "--", "rm", "new"])?
    let _ = succeed(at, ["rm", "box"])?
    assert checks(at)?.is_empty() and support.names(at.data / "environments")?.is_empty()
  }
}

test a_check_that_is_killed_removes_nothing {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "git", "init", "-q"])?
    (at.engine / "starved").write("")?
    let refused = boxes(at, ["rm", "box"])?
    assert refused.code == 1 and "git was killed while it looked for unsaved work" in refused.stderr
    assert support.names(at.data / "environments")?.len() == 1
  }
}

# Put a repository into the workspace without starting a container.
proc init_workspace(at: Checkout) -> Result[Unit, Error] {
  let id = support.names(at.data / "environments")?[0]
  run (at.root / "boxes/.tools/bin/git") init -q (at.data / f"environments/{id}/workspace")?
  Ok()
}

proc make_sharing(dir: Path) -> Result[Checkout, Error] {
  let at = make(dir)?
  (at.engine / "tree/agent").mkdir(parents: true)?
  Ok(at)
}

test an_environment_takes_its_budget_from_the_hosts_until_it_stops {
  tempdir dir {
    let at = make_sharing(dir)?
    let _ = succeed(at, ["exec", "--timeout", "60", "box", "--", "true"])?
    let id = support.names(at.data / "environments")?[0]
    let admissions = (at.engine / "admissions").read_text()?.lines()
    assert admissions[0].starts_with(f"--class agent --name boxes-budget-{id} --memory-max 4128M -- ")
    assert support.names(at.engine / "tree/agent")? == [f"boxes-budget-{id}"]
    let leaf = f"{at.engine}/tree/agent/boxes-budget-{id}"
    assert (at.engine / f"up/boxes-budget-{id}/group").read_text()? == f"{leaf}\n"
    assert (at.engine / f"up/boxes-{id}/group").read_text()?.starts_with(f"{leaf}/")
    let _ = succeed(at, ["exec", "box", "--", "true"])?
    let _ = succeed(at, ["exec", "box", "--", "git", "init", "-q"])?
    let _ = succeed(at, ["stop", "box"])?
    assert support.names(at.engine / "tree/agent")?.is_empty()
    let _ = succeed(at, ["rm", "box"])?
    let asked = [line for line in (at.engine / "admissions").read_text()?.lines() if line.starts_with("--class ")]
    assert asked.len() == 2 and asked[1].starts_with("--class agent --name boxes-check-") and " --memory-max 288M -- " in asked[1]
    assert support.names(at.engine / "tree/agent")?.is_empty()
  }
}

test a_host_without_room_starts_nothing_and_says_so {
  tempdir dir {
    let at = make_sharing(dir)?
    init_workspace(at)?
    (at.engine / "full").write("0")?
    for {argv, memory} in [
      {argv: ["exec", "box", "--", "true"], memory: "4g"},
      {argv: ["exec", "--detach", "box", "--", "true"], memory: "4g"},
      {argv: ["rm", "box"], memory: "256m"},
    ] {
      let refused = boxes(at, argv)?
      assert refused.code == 75 and refused.stdout == ""
      assert f"this host has no room now for a container with {memory} of memory, so nothing was started (launcher: cannot admit)" in refused.stderr
    }
    assert calls(at, "run")? == 0 and succeed(at, ["jobs", "ls", "box"])? == ""
    (at.engine / "full").remove()?
    let _ = succeed(at, ["exec", "box", "--", "true"])?
  }
}

test a_host_with_little_room_still_removes_an_environment {
  tempdir dir {
    let at = make_sharing(dir)?
    init_workspace(at)?
    (at.engine / "full").write("300")?
    assert boxes(at, ["exec", "box", "--", "true"])?.code == 75
    let _ = succeed(at, ["rm", "box"])?
    assert support.names(at.data / "environments")?.is_empty() and support.names(at.engine / "tree/agent")?.is_empty()
  }
}

test a_failed_start_gives_its_room_back {
  tempdir dir {
    let at = make_sharing(dir)?
    (at.engine / "unready").write("")?
    assert boxes(at, ["exec", "box", "--", "true"])?.code == 125
    assert support.names(at.engine / "tree/agent")?.is_empty()
  }
}

test admission_that_is_switched_off_leaves_the_environments_own_budget {
  tempdir dir {
    let at = make_sharing(dir)?
    (at.engine / "off").write("")?
    let _ = succeed(at, ["exec", "--timeout", "60", "box", "--", "true"])?
    let id = support.names(at.data / "environments")?[0]
    assert (at.engine / f"up/boxes-budget-{id}/group").read_text()? == "boxes\n"
  }
}

test limits_in_a_container_end_the_command_and_cut_its_output {
  tempdir dir {
    let at = make(dir)?
    let workspace = Path(succeed(at, ["exec", "box", "--", "pwd", "-P"])?.trim())
    let timed = boxes(at, ["exec", "--timeout", "1", "box", "--", "sh", "-c", "sleep 300 & echo $! >child; echo started; sleep 300"])?
    assert timed.code == 124 and timed.stdout == "started\n" and timed.stderr == "boxes: ended by --timeout 1\n"
    support.disappears(workspace / "child")?
    let over = boxes(at, ["exec", "--max-output", "1000", "box", "--", "sh", "-c", "echo $$ >writer; head -c 100000 /dev/zero | tr '\\0' a; sleep 300"])?
    assert over.code == 123 and over.stdout.byte_len() == 1000 and over.stderr == "boxes: ended by --max-output 1000\n"
    support.disappears(workspace / "writer")?
    let exact = boxes(at, ["exec", "--max-output", "1000", "box", "--", "sh", "-c", "head -c 1000 /dev/zero | tr '\\0' a"])?
    assert exact.code == 0 and exact.stdout.byte_len() == 1000 and exact.stderr == ""
    assert containers_up(at)? == 1
  }
}

# Here a session of its own takes a process out of the container: it holds the output open where nothing ends it.
test a_command_with_limits_ends_although_a_process_outside_holds_its_output {
  tempdir dir {
    let at = make(dir)?
    let workspace = Path(succeed(at, ["exec", "box", "--", "pwd", "-P"])?.trim())
    let helper = dir / "apart.xsh"
    helper.write(r"""let child = spawn process.command_argv("/bin/sleep", ["/bin/sleep", "300"], new_session: true)?
Path(args[0]).write(f"{child.pid}")?
let _ = process.wait_timeout([child], 600s)?
""")?
    let xsh = (fs.cwd()? / ".tools/bin/xsh").resolve()?
    defer { if let Ok(pid) = (workspace / "apart").read_text() { let _ = process.kill(pid.parse_int() ?? 0, "KILL") } }
    let began = time.monotonic()?
    let out = boxes(at, ["exec", "--timeout", "60", "box", "--", "sh", "-c", "\"$0\" \"$1\" \"$PWD/apart\" & sleep 1; echo done", xsh.display(), helper.display()])?
    assert out.code == 0 and out.stdout == "done\n"
    assert time.monotonic()? - began < 20000000000
    assert (workspace / "apart").read_text()? != ""
  }
}

test a_command_with_limits_that_starts_while_stop_removes_the_container_ends_too {
  tempdir dir {
    let at = make(dir)?
    let _ = succeed(at, ["exec", "box", "--", "true"])?
    (at.engine / "racing").write("")?
    let _ = succeed(at, ["stop", "box"])?
    assert containers_up(at)? == 0
    support.disappears(at.engine / "late")?
  }
}

test a_command_with_limits_keeps_its_environment_busy_until_stop_ends_it {
  tempdir dir {
    let at = make(dir)?
    let flags = support.copy_flags(dir)?
    let entry = at.root / "bin/boxes"
    env ({BOXES_DATA: at.data}) { run sh -c r""""$0" exec --max-output 100 box -- sh -c 'echo $$ >"$1"; exec sleep 300' sh "$1" >/dev/null 2>&1 </dev/null &""" $entry (dir / "left") }?
    support.appears(dir / "left")?
    for _i in range(200) {
      if (dir / "left").read_text()? != "" { break }
      time.sleep(50ms)?
    }
    assert "box was not removed: a command is running in it. Run boxes stop box first" in boxes(at, ["rm", "box"])?.stderr
    assert "box cannot be copied: a command is running in it" in boxes(at, ["fork", "box", "--name", "two"] + flags)?.stderr
    let _ = succeed(at, ["stop", "box"])?
    support.disappears(dir / "left")?
    assert containers_up(at)? == 0
    let _ = succeed(at, ["rm", "box"])?
  }
}

test a_tunnel_leads_to_the_container {
  let words = remote.tunnel(p"/ssh", "far", 8080, "172.17.0.9", 3000)
  assert "127.0.0.1:8080:172.17.0.9:3000" in words
}
