##! Pretended IAM, Cloud Resource Manager and Service Usage APIs. They keep everything in the directory that IAC_FAKE_IAM names.
##!
##! Only the requests and fields in tests/fixtures/cloud/iam_requests.json are accepted, which were taken from Google's API descriptions of the
##! revisions named there. What is answered was written from https://docs.cloud.google.com/iam/docs. A test changes what happens with files in
##! that directory: `fault`, `meddle`, `race`, `lag`, `purged`, `refuse` and `no-etag`.

use cloud

## The variable naming the pretended APIs' directory.
export const VARIABLE = "IAC_FAKE_IAM"

## Everything they know: the state of each API, accounts by address, roles by path, and policies by the path of what they are for.
export type Known = {services: Map[Str], accounts: Map[Map[Any]], roles: Map[Map[Any]], policies: Map[Map[Any]], next: Int}

type Described = {query: List[Str], body: Any}
type Description = {revisions: Map[Str], requests: Map[Described]}

proc directory() [env] -> Path {
  Path(env.get(VARIABLE) ?? "")
}

## Read what they know.
export proc known() [env, fs, error] -> Result[Known, Error] {
  json.decode((directory() / "known.json").read_text()?)?.require(Known)
}

## Replace what they know, as someone else changing the project would.
export proc know(next: Known) [env, fs, error] -> Result[Unit, Error] {
  (directory() / "known.json").write(json.encode(next)?)?
  Ok()
}

## The requests that were sent to change something.
export proc writes() [env, fs, error] -> Result[List[Str], Error] {
  let source = directory() / "writes"
  if source.exists()? { Ok(source.read_text()?.lines()) } else { Ok([]) }
}

proc number(name: Str) [env, fs, error] -> Result[Int, Error] {
  let source = directory() / name
  if source.exists()? { Ok(source.read_text()?.parse_int()?) } else { Ok(0) }
}

# Whether a countdown in a file has not run out yet. Counts down.
proc counted(name: Str) [env, fs, error] -> Result[Bool, Error] {
  let left = number(name)?
  if left > 0 { (directory() / name).write(f"{left - 1}")? }
  Ok(left > 0)
}

pure answer(status: Int, body: Map[Any]) -> cloud.Response {
  cloud.Response(status:, body:, at: 0)
}

pure refusal(status: Int, code: Str, message: Str) -> cloud.Response {
  answer(status, {error: {code: status, message: message, status: code}})
}

# What is wrong with a value, by what Google's description says of it.
pure mistakes(wanted: Any, value: Any, at: Str) -> List[Str] {
  match wanted {
    fields is Map[Any] => {
      if value is Map[Any] {
        return [wrong for {key: name, value: inner} in cloud.object(value) for wrong in if name in fields { mistakes(fields.get(name) ?? null, inner, f"{at}.{name}") } else { [f"{at}.{name}"] }]
      }
      [at]
    }
    items is List[Any] => if value is List[Any] { [wrong for inner in cloud.items_of(value) for wrong in mistakes(items[0], inner, f"{at}[]")] } else { [at] }
    else => {
      let sort_of = cloud.text(wanted)
      let fits = match value {
        found is Str => sort_of == "string" or ("|" in sort_of and found in sort_of.split("|"))
        _found is Int => sort_of == "integer"
        _found is Bool => sort_of == "boolean"
        else => false
      }
      if fits { [] } else { [at] }
    }
  }
}

proc described(method: Str, url: Str, body: Map[Any]?) [fs, error] -> Result[Unit, Error] {
  let all = json.decode((fs.cwd()? / "tests/fixtures/cloud/iam_requests.json").read_text()?)?.require(Description)?
  let parts = url.split("?")
  let names = if parts.len() == 2 { [pair.split("=")[0] for pair in parts[1].split("&")] } else { [] }
  for {key: known, value: wanted} in all.requests {
    if !regex.compile("^" + known.replace(".", with: "[.]").replace("*", with: "[^/:?]+") + "$")?.matches(f"{method} {parts[0]}") { continue }
    for name in names { if name not in wanted.query { fail f"Google knows no {name} here: {method} {url}" } }
    if body != null {
      let wrong = if wanted.body == null { ["a body"] } else { mistakes(wanted.body, body, "") }
      if !wrong.is_empty() { fail f"Google knows no {wrong.join(", ")} here: {method} {url}" }
    }
    return Ok()
  }
  fail f"Google has no such request: {method} {url}"
}

## Answer one request.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  described(method, url, body)?
  if method == "GET" or ":getIamPolicy" in url { return respond(method, url, body ?? {}) }
  let log = directory() / "writes"
  log.write([line + "\n" for line in writes()? + [f"{method} {url.split("googleapis.com/")[1]}"]].join(""))?
  # The first word of `fault` is what happens to the request whose number is the second.
  let fault = directory() / "fault"
  let spoiled = if fault.exists()? { fault.read_text()?.split(" ") } else { ["", "0"] }
  let struck = writes()?.len() == spoiled[1].parse_int()?
  if struck and spoiled[0] == "request" { return Err(cloud.CloudError.Unfinished("connection reset")) }
  let before = known()?
  let reply = respond(method, url, body ?? {})?
  # The policy as it was, as if the change had been taken but not made.
  if struck and spoiled[0] == "before" { return Ok(answer(200, as_read(before.policies.get(url.split("/v")[1].split(":")[0].split("/")[1..].join("/"))?, 3))) }
  if struck and spoiled[0] == "answer" { return Err(cloud.CloudError.Unfinished("connection reset")) }
  if struck and spoiled[0] == "operation" { return Ok(answer(200, {name: "operations/1", done: true, error: {code: 9, message: "billing is off"}})) }
  Ok(reply)
}

proc respond(method: Str, url: Str, body: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  let now = known()?
  let api = url.split("/")[2]
  let path = url.split("?")[0].split(f"{api}/")[1].split("/")[1..].join("/")
  if api == "serviceusage.googleapis.com" { return usage(now, path, url, body) }
  if now.services.get(api) != Ok("ENABLED") { return Ok(refusal(403, "PERMISSION_DENIED", f"{api} has not been used in this project before or it is disabled.")) }
  if path.ends_with(":getIamPolicy") {
    let version = if "requestedPolicyVersion=3" in url or cloud.object(body.get("options") ?? null).get("requestedPolicyVersion") == Ok(3) { 3 } else { 1 }
    return policy_read(now, path.split(":")[0], version)
  }
  if path.ends_with(":setIamPolicy") { return policy_write(path.split(":")[0], cloud.object(body.get("policy") ?? null)) }
  if "/roles" in path { return roles(now, method, path, url, body) }
  accounts(now, method, path, url, body)
}

proc usage(now: Known, path: Str, url: Str, body: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  if path.starts_with("operations/") { return Ok(answer(200, {name: path, done: true, response: {}})) }
  if path.ends_with(":batchGet") {
    let names = [pair.split("/")[-1] for pair in url.split("?")[1].split("&")]
    return Ok(answer(200, {services: [{name: f"projects/900/services/{name}", parent: "projects/900", state: now.services.get(name) ?? "DISABLED"} for name in names]}))
  }
  var services = now.services
  for name in cloud.items_of(body.get("serviceIds") ?? null) { services[cloud.text(name)] = "ENABLED" }
  know({...now, services: services})?
  Ok(answer(200, {name: "operations/acat.p2-900-1"}))
}

pure bindings_of(policy: Map[Any]) -> List[Map[Any]] {
  [cloud.object(item) for item in cloud.items_of(policy.get("bindings") ?? null)]
}

proc policy_read(now: Known, target: Str, version: Int) [env, fs, error] -> Result[cloud.Response, Error] {
  if target not in now.policies { return Ok(refusal(404, "NOT_FOUND", f"Unknown: {target}")) }
  let reply = answer(200, as_read(now.policies.get(target)?, version))
  if (directory() / "no-etag").exists()? { Ok({...reply, body: reply.body.remove("etag")}) } else { Ok(reply) }
}

# A caller that does not ask for version 3 sees roles with a suffix in place of conditions:
# https://docs.cloud.google.com/iam/docs/troubleshooting-withcond
pure as_read(policy: Map[Any], version: Int) -> Map[Any] {
  let conditional = true in ["condition" in binding for binding in bindings_of(policy)]
  let shown = [if "condition" in binding and version != 3 { binding.remove("condition").set("role", f"{cloud.text(binding.get("role") ?? null)}_withcond_1") } else { binding } for binding in bindings_of(policy)]
  let out = policy.set("version", if conditional and version == 3 { 3 } else { 1 })
  if shown.is_empty() { out.remove("bindings") } else { out.set("bindings", shown) }
}

proc policy_write(target: Str, policy: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  if (directory() / "refuse").exists()? { return Ok(refusal(409, "ALREADY_EXISTS", "not a conflict of etags")) }
  if counted("meddle")? {
    let before = known()?
    let theirs = before.policies.get(target)?
    let more: Map[Any] = {role: "roles/viewer", members: [f"user:other-{before.next}@example.com"]}
    know({...before, policies: before.policies.set(target, theirs.set("bindings", bindings_of(theirs) + [more]).set("etag", f"etag-{before.next}")), next: before.next + 1})?
  }
  let now = known()?
  if target not in now.policies { return Ok(refusal(404, "NOT_FOUND", f"Unknown: {target}")) }
  let before = now.policies.get(target)?
  if "etag" in policy and policy.get("etag") != before.get("etag") {
    return Ok(refusal(409, "ABORTED", "There were concurrent policy changes. Please retry the whole read-modify-write with exponential backoff."))
  }
  let conditional = true in ["condition" in binding for binding in bindings_of(before) + bindings_of(policy)]
  let full = policy.get("version") == Ok(3)
  if conditional and !full and "etag" in policy { return Ok(refusal(400, "INVALID_ARGUMENT", "Specified policy version cannot be used with conditional role bindings.")) }
  # Without both, every condition is lost.
  let wanted = [if full { binding } else { binding.remove("condition") } for binding in bindings_of(policy)]
  let held = [f"{cloud.text(binding.get("role") ?? null)} {cloud.text(member)}" for binding in bindings_of(before) for member in cloud.items_of(binding.get("members") ?? null)]
  for binding in wanted {
    let role = cloud.text(binding.get("role") ?? null)
    let members = [cloud.text(member) for member in cloud.items_of(binding.get("members") ?? null)]
    if members.is_empty() { return Ok(refusal(400, "INVALID_ARGUMENT", "A binding has no members.")) }
    for member in members {
      if f"{role} {member}" in held { continue }
      if role.starts_with("projects/") and (role not in now.roles or (now.roles.get(role)?.get("deleted") ?? false) == true) { return Ok(refusal(400, "INVALID_ARGUMENT", f"Role {role} does not exist in the resource's hierarchy.")) }
      if member.starts_with("serviceAccount:") and member.split(":")[1] not in now.accounts { return Ok(refusal(400, "INVALID_ARGUMENT", f"Service account {member.split(":")[1]} does not exist.")) }
    }
  }
  # Without a mask only the bindings and the etag are written.
  let next = before.set("bindings", wanted).set("etag", f"etag-{now.next}")
  know({...now, policies: now.policies.set(target, next), next: now.next + 1})?
  Ok(answer(200, as_read(next, 3)))
}

proc roles(now: Known, method: Str, path: Str, url: Str, body: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  let purged = directory() / "purged"
  let gone = if purged.exists()? { purged.read_text()?.lines() } else { [] }
  if path.ends_with("/roles") {
    let id = cloud.text(body.get("roleId") ?? null)
    let name = f"{path}/{id}"
    if id in gone or (name in now.roles and (now.roles.get(name)?.get("deleted") ?? false) == true) { return Ok(refusal(400, "FAILED_PRECONDITION", f"You can't create a role_id ({id}) which has been marked for deletion.")) }
    if name in now.roles { return Ok(refusal(409, "ALREADY_EXISTS", f"A role named {id} already exists.")) }
    return role_kept(now, name, cloud.object(body.get("role") ?? null).set("name", name))
  }
  let name = path.split(":")[0]
  if name not in now.roles or name.split("/")[-1] in gone { return Ok(refusal(404, "NOT_FOUND", f"The role named {name} was not found.")) }
  let role = now.roles.get(name)?
  let deleted = (role.get("deleted") ?? false) == true
  if method == "GET" { return Ok(answer(200, role)) }
  # Someone else changes the role just before the request arrives.
  if method != "DELETE" and counted("race")? {
    let _ = role_kept(now, name, role.set("includedPermissions", ["compute.zones.get"]))?
    return roles(known()?, method, path, url, body)
  }
  if "etag" in body and body.get("etag") != role.get("etag") { return Ok(refusal(409, "ABORTED", "There were concurrent policy changes.")) }
  if path.ends_with(":undelete") {
    if !deleted { return Ok(refusal(400, "FAILED_PRECONDITION", "The role is not deleted.")) }
    return role_kept(now, name, role.remove("deleted"))
  }
  if deleted { return Ok(refusal(400, "FAILED_PRECONDITION", "The role is deleted.")) }
  if method == "DELETE" { return role_kept(now, name, role.set("deleted", true)) }
  var next = role
  for field in url.split("updateMask=")[1].split(",") { next[field] = body.get(field)? }
  role_kept(now, name, next)
}

proc role_kept(now: Known, name: Str, role: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  let next = role.set("etag", f"etag-{now.next}")
  know({...now, roles: now.roles.set(name, next), next: now.next + 1})?
  Ok(answer(200, next))
}

proc accounts(now: Known, method: Str, path: Str, url: Str, body: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  if method == "POST" {
    let address = f"{cloud.text(body.get("accountId") ?? null)}@{path.split("/")[1]}.iam.gserviceaccount.com"
    if address in now.accounts { return Ok(refusal(409, "ALREADY_EXISTS", f"Service account {address} already exists.")) }
    let account: Map[Any] = {...cloud.object(body.get("serviceAccount") ?? null), email: address, uniqueId: f"{1000 + now.next}"}
    let unset: Map[Any] = {etag: "ACAB"}
    know({...now, accounts: now.accounts.set(address, account), policies: now.policies.set(f"{path}/{address}", unset), next: now.next + 1})?
    return Ok(answer(200, account))
  }
  if path.ends_with("/serviceAccounts") {
    # Two to a page, whatever is asked for.
    let names = now.accounts.keys() |> sort
    let from = if "pageToken=" in url { url.split("pageToken=")[1].percent_decode()?.split("+")[0].parse_int()? } else { 0 }
    let page: Map[Any] = {accounts: [now.accounts.get(names[at])? for at in range(from, names.len()) if at < from + 2]}
    return Ok(answer(200, if from + 2 < names.len() { page.set("nextPageToken", f"{from + 2}+/=") } else { page }))
  }
  let address = path.split("/")[-1]
  if address not in now.accounts { return Ok(refusal(404, "NOT_FOUND", f"Unknown service account {address}")) }
  let account = now.accounts.get(address)?
  # A new account is not seen by everyone at once.
  if method == "GET" { return Ok(if counted("lag")? { refusal(404, "NOT_FOUND", f"Unknown service account {address}") } else { answer(200, account) }) }
  var policies: Map[Map[Any]] = {}
  for {key: target, value: policy} in now.policies {
    if target == path { continue }
    let named = [binding.set("members", [if cloud.text(member) == f"serviceAccount:{address}" { f"deleted:{cloud.text(member)}?uid={cloud.text(account.get("uniqueId") ?? null)}" } else { cloud.text(member) } for member in cloud.items_of(binding.get("members") ?? null)]) for binding in bindings_of(policy)]
    policies[target] = policy.set("bindings", named)
  }
  know({...now, accounts: now.accounts.remove(address), policies: policies})?
  Ok(answer(200, {}))
}
