##! Send requests to Google's APIs with a token from the environment.

use cloud
use stamp

const COMPUTE = "https://compute.googleapis.com/compute/v1/projects/"
const ACCOUNT = rx"^https://iam[.]googleapis[.]com/v1/projects/[a-z0-9-]+/serviceAccounts/[a-z0-9-]+@[a-z0-9-]+[.]iam[.]gserviceaccount[.]com$"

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

# The exact requests that the engine needs. Of service accounts it only reads one.
pure known(method: Str, url: Str) -> Bool {
  url.starts_with(COMPUTE) or (method == "GET" and ACCOUNT.matches(url))
}

## Send one request, following no redirect.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  if !known(method, url) { return Err(cloud.CloudError.Refused(f"not a request that is needed here: {method} {url}")) }
  let token = env.get(TOKEN) ?? ""
  if token == "" { return Err(cloud.CloudError.Invalid(f"{TOKEN} is not set")) }
  let payload = bytes.from_text(if body == null { "" } else { json.encode(body)? })
  let reply = net.request({method: method, url: url, headers: headers(method, token, body), body: payload, timeout: 30s, max_body_bytes: 4194304, redirects: 0})?
  let dates = [header.value for header in reply.headers if header.name.lower() == "date"]
  # An error from a proxy in between need not be JSON.
  Ok(cloud.Response(status: reply.status, body: cloud.object(json.decode(reply.body.utf8() ?? "") ?? null), at: if dates.len() == 1 { date(dates[0]) } else { 0 }))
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
