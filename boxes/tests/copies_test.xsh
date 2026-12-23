use copies
use engine
use support

proc make(dir: Path) -> Result[Path, Error] {
  let data = support.data_directory(dir)?
  let _ = support.succeed(data, ["new", "box", "--template", "native"])?
  Ok(data)
}

proc workspace(data: Path, name: Str) -> Result[Path, Error] {
  Ok(Path(engine.environment(engine.DataDirectory(path: data, explicit: true), name)?.workspace))
}

proc fill(data: Path, script: Str) -> Result[Unit, Error] {
  let _ = support.succeed(data, ["exec", "box", "--", "sh", "-c", script])?
  Ok()
}

# Remove the source once its files are copied but the copies are not recorded.
proc remove_source(step: Str) -> Result[Unit, Error] {
  if step == "files" { let _ = support.succeed(Path(env.get("BOXES_DATA")?), ["rm", "box", "--discard"])? }
  Ok()
}

# What a copy must preserve about everything but sockets.
proc contents(root: Path) -> Result[List[Str], Error] {
  var described: List[Str] = []
  for entry in copies.listing(root)? {
    let content = match entry.kind {
      "file" => hash.sha256(entry.path.read_bytes()?).hex()
      "symlink" => entry.path.readlink()?.display()
      else => ""
    }
    described += [f"{entry.path.relative_to(root)} {entry.kind} {if entry.kind == "symlink" { 0 } else { entry.mode }} {entry.modified_ns} {content}"]
  }
  Ok(described)
}

test a_fork_has_the_same_files_and_its_own_identity {
  tempdir dir {
    let data = make(dir)?
    fill(data, "umask 0; mkdir -p .hidden/empty locked; echo secret >.hidden/key; echo run >tool; chmod 751 tool; echo open >open; ln -s tool link; ln -s /nowhere dangling; ln open hard; mkfifo pipe; echo x >locked/file; touch -h -t 202001020304 open locked link; chmod 400 locked/file; chmod 500 locked; echo '*' >.gitignore")?
    assert support.succeed(data, ["fork", "box", "--name", "twin"] + support.copy_flags(dir)?)? == "twin\n"
    let original = workspace(data, "box")?
    let twin = workspace(data, "twin")?
    assert contents(twin)? == contents(original)?
    # Neither this fork nor its files should wait for anything but its own entries to reach the disk.
    assert copies.can_fsync(copies.listing(original)?, links: true)
    assert (twin / "hard").read_text()? == "open\n"
    assert support.succeed(data, ["exec", "twin", "--", "sh", "-c", "echo changed >open; echo $BOXES_ENVIRONMENT"])? == "twin\n"
    assert (original / "open").read_text()? == "open\n"
    assert support.succeed(data, ["ls"])? == "box  running  native\ntwin  running  native\n"
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    assert (twin / ".hidden/key").read_text()? == "secret\n"
  }
}

test a_fork_of_more_than_the_most_entries_to_fsync_has_all_of_them {
  tempdir dir {
    let data = make(dir)?
    fill(data, "mkdir d; i=0; while [ $i -lt 70 ]; do echo $i >d/$i; i=$((i + 1)); done; ln -s d/1 link")?
    assert support.succeed(data, ["fork", "box", "--name", "twin"] + support.copy_flags(dir)?)? == "twin\n"
    assert contents(workspace(data, "twin")?)? == contents(workspace(data, "box")?)?
    assert copies.listing(workspace(data, "twin")?)?.len() == 73
  }
}

proc entry_of(kind: Str, mode: Int) -> copies.Entry {
  copies.Entry(path: Path("/x"), kind:, mode:, size: 0, inode: 1, modified_ns: 0, changed_ns: 0)
}

test links_and_fifos_are_fsynced_through_their_directory_only_where_trusted {
  let own = [entry_of("dir", 0o755), entry_of("file", 0o644), entry_of("socket", 0o600)]
  let links = own + [entry_of("symlink", 0o777), entry_of("fifo", 0o600)]
  assert copies.can_fsync(own, links: false) and copies.can_fsync(own, links: true)
  assert copies.can_fsync(links, links: true) and !copies.can_fsync(links, links: false)
  assert !copies.can_fsync([entry_of("symlink", 0o777)], links: false) and !copies.can_fsync([entry_of("fifo", 0o600)], links: false)
  assert !copies.can_fsync([entry_of("file", 0o200)], links: true) and !copies.can_fsync([entry_of("dir", 0o300)], links: true)
  assert !copies.can_fsync([entry_of("block", 0o600)], links: true)
}

test fsync_writes_a_copy_with_a_dangling_link_and_a_fifo {
  tempdir dir {
    let root = dir / "from"
    root.mkdir()?
    (root / "file").write("x")?
    fs.symlink(Path("/nowhere"), root / "dangling")?
    fs.symlink(Path("file"), root / "link")?
    fs.mkfifo(root / "pipe", 0o600)?
    let entries = copies.listing(root)?
    copies.copy(root, entries, dir / "to", true)?
    copies.fsync(root, entries, dir / "to")?
    copies.sync_filesystem(dir)?
    assert (dir / "to" / "dangling").readlink()? == Path("/nowhere")
  }
}

test numbered_forks_skip_names_in_use {
  tempdir dir {
    let data = make(dir)?
    let full = support.copy_flags(dir)?
    let _ = support.succeed(data, ["new", "box-2", "--template", "native"])?
    assert support.succeed(data, ["fork", "box", "--count", "3"] + full)? == "box-1\nbox-3\nbox-4\n"
    assert "already exists" in support.boxes(data, ["fork", "box", "--name", "box-1"])?.stderr
    assert "not a valid name" in support.boxes(data, ["fork", "box", "--name", "Box"])?.stderr
    assert "there is no environment gone" in support.boxes(data, ["fork", "gone", "--count", "2"])?.stderr
    assert support.names(data / "environments")?.len() == 5 and support.names(data / "locks")? == []
  }
}

test an_interrupted_fork_of_six_leaves_none {
  for step in ["recorded", "files", "uncommitted"] {
    for repeated in [true, false] {
      tempdir dir {
        let data = make(dir)?
        fill(data, "echo work >file")?
        support.killed_after("fork", data, step)?
        assert support.succeed(data, ["ls"])? == "box  running  native\n"
        let _ = support.succeed(data, ["exec", "box", "--", "true"])?
        if repeated {
          assert support.succeed(data, ["fork", "box", "--count", "6"] + support.copy_flags(dir)?)? == "box-1\nbox-2\nbox-3\nbox-4\nbox-5\nbox-6\n"
          assert support.names(data / "environments")?.len() == 7
        } else {
          let _ = support.succeed(data, ["new", "other", "--template", "native"])?
          assert support.names(data / "environments")?.len() == 2 and support.names(data / "locks")? == []
        }
      }
    }
  }
}

test ctrl_c_undoes_a_fork_at_once_unless_it_is_complete {
  for step in ["recorded", "files", "uncommitted", "committed"] {
    tempdir dir {
      let data = make(dir)?
      fill(data, "mkdir locked; echo work >locked/file; chmod 500 locked")?
      support.signalled_after("fork", data, step, "INT", engine.new_id()?)?
      let expected = if step == "committed" { 7 } else { 1 }
      assert support.names(data / "environments")?.len() == expected and support.names(data / "locks")? == []
      assert support.succeed(data, ["ls"])?.lines().len() == expected
    }
  }
}

test a_fork_killed_after_its_record_is_complete_has_all_six {
  tempdir dir {
    let data = make(dir)?
    support.killed_after("fork", data, "committed")?
    assert support.succeed(data, ["ls"])?.lines().len() == 7
    let _ = support.succeed(data, ["exec", "box-6", "--", "true"])?
  }
}

test simultaneous_forks_get_their_own_names {
  tempdir dir {
    let data = make(dir)?
    let full = support.copy_flags(dir)?
    fill(data, "echo work >file")?
    let names = range(4) |> par-map(jobs: 4) { |_i| support.succeed(data, ["fork", "box", "--count", "2"] + full)?.trim() }
    assert (names.join("\n").lines() |> sort()) == ["box-1", "box-2", "box-3", "box-4", "box-5", "box-6", "box-7", "box-8"]
    assert support.names(data / "environments")?.len() == 9
    for name in names.join("\n").lines() { assert (workspace(data, name)? / "file").read_text()? == "work\n" }
  }
}

test a_snapshot_outlives_its_environment {
  tempdir dir {
    let data = make(dir)?
    let full = support.copy_flags(dir)?
    fill(data, "echo first >file")?
    let _ = support.succeed(data, ["snapshot", "save", "box", "--name", "good"] + full)?
    assert "snapshot good already exists" in support.boxes(data, ["snapshot", "save", "box", "--name", "good"])?.stderr
    let _ = support.succeed(data, ["rm", "box", "--discard"])?
    assert support.succeed(data, ["snapshot", "ls"])?.starts_with("good  box  20")
    let _ = support.succeed(data, ["new", "again", "--snapshot", "good"] + full)?
    assert support.succeed(data, ["exec", "again", "--", "sh", "-c", "cat file; echo second >file"])? == "first\n"
    let _ = support.succeed(data, ["new", "more", "--snapshot", "good"] + full)?
    let _ = support.succeed(data, ["snapshot", "rm", "good"])?
    assert support.succeed(data, ["exec", "more", "--", "cat", "file"])? == "first\n"
    assert support.succeed(data, ["snapshot", "ls"])? == "" and support.names(data / "snapshots")? == []
    assert "there is no snapshot good" in support.boxes(data, ["new", "late", "--snapshot", "good"])?.stderr
    assert "there is no snapshot good" in support.boxes(data, ["snapshot", "rm", "good"])?.stderr
  }
}

test an_interrupted_save_or_restore_leaves_nothing {
  for step in ["recorded", "files", "uncommitted"] {
    tempdir dir {
      let data = make(dir)?
      let full = support.copy_flags(dir)?
      support.killed_after("save", data, step)?
      assert support.succeed(data, ["snapshot", "ls"])? == ""
      let _ = support.succeed(data, ["snapshot", "save", "box", "--name", "saved"] + full)?
      assert support.names(data / "snapshots")?.len() == 1
      support.killed_after("restore", data, step)?
      assert support.succeed(data, ["ls"])? == "box  running  native\n"
      let _ = support.succeed(data, ["new", "restored", "--snapshot", "saved"] + full)?
      assert support.names(data / "environments")?.len() == 2 and support.names(data / "locks")? == []
    }
  }
}

test an_interrupted_snapshot_rm_is_finished {
  for step in ["recorded", "files"] {
    for next in [["snapshot", "rm", "saved"], ["new", "late", "--snapshot", "saved"]] {
      tempdir dir {
        let data = make(dir)?
        let _ = support.succeed(data, ["snapshot", "save", "box", "--name", "saved"] + support.copy_flags(dir)?)?
        support.killed_after("forget", data, step)?
        assert support.succeed(data, ["snapshot", "ls"])?.ends_with("  (snapshot rm interrupted)\n")
        assert support.boxes(data, next)?.code == (if next[0] == "new" { 1 } else { 0 })
        assert support.succeed(data, ["snapshot", "ls"])? == "" and support.names(data / "snapshots")? == []
        assert support.succeed(data, ["ls"])? == "box  running  native\n"
      }
    }
  }
}

test copying_refuses_while_a_job_runs_or_files_change {
  tempdir dir {
    let data = make(dir)?
    let full = support.copy_flags(dir)?
    let _ = support.succeed(data, ["exec", "--detach", "box", "--", "sleep", "300"])?
    assert "job 1 is running" in support.boxes(data, ["fork", "box", "--count", "2"])?.stderr
    assert "job 1 is running" in support.boxes(data, ["snapshot", "save", "box", "--name", "s"])?.stderr
    let _ = support.succeed(data, ["stop", "box"])?
    let file = workspace(data, "box")? / "file"
    run sh -c r"""(i=0; while [ ! -e "$1" ] && [ $i -lt 20000000 ]; do echo >>"$0" || break; i=$((i+1)); done; : >"$2") >/dev/null 2>&1 &""" $file (dir / "enough") (dir / "ended")
    # On a busy machine nothing may be written during a copy, which is then good.
    var refused = support.boxes(data, ["fork", "box", "--name", "twin"] + full)?
    for _i in range(20) {
      if refused.code != 0 { break }
      let _ = support.succeed(data, ["rm", "twin", "--discard"])?
      refused = support.boxes(data, ["fork", "box", "--name", "twin"] + full)?
    }
    (dir / "enough").write("")?
    assert refused.code == 1 and "its files changed meanwhile" in refused.stderr
    assert support.names(data / "environments")?.len() == 1 and support.names(data / "locks")? == []
    support.appears(dir / "ended")?
    let _ = support.succeed(data, ["fork", "box", "--count", "2"] + full)?
  }
}

test a_copy_is_dropped_when_its_source_goes_before_it_is_recorded {
  tempdir dir {
    let data = make(dir)?
    let root = fs.cwd()?
    let programs = engine.programs_in(root / ".tools/bin")
    let directory = engine.DataDirectory(path: data, explicit: true)
    let outcome = env ({BOXES_DATA: data}) { engine.fork(directory, "box", engine.Numbered(2), true, programs, engine.new_id()?, remove_source) }?
    match outcome {
      Err(failure) => { assert "there is no environment box" in failure.message }
      Ok(_) => { test.fail("the fork was recorded") }
    }
    assert support.succeed(data, ["ls"])? == "" and support.names(data / "environments")? == []
  }
}

test a_filesystem_that_cannot_clone_is_named_as_the_reason {
  tempdir dir {
    let data = make(dir)?
    fill(data, "echo work >file")?
    let plain = support.boxes(data, ["fork", "box", "--name", "twin"])?
    if support.copy_flags(dir)? == [] {
      assert plain.code == 0
    } else {
      assert plain.code == 1 and "--full-copy" in plain.stderr and support.names(data / "environments")?.len() == 1
    }
  }
}
