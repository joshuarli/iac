##! Sends finished operations to Stats as application events. This file has no dependencies: copy it verbatim
##! and pin it, as its README describes. The wire contract is section 5 of docs/integration.md in
##! github.com/joshuarli/stats.
##!
##! It keeps nothing and runs nothing in the background. The caller stores each Event durably, sends it, and
##! settles it by the Answer. No value, error or answer of this module contains the ingest token.

## Names this producer in every batch.
export const PACKAGE = {name: "stats-xsh", version: "0.1.0"}

## The configuration file exists but cannot be used. The message never quotes the file.
export error ConfigError = Invalid

## The contract refuses the event or batch. The code is the one the receiver would answer.
export error EventError = Refused(code: Str, message: Str)

const MAX_EVENTS = 128
const MAX_BATCH_BYTES = 65536
const MAX_WORK = 16
const MAX_WORK_VALUE = 1000000000000
const MAX_DURATION_MS = 86400000
const RETENTION_MS = 604800000
const MAX_FUTURE_MS = 300000
const MAX_FILE_BYTES = 16384
const MAX_ANSWER_BYTES = 4096

const SERVICE = rx"^[a-z][a-z0-9-]{0,31}$"
const HOST = rx"^h_[0-9a-f]{32}$"
const EVENT_ID = rx"^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$"
const OPERATION = rx"^[a-z][A-Za-z0-9_.-]{0,63}$"
const OUTCOME = rx"^[a-z][a-z0-9_-]{0,31}$"
const RELEASE = rx"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$"
const WORK_KEY = rx"^[a-z][a-z0-9_]{0,31}$"
const ERROR_CODE = rx"^[a-z][a-z0-9_.-]{0,63}$"
const ANSWER_CODE = rx"^[a-z][a-z0-9_]{0,63}$"
const TOKEN = rx"^[A-Za-z0-9._~+/=-]{1,512}$"
# Plain HTTP would show the token to the network, so only loopback and a tailnet may use it.
const ENDPOINT = rx"^(https://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\])|http://(localhost|127\.0\.0\.1|\[::1\]|[A-Za-z0-9.-]+\.ts\.net))(:[0-9]{1,5})?$"

## Where to send, and as whom. The token stays in its file and is read again for each send, so a rotated token
## needs no restart.
export type Config = {endpoint: Str, service: Str, host: Str, token_file: Path, token_in_config: Bool}

## One finished operation. id comes from event_id; duration_ms and work are the caller's own measurements.
export type Operation = {
  id: Str,
  ended_ms: Int,
  name: Str,
  outcome: Str,
  duration_ms: Int,
  work: Map[Int],
  release: Str,
  error_code: Str?,
}

## An event as it is sent. Store both fields: the same id with the same json is always the same event.
export type Event = {id: Str, json: Str}

## What one request carries. Sending the same body again is always safe.
export type Batch = {ids: List[Str], body: Str}

## How many events the receiver stored now, and how many it already had.
export type Stored = {accepted: Int, duplicate: Int}

## The receiver's stable code. id is the refused event when the batch held only one, and otherwise null: the
## receiver does not say which event it was.
export type Refusal = {code: Str, id: Str?}

## What became of a batch.
##
## Acknowledged: every event is stored, now or by an earlier send.
## Conflict: an event id is already stored with different content. Nothing of the batch was stored.
## Refused: the receiver refuses the content. Nothing was stored, and it would refuse the same bytes again
## (except future_event, which ends when the clocks agree).
## RateLimited: nothing was stored. The receiver counts batches by the minute; send the same bytes later.
## Misconfigured: the token, service or endpoint is wrong, whatever the events are. Keep them.
## Uncertain: a timeout, a failed connection or a failing receiver. Send the same bytes again.
export enum Answer {
    Acknowledged(Stored),
    Conflict(Refusal),
    Refused(Refusal),
    RateLimited,
    Misconfigured(Str),
    Uncertain(Str),
}

pure invalid(message: Str) -> ConfigError { .Invalid(message) }

pure refused(code: Str) -> EventError { .Refused(code:, message: f"Stats refuses this: {code}") }

# The owner and mode come from the descriptor that was read, so the file cannot be swapped in between.
proc read_private(file: Path, label: Str) -> Result[Str, Error] {
  let name: RelPath = fp"{file.name()}".require()?
  let found = fs.open_root(file.parent())?.read_regular(name, max_bytes: MAX_FILE_BYTES)?
  if found.uid != applet.current_euid() or found.mode % 64 != 0 {
    return Err(invalid(f"{label} must belong to this user and be closed to everyone else (mode 0600)"))
  }

  Ok(found.data.utf8()?)
}

pure fields(text: Str) -> Result[Map[Str], ConfigError] {
  # The decoder's own message is dropped: it may quote the text, and the text may hold the token.
  let value = json.decode(text) ?? null
  if let Ok(found) = value.require(Map[Str]) {
    Ok(found)
  } else {
    Err(invalid("the Stats configuration must be one JSON object of strings"))
  }
}

pure field(found: Map[Str], key: Str, shape: Regex) -> Result[Str, ConfigError] {
  let value = found.get(key) ?? ""
  if shape.matches(value) { Ok(value) } else { Err(invalid(f"the Stats configuration has no valid {key}")) }
}

proc token(config: Config) -> Result[Str, Error] {
  let text = read_private(config.token_file, "the Stats token file")?
  let value = if config.token_in_config { field(fields(text)?, "token", TOKEN)? } else { text.trim() }
  if TOKEN.matches(value) { Ok(value) } else { Err(invalid("the Stats token file does not hold a token")) }
}

## Reads the configuration, or null when there is no file: then there is nothing to build and nowhere to send.
## The file is a JSON object of strings, private to this user: endpoint, service, host, and either token or
## token_file, an absolute path to a file that is just as private.
export proc load(file: Path) -> Result[Config?, Error] {
  match fs.stat(file) {
    Ok(_) => {}
    Err(failure) => {
      return Ok(null) when failure is NotFound
      return Err(failure)
    }
  }

  let found = fields(read_private(file, "the Stats configuration")?)?
  for {key, value: _} in found {
    if key not in ["endpoint", "service", "host", "token", "token_file"] {
      return Err(invalid("the Stats configuration has an unknown field"))
    }
  }

  let token_in_config = "token" in found
  if token_in_config == "token_file" in found {
    return Err(invalid("the Stats configuration needs either token or token_file"))
  }

  let token_file = if token_in_config { path.absolute(file)? } else { fp"{found.get("token_file")?}" }
  if ! token_file.starts_with(p"/") {
    return Err(invalid("token_file in the Stats configuration must be an absolute path"))
  }

  let config = Config(
    endpoint: field(found, "endpoint", ENDPOINT)?,
    service: field(found, "service", SERVICE)?,
    host: field(found, "host", HOST)?,
    token_file:,
    token_in_config:,
  )
  let _ = token(config)?
  Ok(config)
}

## The event id of what the caller knows as durable_id, on this host. It is the same after a retry, a second
## reconciliation and a reboot.
export pure event_id(config: Config, durable_id: Str) -> Str {
  hash.sha256(bytes.from_text(f"{config.host}\n{durable_id}")).hex()
}

pure work_allowed(work: Map[Int]) -> Bool {
  return false when work.len() > MAX_WORK
  for {key, value} in work {
    return false when ! WORK_KEY.matches(key) or value < 0 or value > MAX_WORK_VALUE
  }

  true
}

pure refusal(operation: Operation, now_ms: Int) -> Str? {
  return "invalid_event_id" unless EVENT_ID.matches(operation.id)
  return "invalid_time" when operation.ended_ms <= 0
  return "expired_event" when operation.ended_ms <= now_ms - RETENTION_MS
  return "future_event" when operation.ended_ms > now_ms + MAX_FUTURE_MS
  return "invalid_operation" unless OPERATION.matches(operation.name)
  return "invalid_outcome" unless OUTCOME.matches(operation.outcome)
  return "invalid_duration" when operation.duration_ms < 0 or operation.duration_ms > MAX_DURATION_MS
  return "invalid_work" unless work_allowed(operation.work)
  return "invalid_release" unless RELEASE.matches(operation.release)
  let code = operation.error_code
  return "invalid_error" when code != null and (operation.outcome == "ok" or ! ERROR_CODE.matches(code))
  null
}

## Builds the event of one finished operation, or refuses it with the code the receiver would answer. now_ms is
## the current wall clock (time.now()), against which the contract bounds ended_ms.
export pure build(config: Config, operation: Operation, now_ms: Int) -> Result[Event, Error] {
  let code = refusal(operation, now_ms)
  return Err(refused(code)) when code != null
  let common = {
    schemaVersion: 1,
    eventId: operation.id,
    atMs: operation.ended_ms,
    operation: operation.name,
    outcome: operation.outcome,
    durationMs: operation.duration_ms,
    work: operation.work,
    release: operation.release,
    service: config.service,
    host: config.host,
  }
  let error_code = operation.error_code
  let text = if error_code == null {
    json.encode(common)?
  } else {
    json.encode({...common, error: {code: error_code}})?
  }
  Ok(Event(id: operation.id, json: text))
}

pure body(events: List[Str]) -> Result[Str, Error] {
  Ok("{\"events\":[" + events.join(",") + "],\"producer\":" + json.encode(PACKAGE)? + "}")
}

## Splits events, in order, into batches within the contract's 128 events and 64 KiB. No events give no batch.
export pure batches(events: List[Event]) -> Result[List[Batch], Error] {
  let empty = body([])?.byte_len()
  var seen: Set[Str] = set.empty()
  var made: List[Batch] = []
  var ids: List[Str] = []
  var texts: List[Str] = []
  var size = empty - 1
  for event in events {
    return Err(refused("duplicate_event_id")) when event.id in seen
    seen = seen.add(event.id)
    let length = event.json.byte_len()
    return Err(refused("too_large")) when empty + length > MAX_BATCH_BYTES
    if ids.len() == MAX_EVENTS or size + length + 1 > MAX_BATCH_BYTES {
      made += [Batch(ids:, body: body(texts)?)]
      ids = []
      texts = []
      size = empty - 1
    }

    ids += [event.id]
    texts += [event.json]
    size += length + 1
  }

  if ids != [] { made += [Batch(ids:, body: body(texts)?)] }
  Ok(made)
}

type Reply = {status: Int, body: Bytes}

type Problem = {code: Str}

type Envelope = {error: Problem}

pure failure_label(failure: Error) -> Str {
  match failure {
    NetError.Timeout {..} | NetError.ConnectTimeout {..} => "timeout"
    NetError.Connect {..} => "connect"
    NetError.Dns {..} => "dns"
    NetError.Tls {..} | NetError.Certificate {..} | NetError.TrustStore {..} => "tls"
    else => "network"
  }
}

pure stored(reply: Reply) -> Stored? {
  let value = json.decode(reply.body.utf8() ?? "") ?? null
  guard let counts = value.require(Stored) else { return null }
  if counts.accepted < 0 or counts.duplicate < 0 { null } else { counts }
}

# The code of Stats' own error answer, or null when something else answered.
pure problem(reply: Reply, secret: Str) -> Str? {
  let value = json.decode(reply.body.utf8() ?? "") ?? null
  guard let envelope = value.require(Envelope) else { return null }
  let code = envelope.error.code
  if ANSWER_CODE.matches(code) and secret not in code { code } else { null }
}

pure classify(reply: Reply, batch: Batch, secret: Str) -> Answer {
  let status = reply.status
  let http = f"http_{status}"
  if status == 200 or status == 202 {
    let counts = stored(reply)
    return Acknowledged(counts) when counts != null and counts.accepted + counts.duplicate == batch.ids.len()
    return Uncertain("malformed_answer")
  }

  return RateLimited when status == 429
  return Uncertain(http) when status == 408 or status == 425 or status >= 500
  let code = problem(reply, secret)
  return Misconfigured(code ?? http) when code == null or status not in [400, 409, 413]
  let found = Refusal(code:, id: if batch.ids.len() == 1 { batch.ids[0] } else { null })
  if status == 409 { Conflict(found) } else { Refused(found) }
}

## Sends one batch once and says what became of it, within deadline. It never fails and never retries.
export proc send(config: Config, batch: Batch, deadline = 5s) -> Answer {
  guard let secret = token(config) else { return Misconfigured("token_unavailable") }
  let answered = net.request({
    method: "POST",
    url: f"{config.endpoint}/ingest/observe/v1/{config.service}/batches",
    headers: [{name: "Authorization", value: f"Bearer {secret}"}, {name: "Content-Type", value: "application/json"}],
    body: bytes.from_text(batch.body),
    timeout: deadline,
    redirects: 0,
    redirect_limit: "return",
    max_body_bytes: MAX_ANSWER_BYTES,
    truncate_body: true,
  })
  match answered {
    Ok(response) => classify(Reply(response.status, response.body), batch, secret)
    Err(failure) => Uncertain(failure_label(failure))
  }
}
