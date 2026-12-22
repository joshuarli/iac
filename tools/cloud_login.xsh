##! Sign in to Google for tools/cloud.xsh, without gcloud. See docs/cloud-engine.md.

use lib.google_login

const USAGE = """usage: cloud_login.xsh login ACCOUNT CLIENT_FILE [storage | as SERVICE_ACCOUNT] | status PROJECT | logout PROJECT

  login   sign in as ACCOUNT in a browser on this machine. CLIENT_FILE is the file that Google's console offers for an
          OAuth client of the type "Desktop app"; what it holds is copied, so it can be deleted afterwards.
          The sign-in is used only for the project that the client was made in. With "storage" it also covers reading and
          writing Cloud Storage, which uploading the archive of a disk image needs; to change that, log out first.
          With "as" and the address of a service account of that project, the engine acts as that account, and what is kept
          here covers only IAM, not Compute Engine. ACCOUNT needs roles/iam.serviceAccountTokenCreator on it
  status  say who is signed in for PROJECT and as which account the engine acts, after asking Google for access as that
  logout  withdraw that access at Google and forget it here

The refresh token is kept in ~/.config/iac/google/PROJECT.json, which only you can read. No token is printed.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud_login.xsh -- login me@example.com ~/Downloads/client.json"""

type Downloaded = {installed: Map[Any]}

proc show(address: Str) [env, fs, net, process, error] -> Result[Unit, Error] {
  # print and eprint may hold text back until the program ends, and it now waits for the browser.
  let _ = unix.write_fd(2, bytes.from_text(f"Open this address in a browser on this machine:\n\n{address}\n\n"))?
  Ok()
}

proc client_in(source: Path) -> Result[google_login.Client, Error] {
  let inner = json.decode(source.read_text()?)?.require(Downloaded)?.installed
  Ok(google_login.Client(project: inner.get("project_id")?.require(Str)?, client_id: inner.get("client_id")?.require(Str)?, client_secret: inner.get("client_secret")?.require(Str)?))
}

proc perform(words: List[Str]) -> Result[Unit, Error] {
  let directory = google_login.private_place()?
  match words[0] {
    "login" => {
      let client = client_in(Path(words[2]))?
      google_login.login(client, words[1], directory, google_login.post, show, storage: words.len() == 4, acts_as: if words.len() == 5 { words[4] } else { "" })?
      print f"signed in as {words[1]} for {client.project}"
    }
    "status" => {
      let _ = google_login.access(directory, words[1], google_login.post, google_login.mint)?
      let saved = google_login.signed_in(directory, words[1])?
      if saved != null { print f"signed in as {saved.account} for {words[1]}{if saved.acts_as == "" { "" } else { f", acting as {saved.acts_as}" }}" }
    }
    else => {
      google_login.logout(directory, words[1], google_login.post)?
      print "signed out"
    }
  }
  Ok()
}

if args.is_empty() or args[0] not in ["login", "status", "logout"] or args.len() not in (if args[0] == "login" { [3, 4, 5] } else { [2] }) or (args.len() == 4 and args[3] != "storage") or (args.len() == 5 and args[3] != "as") {
  eprint (USAGE)
  exit 2
}
if let Err(failure) = perform(args) {
  eprint f"cloud-login: {failure.message}"
  exit 1
}
