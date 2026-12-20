##! Sign in to Google as a desktop program, without gcloud: https://developers.google.com/identity/protocols/oauth2/native-app
##!
##! The refresh token and the client's secret are kept in one private file for each Google Cloud project. No message contains either, nor an access token.

use files

## Why signing in or renewing access did not work.
export error LoginError = Failed

## An OAuth client for desktop programs, and the project it was made in. Google's console offers it as a file.
export type Client = {project: Str, client_id: Str, client_secret: Str}

## What Google's token or revocation address answered.
export type Answer = {status: Int, body: Map[Any]}
## Post a form to one of Google's OAuth addresses.
export type Send = proc(url: Str, form: Map[Str]) [env, fs, net, error] -> Result[Answer, Error]
## Ask the user to open an address in a browser.
export type Show = proc(address: Str) [env, fs, net, process, error] -> Result[Unit, Error]

## Who is signed in, and what is needed to renew access.
export type Saved = {account: Str, client_id: Str, client_secret: Str, refresh_token: Str}

const AUTHORIZE = "https://accounts.google.com/o/oauth2/v2/auth"
const TOKEN = "https://oauth2.googleapis.com/token"
const REVOKE = "https://oauth2.googleapis.com/revoke"
const CONNECTIONS = "https://myaccount.google.com/connections"
const COMPUTE = "https://www.googleapis.com/auth/compute"
const STORAGE = "https://www.googleapis.com/auth/devstorage.read_write"
const SCOPES = "openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/compute"
const PROJECT = rx"^[a-z][a-z0-9-]{4,28}[a-z0-9]$"
const ISSUERS = ["https://accounts.google.com", "accounts.google.com"]
const PATIENCE_MS = 300000
const REQUEST_BYTES = 16384
const UNRESERVED = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
const HEX = "0123456789ABCDEF"

pure escaped(value: Str) -> Str {
  let data = bytes.from_text(value)
  var out = ""
  for i in range(data.len()) {
    let code = data.byte_at(i) ?? 0
    let plain = if code < 128 { value_of(code) } else { "" }
    out += if plain != "" and plain in UNRESERVED { plain } else { "%" + HEX[code / 16..code / 16 + 1] + HEX[code % 16..code % 16 + 1] }
  }
  out
}

pure value_of(code: Int) -> Str {
  bytes.from_ints([code])?.utf8() ?? ""
}

## Fields as an HTML form or a query has them.
export pure encoded(fields: Map[Str]) -> Str {
  [f"{escaped(name)}={escaped(value)}" for {key: name, value: value} in fields].join("&")
}

pure decoded(query: Str) -> Map[Str] {
  var out: Map[Str] = {}
  for pair in query.split("&") {
    let parts = pair.split("=")
    if parts.len() == 2 { out[parts[0]] = parts[1].percent_decode(plus_as_space: true) ?? "" }
  }
  out
}

pure text(value: Any) -> Str {
  match value {
    found is Str => found
    else => ""
  }
}

# Base64 as an address can carry it.
pure url_safe(base64: Str) -> Str {
  base64.replace("+", with: "-").replace("/", with: "_").replace("=", with: "")
}

pure fields_of(value: Any) -> Map[Any] {
  let none: Map[Any] = {}
  match value {
    fields is Map[Any] => fields
    else => none
  }
}

# Google's own words for a refusal. The rest of an answer may hold a token.
pure refusal(answer: Answer) -> Str {
  f"HTTP {answer.status} {text(answer.body.get("error") ?? null)} {text(answer.body.get("error_description") ?? null)}".trim()
}

# 32 bytes that nobody can guess. The random module is not meant for secrets.
proc secret() -> Result[Str, Error] {
  let source = unix.open_fd(p"/dev/urandom")?
  defer { let _ = unix.close_fd(source) }
  let data = unix.read_fd(source, 32)?
  if data.len() != 32 { return Err(LoginError.Failed("the system gave too few random bytes")) }
  Ok(url_safe(data.base64()))
}

# The claims of an ID token. It came straight from Google over TLS, so its signature needs no check.
pure claims(id_token: Str) -> Map[Any] {
  let parts = id_token.split(".")
  if parts.len() != 3 { return fields_of(null) }
  let padding = ["", "", "==", "="][parts[1].byte_len() % 4]
  let body = (parts[1].replace("-", with: "+").replace("_", with: "/") + padding).base64_decode() ?? b""
  fields_of(json.decode(body.utf8() ?? "") ?? null)
}

# What is wrong with who signed in, or an empty text.
pure mistaken(who: Map[Any], client: Client, account: Str, now_ms: Int) -> Str {
  let email = text(who.get("email") ?? null)
  let expires = match who.get("exp") ?? null {
    found is Int => found
    else => 0
  }
  if text(who.get("iss") ?? null) not in ISSUERS { return "the answer does not say that it is Google's" }
  if text(who.get("aud") ?? null) != client.client_id { return "the answer is for another program" }
  if expires * 1000 <= now_ms { return "the answer has expired; is this machine's clock right?" }
  if email != account { return f"signed in as {email}, not {account}" }
  if (who.get("email_verified") ?? false) != true { return f"{email} is not a verified address" }
  ""
}

proc reply(connection: TcpConnection, status: Str, message: Str) -> Result[Unit, Error] {
  connection.send(bytes.from_text(f"HTTP/1.1 {status}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {message.byte_len()}\r\nConnection: close\r\n\r\n{message}"), timeout: 5s)?
  Ok()
}

# The query of a request for "/", or null for anything else.
proc query_of(connection: TcpConnection) -> Result[Map[Str]?, Error] {
  var request = b""
  while "\r\n" not in (request.utf8() ?? "") and request.len() < REQUEST_BYTES {
    let piece = connection.recv(REQUEST_BYTES, timeout: 5s)?
    if piece.len() == 0 { break }
    request = bytes.concat([request, piece])
  }
  let words = (request.utf8() ?? "").split("\r\n")[0].split(" ")
  if words.len() != 3 or words[0] != "GET" or !words[1].starts_with("/?") { return Ok(null) }
  Ok(decoded(words[1].byte_slice(2)))
}

# Wait for the browser to bring Google's answer. Anything else on this machine can connect too, and is turned away.
proc awaited(listener: TcpListener, state: Str) -> Result[Str, Error] {
  let began = time.now()
  while time.now() - began < PATIENCE_MS {
    let connection = match listener.accept(timeout: time.millis(PATIENCE_MS - (time.now() - began) + 1)) {
      Ok(found) => found
      Err(_) => { break }
    }
    let query = query_of(connection) ?? null
    if query == null or (query.get("state") ?? "") != state {
      let _ = reply(connection, "404 Not Found", "Nothing is here.\n")
      connection.close()
      continue
    }
    let code = query.get("code") ?? ""
    let _ = reply(connection, "200 OK", if code == "" { "Not signed in. Look at the terminal.\n" } else { "Look at the terminal. This page can be closed.\n" })
    connection.close()
    if code == "" { return Err(LoginError.Failed(f"Google did not allow it: {query.get("error") ?? "no reason given"}")) }
    return Ok(code)
  }
  Err(LoginError.Failed("nobody signed in within five minutes"))
}

## The directory that sign-ins are kept in.
export proc private_place() -> Result[Path, Error] {
  let home = env.get_or("HOME", "")?
  if !home.starts_with("/") { return Err(LoginError.Failed("HOME is not set")) }
  Ok(Path(home) / ".config/iac/google")
}

pure file_of(project: Str) -> Result[Str, LoginError] {
  if PROJECT.matches(project) { Ok(f"{project}.json") } else { Err(LoginError.Failed(f"not a project ID: {project}")) }
}

## Sign in as one account and keep what is needed to renew access in a private directory, for the client's project only. With `storage`,
## access to Cloud Storage is asked for too.
export proc login(client: Client, account: Str, directory: Path, send: Send, show: Show, storage: Bool = false) -> Result[Unit, Error] {
  let name = file_of(client.project)?
  let before = signed_in(directory, client.project)?
  if before != null { return Err(LoginError.Failed(f"already signed in as {before.account} for {client.project}; log out first")) }
  let verifier = secret()?
  let state = secret()?
  let listener = net.listen("127.0.0.1", 0)?
  let back = f"http://127.0.0.1:{listener.port}"
  let asked = encoded({
    client_id: client.client_id, redirect_uri: back, response_type: "code", scope: if storage { f"{SCOPES} {STORAGE}" } else { SCOPES }, state: state, login_hint: account,
    code_challenge: url_safe(hash.sha256(bytes.from_text(verifier)).base64()), code_challenge_method: "S256", access_type: "offline", prompt: "consent",
  })
  show(f"{AUTHORIZE}?{asked}")?
  let code = awaited(listener, state)?
  listener.close()
  let answer = send(TOKEN, {
    client_id: client.client_id, client_secret: client.client_secret, code: code, code_verifier: verifier, grant_type: "authorization_code", redirect_uri: back,
  })?
  if answer.status != 200 { return Err(LoginError.Failed(refusal(answer))) }
  let wrong = mistaken(claims(text(answer.body.get("id_token") ?? null)), client, account, time.now())
  let refresh = text(answer.body.get("refresh_token") ?? null)
  let granted_scopes = text(answer.body.get("scope") ?? null).split(" ")
  let problem = if wrong != "" {
    wrong
  } else if COMPUTE not in granted_scopes {
    "access to Compute Engine was not granted; tick its box"
  } else if storage and STORAGE not in granted_scopes {
    "access to Cloud Storage was not granted; tick its box"
  } else if refresh == "" { "Google sent no refresh token" } else { "" }
  let granted = if refresh == "" { text(answer.body.get("access_token") ?? null) } else { refresh }
  if problem != "" { return Err(LoginError.Failed(problem + withdrawn(granted, send))) }
  let saved = Saved(account:, client_id: client.client_id, client_secret: client.client_secret, refresh_token: refresh)
  match files.write_atomic(directory, name, json.encode(saved, pretty: true)? + "\n") {
    Ok(_) => Ok()
    Err(failure) => Err(LoginError.Failed(failure.message + withdrawn(granted, send)))
  }
}

# Do not leave a grant behind that nobody keeps. Returns what to add to the message if it is still there.
proc withdrawn(token: Str, send: Send) -> Str {
  match send(REVOKE, {token: token}) {
    Ok(found) if found.status == 200 => ""
    else => f"; withdraw that access yourself at {CONNECTIONS}"
  }
}

## Who is signed in for a project, or null.
export proc signed_in(directory: Path, project: Str) -> Result[Saved?, Error] {
  let source = directory / file_of(project)?
  if !source.exists()? { return Ok(null) }
  let mode = fs.stat(source)?.mode % 512
  if mode % 64 != 0 { return Err(LoginError.Failed(f"others can read {source}; run: chmod 600 {source}")) }
  Ok(json.decode(source.read_text()?)?.require(Saved)?)
}

proc kept(directory: Path, project: Str) -> Result[Saved, Error] {
  let saved = signed_in(directory, project)?
  if saved == null { Err(LoginError.Failed(f"not signed in for {project}; see tools/cloud_login.xsh")) } else { Ok(saved) }
}

## A new access token for a project, good for about an hour. The caller must not print or keep it.
export proc access(directory: Path, project: Str, send: Send) -> Result[Str, Error] {
  let saved = kept(directory, project)?
  let answer = send(TOKEN, {client_id: saved.client_id, client_secret: saved.client_secret, refresh_token: saved.refresh_token, grant_type: "refresh_token"})?
  let token = text(answer.body.get("access_token") ?? null)
  if answer.status == 200 and token != "" { return Ok(token) }
  let again = if text(answer.body.get("error") ?? null) == "invalid_grant" { "; sign in again" } else { "" }
  Err(LoginError.Failed(refusal(answer) + again))
}

## Withdraw the access at Google, then forget it here.
export proc logout(directory: Path, project: Str, send: Send) -> Result[Unit, Error] {
  let saved = kept(directory, project)?
  let answer = send(REVOKE, {token: saved.refresh_token})?
  # Google says this of a token that has already ended.
  if answer.status != 200 and text(answer.body.get("error") ?? null) != "invalid_token" { return Err(LoginError.Failed(refusal(answer))) }
  (directory / file_of(project)?).remove()?
  Ok()
}

## Post a form to Google, following no redirect.
export proc post(url: Str, form: Map[Str]) [env, fs, net, error] -> Result[Answer, Error] {
  let headers = [{name: "Content-Type", value: "application/x-www-form-urlencoded"}]
  let found = net.request({method: "POST", url: url, headers: headers, body: bytes.from_text(encoded(form)), timeout: 30s, max_body_bytes: 65536, redirects: 0})?
  Ok(Answer(status: found.status, body: fields_of(json.decode(found.body.utf8() ?? "") ?? null)))
}
