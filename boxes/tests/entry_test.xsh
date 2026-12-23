type Outcome = {code: Int, stdout: Str, stderr: Str}
type Summary = {schema: Int, ok: Bool}
type Input = {name: Str, version: Str, program: Str}
type Lock = {inputs: List[Input]}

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

test both_runtime_locks_name_one_xsh_revision {
  let root = fs.cwd()?
  let lock = json.read(root / "sources.lock.json")?.require(Lock)?
  let bootstrap = (root / "bootstrap/buildlib-tasks.lock").read_text()?
  for item in lock.inputs {
    if item.program in ["xsh", "xsht"] { assert f" {item.version}\n" in bootstrap }
  }
}
