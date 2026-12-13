##! Check the toolchain floors: python3 -m tools.iac.prereqs on XSH.

use lib.prereqs

proc main(...argv: List[Str]) [env, fs, io, process, time, error] {
  let python = env.get("PYTHON") ?? "python3"
  if !prereqs.on_path(python) {
    eprint f"check-prereqs: {python} is not on PATH; Python {prereqs.dotted(prereqs.PYTHON_MIN)} or newer is required"
    exit 1
  }
  match prereqs.report(python) {
    Ok(line) => print $line
    Err(failure) => {
      eprint f"check-prereqs: {failure.message}"
      exit 1
    }
  }
}
