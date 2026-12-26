##! Send requests to AWS's APIs and tell what their answers mean: done, refused, or that nobody knows.

use aws_sign
use aws_xml
use google_login

## Why there is no result. `Refused` is AWS's own answer, with its code. It did nothing then, unless `doubt`: an earlier try of the same request got no answer,
## and may have done it. After `Unsure` nobody knows. `Invalid` was found here, before anything was sent.
export error AwsError = Refused(message: Str, code: Str, doubt: Bool) | Unsure(message: Str) | Invalid(message: Str)

## The services that are used, by the names that requests are signed with.
export enum Service: Str {
  Ec2 = "ec2", Ebs = "ebs", Scheduler = "scheduler", Quotas = "servicequotas", Sts = "sts", Iam = "iam", Pricing = "pricing", FreeTier = "freetier",
}

## A header of a request.
export type Header = {name: Str, value: Str}
## What came back. `kind` is the header `x-amzn-ErrorType`, or empty.
export type Reply = {status: Int, kind: Str, body: Bytes}
## Send one signed request, once. An error means that nobody knows whether it arrived.
export type Send = proc(method: Str, url: Str, headers: List[Header], body: Bytes) [env, fs, net, time, error] -> Result[Reply, Error]
## Wait.
export type Pause = proc(ms: Int) [env, fs, net, time, error] -> Result[Unit, Error]
## Milliseconds since 1970.
export type Clock = proc() [env, fs, net, time, error] -> Result[Int, Error]
## The outside world.
export type World = {send: Send, pause: Pause, now: Clock}
## With what AWS is asked: a key, the account it belongs to, the regions that are used, and whether Spot instances may be offered.
export type Access = {keys: aws_sign.Keys, account: Str, regions: List[Str], spot: Bool}
## One region, and how it is asked.
export type Place = {world: World, access: Access, region: Str}

## A request. `what` names it in messages. With `again` it is sent again if no answer comes: then doing it twice must be the same as once.
export type Ask = {service: Service, region: Str, method: Str, path: Str, query: Map[Str], headers: Map[Str], body: Bytes, what: Str, again: Bool}

# AWS asks for some seconds, then more: https://docs.aws.amazon.com/ec2/latest/devguide/eventual-consistency.html
const WAITS = [500, 1000, 2000, 4000, 8000]
const PAGES = 500
# The region of what belongs to no region.
const GLOBAL = "us-east-1"
const REGION = rx"^[a-z]{2}(-[a-z]+)+-[0-9]{1,2}$"
const VERSIONS: Map[Str] = {ec2: "2016-11-15", sts: "2011-06-15", iam: "2010-05-08"}
const TARGETS: Map[Str] = {servicequotas: "ServiceQuotasV20190624", pricing: "AWSPriceListService", freetier: "AWSFreeTierService"}
const FORM = "application/x-www-form-urlencoded; charset=utf-8"
const SLOWER = ["RequestLimitExceeded", "Throttling", "ThrottlingException", "RequestThrottleException", "RequestThrottledException", "TooManyRequestsException"]
# What an account's owner cannot allow. AWS says this only in the text: https://docs.aws.amazon.com/IAM/latest/UserGuide/troubleshoot_access-denied.html
const POLICY = rx"explicit deny in a (service|resource) control policy"
const HOSTS = rx"^https://((ec2|ebs|scheduler|servicequotas|sts)[.][a-z0-9-]+[.]amazonaws[.]com|iam[.]amazonaws[.]com|api[.]pricing[.]us-east-1[.]amazonaws[.]com|freetier[.]us-east-1[.]api[.]aws)/"
const LARGEST = 67108864

# Why one try brought no result, if another may.
error Trouble = Slower(message: Str, code: Str) | Lost

## Whether this can be the name of a region.
export pure is_region(name: Str) -> Bool {
  REGION.matches(name)
}

pure host(service: Service, region: Str) -> Str {
  match service {
    Pricing => f"api.pricing.{GLOBAL}.amazonaws.com"
    FreeTier => f"freetier.{GLOBAL}.api.aws"
    Iam => "iam.amazonaws.com"
    else => f"{service}.{region}.amazonaws.com"
  }
}

pure region_of(service: Service, region: Str) -> Str {
  if service in [Pricing, FreeTier, Iam] { GLOBAL } else { region }
}

type Problem = {code: Str, message: Str}

# The forms of an error: EC2's, that of STS and IAM, and that of the services which speak JSON.
pure problem(reply: Reply) -> Problem {
  let body = reply.body.utf8() ?? ""
  if body.trim().starts_with("<") {
    let answer = aws_xml.read(body) ?? {}
    let found = aws_xml.at(answer, if "Response" in answer { "Response/Errors/Error" } else { "ErrorResponse/Error" })
    return Problem(code: aws_xml.text_at(found, "Code"), message: aws_xml.text_at(found, "Message"))
  }
  let answer = json.decode(body) ?? null
  let kind = if reply.kind == "" { aws_xml.text_at(answer, "__type") } else { reply.kind }
  let words = aws_xml.text_at(answer, "message")
  Problem(code: kind.split(":")[0].split("#")[-1], message: if words == "" { aws_xml.text_at(answer, "Message") } else { words })
}

# AWS's words without what must not be shown. After a wrong signature it repeats the request with the token in it, from the second line on.
pure shown(message: Str, keys: aws_sign.Keys) -> Str {
  var out = message.split("\n")[0].split(" Encoded authorization failure message")[0]
  for secret in [keys.secret, keys.token] { if secret != "" { out = out.replace(secret, with: "...") } }
  out
}

# Whether EC2 had no room. It answers this with a status that otherwise means that nobody knows:
# https://docs.aws.amazon.com/ec2/latest/devguide/errors-overview.html#api-error-codes-table-server
pure no_room(code: Str) -> Bool {
  code.starts_with("Insufficient") or code == "UnfulfillableCapacity"
}

# What an answer means. `doubt` is whether an earlier try got none.
pure judged(ask: Ask, keys: aws_sign.Keys, reply: Reply, doubt: Bool) -> Result[Reply, Error] {
  return Ok(reply) when reply.status >= 200 and reply.status < 300
  let found = problem(reply)
  let words = shown(found.message, keys)
  let place = f"{ask.what} in {region_of(ask.service, ask.region)}"
  return Err(Trouble.Slower(f"{place}: AWS asks for fewer requests: {found.code}", code: found.code)) when found.code in SLOWER or reply.status == 429
  # The only one of these that AWS says to repeat: https://docs.aws.amazon.com/ebs/latest/userguide/error-retries.html
  return Err(Trouble.Lost(f"{place}: {words}")) when found.code == "ValidationException" and words.starts_with("Failed to read block data")
  return Err(Trouble.Lost(f"{place}: HTTP {reply.status} {found.code}")) when found.code == "" or (reply.status >= 500 and !no_room(found.code))
  let why = if POLICY.matches(words) { "a service control policy of the account forbids it, which only the policy's owner can change" } else { words }
  Err(AwsError.Refused(f"{place}: {found.code}: {why}", code: found.code, doubt:))
}

proc tried(world: World, keys: aws_sign.Keys, ask: Ask, doubt: Bool) -> Result[Reply, Error] {
  let place = host(ask.service, ask.region)
  let at = time.format_ms(world.now()?, "%Y%m%dT%H%M%SZ", utc: true)?
  let request = aws_sign.Request(method: ask.method, host: place, path: ask.path, query: ask.query, headers: ask.headers, body: ask.body)
  let signed = aws_sign.signed(request, keys, region_of(ask.service, ask.region), f"{ask.service}", at)?
  let asked = google_login.encoded(ask.query)
  let url = f"https://{place}{ask.path}{if asked == "" { "" } else { f"?{asked}" }}"
  match world.send(ask.method, url, [Header(name: key, value:) for {key, value} in signed.remove("host")], ask.body) {
    Ok(reply) => judged(ask, keys, reply, doubt)
    Err(failure) => Err(Trouble.Lost(f"{ask.what}: the connection failed: {failure.message}"))
  }
}

## Send a request, and again after a while if AWS asks for that or, where it may be repeated, if no answer came.
export proc call(world: World, keys: aws_sign.Keys, ask: Ask) -> Result[Reply, Error] {
  return Err(AwsError.Invalid(f"not a region: {ask.region}")) unless is_region(ask.region)
  var doubt = false
  var last: AwsError = .Unsure(ask.what)
  for ms in [0, @WAITS] {
    world.pause(ms) when ms > 0
    match tried(world, keys, ask, doubt) {
      Ok(reply) => return Ok(reply)
      Err(Trouble.Slower {message, code}) => { last = .Refused(message, code:, doubt:) }
      Err(Trouble.Lost {message}) => {
        doubt = true
        last = .Unsure(f"{message}. Nobody knows whether it was done")
        return Err(last) unless ask.again
      }
      Err(failure) => return Err(failure)
    }
  }
  Err(last)
}

# Nested values as the parameters of a query: `{Filter: [{Name: "a", Value: ["b"]}]}` is `Filter.1.Name=a&Filter.1.Value.1=b`.
pure flat(prefix: Str, value: Any) -> Map[Str] {
  var out: Map[Str] = {}
  let dot = if prefix == "" { "" } else { "." }
  match value {
    found is Str => { out[prefix] = found }
    found is Map[Any] => { for {key, value: inner} in found { out = {...out, ...flat(f"{prefix}{dot}{key}", inner)} } }
    found is List[Any] => { for index, inner in found { out = {...out, ...flat(f"{prefix}{dot}{index + 1}", inner)} } }
    else => { out[prefix] = json.encode(value) ?? "" }
  }
  out
}

## Ask one of the services that take a form and answer with XML. Returns what is inside the answer.
export proc query(world: World, keys: aws_sign.Keys, service: Service, region: Str, action: Str, fields: Map[Any], again = true) -> Result[Any, Error] {
  let form = flat("", fields).set("Action", action).set("Version", VERSIONS.get(f"{service}")?)
  let what = f"{service} {action}"
  let reply = call(world, keys, Ask(
    service:, region:, method: "POST", path: "/", query: {}, headers: {"content-type": FORM}, body: bytes.from_text(google_login.encoded(form)), what:, again:,
  ))?
  match aws_xml.read(reply.body.utf8() ?? "") {
    Ok(root) if f"{action}Response" in root => Ok(root.get(f"{action}Response")?)
    else => Err(AwsError.Unsure(f"{what}: AWS did it, but its answer cannot be read"))
  }
}

## Ask EC2.
export proc ec2(place: Place, action: Str, fields: Map[Any], again = true) -> Result[Any, Error] {
  query(place.world, place.access.keys, .Ec2, place.region, action, fields, again:)
}

## Ask EC2 about something that was made a moment ago, which not all of EC2 may know yet:
## https://docs.aws.amazon.com/ec2/latest/devguide/eventual-consistency.html
export proc soon(place: Place, action: Str, fields: Map[Any]) -> Result[Any, Error] {
  for ms in WAITS {
    match ec2(place, action, fields) {
      Ok(found) => return Ok(found)
      Err(failure) => return Err(failure) unless code_of(failure).ends_with(".NotFound")
    }
    place.world.pause(ms)
  }
  ec2(place, action, fields)
}

## Ask EC2 for every page of a list, which is called `set` in its answers.
export proc pages(place: Place, action: Str, fields: Map[Any], set: Str) -> Result[List[Any], Error] {
  var found = []
  var token = ""
  for _ in range(PAGES) {
    let page = ec2(place, action, if token == "" { fields } else { fields.set("NextToken", token) })?
    found += aws_xml.list_at(page, set)
    let next = aws_xml.text_at(page, "nextToken")
    return Ok(found) when next == ""
    break when next == token
    token = next
  }
  Err(AwsError.Unsure(f"ec2 {action} in {place.region}: the list does not end"))
}

pure decoded(what: Str, body: Bytes) -> Result[Map[Any], AwsError] {
  if let Ok(found is Map[Any]) = json.decode(body.utf8() ?? "") { Ok(found) } else { Err(.Unsure(f"{what}: AWS's answer cannot be read")) }
}

## Ask one of the services that take JSON. All that is asked of them only reads.
export proc read(place: Place, service: Service, action: Str, body: Map[Any]) -> Result[Map[Any], Error] {
  let what = f"{service} {action}"
  let headers: Map[Str] = {"content-type": if service == .FreeTier { "application/x-amz-json-1.0" } else { "application/x-amz-json-1.1" }, "x-amz-target": f"{TARGETS.get(f"{service}")?}.{action}"}
  let reply = call(place.world, place.access.keys, Ask(service:, region: place.region, method: "POST", path: "/", query: {}, headers:, body: bytes.from_text(json.encode(body)?), what:, again: true))?
  Ok(decoded(what, reply.body)?)
}

## Ask one of the services whose requests are a method and a path.
export proc rest(place: Place, service: Service, what: Str, method: Str, path: Str, query: Map[Str], body: Map[Any]?) -> Result[Map[Any], Error] {
  let payload = if body == null { b"" } else { bytes.from_text(json.encode(body)?) }
  let headers: Map[Str] = {"content-type": "application/json"}
  let reply = call(place.world, place.access.keys, Ask(service:, region: place.region, method:, path:, query:, headers:, body: payload, what: f"{service} {what}", again: true))?
  if reply.body.is_empty() { Ok({}) } else { Ok(decoded(f"{service} {what}", reply.body)?) }
}

## The code of AWS's refusal, or an empty text for any other error.
export pure code_of(failure: Error) -> Str {
  if let AwsError.Refused {code} = failure { code } else { "" }
}

proc send(method: Str, url: Str, headers: List[Header], body: Bytes) [env, fs, net, time, error] -> Result[Reply, Error] {
  return Err(AwsError.Invalid(f"not an address of AWS's that is used here: {url}")) unless HOSTS.matches(url)
  let reply = net.request({method, url, headers, body, timeout: 60s, max_body_bytes: LARGEST, redirects: 0})?
  let kinds = [header.value for header in reply.headers if header.name.lower() == "x-amzn-errortype"]
  Ok(Reply(reply.status, if kinds.is_empty() { "" } else { kinds[0] }, reply.body))
}

proc pause(ms: Int) [env, fs, net, time, error] {
  time.sleep(time.millis(ms))
}

proc now() [env, fs, net, time, error] -> Result[Int, Error] {
  Ok(time.now())
}

## AWS itself.
export pure real() -> World {
  World(send:, pause:, now:)
}
