use support

proc git(argv: List[Str]) -> Result[Unit, Error] {
  let program = fs.cwd()? / ".tools/bin/git"
  let words = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + argv
  run $program @words
  Ok()
}

# The files of a data directory but its record, which SQLite folds its log into when the first command opens it after a crash.
proc snapshot(directory: Path) -> Result[List[Str], Error] {
  Ok(fs.walk(directory, gitignore: false, hidden: true)? |> where { |entry| !entry.path.name().starts_with("state.sqlite") } |> map { |entry| if entry.kind == "file" { f"{entry.path} {hash.sha256(entry.path.read_bytes()?).hex()}" } else { entry.path.display() } } |> sort())
}

# Every row of every table of the record.
proc records(data: Path) -> Result[List[Any], Error] {
  var all: List[Any] = []
  with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
    for table in ["claims", "environments", "jobs", "operations", "snapshots"] {
      all += [db.query(f"SELECT * FROM {table} ORDER BY 1")?.rows]
    }
  }?
  Ok(all)
}

test an_environment_is_made_used_and_removed {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    assert support.succeed(data, ["ls"])? == "box  running  native\n"
    let _ = support.succeed(data, ["exec", "box", "--", "touch", "here"])?
    assert support.succeed(data, ["exec", "box", "--", "ls"])? == "here\n"
    let again = support.boxes(data, ["new", "box", "--template", "native"])?
    assert again.code == 1 and "already exists" in again.stderr
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    assert support.succeed(data, ["ls"])? == ""
    assert support.names(data / "environments")? == [] and support.names(data / "locks")? == []
  }
}

test a_killed_new_is_undone_or_complete {
  for step in ["recorded", "files", "uncommitted", "committed"] {
    tempdir dir {
      let data = support.data_directory(dir)?
      support.killed_after("new", data, step)?
      let repeated = support.boxes(data, ["new", "box", "--template", "native"])?
      assert repeated.code == (if step == "committed" { 1 } else { 0 })
      assert support.succeed(data, ["ls"])? == "box  running  native\n"
      assert support.names(data / "environments")?.len() == 1
      let _ = support.succeed(data, ["exec", "box", "--", "true"])?
    }
  }
}

test a_killed_rm_is_finished_by_repeating_it {
  for step in ["recorded", "files"] {
    tempdir dir {
      let data = support.data_directory(dir)?
      let _ = support.succeed(data, ["new", "box", "--template", "native"])?
      let _ = support.succeed(data, ["exec", "box", "--", "touch", "work"])?
      support.killed_after("rm", data, step)?
      assert support.succeed(data, ["ls"])? == "box  running  native  (rm interrupted)\n"
      assert support.boxes(data, ["exec", "box", "--", "true"])?.code == 125
      let _ = support.succeed(data, ["rm", "box"])?
      assert support.succeed(data, ["ls"])? == "" and support.names(data / "environments")? == []
    }
  }
}

test a_finished_rm_killed_before_it_exits_leaves_nothing_to_settle {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    support.killed_after("rm", data, "committed")?
    assert support.succeed(data, ["ls"])? == ""
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    assert support.names(data / "environments")?.len() == 1 and support.names(data / "locks")? == []
  }
}

test exec_blames_boxes_when_the_workspace_is_gone {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    Path(support.succeed(data, ["exec", "box", "--", "pwd", "-P"])?.trim()).remove()?
    assert support.boxes(data, ["exec", "box", "--", "true"])?.code == 125
  }
}

test a_name_is_reusable_after_an_interrupted_rm {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let _ = support.succeed(data, ["exec", "box", "--", "touch", "old"])?
    support.killed_after("rm", data, "recorded")?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    assert support.succeed(data, ["exec", "box", "--", "ls"])? == "" and support.names(data / "environments")?.len() == 1
  }
}

test simultaneous_new_commands_make_one_environment {
  tempdir dir {
    let data = support.data_directory(dir)?
    let codes = range(8) |> par-map(jobs: 8) { |_i| support.boxes(data, ["new", "box", "--template", "native"])?.code }
    assert (codes |> sort()) == [0, 1, 1, 1, 1, 1, 1, 1]
    assert support.names(data / "environments")?.len() == 1 and support.names(data / "locks")? == []
    let _ = support.succeed(data, ["exec", "box", "--", "true"])?
  }
}

test a_command_waits_for_a_write_that_takes_longer_than_sqlite_does {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "other", "--template", "native"])?
    let db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)?
    db.begin(mode: .Immediate)
    let out = dir / "out"
    env ({BOXES_DATA: data}) {
      run sh -c r"""("$0" new box --template native >"$1.part" 2>&1; echo $? >>"$1.part"; mv "$1.part" "$1") >/dev/null 2>&1 &""" (fs.cwd()?.parent() / "bin/boxes") $out
    }?
    time.sleep(7s)?
    assert !out.exists()?
    db.rollback()
    support.appears(out)?
    assert out.read_text()? == "0\n"
  }
}

test commands_finish_when_another_holds_the_record_for_longer_than_sqlite_waits {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "gone", "--template", "native"])?
    let _ = support.succeed(data, ["new", "used", "--template", "native"])?
    let db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)?
    db.begin(mode: .Exclusive)
    # Each starts with the name of its output file.
    let commands = [
      ["ls", "ls"], ["rm", "rm", "gone", "--discard"], ["exec", "exec", "used", "--", "true"],
      ["new", "new", "fresh", "--template", "native"],
    ]
    for words in commands {
      let name = words[0]
      let argv = words[1..]
      env ({BOXES_DATA: data}) {
        run sh -c r"""(out=$1; shift; "$0" "$@" >"$out.part" 2>&1; echo $? >>"$out.part"; mv "$out.part" "$out") >/dev/null 2>&1 &""" (fs.cwd()?.parent() / "bin/boxes") (dir / name) @argv
      }?
    }
    time.sleep(7500ms)?
    db.rollback()
    var failures: List[Str] = []
    for words in commands {
      let name = words[0]
      support.appears(dir / name)?
      let out = (dir / name).read_text()?
      if out != "0\n" and !out.ends_with("\n0\n") { failures += [f"{name}: {out.trim()}"] }
    }
    assert failures == [], failures.join("; ")
    assert support.succeed(data, ["ls"])? == "fresh  running  native\nused  running  native\n"
  }
}

test a_command_commits_while_another_reads_for_longer_than_sqlite_waits {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "used", "--template", "native"])?
    let db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)?
    db.begin()
    let _ = db.query("SELECT count(*) FROM environments")?
    let out = dir / "out"
    env ({BOXES_DATA: data}) {
      run sh -c r"""("$0" new fresh --template native >"$1.part" 2>&1; echo $? >>"$1.part"; mv "$1.part" "$1") >/dev/null 2>&1 &""" (fs.cwd()?.parent() / "bin/boxes") $out
    }?
    time.sleep(7500ms)?
    db.rollback()
    support.appears(out)?
    assert out.read_text()? == "0\n"
    assert support.succeed(data, ["ls"])? == "fresh  running  native\nused  running  native\n"
  }
}

test the_record_is_in_write_ahead_mode_with_full_syncing_and_leaves_no_log_behind {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let _ = support.succeed(data, ["ls"])?
    assert support.names(data)? == [".boxes-data", "environments", "locks", "state.sqlite", "tmux"]
    # A connection that boxes did not configure shows what a boxes command gets.
    with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
      assert db.query("PRAGMA journal_mode")?.rows[0][0] == "wal"
      assert db.query("PRAGMA synchronous")?.rows[0][0] == 2
    }?
  }
}

test rm_refuses_every_kind_of_unsaved_work {
  tempdir dir {
    let data = support.data_directory(dir)?
    let origin = dir / "origin.git"
    git(["init", "--quiet", "--bare", origin.display()])?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let work = support.succeed(data, ["exec", "box", "--", "pwd", "-P"])?.trim()
    let file = fp"{work}/file"
    file.write("1")?
    assert "not in a Git checkout" in support.boxes(data, ["rm", "box"])?.stderr
    git(["init", "--quiet", work])?
    assert "uncommitted" in support.boxes(data, ["rm", "box"])?.stderr
    git(["-C", work, "add", "file"])?
    git(["-C", work, "commit", "--quiet", "-m", "one"])?
    assert "not pushed" in support.boxes(data, ["rm", "box"])?.stderr
    git(["-C", work, "remote", "add", "origin", origin.display()])?
    git(["-C", work, "push", "--quiet", "origin", "main"])?
    file.write("2")?
    git(["-C", work, "stash", "--quiet"])?
    assert "stashed" in support.boxes(data, ["rm", "box"])?.stderr
    git(["-C", work, "stash", "drop", "--quiet"])?
    git(["-C", work, "checkout", "--quiet", "--detach"])?
    git(["-C", work, "commit", "--quiet", "--allow-empty", "-m", "detached"])?
    assert "not pushed" in support.boxes(data, ["rm", "box"])?.stderr
    git(["-C", work, "checkout", "--quiet", "main"])?
    assert file.read_text()? == "1"
    let _ = support.succeed(data, ["rm", "box"])?
  }
}

test rm_refuses_files_that_git_ignores_unless_their_directory_is_ignored {
  tempdir dir {
    let data = support.data_directory(dir)?
    let origin = dir / "origin.git"
    git(["init", "--quiet", "--bare", origin.display()])?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let work = support.succeed(data, ["exec", "box", "--", "pwd", "-P"])?.trim()
    fp"{work}/.gitignore".write("target/\n*.env\n")?
    for step in [["init", "--quiet"], ["add", ".gitignore"], ["commit", "--quiet", "-m", "one"], ["remote", "add", "origin", origin.display()], ["push", "--quiet", "origin", "main"], ["config", "status.showUntrackedFiles", "no"]] {
      git(["-C", work] + step)?
    }
    let _ = support.succeed(data, ["exec", "box", "--", "sh", "-c", "mkdir target target/deep only 'two words'; touch target/deep/x target/y.env only/a.env 'two words/b.env'"])?
    let some = support.boxes(data, ["rm", "box"])?
    assert some.code == 1 and "Git ignores these files in it: only/a.env, \"two words/b.env\". Save the work, or pass --discard to lose it" in some.stderr
    let _ = support.succeed(data, ["exec", "box", "--", "sh", "-c", "for i in 1 2 3 4 5 6 7; do touch $i.env; done"])?
    assert "1.env, 2.env, 3.env, 4.env, 5.env and 4 more" in support.boxes(data, ["rm", "box"])?.stderr
    let _ = support.succeed(data, ["exec", "box", "--", "sh", "-c", "rm *.env */*.env"])?
    let _ = support.succeed(data, ["rm", "box"])?
  }
}

test rm_removes_directories_their_owner_cannot_write {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    let _ = support.succeed(data, ["exec", "box", "--", "sh", "-c", "mkdir -p a/b && touch a/b/c && chmod 500 a/b a"])?
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    assert support.names(data / "environments")? == []
  }
}

test reading_changes_nothing {
  tempdir dir {
    let data = support.data_directory(dir)?
    assert support.succeed(data, ["ls"])? == "" and support.names(data)? == [".boxes-data"]
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    support.killed_after("rm", data, "recorded")?
    let before = snapshot(data)?
    let recorded = records(data)?
    let _ = support.succeed(data, ["ls", "--json"])?
    let _ = support.succeed(data, ["inspect", "box"])?
    assert snapshot(data)? == before and records(data)? == recorded
  }
}

test an_unmounted_data_directory_stops_every_command {
  tempdir dir {
    for argv in [["new", "box", "--template", "native"], ["ls"], ["inspect", "box"], ["rm", "box", "--discard"], ["exec", "box", "--", "true"]] {
      let refused = support.boxes(dir, argv)?
      assert refused.code == (if argv[0] == "exec" { 125 } else { 1 }) and "may not be mounted" in refused.stderr
    }
    assert support.names(dir)? == []
  }
}

test exec_passes_through_status_input_and_arguments {
  tempdir dir {
    let data = support.data_directory(dir)?
    let _ = support.succeed(data, ["new", "box", "--template", "native"])?
    assert support.boxes(data, ["exec", "box", "--", "sh", "-c", "exit 7"])?.code == 7
    assert support.boxes(data, ["exec", "box", "--", "no-such-program"])?.code == 127
    assert support.boxes(data, ["exec", "box", "--", "/etc/hosts"])?.code == 126
    assert support.boxes(data, ["exec", "missing", "--", "true"])?.code == 125
    assert support.succeed(data, ["exec", "box", "--", "printf", "%s|", "-h", "--json", "a b", "--"])? == "-h|--json|a b|--|"
    assert support.succeed(data, ["exec", "box", "--", "sh", "-c", "echo $BOXES_ENVIRONMENT"])? == "box\n"
  }
}
