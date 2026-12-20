use google_login

const FAKE = "IAC_FAKE_OAUTH"
const CLIENT = google_login.Client(client_id: "client-1", client_secret: "secret-1")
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
  json.decode((directory() / "answer").read_text()?)?.require(google_login.Answer)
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

pure granted(email: Str, scope: Str) -> google_login.Answer {
  let claims = safe(bytes.from_text(f"{{\"email\":\"{email}\",\"email_verified\":true}}").base64())
  let body: Map[Any] = {access_token: "access-1", refresh_token: "refresh-1", scope: f"openid {scope}", id_token: f"e30.{claims}.sig"}
  google_login.Answer(status: 200, body:)
}

proc sign_in(dir: Path, answer: google_login.Answer, comes_back: Str = "code=4%2Fcode") -> Result[Unit, Error] {
  (dir / "browser").write(comes_back)?
  (dir / "answer").write(json.encode(answer)?)?
  env ({IAC_FAKE_OAUTH: dir}) { google_login.login(CLIENT, "me@example.com", dir / "private", google, browser)? }
}

proc renewed(dir: Path, answer: google_login.Answer) -> Result[Str, Error] {
  (dir / "answer").write(json.encode(answer)?)?
  env ({IAC_FAKE_OAUTH: dir}) { google_login.access(dir / "private", google)? }
}

pure message(result: Result[Unit, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test signing_in_keeps_what_renews_access { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted("me@example.com", COMPUTE))?
  let asked = json.decode((dir / "asked").read_text()?)?.require(Map[Str])?
  let exchange = sent(dir)?[0]
  assert exchange.form.get("code")? == "4/code" and exchange.form.get("redirect_uri")? == asked.get("redirect_uri")?
  # Only whoever began can finish: Google compares these.
  assert asked.get("code_challenge")? == safe(hash.sha256(bytes.from_text(exchange.form.get("code_verifier")?)).base64())
  let kept = dir / "private/google.json"
  assert fs.stat(kept)?.mode % 512 == 0o600
  let fresh: Map[Any] = {access_token: "access-2"}
  assert renewed(dir, google_login.Answer(status: 200, body: fresh))? == "access-2"
  assert sent(dir)?[1].form.get("refresh_token")? == "refresh-1"
  env ({IAC_FAKE_OAUTH: dir}) { google_login.logout(dir / "private", google)? }?
  assert sent(dir)?[2].form.get("token")? == "refresh-1" and !kept.exists()?
}

test a_sign_in_that_is_not_as_asked_is_withdrawn { |ctx|
  for case in [
    {email: "work@example.com", scope: COMPUTE, says: "signed in as work@example.com, not me@example.com"},
    {email: "me@example.com", scope: "email", says: "access to Compute Engine was not granted; tick its box"},
  ] {
    let dir = test.temp_dir(ctx)? / case.says
    dir.mkdir()?
    assert message(sign_in(dir, granted(case.email, case.scope))) == case.says
    assert sent(dir)?[1].form.get("token")? == "refresh-1" and !(dir / "private").exists()?
  }
  let dir = test.temp_dir(ctx)?
  (dir / "down").write("")?
  assert "withdraw that access yourself at https://myaccount.google.com/connections" in message(sign_in(dir, granted("work@example.com", COMPUTE)))
  (dir / "forms").remove()?
  assert message(sign_in(dir, granted("me@example.com", COMPUTE), comes_back: "error=access_denied")) == "Google did not allow it: access_denied"
  assert !(dir / "forms").exists()?
}

test an_ended_or_exposed_sign_in_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  sign_in(dir, granted("me@example.com", COMPUTE))?
  let body: Map[Any] = {error: "invalid_grant", error_description: "Token has been expired or revoked.", hint: "refresh-1"}
  let ended = google_login.Answer(status: 400, body:)
  match renewed(dir, ended) {
    Ok(_) => test.fail("accepted")
    Err(failure) => { assert failure.message == "HTTP 400 invalid_grant Token has been expired or revoked.; sign in again" }
  }
  (dir / "private/google.json").chmod(0o644)?
  assert "others can read" in (match renewed(dir, ended) {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  })
}
