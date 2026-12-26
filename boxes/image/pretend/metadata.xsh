##! Pretends to be the metadata service of AWS for one connection, which is its standard input and output. Usage: metadata.xsh DIRECTORY
##! What the service holds are files in DIRECTORY, which a test changes while the machine runs, and each request is added to its file `requests`.
##! While there is a file `silent`, nothing answers.

const TOKEN = "pretended-token"
const FILES: Map[Str] = {
  "/latest/user-data": "user-data",
  "/latest/meta-data/spot/instance-action": "spot",
  "/latest/meta-data/events/recommendations/rebalance": "rebalance",
}

type Answer = {status: Int, body: Str}

proc answer(directory: Path, method: Str, target: Str, headers: Map[Str]) -> Result[Answer, Error] {
  if method == "PUT" and target == "/latest/api/token" {
    return Ok(if "x-aws-ec2-metadata-token-ttl-seconds" in headers { Answer(status: 200, body: TOKEN) } else { Answer(status: 400, body: "") })
  }
  return Ok(Answer(status: 401, body: "")) when headers.get("x-aws-ec2-metadata-token") != Ok(TOKEN)
  let held = directory / (FILES.get(target) ?? "none")
  Ok(if held.exists()? { Answer(status: 200, body: held.read_text()?) } else { Answer(status: 404, body: "") })
}

proc main() {
  let directory = Path(args[0])
  var received = b""
  loop {
    let more = unix.read_fd(0, 4096)?
    return when more.is_empty()
    received = bytes.concat([received, more])
    if let head = net.parse_request_head(received)? {
      return when (directory / "silent").exists()?
      let headers: Map[Str] = {[header.name.lower()]: header.value for header in head.headers}
      let found = answer(directory, head.method, head.target, headers)?
      let record = unix.open_fd(directory / "requests", write: true, flags: ["append"])?
      let _ = unix.write_fd(record, bytes.from_text(f"{head.method} {head.target} {found.status}\n"))?
      unix.close_fd(record)
      let _ = unix.write_fd(1, bytes.from_text(f"HTTP/1.1 {found.status} Pretended\r\nContent-Length: {found.body.byte_len()}\r\nConnection: close\r\n\r\n{found.body}"))?
      return
    }
  }
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    eprint $failure.message
    exit 1
  }
}
