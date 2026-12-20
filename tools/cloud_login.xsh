##! Sign in to Google for tools/cloud.xsh, without gcloud. See docs/cloud-engine.md.

use lib.google_login

const USAGE = """usage: cloud_login.xsh login ACCOUNT CLIENT_FILE | status | logout

  login   sign in as ACCOUNT in a browser on this machine. CLIENT_FILE is the file that Google's console offers for an
          OAuth client of the type "Desktop app"; what it holds is copied, so it can be deleted afterwards
  status  say who is signed in, after asking Google whether that still works
  logout  withdraw the access at Google and forget it here

The refresh token is kept in ~/.config/iac/google.json, which only you can read. No token is printed.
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
  Ok(google_login.Client(client_id: inner.get("client_id")?.require(Str)?, client_secret: inner.get("client_secret")?.require(Str)?))
}

proc perform(words: List[Str]) -> Result[Unit, Error] {
  let directory = google_login.private_place()?
  match words[0] {
    "login" => {
      google_login.login(client_in(Path(words[2]))?, words[1], directory, google_login.post, show)?
      print f"signed in as {words[1]}"
    }
    "status" => {
      let _ = google_login.access(directory, google_login.post)?
      let saved = google_login.signed_in(directory)?
      if saved != null { print f"signed in as {saved.account}" }
    }
    else => {
      google_login.logout(directory, google_login.post)?
      print "signed out"
    }
  }
  Ok()
}

if args.is_empty() or args.len() != (if args[0] == "login" { 3 } else { 1 }) or args[0] not in ["login", "status", "logout"] {
  eprint (USAGE)
  exit 2
}
if let Err(failure) = perform(args) {
  eprint f"cloud-login: {failure.message}"
  exit 1
}
