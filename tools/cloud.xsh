##! Change disposable Google Cloud resources to match a declaration. An experiment; see docs/cloud-engine.md.

use lib.cloud
use lib.cloud_google

const USAGE = """usage: cloud.xsh plan|apply|settle|show DECLARATION STATE_DIRECTORY

  plan    show what would change, and save that plan in the state directory
  apply   carry out exactly the saved plan; refuses if anything has changed since
  settle  find out what became of an interrupted change, and finish it
  show    print the recorded state

Only resources named iac-trial-... can be changed. GOOGLE_OAUTH_ACCESS_TOKEN holds the access token.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud.xsh -- plan tests/fixtures/cloud/trial.toml .work/cloud"""

proc nothing(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

proc perform(action: Str, source: Path, directory: Path) -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let wanted = cloud.declared(schema, source.read_text()?)?
  let world = cloud.World(call: cloud_google.call, pause: cloud_google.pause, after: nothing)
  let saved = directory / "plan.json"
  match action {
    "plan" => {
      let found = cloud.plan(world, schema, wanted, cloud.load(directory, wanted.project)?)?
      directory.mkdir(parents: true)?
      saved.write_atomic(json.encode(found, pretty: true)? + "\n")?
      print (cloud.render(found))
    }
    "apply" => {
      if !saved.exists()? { return Err(cloud.CloudError.Stale("there is no saved plan; run plan first")) }
      let reviewed = json.decode(saved.read_text()?)?.require(cloud.Plan)?
      cloud.apply(world, schema, wanted, directory, reviewed)?
      saved.remove()?
      print f"{reviewed.steps.len()} changes made"
    }
    "settle" => { print (if cloud.settle(world, schema, directory, wanted.project)? { "finished the interrupted change" } else { "nothing was interrupted" }) }
    else => { print (json.encode(cloud.load(directory, wanted.project)?, pretty: true)?) }
  }
  Ok()
}

if args.len() != 3 or args[0] not in ["plan", "apply", "settle", "show"] {
  eprint (USAGE)
  exit 2
}
if let Err(failure) = perform(args[0], Path(args[1]), Path(args[2])) {
  eprint f"cloud: {failure.message}"
  exit 1
}
