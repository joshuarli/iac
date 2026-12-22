use google_login

const FAKE = "IAC_FAKE_OAUTH"
const CLIENT = google_login.Client(project: "trial-project", client_id: "client-1", client_secret: "secret-1")
const COMPUTE = "https://www.googleapis.com/auth/compute"

proc directory() -> Path {
  Path(env.get(FAKE) ?? "")
}

pure query(address: Str) -> Map[Str] {
  var out: Map[Str] = {}
  for pair in address.split("?")[1].split("&") { out[pair.split("=")[0]] = pair.split("=")[1].percent_decode() ?? "" }
  out
}

# A browser in which the user agrees. Before it comes back, something else connects.
proc browser(address: Str) [env, fs, net, process, error] -> Result[Unit, Error] {
  let asked = query(address)
  (directory() / "asked").write(json.encode(asked)?)?
  let port = asked.get("redirect_uri")?.split(":")[-1].parse_int()?
  let comes_back = (directory() / "browser").read_text()?
  for target in ["/favicon.ico", "/?state=guess&code=stolen", f"/?state={asked.get("state")?}&{comes_back}"] {
    net.connect("127.0.0.1", port)?.send(bytes.from_text(f"GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))?
  }
  Ok()
}

# Google: notes each form that it gets, and gives the answer that the test wrote.
proc google(url: Str, form: Map[Str]) [env, fs, net, error] -> Result[google_login.Answer, Error] {
  let forms = directory() / "forms"
  forms.write((if forms.exists()? { forms.read_text()? } else { "" }) + json.encode({url: url, form: form})? + "\n")?
  if url.ends_with("/revoke") { return Ok(google_login.Answer(status: if (directory() / "down").exists()? { 503 } else { 200 }, body: {})) }
  # A file in the way, so that nothing can be kept.
  if (directory() / "spoil").exists()? { (directory() / "private").write("")? }
  json.decode((directory() / "answer").read_text()?)?.require(google_login.Answer)
}

# Google's address for tokens of service accounts: notes what it is asked, and gives the answer in the file `minted`.
proc minted(url: Str, token: Str, body: Map[Any]) [env, fs, net, error] -> Result[google_login.Answer, Error] {
  (directory() / "asked-for-account").write(json.encode({url: url, token: token, body: body})?)?
  json.decode((directory() / "minted").read_text()?)?.require(google_login.Answer)
}

type Sent = {url: Str, form: Map[Str]}

proc sent(dir: Path) -> Result[List[Sent], Error] {
  var found: List[Sent] = []
  for line in (dir / "forms").read_text()?.lines() { found += [json.decode(line)?.require(Sent)?] }
  Ok(found)
}

pure safe(base64: Str) -> Str {
  base64.replace("+", with: "-").replace("/", with: "_").replace("=", with: "")
}

type Claims = {iss: Str, aud: Str, exp: Int, email: Str, email_verified: Bool}

const ME = Claims(iss: "https://accounts.google.com", aud: "client-1", exp: 4102444800, email: "me@example.com", email_verified: true)

pure granted(who: Claims, scope: Str) -> google_login.Answer {
  let claims = safe(bytes.from_text(json.encode(who) ?? "").base64())
  let body: Map[Any] = {access_token: "access-1", refresh_token: "refresh-1", scope: f"openid {scope}", id_token: f"e30.{claims}.sig"}
  google_login.Answer(status: 200, body:)
}

proc sign_in(dir: Path, answer: google_login.Answer, comes_back: Str = "code=4%2Fcode", storage: Bool = false, acts_as: Str = "") -> Result[Unit, Error] {
  (dir / "browser").write(comes_back)?
  (dir / "answer").write(json.encode(answer)?)?
  env ({IAC_FAKE_OAUTH: dir}) { google_login.login(CLIENT, "me@example.com", dir / "private", google, browser, storage:, acts_as:)? }
}

proc renewed(dir: Path, answer: google_login.Answer) -> Result[Str, Error] {
  (dir / "answer").write(json.encode(answer)?)?
  env ({IAC_FAKE_OAUTH: dir}) { google_login.access(dir / "private", "trial-project", google, minted)? }
}

pure message(result: Result[Unit, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test signing_in_keeps_what_renews_access { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted(ME, COMPUTE))?
  let asked = json.decode((dir / "asked").read_text()?)?.require(Map[Str])?
  let exchange = sent(dir)?[0]
  assert exchange.form.get("code")? == "4/code" and exchange.form.get("redirect_uri")? == asked.get("redirect_uri")?
  # Only whoever began can finish: Google compares these.
  assert asked.get("code_challenge")? == safe(hash.sha256(bytes.from_text(exchange.form.get("code_verifier")?)).base64())
  let kept = dir / "private/trial-project.json"
  assert fs.stat(kept)?.mode % 512 == 0o600
  let fresh: Map[Any] = {access_token: "access-2"}
  assert renewed(dir, google_login.Answer(status: 200, body: fresh))? == "access-2"
  assert sent(dir)?[1].form.get("refresh_token")? == "refresh-1"
  env ({IAC_FAKE_OAUTH: dir}) { google_login.logout(dir / "private", "trial-project", google)? }?
  assert sent(dir)?[2].form.get("token")? == "refresh-1" and !kept.exists()?
}

test a_sign_in_that_is_not_as_asked_is_withdrawn { |ctx|
  for case in [
    {who: {...ME, email: "work@example.com"}, scope: COMPUTE, says: "signed in as work@example.com, not me@example.com"},
    {who: {...ME, email_verified: false}, scope: COMPUTE, says: "me@example.com is not a verified address"},
    {who: {...ME, iss: "https://accounts.example.com"}, scope: COMPUTE, says: "the answer does not say that it is Google's"},
    {who: {...ME, aud: "client-2"}, scope: COMPUTE, says: "the answer is for another program"},
    {who: {...ME, exp: 1000000000}, scope: COMPUTE, says: "the answer has expired; is this machine's clock right?"},
    {who: ME, scope: "email", says: "access to Compute Engine was not granted; tick its box"},
  ] {
    let dir = test.temp_dir(ctx)?
    assert message(sign_in(dir, granted(case.who, case.scope))) == case.says
    assert sent(dir)?[1].form.get("token")? == "refresh-1" and !(dir / "private").exists()?
  }
  let dir = test.temp_dir(ctx)?
  (dir / "down").write("")?
  assert "withdraw that access yourself at https://myaccount.google.com/connections" in message(sign_in(dir, granted({...ME, email: "work@example.com"}, COMPUTE)))
  (dir / "forms").remove()?
  assert message(sign_in(dir, granted(ME, COMPUTE), comes_back: "error=access_denied")) == "Google did not allow it: access_denied"
  assert !(dir / "forms").exists()?
}

test a_sign_in_that_cannot_be_kept_is_withdrawn { |ctx|
  let dir = test.temp_dir(ctx)?
  (dir / "spoil").write("")?
  assert message(sign_in(dir, granted(ME, COMPUTE))) != "accepted"
  assert sent(dir)?.len() == 2 and sent(dir)?[1].form.get("token")? == "refresh-1"
}

test access_to_cloud_storage_is_asked_for_only_when_wanted { |ctx|
  let storage = "https://www.googleapis.com/auth/devstorage.read_write"
  let narrow = test.temp_dir(ctx)?
  sign_in(narrow, granted(ME, COMPUTE))?
  assert json.decode((narrow / "asked").read_text()?)?.require(Map[Str])?.get("scope")? == f"openid https://www.googleapis.com/auth/userinfo.email {COMPUTE}"
  let wide = test.temp_dir(ctx)?
  sign_in(wide, granted(ME, f"{COMPUTE} {storage}"), storage: true)?
  assert json.decode((wide / "asked").read_text()?)?.require(Map[Str])?.get("scope")? == f"openid https://www.googleapis.com/auth/userinfo.email {COMPUTE} {storage}"
  # Google lets the user leave it out.
  let partial = test.temp_dir(ctx)?
  assert message(sign_in(partial, granted(ME, COMPUTE), storage: true)) == "access to Cloud Storage was not granted; tick its box"
  assert sent(partial)?[1].form.get("token")? == "refresh-1" and !(partial / "private").exists()?
}

test signing_in_twice_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted(ME, COMPUTE))?
  (dir / "asked").remove()?
  assert message(sign_in(dir, granted(ME, COMPUTE))) == "already signed in as me@example.com for trial-project; log out first"
  assert !(dir / "asked").exists()? and sent(dir)?.len() == 1
}

test an_ended_or_exposed_sign_in_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted(ME, COMPUTE))?
  let body: Map[Any] = {error: "invalid_grant", error_description: "Token has been expired or revoked.", hint: "refresh-1"}
  let ended = google_login.Answer(status: 400, body:)
  match renewed(dir, ended) {
    Ok(_) => test.fail("accepted")
    Err(failure) => { assert failure.message == "HTTP 400 invalid_grant Token has been expired or revoked.; sign in again" }
  }
  (dir / "private/trial-project.json").chmod(0o644)?
  assert "others can read" in (match renewed(dir, ended) {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  })
}

test a_sign_in_serves_one_project { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted(ME, COMPUTE))?
  for case in [{project: "other-project", says: "not signed in for other-project"}, {project: "../trial-project", says: "not a project ID"}] {
    match env ({IAC_FAKE_OAUTH: dir}) { google_login.access(dir / "private", case.project, google, minted) }? {
      Ok(_) => test.fail("accepted")
      Err(failure) => { assert case.says in failure.message }
    }
  }
  assert sent(dir)?.len() == 1
}

const IAM = "https://www.googleapis.com/auth/iam"
const ENGINE = "iac-engine@trial-project.iam.gserviceaccount.com"

type Asked = {url: Str, token: Str, body: Map[Any]}

test a_sign_in_can_be_kept_to_act_as_a_service_account_only { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted(ME, IAM), acts_as: ENGINE)?
  # What is kept cannot reach Compute Engine by itself.
  assert json.decode((dir / "asked").read_text()?)?.require(Map[Str])?.get("scope")? == f"openid https://www.googleapis.com/auth/userinfo.email {IAM}"
  let mine: Map[Any] = {access_token: "access-of-me"}
  let fresh = google_login.Answer(status: 200, body: mine)
  let theirs: Map[Any] = {accessToken: "access-of-engine", expireTime: "2026-12-22T01:00:00Z"}
  (dir / "minted").write(json.encode(google_login.Answer(status: 200, body: theirs))?)?
  assert renewed(dir, fresh)? == "access-of-engine"
  let asked = json.decode((dir / "asked-for-account").read_text()?)?.require(Asked)?
  assert asked.url == f"https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/{ENGINE}:generateAccessToken" and asked.token == "access-of-me"
  assert json.encode(asked.body.get("scope")?)? == "[\"https://www.googleapis.com/auth/cloud-platform\"]" and asked.body.get("lifetime")? == "3600s"
  assert "access-of" not in (dir / "private/trial-project.json").read_text()? and [item.path.name() for item in fs.files(dir / "private")] == ["trial-project.json"]
  # The person's own access never takes the place of the account's.
  let refusal: Map[Any] = {error: {code: 403, message: "Permission 'iam.serviceAccounts.getAccessToken' denied", status: "PERMISSION_DENIED"}}
  for answer in [google_login.Answer(status: 403, body: refusal), google_login.Answer(status: 200, body: {})] {
    (dir / "minted").write(json.encode(answer)?)?
    match renewed(dir, fresh) {
      Ok(_) => test.fail("accepted")
      Err(failure) => { assert failure.message.starts_with(f"me@example.com got no access as {ENGINE}: HTTP {answer.status}") and "access-of" not in failure.message }
    }
  }
  # An address that someone wrote into the file goes nowhere.
  let kept = dir / "private/trial-project.json"
  let before = kept.read_text()?
  (dir / "asked-for-account").remove()?
  for wrong in ["iac-engine@other-project.iam.gserviceaccount.com", "x/../iac-engine@trial-project.iam.gserviceaccount.com"] {
    kept.write(before.replace(ENGINE, with: wrong))?
    kept.chmod(0o600)?
    assert renewed(dir, fresh) is Err(_) and !(dir / "asked-for-account").exists()?, wrong
  }
}

test acting_as_an_account_is_refused_or_withdrawn_unless_it_is_as_asked { |ctx|
  for wrong in ["iac-engine@other-project.iam.gserviceaccount.com", "me@example.com", f"x/{ENGINE}"] {
    let dir = test.temp_dir(ctx)?
    assert message(sign_in(dir, granted(ME, IAM), acts_as: wrong)) == f"not the address of a service account of trial-project: {wrong}" and !(dir / "asked").exists()?
  }
  let dir = test.temp_dir(ctx)?
  assert message(sign_in(dir, granted(ME, COMPUTE), acts_as: ENGINE)) == "access to IAM was not granted; tick its box"
  assert sent(dir)?[1].form.get("token")? == "refresh-1" and !(dir / "private").exists()?
}

test a_sign_in_from_before_service_accounts_still_works { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted(ME, COMPUTE))?
  let kept = dir / "private/trial-project.json"
  let older = json.decode(kept.read_text()?)?.require(Map[Any])?.remove("acts_as")
  kept.write(json.encode(older)?)?
  kept.chmod(0o600)?
  let fresh: Map[Any] = {access_token: "access-2"}
  assert "acts_as" not in kept.read_text()? and renewed(dir, google_login.Answer(status: 200, body: fresh))? == "access-2"
}
