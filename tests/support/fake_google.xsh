##! A pretended Compute API. It keeps everything in the directory IAC_FAKE_GOOGLE names, and fails as `fault` there says.

use cloud

## The variable naming the pretended API's directory.
export const VARIABLE = "IAC_FAKE_GOOGLE"

## Everything it knows. `seen` maps a request's ID to the name of the operation it started.
export type Known = {resources: Map[Map[Any]], operations: List[Map[Any]], seen: Map[Str], next: Int}

const LINK = "https://www.googleapis.com/compute/v1/"

proc directory() [env] -> Path {
  Path(env.get(VARIABLE) ?? "")
}

## Read what it knows.
export proc known() [env, fs, error] -> Result[Known, Error] {
  let source = directory() / "known.json"
  if !source.exists()? { return Ok(Known(resources: {}, operations: [], seen: {}, next: 1)) }
  json.decode(source.read_text()?)?.require(Known)
}

## Replace what it knows, as someone else changing the project would.
export proc know(next: Known) [env, fs, error] -> Result[Unit, Error] {
  (directory() / "known.json").write(json.encode(next)?)?
  Ok()
}

## How many requests that change something it has been sent.
export proc writes() [env, fs, error] -> Result[Int, Error] {
  let source = directory() / "writes"
  if !source.exists()? { return Ok(0) }
  Ok(source.read_text()?.lines().len())
}

pure answer(status: Int, body: Map[Any]) -> cloud.Response {
  cloud.Response(status:, body:)
}

pure refusal(status: Int, message: Str) -> cloud.Response {
  answer(status, {error: {message: message}})
}

pure text(value: Any) -> Str {
  match value {
    found is Str => found
    else => ""
  }
}

# Google leaves out what is false.
pure reported(fields: Map[Any]) -> Map[Any] {
  var out: Map[Any] = {}
  for {key: name, value: inner} in fields { if (json.encode(inner) ?? "") != "false" { out[name] = inner } }
  out
}

proc change(method: Str, path: Str, request: Str, body: Map[Any]) [env, fs, error] -> Result[cloud.Response, Error] {
  let before = known()?
  if request in before.seen {
    let name = before.seen.get(request)?
    for operation in before.operations { if operation.get("name")? == name { return Ok(answer(200, operation)) } }
  }
  let name = if method == "POST" { text(body.get("name") ?? null) } else { path.split("/")[-1] }
  let target = if method == "POST" { f"{path}/{name}" } else { path }
  if method == "POST" and target in before.resources { return Ok(refusal(409, f"The resource '{name}' already exists")) }
  if method != "POST" and target not in before.resources { return Ok(refusal(404, f"The resource '{name}' was not found")) }
  if method == "DELETE" {
    for {key: other, value: fields} in before.resources {
      if text(fields.get("network") ?? null) == f"{LINK}{target}" { return Ok(refusal(400, f"The network is already being used by '{other}'")) }
    }
  }
  let defaults: Map[Any] = if "/firewalls" in path { {priority: 1000, direction: "INGRESS"} } else { {networkFirewallPolicyEnforcementOrder: "AFTER_CLASSIC_FIREWALL"} }
  let id = if method == "POST" { f"{9000 + before.next}" } else { text(before.resources.get(target)?.get("id") ?? null) }
  let operation: Map[Any] = {name: f"operation-{before.next}", status: "RUNNING", clientOperationId: request, targetId: id}
  let finished: Map[Any] = {...operation, status: "DONE"}
  let resources = match method {
    "POST" => before.resources.set(target, reported({...defaults, ...body, id: id, selfLink: f"{LINK}{target}", creationTimestamp: "now"}))
    "PATCH" => before.resources.set(target, reported({...before.resources.get(target)?, ...body}))
    else => before.resources.remove(target)
  }
  know(Known(resources:, operations: before.operations + [finished], seen: before.seen.set(request, f"operation-{before.next}"), next: before.next + 1))?
  Ok(answer(200, operation))
}

## Answer one request.
export proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, error] -> Result[cloud.Response, Error] {
  let parts = url.split("compute/v1/")[1].split("?")
  let fault = directory() / "fault"
  if method != "GET" {
    let log = directory() / "writes"
    log.write((if log.exists()? { log.read_text()? } else { "" }) + f"{method} {parts[0]}\n")?
    let spoiled = if fault.exists()? { fault.read_text()? } else { "" }
    if spoiled != "" { fault.remove()? }
    # The request is lost on its way there, or its answer on the way back.
    if spoiled == "request" { return Err(cloud.CloudError.Unfinished("connection reset")) }
    # Google accepts the request, and fails later.
    if spoiled == "operation" {
      let before = known()?
      let operation: Map[Any] = {name: f"operation-{before.next}", status: "DONE", clientOperationId: parts[1].split("=")[1], targetId: "0", error: {errors: [{code: "QUOTA_EXCEEDED"}]}}
      know({...before, operations: before.operations + [operation], next: before.next + 1})?
      return Ok(answer(200, {...operation, status: "RUNNING"}))
    }
    let reply = change(method, parts[0], parts[1].split("=")[1], body ?? {})?
    if spoiled == "answer" { return Err(cloud.CloudError.Unfinished("connection reset")) }
    return Ok(reply)
  }
  let now = known()?
  if "/operations" in parts[0] {
    if parts.len() > 1 {
      let request = parts[1].split("%22")[1]
      return Ok(answer(200, {items: [operation for operation in now.operations if operation.get("clientOperationId")? == request]}))
    }
    for operation in now.operations { if operation.get("name")? == parts[0].split("/")[-1] { return Ok(answer(200, operation)) } }
    return Ok(refusal(404, "no such operation"))
  }
  if parts[0] in now.resources { Ok(answer(200, now.resources.get(parts[0])?)) } else { Ok(refusal(404, "not found")) }
}
