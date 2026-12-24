##! Listens where nothing from the agent may arrive, and logs what does: xsh sink.xsh -- IPV4 IPV6 PORT
##!
##! TCP and UDP over IPv4 and IPv6, and the abstract Unix socket @box31-sink. Answers everything with "sink".

cli main(ipv4: Str, ipv6: Str, port: Int) {
  let c = linux.net_constants()
  var streams: List[Int] = []
  var fds: List[Int] = []
  for place in [{family: "inet", address: ipv4, number: c.AF_INET}, {family: "inet6", address: ipv6, number: c.AF_INET6}, {family: "unix", address: "@box31-sink", number: c.AF_UNIX}] {
    for kind in [c.SOCK_STREAM, c.SOCK_DGRAM] {
      if place.family == "unix" and kind == c.SOCK_DGRAM { continue }
      let fd = linux.socket(place.number, kind)?
      if place.family == "inet6" { linux.setsockopt_int(fd, c.SOL_IPV6, c.IPV6_V6ONLY, 1)? }
      linux.bind(fd, {family: place.family, address: place.address, port: port})?
      if kind == c.SOCK_STREAM {
        linux.listen(fd, 16)?
        streams += [fd]
      }
      fds += [fd]
    }
  }
  eprint "ready"
  while true {
    io.flush_stderr()?
    for ready in unix.poll_fds([{fd: fd, events: ["readable"]} for fd in fds])? {
      if ready.fd in streams {
        let peer = linux.accept(ready.fd)?.fd
        linux.set_socket_timeout(peer, c.SO_RCVTIMEO, 500)?
        let data = match linux.recvfrom(peer, 4096) {
          Ok(message) => message.data.decode_lossy()
          Err(_) => ""
        }
        eprint f"received {data}"
        let _ = linux.sendto(peer, b"sink")
        unix.close_fd(peer)?
      } else {
        let message = linux.recvfrom(ready.fd, 4096)?
        eprint f"received {message.data.decode_lossy()}"
        let _ = linux.sendto(ready.fd, b"sink", message.address.raw)
      }
    }
  }
}
