##! Compare Google Cloud resources with a declaration, and change disposable ones to match. An experiment; see docs/cloud-engine.md.

use lib.cloud
use lib.cloud_google
use lib.google_login

const USAGE = """usage: cloud.xsh plan|apply|settle|adopt|show DECLARATION STATE_DIRECTORY

  plan    show what would change, and save that plan in the state directory
  apply   carry out exactly the saved plan; refuses if anything has changed since
  settle  find out what became of an interrupted change, and finish it
  adopt   record declared resources that were not made here, or that replaced recorded ones, if they are as declared;
          prints what Google reports that the declaration leaves open; changes nothing in Google Cloud
  show    print the recorded state

Only networks and firewall rules named iac-trial-... can be changed. Access comes from GOOGLE_OAUTH_ACCESS_TOKEN if it is set,
and else from the sign-in for the declared project; see tools/cloud_login.xsh.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud.xsh -- plan tests/fixtures/cloud/trial.toml .work/cloud"""

proc nothing(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

# An access token, for this process only.
proc access_token(project: Str) -> Result[Str, Error] {
  let given = env.get_or(cloud_google.TOKEN, "")?
  if given != "" { return Ok(given) }
  google_login.access(google_login.private_place()?, project, google_login.post)
}

proc perform(action: Str, schema: Map[Any], wanted: cloud.Declaration, directory: Path) -> Result[Unit, Error] {
  let world = cloud.World(call: if action in ["apply", "settle"] { cloud_google.call } else { cloud_google.look }, pause: cloud_google.pause, after: nothing)
  let saved = directory / "plan.json"
  match action {
    "plan" => {
      let found = cloud.plan(schema, wanted, cloud.load(directory, wanted.project)?, cloud.observe(world, wanted)?)?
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
    "adopt" => { print (cloud.render_adopted(cloud.adopt(world, schema, wanted, directory)?)) }
    "settle" => { print (if cloud.settle(world, schema, directory, wanted.project)? { "finished the interrupted change" } else { "nothing was interrupted" }) }
    else => { print (json.encode(cloud.load(directory, wanted.project)?, pretty: true)?) }
  }
  Ok()
}

if args.len() != 3 or args[0] not in ["plan", "apply", "settle", "adopt", "show"] {
  eprint (USAGE)
  exit 2
}
proc with_access() -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let wanted = cloud.declared(schema, Path(args[1]).read_text()?)?
  if args[0] == "show" { return perform(args[0], schema, wanted, Path(args[2])) }
  env ({GOOGLE_OAUTH_ACCESS_TOKEN: access_token(wanted.project)?}) { perform(args[0], schema, wanted, Path(args[2]))? }
}

if let Err(failure) = with_access() {
  eprint f"cloud: {failure.message}"
  exit 1
}
