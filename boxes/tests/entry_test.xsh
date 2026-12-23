type Outcome = {code: Int, stdout: Str, stderr: Str}
type Summary = {schema: Int, ok: Bool}

proc boxes(argv: List[Str]) -> Result[Outcome, Error] {
  let entry = fs.cwd()?.parent() / "bin/boxes"
  let out = run.capture --text $entry @argv
  Ok(Outcome(code: out.status.exit_code()?, stdout: out.stdout, stderr: out.stderr))
}

test help_goes_to_stdout_and_usage_errors_to_stderr {
  let help = boxes(["--help"])?
  assert help.code == 0 and help.stderr == "" and help.stdout.starts_with("usage: boxes")
  assert boxes([])?.stdout == help.stdout
  let refused = boxes(["frobnicate"])?
  assert refused.code == 2 and refused.stdout == "" and "boxes -h" in refused.stderr
}

test a_redirected_version_is_one_stable_line {
  let out = boxes(["--version"])?
  assert out.code == 0 and out.stderr == "" and out.stdout == "boxes 0.4.0\n"
}

test doctor_json_is_one_document {
  let out = boxes(["doctor", "--json"])?
  assert out.code == 0 and out.stderr == ""
  let report = json.decode(out.stdout)?.require(Summary)?
  assert report.schema == 1 and report.ok
}

test iac_buildlib_and_the_tests_use_one_xsh {
  let root = fs.cwd()?
  let pinned = (root.parent() / "bootstrap/xsh.lock").read_text()?
  assert (root / "bootstrap/buildlib-tasks.lock").read_text()?.starts_with(pinned)
  let revisions = [line.split(" ")[-1] for line in pinned.lines() + (root.parent() / "bootstrap/xsht.lock").read_text()?.lines()]
  assert revisions.len() == 6 and set.from(revisions).len() == 1
}
