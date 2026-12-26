##! Send requests to Azure's Resource Manager and tell what their answers mean: done, refused, or that nobody knows.

use aws_xml
use google_login

## The tag of everything that is made here, with what it is for: `lease`, `network` or `image`.
export const TAG = "iac-compute"

## Why there is no result. `Refused` is Azure's own answer. `codes` are its codes, the outermost first, because it puts the reason inside others,
## and `status` is that of HTTP, or zero if Azure had accepted the request and it failed later. It did nothing then, unless `doubt`: an earlier try of the
## same request got no answer, and may have done it. After `Unsure` nobody knows. `Invalid` was found here, before anything was sent.
export error AzureError = Refused(message: Str, codes: List[Str], status: Int, doubt: Bool) | Unsure(message: Str) | Invalid(message: Str)

## A header of a request.
export type Header = {name: Str, value: Str}
## What came back. The names of the headers are in small letters.
export type Reply = {status: Int, headers: Map[Str], body: Bytes}
## Send one request, once. An error means that nobody knows whether it arrived.
export type Send = proc(method: Str, url: Str, headers: List[Header], body: Bytes) [env, fs, net, time, error] -> Result[Reply, Error]
## Wait.
export type Pause = proc(ms: Int) [env, fs, net, time, error] -> Result[Unit, Error]
## Milliseconds since 1970.
export type Clock = proc() [env, fs, net, time, error] -> Result[Int, Error]
## The outside world.
export type World = {send: Send, pause: Pause, now: Clock}
## With what Azure is asked: a token, the subscription, and the regions that are used.
export type Access = {token: Str, subscription: Str, regions: List[Str]}
## A subscription, and how it is asked.
export type Place = {world: World, access: Access}

## A request. `what` names it in messages, and `secrets` must not be in any. With `again` it is sent again if no answer comes: then doing it twice
## must be the same as once.
export type Ask = {method: Str, url: Str, headers: Map[Str], body: Bytes, what: Str, again: Bool, secrets: List[Str]}

## Where the Resource Manager is.
export const MANAGER = "https://management.azure.com"
## Where Graph is, which has the applications and service principals.
export const GRAPH = "https://graph.microsoft.com"
const WAITS = [500, 1000, 2000, 4000, 8000]
# The longest that Azure may ask to wait, in seconds: https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/request-limits-and-throttling
const LONGEST = 300
const PAGES = 500
# How often a change that goes on is looked at, and how many times.
const LOOK = 5000
const LOOKS = 240
const REGION = rx"^[a-z]+[0-9]?$"
const LARGEST = 67108864
const HOSTS = rx"^https://(management[.]azure[.]com|login[.]microsoftonline[.]com|graph[.]microsoft[.]com|prices[.]azure[.]com|[a-z0-9-]+([.][a-z0-9-]+)*[.]blob[.](core[.]windows|storage[.]azure)[.]net)/"

# The version of the API for each kind of resource, the first that fits. All were read on 2026-12-26 from https://github.com/Azure/azure-rest-api-specs
type Pinned = {kind: Str, version: Str}
const VERSIONS = [
  Pinned(kind: "Microsoft.Compute/skus", version: "2021-07-01"),
  Pinned(kind: "Microsoft.Compute/disks", version: "2025-01-02"),
  Pinned(kind: "Microsoft.Compute/snapshots", version: "2025-01-02"),
  Pinned(kind: "Microsoft.Compute/galleries", version: "2025-12-03"),
  Pinned(kind: "Microsoft.Compute/", version: "2025-11-01"),
  Pinned(kind: "Microsoft.Network/", version: "2025-05-01"),
  Pinned(kind: "Microsoft.DevTestLab/", version: "2018-09-15"),
  Pinned(kind: "Microsoft.ComputeSchedule/", version: "2025-05-01"),
  Pinned(kind: "Microsoft.Authorization/", version: "2022-04-01"),
]
const RESOURCES = "2025-04-01"
const SUBSCRIPTIONS = "2022-12-01"
const SUBSCRIPTION_ITSELF = rx"^/subscriptions/[^/]+(/locations)?$"

# Why one try brought no result, if another may. `after` is how many seconds Azure asks to wait.
error Trouble = Slower(message: Str, codes: List[Str], after: Int) | Lost(message: Str, after: Int)

## An ID in the form that Azure wants, which is the same for the same text.
export pure id_of(text: Str) -> Str {
  let digits = hash.sha256(bytes.from_text(text)).hex()
  [digits.byte_slice(start, length:) for {start, length} in [{start: 0, length: 8}, {start: 8, length: 4}, {start: 12, length: 4}, {start: 16, length: 4}, {start: 20, length: 12}]].join("-")
}

## Whether this can be the name of a region.
export pure is_region(name: Str) -> Bool {
  REGION.matches(name)
}

## The version of the API for a kind of resource such as `Microsoft.Compute/disks`.
export pure version(kind: Str) -> Str {
  for one in VERSIONS { return one.version when kind.starts_with(one.kind) }
  RESOURCES
}

pure version_at(path: Str) -> Str {
  return SUBSCRIPTIONS when SUBSCRIPTION_ITSELF.matches(path)
  if path.ends_with("/register") { RESOURCES } else { version(path.split("/providers/")[-1]) }
}

## The whole number at a path, as a number or as a text, or zero.
export pure number_at(value: Any, path: Str) -> Int {
  match aws_xml.at(value, path) {
    text is Str => text.split(".")[0].parse_int() ?? 0
    found => (json.encode(found) ?? "").split(".")[0].parse_int() ?? 0
  }
}

## The path of a resource group.
export pure group_path(access: Access, name: Str) -> Str {
  f"/subscriptions/{access.subscription}/resourceGroups/{name}"
}

# One value, or another if there is none.
pure either(one: Any, other: Any) -> Any {
  if one == null { other } else { one }
}

# An error that Azure put as text into the message of another, or null.
pure quoted(message: Str) -> Any {
  return null unless message.trim().starts_with("{")
  let inner = json.decode(message) ?? null
  either(aws_xml.at(inner, "error"), inner)
}

# Everything that an error consists of, the outermost first.
pure layers(found: Any, depth: Int) -> List[Any] {
  return [] when found == null or depth == 0
  [found, @layers(quoted(aws_xml.text_at(found, "message")), depth - 1), @[layer for inner in aws_xml.list_at(found, "details") for layer in layers(inner, depth - 1)]]
}

type Problem = {codes: List[Str], message: Str}

## What an error of Azure's says: its codes, and its innermost message, which is the only one with the reason.
export pure problem(found: Any) -> Problem {
  let all = layers(found, 6)
  let messages = [aws_xml.text_at(layer, "message") for layer in all if quoted(aws_xml.text_at(layer, "message")) == null]
  Problem([aws_xml.text_at(layer, "code") for layer in all if aws_xml.text_at(layer, "code") != ""], if messages.is_empty() { "" } else { messages[-1] })
}

# The forms of an error: that of the Resource Manager and of Graph, that of the sign-in, and that of storage, which has its code in a header.
pure problem_in(reply: Reply) -> Problem {
  let answer = json.decode(reply.body.utf8() ?? "") ?? null
  let kind = aws_xml.text_at(answer, "error")
  return Problem([kind], aws_xml.text_at(answer, "error_description")) when kind != ""
  let stored = reply.headers.get("x-ms-error-code") ?? ""
  return Problem([stored], "") when answer == null and stored != ""
  problem(either(aws_xml.at(answer, "error"), answer))
}

# Azure's words without what must not be shown.
pure shown(message: Str, secrets: List[Str]) -> Str {
  var out = message.trim().split("\n")[0].trim()
  for secret in secrets { if secret != "" { out = out.replace(secret, with: "...") } }
  out
}

pure judged(ask: Ask, reply: Reply, doubt: Bool) -> Result[Reply, Error] {
  return Ok(reply) when reply.status >= 200 and reply.status < 300
  let found = problem_in(reply)
  let after = (reply.headers.get("retry-after") ?? "").parse_int() ?? 0
  return Err(Trouble.Slower(f"{ask.what}: Azure asks for fewer requests", codes: found.codes, after:)) when reply.status == 429
  return Err(Trouble.Lost(f"{ask.what}: HTTP {reply.status} {found.codes.join(", ")}", after:)) when found.codes.is_empty() or reply.status >= 500 or reply.status == 408
  Err(AzureError.Refused(f"{ask.what}: {found.codes[-1]}: {shown(found.message, ask.secrets)}", codes: found.codes, status: reply.status, doubt:))
}

proc tried(world: World, ask: Ask, doubt: Bool) -> Result[Reply, Error] {
  match world.send(ask.method, ask.url, [Header(name: key, value:) for {key, value} in ask.headers], ask.body) {
    Ok(reply) => judged(ask, reply, doubt)
    Err(AzureError.Invalid) => Err(AzureError.Invalid(f"{ask.what}: not an address that is used here"))
    # The reason can have the address in it, and the address of a disk is a secret.
    Err(_) => Err(Trouble.Lost(f"{ask.what}: the connection failed", after: 0))
  }
}

## Send a request, and again after a while if Azure asks for that or, where it may be repeated, if no answer came.
export proc call(world: World, ask: Ask) -> Result[Reply, Error] {
  var doubt = false
  var after = 0
  var last: AzureError = .Unsure(ask.what)
  for ms in [0, @WAITS] {
    world.pause(if after * 1000 > ms { after * 1000 } else { ms }) when ms > 0
    match tried(world, ask, doubt) {
      Ok(reply) => return Ok(reply)
      Err(Trouble.Slower {message, codes, after: seconds}) => {
        last = .Refused(message, codes:, status: 429, doubt:)
        after = seconds
      }
      Err(Trouble.Lost {message, after: seconds}) => {
        doubt = true
        after = seconds
        last = .Unsure(f"{message}. Nobody knows whether it was done")
        return Err(last) unless ask.again
      }
      Err(failure) => return Err(failure)
    }
    break when after > LONGEST
  }
  Err(last)
}

## Make a resource group, or see that it is there. Its tags are then these.
export proc put_group(place: Place, name: Str, region: Str, tags: Map[Str]) -> Result[Unit, Error] {
  let _ = begin(place, f"making the resource group {name}", "PUT", group_path(place.access, name), body: {location: region, tags: tags})?
}

## What an answer holds, which is JSON or nothing.
export pure decoded(what: Str, body: Bytes) -> Result[Any, AzureError] {
  return Ok({}) when body.is_empty()
  guard let found = json.decode(body.utf8() ?? "") else { fail .Unsure(f"{what}: Azure's answer cannot be read") }
  Ok(found)
}

## Send JSON, or nothing, to a whole address with a token.
export proc send_json(world: World, token: Str, what: Str, method: Str, url: Str, body: Map[Any] = {}, headers: Map[Str] = {}, again = true) -> Result[Reply, Error] {
  # Azure answers 411 to a POST that does not say that it has no body.
  let kind: Map[Str] = if !body.is_empty() { {"content-type": "application/json"} } else if method == "POST" { {"content-length": "0"} } else { {} }
  let payload = if body.is_empty() { b"" } else { bytes.from_text(json.encode(body)?) }
  call(world, Ask(method:, url:, headers: {...kind, ...headers, authorization: f"Bearer {token}"}, body: payload, what:, again:, secrets: [token]))
}

pure address(path: Str, query: Map[Str]) -> Str {
  f"{MANAGER}{path}?{google_login.encoded(query.set("api-version", version_at(path)))}"
}

## Ask for one change, and do not wait for its end. Without `again` it is not repeated if no answer comes.
export proc begin(place: Place, what: Str, method: Str, path: Str, body: Map[Any] = {}, query: Map[Str] = {}, again = true) -> Result[Reply, Error] {
  send_json(place.world, place.access.token, what, method, address(path, query), body:, again:)
}

## Read something.
export proc read(place: Place, what: Str, path: Str, query: Map[Str] = {}) -> Result[Any, Error] {
  Ok(decoded(what, begin(place, what, "GET", path, query:)?.body)?)
}

## Whether an error says that something is not there. A subscription that is not there says nothing about what is in it.
export pure is_missing(failure: Error) -> Bool {
  if let AzureError.Refused {status, codes} = failure { status == 404 and true not in ["Subscription" in code for code in codes] } else { false }
}

## Read something that may not be there. Then it is null.
export proc look(place: Place, what: Str, path: Str, query: Map[Str] = {}) -> Result[Any, Error] {
  match read(place, what, path, query:) {
    Ok(found) => Ok(found)
    Err(failure) => if is_missing(failure) { Ok(null) } else { Err(failure) }
  }
}

## Read every page of a list.
export proc pages(place: Place, what: Str, path: Str, query: Map[Str] = {}) -> Result[List[Any], Error] {
  var found = []
  var url = address(path, query)
  for _ in range(PAGES) {
    let page = decoded(what, send_json(place.world, place.access.token, what, "GET", url)?.body)?
    found += aws_xml.list_at(page, "value")
    let next = aws_xml.text_at(page, "nextLink")
    return Ok(found) when next == ""
    break when next == url
    url = next
  }
  Err(AzureError.Unsure(f"{what}: the list does not end"))
}

## The codes of Azure's refusal, or none for any other error.
export pure codes_of(failure: Error) -> List[Str] {
  if let AzureError.Refused {codes} = failure { codes } else { [] }
}

# What became of a change that Azure had accepted.
pure failed(what: Str, state: Str, reason: Any) -> AzureError {
  let found = problem(reason)
  let end = if state == "Canceled" { "was canceled" } else { "failed" }
  let why = if found.message == "" { "" } else { f": {shown(found.message, [])}" }
  let ended: AzureError = .Refused(f"{what} {end}{why}", codes: [state, @found.codes], status: 0, doubt: false)
  ended
}

# Look at a change that goes on until it has ended: https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/async-operations
proc followed(place: Place, what: Str, url: Str, says_status: Bool) -> Result[Any, Error] {
  for _ in range(LOOKS) {
    guard let reply = send_json(place.world, place.access.token, what, "GET", url) else { |failure|
      return Err(AzureError.Unsure(f"{what}: Azure accepted it, but does not say what became of it: {failure.message}"))
    }
    let answer = decoded(what, reply.body)?
    let state = if says_status { aws_xml.text_at(answer, "status") } else if reply.status == 202 { "" } else { "Succeeded" }
    return Ok(either(aws_xml.at(answer, "properties/output"), answer)) when state == "Succeeded"
    return Err(failed(what, state, aws_xml.at(answer, "error"))) when state in ["Failed", "Canceled"]
    let after = (reply.headers.get("retry-after") ?? "").parse_int() ?? 0
    place.world.pause(if after > 0 and after <= LONGEST { after * 1000 } else { LOOK })
  }
  Err(AzureError.Unsure(f"{what}: Azure accepted it, but it has not ended yet"))
}

## Ask for one change, wait for its end, and return what came of it.
export proc change(place: Place, what: Str, method: Str, path: Str, body: Map[Any] = {}, query: Map[Str] = {}) -> Result[Any, Error] {
  let reply = begin(place, what, method, path, body:, query:)?
  let operation = reply.headers.get("azure-asyncoperation") ?? ""
  let result = reply.headers.get("location") ?? ""
  return followed(place, what, operation, true) when operation != ""
  return followed(place, what, result, false) when result != "" and reply.status == 202
  let answer = decoded(what, reply.body)?
  let state = aws_xml.text_at(answer, "properties/provisioningState")
  if state in ["", "Succeeded"] { Ok(answer) } else { settled(place, what, path) }
}

## Wait until a resource is made, by its own word, and return it.
export proc settled(place: Place, what: Str, path: Str) -> Result[Any, Error] {
  for _ in range(LOOKS) {
    let found = read(place, what, path)?
    let state = aws_xml.text_at(found, "properties/provisioningState")
    return Ok(found) when state == "Succeeded"
    return Err(failed(what, state, aws_xml.at(found, "properties/error"))) when state in ["Failed", "Canceled"]
    place.world.pause(LOOK)
  }
  Err(AzureError.Unsure(f"{what}: Azure accepted it, but it has not ended yet"))
}

## Wait until something is gone.
export proc gone(place: Place, what: Str, path: Str) -> Result[Unit, Error] {
  for _ in range(LOOKS) {
    return when look(place, what, path)? == null
    place.world.pause(LOOK)
  }
  Err(AzureError.Unsure(f"{what}: it is still being deleted"))
}

## Delete something without waiting until it is gone. What is gone already is no error.
export proc drop(place: Place, what: Str, path: Str, query: Map[Str] = {}) -> Result[Unit, Error] {
  if let Err(failure) = begin(place, what, "DELETE", path, query:) { return Err(failure) unless is_missing(failure) }
}

proc send(method: Str, url: Str, headers: List[Header], body: Bytes) [env, fs, net, time, error] -> Result[Reply, Error] {
  let trusted = url.starts_with(MANAGER + "/") or url.starts_with(GRAPH + "/")
  return Err(AzureError.Invalid("")) when !HOSTS.matches(url) or (!trusted and "authorization" in [header.name for header in headers])
  let reply = net.request({method, url, headers, body, timeout: 60s, max_body_bytes: LARGEST, redirects: 0})?
  Ok(Reply(reply.status, {[header.name.lower()]: header.value for header in reply.headers}, reply.body))
}

proc pause(ms: Int) [env, fs, net, time, error] {
  time.sleep(time.millis(ms))
}

proc now() [env, fs, net, time, error] -> Result[Int, Error] {
  Ok(time.now())
}

## Azure itself.
export pure real() -> World {
  World(send:, pause:, now:)
}
