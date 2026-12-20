##! The roles with which Google lets the engine do what it needs and nothing else. See docs/cloud-engine.md.

use lib.cloud
use lib.cloud_google
use lib.cloud_role

const USAGE = """usage: cloud_role.xsh show | commands PROJECT MEMBER SERVICE_ACCOUNT | probe DECLARATION

  show      print the roles as JSON, as they are in inventory/cloud/roles.json
  commands  print the gcloud commands that make the roles in PROJECT and grant them to MEMBER, which is user:ADDRESS or
            serviceAccount:ADDRESS. SERVICE_ACCOUNT is the address of the one that instances run as. Runs nothing
  probe     ask Google what the access in use may do in the declared project and to each declared disk, image, instance,
            firewall rule and service account, and compare that with the roles. Changes nothing

For probe, access comes from GOOGLE_OAUTH_ACCESS_TOKEN if it is set, and else from the sign-in for the declared project. Asking
about the project or a service account needs a token with the scope cloud-platform.
Exit status: 0 success, 1 failure or an answer that is not as it should be, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud_role.xsh -- probe inventory/cloud/boxes.toml"""

proc perform(words: List[Str]) -> Result[Bool, Error] {
  match words[0] {
    "show" => { print (json.encode(cloud_role.roles(), pretty: true)?) }
    "commands" => { print (cloud_role.commands(words[1], words[2], words[3])?.join("\n")) }
    else => {
      let root = process.script_path()?.resolve()?.parent().parent()
      let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
      let wanted = cloud.declared(schema, Path(words[1]).read_text()?)?
      let found = env ({GOOGLE_OAUTH_ACCESS_TOKEN: cloud_google.access_token(wanted.project)?}) { cloud_role.probe(cloud_google.permitted, wanted)? }?
      print ([item.text for item in found].join("\n"))
      return Ok(false not in [item.as_expected for item in found])
    }
  }
  Ok(true)
}

let counts: Map[Int] = {show: 1, commands: 4, probe: 2}
if args.is_empty() or args[0] not in counts or args.len() != counts.get(args[0])? {
  eprint (USAGE)
  exit 2
}
match perform(args) {
  Ok(fine) => { exit 1 unless fine }
  Err(failure) => {
    eprint f"cloud-role: {failure.message}"
    exit 1
  }
}
