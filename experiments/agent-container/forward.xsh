##! Passes bytes from one address to another, one connection at a time: xsh forward.xsh -- LISTEN CONNECT
##!
##! An address is a path, for a Unix socket, or an IPv4 address with a port.

type Address = {family: Str, address: Str, port: Int}

pure parsed(value: Str) -> Result[Address, Error] {
  if value.starts_with("/") { return Ok(Address(family: "unix", address: value, port: 0)) }
  let parts = value.split(":")
  Ok(Address(family: "inet", address: parts[0], port: parts[1].parse_int()?))
}

proc opened(at: Address) -> Result[Int, Error] {
  let c = linux.net_constants()
  linux.socket(if at.family == "unix" { c.AF_UNIX } else { c.AF_INET }, c.SOCK_STREAM)
}

proc send_all(fd: Int, data: Bytes) -> Result[Unit, Error] {
  var rest = data
  while !rest.is_empty() {
    let sent = linux.sendto(fd, rest)?
    rest = rest[sent..]
  }
  Ok()
}

# Until the far side has ended, or either fails. The near side may end first: the answer still has to come back.
proc relay(near: Int, far: Int) -> Result[Unit, Error] {
  let c = linux.net_constants()
  var reading = [near, far]
  while far in reading {
    for ready in unix.poll_fds([{fd: fd, events: ["readable"]} for fd in reading])? {
      let data = linux.recvfrom(ready.fd, 65536)?.data
      let other = if ready.fd == near { far } else { near }
      if data.is_empty() {
        reading = [fd for fd in reading if fd != ready.fd]
        linux.shutdown(other, c.SHUT_WR)?
      } else { send_all(other, data)? }
    }
  }
  Ok()
}

cli main(listen: Str, connect: Str) {
  let c = linux.net_constants()
  let here = parsed(listen)?
  let there = parsed(connect)?
  let listener = opened(here)?
  if here.family == "inet" { linux.setsockopt_int(listener, c.SOL_SOCKET, c.SO_REUSEADDR, 1)? }
  linux.bind(listener, here)?
  linux.listen(listener, 16)?
  eprint "forward: ready"
  io.flush_stderr()?
  while true {
    let near = linux.accept(listener)?.fd
    let far = opened(there)?
    let _ = try {
      linux.connect(far, there)?
      relay(near, far)?
    }
    unix.close_fd(far)?
    unix.close_fd(near)?
  }
}
