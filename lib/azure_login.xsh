##! Sign in to Azure as the service principal that tools/azure_bootstrap.xsh makes, without a person or a browser. No message contains its secret or a token.
##! https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-client-creds-grant-flow

use aws_xml
use azure_api
use files
use google_login

## What is kept between runs, in a file that only its owner can read. `regions` are those that are used, and `until` is when the secret ends.
export type Kept = {tenant: Str, subscription: Str, client: Str, secret: Str, until: Int, regions: List[Str]}
# A token, and until when it can be used.
type Token = {client: Str, token: Str, until: Int}

const GUID = rx"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"
const KEY_FILE = "compute.json"
const TOKEN_FILE = "token.json"
# A token must outlast what is done with it: a launch can take most of this.
const MARGIN = 1200
const VARIABLES = ["AZURE_TENANT_ID", "AZURE_SUBSCRIPTION_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET", "AZURE_REGION"]

## Whether this is an ID as Azure gives them.
export pure is_id(text: Str) -> Bool {
  GUID.matches(text)
}

# The directory for the secret, the token and what may be remembered.
proc directory() -> Result[Path, Error] {
  let home = env.get_or("HOME", "")?
  return Err(azure_api.AzureError.Invalid("HOME is not set")) unless home.starts_with("/")
  Ok(fp"{home}/.local/state/iac/azure")
}

## The file with the secret.
export proc source() [env, error] -> Result[Path, Error] {
  Ok(directory()? / KEY_FILE)
}

# Write a file that only this user can read, all of it or nothing.
proc put(name: Str, text: Str) {
  let place = directory()?
  files.private_directory(place)
  let target = place / name
  let staged = fs.temp_sibling(target)?
  defer { let _ = staged.remove() }
  staged.write(text, mode: 0o600)
  fs.fsync(staged)
  staged.rename(to: target, overwrite: true)
  fs.fsync(place)
}

## Keep the secret.
export proc keep(all: Kept) [env, fs, error] -> Result[Unit, Error] {
  put(KEY_FILE, json.encode(all, pretty: true)? + "\n")
}

# What is wrong with settings, or an empty text.
pure mistaken(all: Kept) -> Str {
  let wrong = [
    {is: false in [is_id(id) for id in [all.tenant, all.subscription, all.client]], why: "the tenant, the subscription or the client is not an ID"},
    {is: all.secret == "", why: "the secret is missing"},
    {is: all.regions.is_empty() or false in [azure_api.is_region(name) for name in all.regions], why: "the regions are missing or not names of regions"},
  ]
  let found = [one.why for one in wrong if one.is]
  if found.is_empty() { "" } else { found[0] }
}

# The text of a file that only this user can read, or null if there is none.
proc private_text(file: Path) -> Result[Str?, Error] {
  return Ok(null) unless file.exists()
  let info = fs.stat(file, follow_symlinks: false)?
  return Err(azure_api.AzureError.Invalid(f"{file} must be a file that only you can read; run: chmod 600 {file}")) when info.kind != "file" or info.mode % 64 != 0 or info.uid != user.current()?.uid
  Ok(file.read_text()?)
}

## What is kept, or null if there is nothing.
export proc kept() [env, fs, error] -> Result[Kept?, Error] {
  let file = source()?
  let text = private_text(file)?
  return Ok(null) when text == null
  # The reason would quote what is in the file.
  guard let found = json.decode(text)?.require(Kept) else { return Err(azure_api.AzureError.Invalid(f"{file} is not what tools/azure_bootstrap.xsh writes")) }
  let wrong = mistaken(found)
  return Err(azure_api.AzureError.Invalid(f"{file}: {wrong}")) when wrong != ""
  Ok(found)
}

proc from_environment() -> Result[Kept?, Error] {
  let values = [env.get_or(name, "")? for name in VARIABLES]
  return Ok(null) when values[3] == ""
  let found = Kept(tenant: values[0], subscription: values[1], client: values[2], secret: values[3], until: 0, regions: [values[4]])
  let wrong = mistaken(found)
  return Err(azure_api.AzureError.Invalid(f"AZURE_CLIENT_SECRET is set, but {wrong}; it needs {VARIABLES.join(", ")}")) when wrong != ""
  Ok(found)
}

## Get a token with the secret.
export proc signed_in(world: azure_api.World, all: Kept) -> Result[Str, Error] {
  let form: Map[Str] = {client_id: all.client, client_secret: all.secret, grant_type: "client_credentials", scope: f"{azure_api.MANAGER}/.default"}
  let what = "signing in to Azure"
  let reply = azure_api.call(world, azure_api.Ask(
    method: "POST", url: f"https://login.microsoftonline.com/{all.tenant}/oauth2/v2.0/token", headers: {"content-type": "application/x-www-form-urlencoded"},
    body: bytes.from_text(google_login.encoded(form)), what:, again: true, secrets: [all.secret],
  ))?
  let answer = azure_api.decoded(what, reply.body)?
  let token = aws_xml.text_at(answer, "access_token")
  return Err(azure_api.AzureError.Unsure(f"{what}: the answer has no token")) when token == ""
  # Without this file the next run signs in again.
  let _ = put(TOKEN_FILE, json.encode(Token(client: all.client, token:, until: world.now()? / 1000 + azure_api.number_at(answer, "expires_in")))?)
  Ok(token)
}

proc remembered(world: azure_api.World, client: Str) -> Result[Str, Error] {
  let text = private_text(directory()? / TOKEN_FILE) ?? null
  return Ok("") when text == null
  guard let found = (json.decode(text) ?? null).require(Token) else { return Ok("") }
  Ok(if found.client == client and found.until - MARGIN > world.now()? / 1000 { found.token } else { "" })
}

## Get access, as the service principal in the environment or else as the one that is kept.
export proc access(world: azure_api.World) [env, fs, net, time, error] -> Result[azure_api.Access, Error] {
  let given = from_environment()?
  let all = if given == null { kept()? } else { given }
  if all == null { return Err(azure_api.AzureError.Invalid(f"there is no secret for Azure: {source()?} is missing; see docs/azure.md")) }
  let known = remembered(world, all.client)?
  Ok(azure_api.Access(token: if known == "" { signed_in(world, all)? } else { known }, subscription: all.subscription, regions: all.regions))
}
