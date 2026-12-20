##! Send requests to Google's Compute API with a token from the environment.

use cloud

const API = "https://compute.googleapis.com/compute/v1/projects/"

## The variable that holds the access token. The OpenTofu provider reads the same one.
export const TOKEN = "GOOGLE_OAUTH_ACCESS_TOKEN"

## Send one request, following no redirect.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, error] -> Result[cloud.Response, Error] {
  if !url.starts_with(API) { return Err(cloud.CloudError.Refused(f"not a Compute address: {url}")) }
  let token = env.get(TOKEN) ?? ""
  if token == "" { return Err(cloud.CloudError.Invalid(f"{TOKEN} is not set")) }
  let headers = [{name: "Authorization", value: f"Bearer {token}"}, {name: "Content-Type", value: "application/json"}]
  let payload = bytes.from_text(if body == null { "" } else { json.encode(body)? })
  let reply = net.request({method: method, url: url, headers: headers, body: payload, timeout: 30s, max_body_bytes: 4194304, redirects: 0})?
  # An error from a proxy in between need not be JSON.
  Ok(cloud.Response(status: reply.status, body: cloud.object(json.decode(reply.body.utf8() ?? "") ?? null)))
}

## Send one request, if it is one that changes nothing.
export proc look(method: Str, url: Str, body: Map[Any]?) [env, fs, net, error] -> Result[cloud.Response, Error] {
  if method != "GET" { return Err(cloud.CloudError.Refused(f"{method} {url}: only reading is allowed here")) }
  call(method, url, body)
}

## Wait.
export proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  time.sleep(time.millis(ms))?
  Ok()
}
