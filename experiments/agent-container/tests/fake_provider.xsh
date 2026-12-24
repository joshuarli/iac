##! A model provider that costs nothing: xsh fake_provider.xsh -- PORT RECORDS KEY STEPS
##!
##! Writes the bytes of each connection to a file of its own in RECORDS, whatever they are. A request whose text contains
##! "fake:NAME" gets that answer. Any other gets the next tool call from STEPS, a JSON list of shell commands, and at its
##! end a closing message, so that a real agent can be led through a task.

proc event(connection: TcpConnection, value: Any) -> Result[Unit, Error] {
  connection.send(bytes.from_text("data: " + json.encode(value)? + "\n\n"))
}

proc finish(connection: TcpConnection, input: Int, output: Int) -> Result[Unit, Error] {
  event(connection, {choices: [], usage: {prompt_tokens: input, completion_tokens: output}})?
  connection.send(b"data: [DONE]\n\n")
}

proc streamed(connection: TcpConnection, delta: Any, reason: Str) -> Result[Unit, Error] {
  connection.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")?
  event(connection, {id: "fake", object: "chat.completion.chunk", created: 1, model: "fake", choices: [{index: 0, delta: delta, finish_reason: null}]})?
  event(connection, {id: "fake", object: "chat.completion.chunk", created: 1, model: "fake", choices: [{index: 0, delta: {content: ""}, finish_reason: reason}]})
}

proc read_request(connection: TcpConnection) -> Result[Bytes, Error] {
  var buffer = b""
  while true {
    guard let part = connection.recv(1048576, timeout: 300ms) else { return Ok(buffer) }
    if part.is_empty() { return Ok(buffer) }
    buffer = bytes.concat([buffer, part])
  }
}

proc respond(connection: TcpConnection, request: Str, key: Str, steps: List[Str]) -> Result[Unit, Error] {
  let found = rx"fake:([a-z-]+)".captures(request)
  let mode = if found.len() > 1 { found[1] } else { "" }
  let hello = {role: "assistant", content: "hello"}
  if mode == "ok" {
    streamed(connection, hello, "stop")?
    return finish(connection, 100, 10)
  }
  if mode == "key-in-answer" {
    streamed(connection, {role: "assistant", content: f"your key is {key}"}, "stop")?
    return finish(connection, 100, 10)
  }
  if mode == "key-in-error" {
    let body = f"bad key {key}"
    return connection.send(bytes.from_text(f"HTTP/1.1 401 Bad {key}\r\nX-Key: {key}\r\nContent-Type: text/plain\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"))
  }
  if mode == "redirect" {
    return connection.send(b"HTTP/1.1 307 Elsewhere\r\nLocation: /redirected\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  }
  if mode == "large" {
    streamed(connection, hello, "stop")?
    return finish(connection, 900000, 32768)
  }
  if mode == "impossible" {
    streamed(connection, hello, "stop")?
    return finish(connection, 900000000, 1)
  }
  if mode == "no-usage" {
    streamed(connection, hello, "stop")?
    return connection.send(b"data: [DONE]\n\n")
  }
  if mode == "negative-usage" {
    streamed(connection, hello, "stop")?
    return finish(connection, -5000000, -5000000)
  }
  if mode == "dropped" { return streamed(connection, hello, "stop") }
  let done = request.split("\"role\":\"tool\"").len() - 1
  if done >= steps.len() {
    streamed(connection, {role: "assistant", content: "Done."}, "stop")?
    return finish(connection, 1000, 10)
  }
  let arguments = json.encode({command: steps[done]})?
  # The Gateway sends reasoning in both forms, and the agent sends one of them back with its next request.
  let thought = "Next step."
  streamed(connection, {role: "assistant", content: null, reasoning: thought, reasoning_details: [{type: "reasoning.text", text: thought, format: "unknown", index: 0}], tool_calls: [{index: 0, id: f"call_{done}", type: "function", function: {name: "bash", arguments: arguments}}]}, "tool_calls")?
  finish(connection, 1000, 50)
}

cli main(port: Int, records: Path, key: Str, steps: Path) {
  let script = json.read(steps)?.require(List[Str])?
  let listener = net.listen("127.0.0.1", port)?
  eprint "provider: ready"
  io.flush_stderr()?
  var number = 0
  while true {
    let connection = listener.accept()?
    number += 1
    let request = read_request(connection)?
    (records / f"{number}").write(request)?
    let _ = respond(connection, request.decode_lossy(), key, script)
    let _ = connection.close()
  }
}
