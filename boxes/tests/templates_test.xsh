use engine
use templates

# No engine is there, so containers cannot run.
let PROGRAMS = engine.Programs(git: p".tools/bin/git", tmux: p".tools/bin/tmux", ctrs: p"/nonexistent/ctrs", boxes: p"/nonexistent/boxes")
const DIGEST = "294b683cb724975bec92580e1e685676bd4b50bda910ddb8c51d4cabeaec77e6"

proc nothing(step: Str) -> Result[Unit, Error] {
  Ok()
}

proc refusal(outcome: Result[Unit, Error]) -> Str {
  match outcome {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test isolation_is_never_weakened {
  tempdir dir {
    let data = engine.DataDirectory(path: dir / "data", explicit: false)
    for isolation in ["container", "vm"] {
      let rest = if isolation == "container" { f"image = \"alpine@sha256:{DIGEST}\"\nmemory = \"1g\"\ncpus = 1\n" } else { "" }
      (dir / "strict.toml").write(f"isolation = \"{isolation}\"\n{rest}")?
      let strict = templates.load(dir, "strict")?
      let message = refusal(engine.create(data, "box", strict, PROGRAMS, engine.new_id()?, nothing))?
      assert f"requires {isolation} isolation" in message
    }
    assert !data.path.exists()?
  }
}

test the_default_data_directory_is_made_on_first_use {
  tempdir dir {
    let data = engine.DataDirectory(path: dir / "share/boxes", explicit: false)
    (dir / "open.toml").write("isolation = \"native\"\n")?
    # As if the first use was killed before it finished.
    data.path.mkdir(parents: true)?
    assert engine.environments(data)?.is_empty()
    engine.create(data, "box", templates.load(dir, "open")?, PROGRAMS, engine.new_id()?, nothing)?
    assert engine.environments(data)?.len() == 1
  }
}

test a_template_must_be_complete_and_understood {
  tempdir dir {
    for body in ["", "isolation = \"none\"\n", "isolation = \"native\"\nimage = \"x\"\n", "isolation = \"container\"\n", "isolation = \"container\"\nimage = \"alpine:3\"\n", "isolation = \"native\"\nroot = true\n", "not toml"] {
      (dir / "bad.toml").write(body)?
      assert templates.load(dir, "bad") is Err(_)
    }
    assert templates.load(dir, "absent") is Err(_)
    assert templates.load(dir, "../bad") is Err(_)
  }
}

test a_container_must_state_what_it_may_use {
  tempdir dir {
    let rest = f"isolation = \"container\"\nimage = \"alpine@sha256:{DIGEST}\"\n"
    for budget in ["", "memory = \"4g\"\n", "cpus = 4\n", "memory = \"4\"\ncpus = 4\n", "memory = \"0g\"\ncpus = 4\n", "memory = \"4g\"\ncpus = 0\n", "memory = \"4g\"\ncpus = \"4\"\n"] {
      (dir / "bad.toml").write(rest + budget)?
      assert templates.load(dir, "bad") is Err(_)
      assert budget == "" or templates.parse_kept("bad", rest + budget) is Err(_)
    }
    (dir / "native.toml").write("isolation = \"native\"\nmemory = \"4g\"\ncpus = 4\n")?
    assert templates.load(dir, "native") is Err(_)
    (dir / "large.toml").write(rest + "memory = \"12g\"\ncpus = 16\n")?
    assert templates.load(dir, "large")?.container?.budget == templates.Budget(memory: "12g", cpus: 16)
    assert templates.parse_kept("older", rest)?.container?.budget == templates.Budget(memory: "4g", cpus: 4)
    assert templates.load(p"templates", "container")?.container?.budget == templates.Budget(memory: "4g", cpus: 4)
  }
}

test names_cannot_leave_the_data_directory {
  for name in ["", ".", "..", "a/b", "-x", "A", "a b", "abcdefghijabcdefghijabcdefghijabcdefghijk"] {
    assert !templates.valid_name(name)
  }
  assert templates.valid_name("xsh-2")
}
