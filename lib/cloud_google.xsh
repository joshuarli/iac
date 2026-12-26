##! Send requests to Google's APIs with a token from the environment.

use cloud
use cloud_upload
use google_login
use stamp

const COMPUTE = "https://compute.googleapis.com/compute/v1/projects/"
const ACCOUNT = rx"^https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/serviceAccounts/[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com$"
const OBJECT = rx"^GET https://storage[.]googleapis[.]com/storage/v1/b/iac-trial-[a-z0-9-]+/o/[0-9a-f]{64}[.]tar[.]gz$"
# The requests to Cloud Storage. Each that changes something is for a name starting with iac-trial-, and says what it expects to find.
const STORAGE = [
  rx"^GET https://storage[.]googleapis[.]com/storage/v1/b[?]project=[a-z0-9-]+&prefix=iac-trial-[a-z0-9-]+$",
  OBJECT,
  rx"^POST https://storage[.]googleapis[.]com/storage/v1/b[?]project=[a-z0-9-]+$",
  rx"^POST https://storage[.]googleapis[.]com/upload/storage/v1/b/iac-trial-[a-z0-9-]+/o[?]uploadType=resumable&ifGenerationMatch=0&name=[0-9a-f]{64}[.]tar[.]gz$",
  rx"^DELETE https://storage[.]googleapis[.]com/storage/v1/b/iac-trial-[a-z0-9-]+/o/[0-9a-f]{64}[.]tar[.]gz[?]ifGenerationMatch=[1-9][0-9]*$",
  rx"^DELETE https://storage[.]googleapis[.]com/storage/v1/b/iac-trial-[a-z0-9-]+[?]ifMetagenerationMatch=[1-9][0-9]*$",
]
const SESSION = rx"^https://storage[.]googleapis[.]com/upload/storage/v1/b/iac-trial-[a-z0-9-]+/o[?][A-Za-z0-9_=&%.-]+$"

## The variable that holds the access token. The OpenTofu provider reads the same one.
export const TOKEN = "GOOGLE_OAUTH_ACCESS_TOKEN"

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

## An HTTP date such as `Sun, 20 Dec 2026 09:32:28 GMT` in milliseconds since 1970, or zero if it is not one.
export proc date(value: Str) [time] -> Int {
  let words = value.split(" ")
  if words.len() != 6 or words[2] not in MONTHS or words[5] != "GMT" { return 0 }
  let month = [index + 1 for index in range(12) if MONTHS[index] == words[2]][0]
  let seconds = stamp.parse(f"{words[3]}-{if month < 10 { "0" } else { "" }}{month}-{words[1]}T{words[4]}Z")
  if seconds == null { 0 } else { seconds * 1000 }
}

type Header = {name: Str, value: Str}

## What goes with a request. Google refuses a POST that does not say how long it is, and the runtime does not say so for an empty one.
export pure headers(method: Str, token: Str, body: Map[Any]?) -> List[Header] {
  [Header(name: "Authorization", value: f"Bearer {token}"), Header(name: "Content-Type", value: "application/json")]
    + (if method == "POST" and body == null { [Header(name: "Content-Length", value: "0")] } else { [] })
}

# The questions which permissions the access in use has. They change nothing.
const QUESTION = rx"^https://(cloudresourcemanager[.]googleapis[.]com/v3/projects/[a-z0-9-]+:|iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/serviceAccounts/[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com:|compute[.]googleapis[.]com/compute/v1/projects/[a-z0-9-]+/(global|zones/[a-z0-9-]+)/[a-z]+/[a-z0-9-]+/)testIamPermissions$"

## An access token for a project, from the environment or else from the sign-in.
export proc access_token(project: Str) -> Result[Str, Error] {
  let given = env.get_or(TOKEN, "")?
  if given != "" { return Ok(given) }
  google_login.access(google_login.private_place()?, project, google_login.post, google_login.mint)
}

# A question for the billing export.
const BILLING = rx"^https://bigquery[.]googleapis[.]com/bigquery/v2/projects/[a-z0-9-]+/queries$"

# The exact requests that the engine needs. Of service accounts and archives it only reads one.
pure known(method: Str, url: Str) -> Bool {
  url.starts_with(COMPUTE) or (method == "GET" and ACCOUNT.matches(url)) or OBJECT.matches(f"{method} {url}")
}

type Reply = {status: Int, headers: List[Header], body: Bytes}

proc sent(method: Str, url: Str, body: Map[Any]?) -> Result[Reply, Error] {
  let token = env.get(TOKEN) ?? ""
  if token == "" { return Err(cloud.CloudError.Invalid(f"{TOKEN} is not set")) }
  let payload = bytes.from_text(if body == null { "" } else { json.encode(body)? })
  # A request whose connection fails may have reached Google or not, so the change it belongs to is left for settle.
  match net.request({method: method, url: url, headers: headers(method, token, body), body: payload, timeout: 30s, max_body_bytes: 4194304, redirects: 0}) {
    Ok(reply) => Ok(Reply(status: reply.status, headers: reply.headers, body: reply.body))
    Err(failure) => Err(cloud.CloudError.Unfinished(f"{method} {url}: the connection failed: {failure.message}"))
  }
}

pure decoded(body: Bytes) -> Map[Any] {
  cloud.object(json.decode(body.utf8() ?? "") ?? null)
}

pure header(headers: List[Header], name: Str) -> Str {
  for item in headers { if item.name.lower() == name { return item.value } }
  ""
}

pure answer(reply: Reply) -> cloud_upload.Answer {
  cloud_upload.Answer(status: reply.status, body: decoded(reply.body), location: header(reply.headers, "location"), range: header(reply.headers, "range"))
}

## Send one request to Cloud Storage, following no redirect.
export proc ask(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  let named = cloud.text(cloud.object(body).get("name") ?? null)
  if true not in [pattern.matches(f"{method} {url}") for pattern in STORAGE] or (body != null and !named.starts_with("iac-trial-")) {
    return Err(cloud.CloudError.Refused(f"not a request that is needed here: {method} {url}"))
  }
  Ok(answer(sent(method, url, body)?))
}

type Part = {method: Str, url: Str, headers: List[Header], body: Bytes, timeout: Duration, max_body_bytes: Int, redirects: Int, redirect_limit: Str}

## The request with a part of an archive. The last one has the checksum of the whole, which Google compares before it makes the object:
## https://docs.cloud.google.com/storage/docs/data-validation
export pure part_request(session: Str, data: Bytes, offset: Int, archive: cloud_upload.Archive) -> Part {
  let end = offset + data.len()
  let headers = [Header(name: "Content-Range", value: f"bytes {offset}-{end - 1}/{archive.size}")]
    + (if end == archive.size { [Header(name: "X-Goog-Hash", value: f"md5={archive.md5}")] } else { [] })
  # Cloud Storage says 308 for "send more", which the runtime otherwise takes for a redirect that it may not follow.
  Part(method: "PUT", url: session, headers:, body: data, timeout: 300s, max_body_bytes: 4194304, redirects: 0, redirect_limit: "return")
}

## Send part of an archive. The address is enough to be let in, so the token stays here.
export proc put(session: Str, data: Bytes, offset: Int, archive: cloud_upload.Archive) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  if !SESSION.matches(session) { return Err(cloud.CloudError.Refused("the upload was given an address that is not one of Cloud Storage's")) }
  match net.request(part_request(session, data, offset, archive)) {
    Ok(reply) => Ok(answer(Reply(status: reply.status, headers: reply.headers, body: reply.body)))
    Err(_) => Err(cloud.CloudError.Unfinished(f"the connection failed while sending the bytes from {offset}"))
  }
}

## Send one request to Compute Engine or IAM, or ask Cloud Storage about an archive, following no redirect.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if !known(method, url) { return Err(cloud.CloudError.Refused(f"not a request that is needed here: {method} {url}")) }
  responded(method, url, body)
}

## Ask BigQuery what Google has charged. `cloud_budget.question` makes the only question there is.
export proc query(url: Str, body: Map[Any]) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if !BILLING.matches(url) or !cloud.text(body.get("query") ?? null).starts_with("SELECT ") { return Err(cloud.CloudError.Refused(f"not a question for the billing export: {url}")) }
  responded("POST", url, body)
}

## Ask which of some permissions the access in use has for the thing at an address.
export proc permitted(url: Str, permissions: List[Str]) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if !QUESTION.matches(url) { return Err(cloud.CloudError.Refused(f"not a question about permissions: {url}")) }
  let body: Map[Any] = {permissions: permissions}
  responded("POST", url, body)
}

proc responded(method: Str, url: Str, body: Map[Any]?) -> Result[cloud.Response, Error] {
  let reply = sent(method, url, body)?
  let dates = [header.value for header in reply.headers if header.name.lower() == "date"]
  # An error from a proxy in between need not be JSON.
  Ok(cloud.Response(status: reply.status, body: decoded(reply.body), at: if dates.len() == 1 { date(dates[0]) } else { 0 }))
}

## Send one request, if it is one that changes nothing.
export proc look(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if method != "GET" { return Err(cloud.CloudError.Refused(f"{method} {url}: only reading is allowed here")) }
  call(method, url, body)
}

## Wait.
export proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  time.sleep(time.millis(ms))?
  Ok()
}

## Milliseconds since this machine started, including the time it slept.
export proc uptime() [env, fs, time, error] -> Result[Int, Error] {
  Ok(time.boottime()? / 1000000)
}
