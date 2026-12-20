##! Sign in to Google as a desktop program, without gcloud: https://developers.google.com/identity/protocols/oauth2/native-app
##!
##! The refresh token and the client's secret are kept in one private file. No message contains either, nor an access token.

use files

## Why signing in or renewing access did not work.
export error LoginError = Failed

## An OAuth client for desktop programs. Google's console offers it as a file.
export type Client = {client_id: Str, client_secret: Str}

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
const SCOPES = "openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/compute"
const NAME = "google.json"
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

# The claims of an ID token. It came straight from Google over TLS, so its signature needs no check.
pure claims(id_token: Str) -> Map[Any] {
  let parts = id_token.split(".")
  if parts.len() != 3 { return fields_of(null) }
  let padding = ["", "", "==", "="][parts[1].byte_len() % 4]
  let body = (parts[1].replace("-", with: "+").replace("_", with: "/") + padding).base64_decode() ?? b""
  fields_of(json.decode(body.utf8() ?? "") ?? null)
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

## Where a sign-in is kept.
export proc private_place() -> Result[Path, Error] {
  let home = env.get_or("HOME", "")?
  if !home.starts_with("/") { return Err(LoginError.Failed("HOME is not set")) }
  Ok(Path(home) / ".config/iac")
}

## Sign in as one account and keep what is needed to renew access in a private directory.
export proc login(client: Client, account: Str, directory: Path, send: Send, show: Show) -> Result[Unit, Error] {
  let verifier = url_safe(random.bytes(32)?.base64())
  let state = url_safe(random.bytes(32)?.base64())
  let listener = net.listen("127.0.0.1", 0)?
  let back = f"http://127.0.0.1:{listener.port}"
  let asked = encoded({
    client_id: client.client_id, redirect_uri: back, response_type: "code", scope: SCOPES, state: state, login_hint: account,
    code_challenge: url_safe(hash.sha256(bytes.from_text(verifier)).base64()), code_challenge_method: "S256", access_type: "offline", prompt: "consent",
  })
  show(f"{AUTHORIZE}?{asked}")?
  let code = awaited(listener, state)?
  listener.close()
  let answer = send(TOKEN, {
    client_id: client.client_id, client_secret: client.client_secret, code: code, code_verifier: verifier, grant_type: "authorization_code", redirect_uri: back,
  })?
  if answer.status != 200 { return Err(LoginError.Failed(refusal(answer))) }
  let who = claims(text(answer.body.get("id_token") ?? null))
  let email = text(who.get("email") ?? null)
  let refresh = text(answer.body.get("refresh_token") ?? null)
  let problem = if email != account or (who.get("email_verified") ?? false) != true {
    f"signed in as {email}, not {account}"
  } else if COMPUTE not in text(answer.body.get("scope") ?? null).split(" ") {
    "access to Compute Engine was not granted; tick its box"
  } else if refresh == "" { "Google sent no refresh token" } else { "" }
  if problem != "" {
    # Do not leave a grant behind that nobody keeps.
    let withdrawn = match send(REVOKE, {token: if refresh == "" { text(answer.body.get("access_token") ?? null) } else { refresh }}) {
      Ok(found) => found.status == 200
      Err(_) => false
    }
    return Err(LoginError.Failed(problem + (if withdrawn { "" } else { f"; withdraw that access yourself at {CONNECTIONS}" })))
  }
  let saved = Saved(account:, client_id: client.client_id, client_secret: client.client_secret, refresh_token: refresh)
  let _ = files.write_atomic(directory, NAME, json.encode(saved, pretty: true)? + "\n")?
  Ok()
}

## Who is signed in, or null.
export proc signed_in(directory: Path) -> Result[Saved?, Error] {
  let source = directory / NAME
  if !source.exists()? { return Ok(null) }
  let mode = fs.stat(source)?.mode % 512
  if mode % 64 != 0 { return Err(LoginError.Failed(f"others can read {source}; run: chmod 600 {source}")) }
  Ok(json.decode(source.read_text()?)?.require(Saved)?)
}

proc kept(directory: Path) -> Result[Saved, Error] {
  let saved = signed_in(directory)?
  if saved == null { Err(LoginError.Failed("not signed in; see tools/cloud_login.xsh")) } else { Ok(saved) }
}

## A new access token, good for about an hour. The caller must not print or keep it.
export proc access(directory: Path, send: Send) -> Result[Str, Error] {
  let saved = kept(directory)?
  let answer = send(TOKEN, {client_id: saved.client_id, client_secret: saved.client_secret, refresh_token: saved.refresh_token, grant_type: "refresh_token"})?
  let token = text(answer.body.get("access_token") ?? null)
  if answer.status == 200 and token != "" { return Ok(token) }
  let again = if text(answer.body.get("error") ?? null) == "invalid_grant" { "; sign in again" } else { "" }
  Err(LoginError.Failed(refusal(answer) + again))
}

## Withdraw the access at Google, then forget it here.
export proc logout(directory: Path, send: Send) -> Result[Unit, Error] {
  let saved = kept(directory)?
  let answer = send(REVOKE, {token: saved.refresh_token})?
  # Google says this of a token that has already ended.
  if answer.status != 200 and text(answer.body.get("error") ?? null) != "invalid_token" { return Err(LoginError.Failed(refusal(answer))) }
  (directory / NAME).remove()?
  Ok()
}

## Post a form to Google, following no redirect.
export proc post(url: Str, form: Map[Str]) [env, fs, net, error] -> Result[Answer, Error] {
  let headers = [{name: "Content-Type", value: "application/x-www-form-urlencoded"}]
  let found = net.request({method: "POST", url: url, headers: headers, body: bytes.from_text(encoded(form)), timeout: 30s, max_body_bytes: 65536, redirects: 0})?
  Ok(Answer(status: found.status, body: fields_of(json.decode(found.body.utf8() ?? "") ?? null)))
}
