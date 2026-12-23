##! A pretended Stats receiver on this machine, for tests/receipts_test.xsh. Usage: fake_stats.xsh DIR
##!
##! It writes its port to DIR/port and each request's body as a line of DIR/requests, and ends when DIR/stop exists. It keeps
##! the events it accepts in DIR/stored, one file each. Each line of DIR/plan spoils one request: a number answers with that
##! status, and `lose` stores the events but closes the connection without an answer. While DIR/refuse exists, a batch with an
##! event that contains its text is refused with the code in DIR/code.

type Received = {eventId: Str}
type Sent = {events: List[Any]}
type Reply = {status: Int, body: Str}

proc request_body(connection: TcpConnection) -> Result[Str, Error] {
  var got = b""
  while true {
    let text = got.utf8() ?? ""
    let parts = text.split("\r\n\r\n")
    if parts.len() > 1 {
      let length = [line.split(":")[1].trim().parse_int()? for line in parts[0].lines() if line.lower().starts_with("content-length:")][0]
      let body = parts[1..].join("\r\n\r\n")
      if body.byte_len() >= length { return Ok(body) }
    }
    let piece = connection.recv(65536, timeout: 5s)?
    if piece.len() == 0 { return Ok("") }
    got = bytes.concat([got, piece])
  }
  Ok("")
}

pure problem(status: Int, code: Str) -> Reply {
  Reply(status:, body: "{\"error\":{\"code\":\"" + code + "\"}}")
}

proc store(dir: Path, body: Str) -> Result[Reply, Error] {
  let events = json.decode(body)?.require(Sent)?.events
  let refused = if (dir / "refuse").exists()? { (dir / "refuse").read_text()? } else { "" }
  if refused != "" and refused in body { return Ok(problem(400, (dir / "code").read_text()?)) }
  var fresh: Map[Str] = {}
  var duplicate = 0
  for event in events {
    let id = event.require(Received)?.eventId
    let text = json.encode(event)?
    let kept = dir / "stored" / id
    if !kept.exists()? {
      fresh[id] = text
    } else if kept.read_text()? == text {
      duplicate += 1
    } else {
      return Ok(problem(409, "event_conflict"))
    }
  }
  for {key, value} in fresh { (dir / "stored" / key).write(value)? }
  Ok(Reply(status: 200, body: json.encode({accepted: fresh.len(), duplicate: duplicate})?))
}

proc next_plan(dir: Path) -> Result[Str, Error] {
  let plan = dir / "plan"
  if !plan.exists()? { return Ok("") }
  let lines = plan.read_text()?.lines()
  if lines.is_empty() { return Ok("") }
  plan.write([f"{line}\n" for line in lines[1..]].join(""))?
  Ok(lines[0])
}

proc serve(dir: Path, connection: TcpConnection) -> Result[Unit, Error] {
  let body = request_body(connection)?
  if body == "" { return Ok() }
  let requests = dir / "requests"
  requests.write((if requests.exists()? { requests.read_text()? } else { "" }) + body + "\n")?
  let planned = next_plan(dir)?
  let reply = if planned in ["", "lose"] { store(dir, body)? } else { problem(planned.parse_int()?, "planned") }
  if planned != "lose" {
    connection.send(bytes.from_text(f"HTTP/1.1 {reply.status} Planned\r\nContent-Type: application/json\r\nContent-Length: {reply.body.byte_len()}\r\nConnection: close\r\n\r\n{reply.body}"))?
  }
  Ok()
}

let dir = Path(args[0])
(dir / "stored").mkdir(parents: true)?
let listener = net.listen("127.0.0.1", 0)?
(dir / "port.new").write(f"{listener.port}")?
(dir / "port.new").rename(to: dir / "port")?
# A test that failed may not say when to stop.
let last = time.now() + 110000
while !(dir / "stop").exists()? and time.now() < last {
  match listener.accept(timeout: 50ms) {
    Ok(connection) => {
      if let Err(failure) = serve(dir, connection) { eprint (failure.message) }
      connection.close()?
    }
    Err(_) => {}
  }
}
