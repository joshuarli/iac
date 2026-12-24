##! The only way out of the agent's container: one model endpoint, reached through a Unix socket.
##!
##! A request is parsed, checked against closed lists and written anew, so nothing that the container sent reaches the
##! provider unread. The provider's key is added here and is never written, logged or returned. The money spent is in a
##! file, reserved at the worst case before each request, so a proxy that is killed or started again keeps the limit.

const MODEL = "deepseek/deepseek-v4.1-flash-1214"
const TARGET = "/v1/chat/completions"
const HOST = "127.0.0.1:8080"
const LIMIT = 1000000000
# Billionths of a dollar for a token: the highest price of any provider that Vercel lists for this model at
# https://ai-gateway.vercel.sh/v1/models/deepseek/deepseek-v4.1-flash-1214/endpoints, read on 2026-12-24.
const INPUT_PRICE = 300
const CACHED_PRICE = 6
const OUTPUT_PRICE = 1200
const MAX_OUTPUT = 32768
# A token is at least one byte of the request. The provider's chat template adds tokens of its own to it.
const TEMPLATE_TOKENS = 4096
const MAX_HEAD = 16384
const MAX_BODY = 1048576
const MAX_LINE = 1048576
const MAX_ANSWER = 33554432

const REQUEST_FIELDS = ["model", "messages", "tools", "tool_choice", "stream", "stream_options", "max_tokens", "temperature", "reasoning"]
const MESSAGE_FIELDS = ["role", "content", "name", "tool_calls", "tool_call_id", "reasoning", "reasoning_content", "reasoning_details"]
const ROLES = ["system", "user", "assistant", "tool"]

## Why a request was not carried out. The message is one of this module's own and never repeats what was sent.
export error Refused = Request | Budget | Provider

## `upstream` is an origin such as https://example.com. The socket must not exist yet; the ledger may.
export type Gateway = {socket: Path, ledger: Path, upstream: Str, key: Str, seconds: Int}

type Header = {name: Str, value: Str}

type Usage = {input: Int, cached: Int, output: Int}

proc spent(ledger: Path) -> Result[Int, Error] {
  if !ledger.exists()? { return Ok(0) }
  let value = ledger.read_text()?.trim().parse_int()?
  if value < 0 { return Err(Refused.Budget("the ledger is not a sum of money")) }
  Ok(value)
}

proc record(ledger: Path, value: Int) -> Result[Unit, Error] {
  ledger.write_atomic(f"{value}\n")?
  fs.fsync(ledger.parent())
}

pure only(value: Map[Any], names: List[Str], what: Str) -> Result[Unit, Error] {
  for name in value.keys() {
    if name not in names { return Err(Refused.Request(f"{what} has a field that is not allowed")) }
  }
  Ok()
}

pure object(value: Any, what: Str) -> Result[Map[Any], Error] {
  match value.require(Map[Any]) {
    Ok(found) => Ok(found)
    Err(_) => Err(Refused.Request(f"{what} is not an object"))
  }
}

pure items(value: Any, what: Str) -> Result[List[Any], Error] {
  match value.require(List[Any]) {
    Ok(found) => Ok(found)
    Err(_) => Err(Refused.Request(f"{what} is not a list"))
  }
}

pure text(value: Any, what: Str) -> Result[Str, Error] {
  match value.require(Str) {
    Ok(found) => Ok(found)
    Err(_) => Err(Refused.Request(f"{what} is not text"))
  }
}

# Only text: a provider fetches an image or a file from the address that a message names, which would be a way out.
pure check_content(value: Any) -> Result[Unit, Error] {
  if value is Str or value == null { return Ok() }
  for part in items(value, "content")? {
    let fields = object(part, "a content part")?
    only(fields, ["type", "text"], "a content part")?
    if text(fields.get("type") ?? null, "a content type")? != "text" { return Err(Refused.Request("content may only be text")) }
    let _ = text(fields.get("text") ?? null, "content")?
  }
  Ok()
}

pure check_function(value: Any, names: List[Str], what: Str) -> Result[Unit, Error] {
  let fields = object(value, what)?
  only(fields, ["id", "type", "function", "index"], what)?
  if text(fields.get("type") ?? null, what)? != "function" { return Err(Refused.Request(f"{what} is not a function")) }
  only(object(fields.get("function") ?? null, what)?, names, what)
}

pure check_message(value: Any) -> Result[Unit, Error] {
  let fields = object(value, "a message")?
  only(fields, MESSAGE_FIELDS, "a message")?
  if text(fields.get("role") ?? null, "a role")? not in ROLES { return Err(Refused.Request("a message has a role that is not allowed")) }
  check_content(fields.get("content") ?? null)?
  for name in ["name", "tool_call_id", "reasoning", "reasoning_content"] {
    if name in fields { let _ = text(fields.get(name)?, f"a message's {name}")? }
  }
  if "reasoning_details" in fields {
    for part in items(fields.get("reasoning_details")?, "reasoning_details")? {
      let detail = object(part, "a reasoning detail")?
      only(detail, ["type", "text", "summary", "data", "id", "format", "index", "signature"], "a reasoning detail")?
      if text(detail.get("type") ?? null, "a reasoning type")? not in ["reasoning.text", "reasoning.summary", "reasoning.encrypted"] { return Err(Refused.Request("a reasoning type is not allowed")) }
      for value in detail.values() {
        if !(value == null or value is Str or value is Int) { return Err(Refused.Request("a reasoning detail is not plain")) }
      }
    }
  }
  if "tool_calls" in fields {
    for call in items(fields.get("tool_calls")?, "tool_calls")? { check_function(call, ["name", "arguments"], "a tool call")? }
  }
  Ok()
}

## The request to send for the one that arrived, or why there is none.
export pure rewritten(body: Bytes) -> Result[Str, Error] {
  let decoded = match body.utf8() {
    Ok(found) => json.decode(found)
    Err(failure) => Err(failure)
  }
  guard let value = decoded else { return Err(Refused.Request("the body is not JSON")) }
  let fields = object(value, "the body")?
  only(fields, REQUEST_FIELDS, "the body")?
  if text(fields.get("model") ?? null, "model")? != MODEL { return Err(Refused.Request("the model is not allowed")) }
  if (fields.get("stream") ?? null) != true { return Err(Refused.Request("the answer must be streamed")) }
  for message in items(fields.get("messages") ?? null, "messages")? { check_message(message)? }
  var sent: Map[Any] = {model: MODEL, messages: fields.get("messages")?, stream: true, stream_options: {include_usage: true}}
  if "tools" in fields {
    for tool in items(fields.get("tools")?, "tools")? { check_function(tool, ["name", "description", "parameters", "strict"], "a tool")? }
    sent["tools"] = fields.get("tools")?
  }
  if "tool_choice" in fields {
    if text(fields.get("tool_choice")?, "tool_choice")? not in ["auto", "none", "required"] { return Err(Refused.Request("tool_choice is not allowed")) }
    sent["tool_choice"] = fields.get("tool_choice")?
  }
  if "temperature" in fields {
    let given = fields.get("temperature")?
    if !(given is Int or given is Float) { return Err(Refused.Request("temperature is not a number")) }
    sent["temperature"] = given
  }
  if "reasoning" in fields {
    let reasoning = object(fields.get("reasoning")?, "reasoning")?
    only(reasoning, ["effort"], "reasoning")?
    if text(reasoning.get("effort") ?? null, "effort")? not in ["none", "low", "high", "max"] { return Err(Refused.Request("the effort is not allowed")) }
    sent["reasoning"] = reasoning
  }
  guard let asked = (fields.get("max_tokens") ?? MAX_OUTPUT).require(Int) else { return Err(Refused.Request("max_tokens is not a whole number")) }
  if asked < 1 { return Err(Refused.Request("max_tokens is not positive")) }
  sent["max_tokens"] = if asked < MAX_OUTPUT { asked } else { MAX_OUTPUT }
  json.encode(sent)
}

pure valued(headers: List[Header], name: Str) -> List[Str] {
  [header.value for header in headers if header.name.lower() == name]
}

# The length of the body, once everything about the head is as expected.
pure check_head(method: Str, target: Str, version: Str, headers: List[Header]) -> Result[Int, Error] {
  if method != "POST" or target != TARGET or version != "HTTP/1.1" { return Err(Refused.Request("only POST /v1/chat/completions is served")) }
  if valued(headers, "host") != [HOST] { return Err(Refused.Request("the Host header is not allowed")) }
  for name in ["transfer-encoding", "expect", "upgrade", "content-encoding"] {
    if !valued(headers, name).is_empty() { return Err(Refused.Request("a header is not allowed")) }
  }
  let types = valued(headers, "content-type")
  if types.len() != 1 or types[0].lower().split(";")[0].trim() != "application/json" { return Err(Refused.Request("the body must be JSON")) }
  let lengths = valued(headers, "content-length")
  if lengths.len() != 1 or !rx"^(0|[1-9][0-9]{0,8})$".matches(lengths[0]) { return Err(Refused.Request("there must be one plain Content-Length")) }
  let length = lengths[0].parse_int()?
  if length > MAX_BODY { return Err(Refused.Request("the body is too large")) }
  Ok(length)
}

proc received(fd: Int) -> Result[Bytes, Error] {
  let deadline = time.monotonic()? + 30000000000
  var buffer = b""
  var start = 0
  var end = 0
  while true {
    if start == 0 {
      guard let head = net.parse_request_head(buffer) else { return Err(Refused.Request("the head is malformed")) }
      if head != null {
        start = head.consumed
        end = start + check_head(head.method, head.target, head.version, head.headers)?
      }
      if (if start == 0 { buffer.len() } else { start }) > MAX_HEAD { return Err(Refused.Request("the head is too large")) }
    }
    if start > 0 and buffer.len() > end { return Err(Refused.Request("more was sent than one request")) }
    if start > 0 and buffer.len() == end { return Ok(buffer[start..]) }
    if time.monotonic()? > deadline { return Err(Refused.Request("the request took too long")) }
    guard let part = linux.recvfrom(fd, 65536) else { return Err(Refused.Request("the request took too long")) }
    if part.data.is_empty() { return Err(Refused.Request("the request ended early")) }
    buffer = bytes.concat([buffer, part.data])
  }
}

proc send_all(fd: Int, data: Bytes) -> Result[Unit, Error] {
  var rest = data
  while !rest.is_empty() {
    let sent = linux.sendto(fd, rest)?
    rest = rest[sent..]
  }
  Ok()
}

proc reply(fd: Int, status: Int, message: Str) -> Result[Unit, Error] {
  let body = json.encode({error: {message: message, type: "proxy"}})?
  send_all(fd, bytes.from_text(f"HTTP/1.1 {status} Proxy\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"))
}

pure count(fields: Map[Any], name: Str) -> Int {
  (fields.get(name) ?? null).require(Int) ?? -1
}

# What an event says was used, or null. Counts that cannot be true are as good as none.
pure usage_in(line: Bytes) -> Usage? {
  if !line.starts_with(b"data:") { return null }
  guard let event = json.decode(line[5..].utf8() ?? "") else { return null }
  guard let fields = event.require(Map[Any]) else { return null }
  guard let usage = (fields.get("usage") ?? null).require(Map[Any]) else { return null }
  let input = count(usage, "prompt_tokens")
  let output = count(usage, "completion_tokens")
  let details = (usage.get("prompt_tokens_details") ?? null).require(Map[Any]) ?? {}
  let cached = count(details, "cached_tokens")
  if input < 1 or output < 0 { return null }
  Usage(input:, output:, cached: if cached < 0 or cached > input { 0 } else { cached })
}

pure cost(usage: Usage) -> Int {
  (usage.input - usage.cached) * INPUT_PRICE + usage.cached * CACHED_PRICE + usage.output * OUTPUT_PRICE
}

# Pass the answer on line by line. Returns what it cost once it has ended as it should, else null.
proc relay(fd: Int, answer: HttpStream, key: Bytes) -> Result[Int?, Error] {
  send_all(fd, b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n")?
  var pending = b""
  var total = 0
  var price: Int? = null
  while true {
    let part = answer.read(65536)?
    if part == null { return Ok(null) }
    total += part.len()
    if total > MAX_ANSWER { return Err(Refused.Provider("the answer is too large")) }
    pending = bytes.concat([pending, part])
    var end = pending.find(b"\n")
    while end != null {
      let line = pending[..end + 1]
      pending = pending[end + 1..]
      if line.find(key) != null { return Err(Refused.Provider("the answer holds the key")) }
      send_all(fd, line)?
      let seen = usage_in(line)
      if seen != null {
        let now = cost(seen)
        price = if price == null or now > price { now } else { price }
      }
      if line.trim() == b"data: [DONE]" { return Ok(price) }
      end = pending.find(b"\n")
    }
    if pending.len() > MAX_LINE { return Err(Refused.Provider("a line of the answer is too long")) }
  }
}

proc ask(g: Gateway, fd: Int, body: Str) -> Result[Int?, Error] {
  let asked = net.open({
    method: "POST", url: g.upstream + TARGET, body: bytes.from_text(body),
    headers: [{name: "Authorization", value: f"Bearer {g.key}"}, {name: "Content-Type", value: "application/json"}, {name: "Accept", value: "text/event-stream"}],
    redirects: 0, redirect_limit: "return", timeout: 15m, connect_timeout: 20s, headers_timeout: 5m, body_idle_timeout: 3m,
  })
  guard let answer = asked else {
    reply(fd, 502, "the provider could not be reached")?
    return Ok(null)
  }
  let kind = [header.value for header in answer.headers if header.name.lower() == "content-type"]
  if answer.status != 200 or kind.len() != 1 or !kind[0].lower().starts_with("text/event-stream") {
    reply(fd, if answer.status >= 400 and answer.status < 600 { answer.status } else { 502 }, f"the provider answered with status {answer.status}")?
    return Ok(null)
  }
  relay(fd, answer, bytes.from_text(g.key))
}

# One request. Returns the line to log, which holds nothing that either side sent.
proc answer(g: Gateway, fd: Int) -> Result[Str, Error] {
  let prepared = match received(fd) {
    Ok(body) => rewritten(body)
    Err(failure) => Err(failure)
  }
  guard let body = prepared else { |failure|
    let reason = if failure is Refused { failure.message } else { "the request could not be read" }
    let _ = reply(fd, 400, reason)
    return Ok(f"refused: {reason}")
  }
  let before = spent(g.ledger)?
  let worst = (body.byte_len() + TEMPLATE_TOKENS) * INPUT_PRICE + MAX_OUTPUT * OUTPUT_PRICE
  if before + worst > LIMIT {
    let _ = reply(fd, 402, "the spending limit is reached")
    return Ok(f"refused: the spending limit is reached, spent {before} of {LIMIT}")
  }
  record(g.ledger, before + worst)?
  let outcome = try { ask(g, fd, body)? }
  let price = outcome ?? null
  if price == null { return Ok(f"charged the worst case {worst}, spent {before + worst} of {LIMIT}") }
  # More than the worst case means that the reservation is wrong, so no later one can be trusted either.
  if price > worst {
    record(g.ledger, LIMIT)?
    return Ok(f"stopped: an answer cost {price}, more than the worst case {worst}")
  }
  record(g.ledger, before + price)?
  Ok(f"charged {price}, spent {before + price} of {LIMIT}")
}

## Serve one request after another until the time is over.
export proc serve(g: Gateway) -> Result[Unit, Error] {
  if g.key.byte_len() < 8 { return Err(Refused.Provider("there is no key")) }
  let _ = spent(g.ledger)?
  let c = linux.net_constants()
  let listener = linux.socket(c.AF_UNIX, c.SOCK_STREAM)?
  linux.bind(listener, {family: "unix", address: g.socket.display()})?
  linux.listen(listener, 16)?
  let end = time.monotonic()? + g.seconds * 1000000000
  eprint "proxy: ready"
  while time.monotonic()? < end {
    io.flush_stderr()?
    if unix.poll_fds([{fd: listener, events: ["readable"]}], timeout: 1s)?.is_empty() { continue }
    guard let peer = linux.accept(listener) else { continue }
    linux.set_socket_timeout(peer.fd, c.SO_RCVTIMEO, 10000)?
    linux.set_socket_timeout(peer.fd, c.SO_SNDTIMEO, 30000)?
    match answer(g, peer.fd) {
      Ok(line) => eprint f"proxy: {line}"
      Err(_) => return Err(Refused.Budget("the ledger could not be kept"))
    }
    let _ = linux.shutdown(peer.fd, c.SHUT_RDWR)
    unix.close_fd(peer.fd)?
  }
  eprint "proxy: the time is over"
  Ok()
}
