##! Make the engine's account at Google, its roles and their grants, or take them back. See docs/cloud-engine.md.
##!
##! This is not part of the engine: it is started by the owner, with access that is given for that one run.

use lib.cloud_bootstrap

const USAGE = """usage: cloud_bootstrap.xsh plan PROJECT MEMBER SERVICE_ACCOUNT WHO DIRECTORY [CLIENT_FILE]
       cloud_bootstrap.xsh apply DIRECTORY PLAN [CLIENT_FILE]
       cloud_bootstrap.xsh undo PROJECT MEMBER SERVICE_ACCOUNT WHO [CLIENT_FILE]

  plan   show what is missing for MEMBER to have the roles in inventory/cloud/roles.json, save that plan in DIRECTORY, and print
         its digest; changes nothing. Refuses if MEMBER, or the account that instances run as, has anything else in the policies
         of the project and its service accounts. Grants on folders or on other resources are not seen.
         MEMBER is serviceAccount:NAME@PROJECT.iam.gserviceaccount.com, which is made if it does not exist, or user:ADDRESS.
         SERVICE_ACCOUNT is the address of the one that instances run as.
         WHO is user:ADDRESS, who gets roles/iam.serviceAccountTokenCreator on MEMBER only, to sign in as it, or nobody
  apply  carry out what is left of the plan with the digest PLAN; refuses if anything else would have to be done by now
  undo   take the roles from MEMBER, also on other service accounts, and from WHO the right to sign in as MEMBER; delete the roles
         that nobody else has, and the account if `apply` made it; SERVICE_ACCOUNT must exist

All three can be repeated after an interruption. Access comes from IAC_BOOTSTRAP_TOKEN if it is set. Otherwise CLIENT_FILE is
needed, the file that Google's console offers for an OAuth client of the type "Desktop app" in PROJECT: you sign in with it in a
browser. The token needs the scope cloud-platform. It is not kept, and the engine's sign-in is never used.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud_bootstrap.xsh -- plan my-project serviceAccount:iac-engine@my-project.iam.gserviceaccount.com vm@my-project.iam.gserviceaccount.com user:me@example.com .work/cloud ~/Downloads/client.json"""

type Downloaded = {installed: Map[Any]}

proc browse(address: Str) [env, fs, io, net, process, error] -> Result[Str, Error] {
  # print and eprint may hold text back until the program ends, and it now waits for an answer.
  let _ = unix.write_fd(2, bytes.from_text(f"Open this address in a browser and sign in as an owner of the project:\n\n{address}\n\nThe browser then ends at a page on 127.0.0.1 that does not load. Copy that page's address from the\naddress bar, paste it here and press Enter:\n"))?
  io.stdin_line()
}

proc client_in(source: Path) -> Result[cloud_bootstrap.Client, Error] {
  let inner = json.decode(source.read_text()?)?.require(Downloaded)?.installed
  Ok(cloud_bootstrap.Client(project: inner.get("project_id")?.require(Str)?, client_id: inner.get("client_id")?.require(Str)?, client_secret: inner.get("client_secret")?.require(Str)?))
}

proc access(project: Str, client_file: Str) -> Result[Str, Error] {
  let given = env.get_or(cloud_bootstrap.TOKEN, "")?
  if given != "" { return Ok(given) }
  if client_file == "" { fail f"{cloud_bootstrap.TOKEN} is not set, and no CLIENT_FILE is given to sign in with" }
  let client = client_in(Path(client_file))?
  if client.project != project { fail f"the client was made in {client.project}, not in {project}" }
  cloud_bootstrap.sign_in(client, browse, cloud_bootstrap.post)
}

proc perform(words: List[Str], client_file: Str) -> Result[Unit, Error] {
  if words[0] == "apply" {
    let reviewed = cloud_bootstrap.saved(Path(words[1]), words[2])?
    let world = cloud_bootstrap.World(call: cloud_bootstrap.call, pause: cloud_bootstrap.pause)
    let made = env ({IAC_BOOTSTRAP_TOKEN: access(reviewed.wanted.project, client_file)?}) { cloud_bootstrap.apply(world, reviewed)? }?
    print f"{made} changes made"
    return Ok()
  }
  let wanted = cloud_bootstrap.Wanted(project: words[1], member: words[2], runs_as: words[3], signs_in: if words[4] == "nobody" { "" } else { words[4] })
  let reading = cloud_bootstrap.World(call: cloud_bootstrap.look, pause: cloud_bootstrap.pause)
  env ({IAC_BOOTSTRAP_TOKEN: access(wanted.project, client_file)?}) {
    if words[0] == "plan" {
      let found = cloud_bootstrap.plan(reading, wanted)?
      print (cloud_bootstrap.render(found))
      if !found.plan.steps.is_empty() { print f"plan {cloud_bootstrap.save(Path(words[5]), found.plan)?}" }
    } else {
      let found = cloud_bootstrap.undoing(reading, wanted)?
      print (cloud_bootstrap.render(found))
      cloud_bootstrap.carry_out(cloud_bootstrap.World(call: cloud_bootstrap.call, pause: cloud_bootstrap.pause), found.plan)?
      print f"{found.plan.steps.len()} changes made"
    }
  }
}

let counts: Map[Int] = {plan: 6, apply: 3, undo: 5}
if args.is_empty() or args[0] not in counts or args.len() not in [counts.get(args[0])?, counts.get(args[0])? + 1] {
  eprint (USAGE)
  exit 2
}
let least = counts.get(args[0])?
let client_file = if args.len() > least { args[least] } else { "" }
let done = perform(args, client_file)
if client_file != "" and env.get_or(cloud_bootstrap.TOKEN, "")? == "" { eprint (cloud_bootstrap.REMAINS) }
if let Err(failure) = done {
  eprint f"cloud-bootstrap: {failure.message}"
  exit 1
}
