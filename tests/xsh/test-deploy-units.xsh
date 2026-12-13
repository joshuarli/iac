# The payload staged by tools/deploy-units.sh, driven with a fake bin/iac that records what package received.

pure fake_iac() -> Str {
  [
  "#!/bin/sh",
  "set -eu",
  "command=$1",
  "shift",
  "if [ \"$command\" = package ]; then",
  "  while [ $# -gt 0 ]; do",
  "    case \"$1\" in",
  "      --tree) tree=$2; shift ;;",
  "      --executable) executable=$2; shift ;;",
  "    esac",
  "    shift",
  "  done",
  "  rm -rf \"$RECORD\"",
  "  mkdir -p \"$RECORD\"",
  "  cp -R \"$tree\" \"$RECORD/tree\"",
  "  printf '%s' \"$executable\" > \"$RECORD/executable\"",
  "fi",
  "",
  ].join("\n")
}

# A repository holding the script and the fake iac, initialised and not yet committed.
proc fixture(dir: Path) [env, fs, process, error] -> Result[Path] {
  let repo = fp"{dir}/repo"
  fp"{repo}/tools".mkdir(parents: true)?
  fp"{repo}/bin".mkdir()?
  fp"tools/deploy-units.sh".copy(to: fp"{repo}/tools/deploy-units.sh")?
  fp"{repo}/bin/iac".write(fake_iac(), mode: 0o755)?
  git(repo, ["init", "-q"])?
  Ok(repo)
}

proc git(repo: Path, argv: List[Str]) [env, fs, process, error] -> Result[Unit] {
  env ({GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null"}) {
    run git -c user.name=t -c "user.email=t@example.invalid" -c commit.gpgsign=false -C $repo @argv
  }
  Ok()
}

proc commit(repo: Path) [env, fs, process, error] -> Result[Unit] {
  git(repo, ["add", "-A"])?
  git(repo, ["commit", "-q", "-m", "fixture"])?
  Ok()
}

type Ran = {code: Int, stderr: Str}

# Run the script for target in repo; the fake iac records its package call under record.
proc run_script(repo: Path, record: Path, target: Str) [env, fs, process, error] -> Result[Ran] {
  let script = fp"{repo}/tools/deploy-units.sh"
  let out = run.capture --text GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null RECORD=$record sh $script $target
  Ok(Ran(code: out.status.exit_code()?, stderr: out.stderr))
}

proc names(directory: Path) [fs, error] -> Result[List[Str]] {
  Ok([entry.name for entry in fs.children(directory)?] |> sort())
}

test the_payload_is_the_committed_bytes_not_the_working_tree { |ctx|
  let dir = test.temp_dir(ctx)?
  let repo = fixture(dir)?
  let record = fp"{dir}/record"
  let payload = fp"{repo}/trees/w/e"
  payload.mkdir(parents: true)?
  fp"{payload}/unit.sh".write("#!/bin/sh\ntrue\n", mode: 0o755)?
  fp"{repo}/.gitignore".write("ignored.txt\n")?
  commit(repo)?
  fp"{payload}/untracked.txt".write("untracked")?
  fp"{payload}/ignored.txt".write("ignored")?
  let result = run_script(repo, record, "w:e")?
  assert result.code == 0, result.stderr
  assert names(fp"{record}/tree")? == ["REVISION", "marker", "unit.sh"]
  let unit = [entry for entry in fs.children(fp"{record}/tree")? if entry.name == "unit.sh"]
  assert unit[0].owner_executable
  assert fp"{record}/executable".read_text()? == "marker"
}

test an_executable_named_for_the_environment_is_the_entry { |ctx|
  let dir = test.temp_dir(ctx)?
  let repo = fixture(dir)?
  let record = fp"{dir}/record"
  let payload = fp"{repo}/trees/w/e"
  payload.mkdir(parents: true)?
  fp"{payload}/e".write("#!/bin/sh\ntrue\n", mode: 0o755)?
  commit(repo)?
  let result = run_script(repo, record, "w:e")?
  assert result.code == 0, result.stderr
  assert fp"{record}/executable".read_text()? == "e"
}

test a_record_without_a_committed_payload_gets_a_marker { |ctx|
  let dir = test.temp_dir(ctx)?
  let repo = fixture(dir)?
  let record = fp"{dir}/record"
  fp"{repo}/README".write("x")?
  commit(repo)?
  let stray = fp"{repo}/trees/w/e"
  stray.mkdir(parents: true)?
  fp"{stray}/untracked.txt".write("untracked")?
  let result = run_script(repo, record, "w:e")?
  assert result.code == 0, result.stderr
  assert names(fp"{record}/tree")? == ["REVISION", "marker"]
}
