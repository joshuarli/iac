##! Hosted-gate preparation steps: jaq, siblings, versions.

use lib.workflow

const SETTINGS = ["RUNNER_TEMP", "GITHUB_PATH", "GITHUB_ENV", "JAQ_VERSION", "JAQ_RELEASE", "JAQ_SHA256_X86_64", "JAQ_SHA256_AARCH64", "IAC_HOSTED_PUBLIC_ONLY"]
const FIXTURE = "tests/fixtures/delegation/integration.toml"

proc snapshot() [env] -> Map[Str] {
  var found: Map[Str] = {}
  for name in SETTINGS {
    match env.get(name) {
      Ok(value) => {
        found[name] = value
      }
      Err(_) => {}
    }
  }
  found
}

proc machine() [process, error] -> Str {
  match try run.capture --text uname -m {
    Ok(seen) => seen.stdout.trim()
    Err(_) => ""
  }
}

proc install(environment: Map[Str]) [fs, process, time, error] -> Result[Unit, workflow.WorkflowError] {
  let runner_temp = workflow.py_path(workflow.setting(environment, "RUNNER_TEMP")?)
  let binary = workflow.install_jaq(environment, runner_temp, machine(), workflow.JAQ_RELEASES, workflow.curl())?
  let target = workflow.py_path(workflow.setting(environment, "GITHUB_PATH")?)
  workflow.append_path(target, workflow.py_parent(binary))?
  print f"jaq: {binary}"
  Ok()
}

proc siblings(environment: Map[Str]) [fs, process, error] -> Result[Unit, workflow.WorkflowError] {
  let runner_temp = workflow.py_path(workflow.setting(environment, "RUNNER_TEMP")?)
  let public_only = (environment.get("IAC_HOSTED_PUBLIC_ONLY") ?? "") == "1"
  let exported = workflow.checkout_siblings(FIXTURE, workflow.py_join(runner_temp, "siblings"), ["git"], public_only)?
  if public_only {
    print "::notice::Private Discover checkout not available to the hosted gate"
  }
  workflow.append_env(workflow.py_path(workflow.setting(environment, "GITHUB_ENV")?), exported)?
  for entry in exported {
    print f"{entry.name}: {entry.value}"
  }
  Ok()
}

proc versions() [env, process, error] -> Result[Unit, workflow.WorkflowError] {
  let python = env.get("PYTHON") ?? "python3"
  for line in workflow.report_versions(python, machine())? {
    print $line
  }
  Ok()
}

proc main(...argv: List[Str]) [env, fs, io, process, time, error] {
  if argv.len() != 1 or argv[0] not in ["jaq", "siblings", "versions"] {
    eprint $workflow.USAGE
    exit 2
  }
  let environment = snapshot()
  let outcome = match argv[0] {
    "jaq" => install(environment)
    "siblings" => siblings(environment)
    else => versions()
  }
  match outcome {
    Ok(_) => exit 0
    Err(failure) => {
      eprint f"prepare: {failure.message}"
      exit 1
    }
  }
}
