##! The tailnet as this machine's tailscale reports it: which nodes there are, and whether one can be enrolled.
##! Nothing here joins, signs or changes a node.

use check
use inventory
use tables

const LIMIT = 15s
const NODE_ID = rx"^[A-Za-z0-9]{1,64}$"
const NODE_KEY = rx"^nodekey:[0-9a-f]{64}$"

## One node: its stable ID and key, its MagicDNS label, the host name it reports, and its tailnet address.
export type Node = {id: Str, key: Str, label: Str, hostname: Str, address: Str, online: Bool, expired: Bool}

## This machine's node, and every node it sees, itself included.
export type Tailnet = {self: Node, nodes: List[Node]}

## The first label of a DNS name or host name, in lower case.
export pure first_label(name: Str) -> Str {
  name.split(".")[0].lower()
}

pure text_at(raw: Map[Any], key: Str) -> Str {
  match check.optional(raw, key) {
    found is Str => found
    else => ""
  }
}

pure flag_at(raw: Map[Any], key: Str) -> Bool {
  check.optional(raw, key) == true
}

# An IPv4 address of the range that tailscale assigns, 100.64.0.0/10.
pure assigned(address: Str) -> Bool {
  if !inventory.ipv4(address) {
    return false
  }
  let second = address.split(".")[1].parse_int() ?? 0
  address.starts_with("100.") and second >= 64 and second <= 127
}

# A reported node, or null when it lacks what identifies one: a peer chooses its own host name, so nothing here is trusted.
pure node_of(value: Any) -> Node? {
  let raw = tables.tabled(value)
  let addresses = match check.optional(raw, "TailscaleIPs") {
    found is List[Any] => [item for item in found if item is Str and assigned(check.python_str(item))]
    else => []
  }
  let id = text_at(raw, "ID")
  let key = text_at(raw, "PublicKey")
  if addresses.is_empty() or !NODE_ID.matches(id) or !NODE_KEY.matches(key) {
    return null
  }
  Node(
    id:, key:, label: tui.safe_single_line(first_label(text_at(raw, "DNSName"))), hostname: tui.safe_single_line(text_at(raw, "HostName")),
    address: check.python_str(addresses[0]), online: flag_at(raw, "Online"), expired: flag_at(raw, "Expired"),
  )
}

## Read the output of "tailscale status --json".
export pure parse(text: Str) -> Result[Tailnet, Error] {
  let raw = tables.tabled(json.decode(text)?)
  let state = text_at(raw, "BackendState")
  if state != "Running" {
    fail f"tailscale is not connected here (state {check.quote(state)})"
  }
  guard let self_node = node_of(check.optional(raw, "Self")) else {
    fail "tailscale does not say which node this machine is"
  }
  var nodes = [self_node]
  for peer in tables.tabled(check.optional(raw, "Peer")).values() {
    if let node = node_of(peer) {
      nodes += [node]
    }
  }
  Ok(Tailnet(self: self_node, nodes:))
}

## Ask this machine's tailscale for the tailnet.
export proc read() [env, process, error] -> Result[Tailnet, Error] {
  let out = match try run.capture --text --timeout=LIMIT tailscale status --json {
    Ok(found) => found
    Err(error) => {
      fail f"cannot read the tailnet: {error.message}"
    }
  }
  if !out.status.ok {
    fail f"cannot read the tailnet: {tui.safe_single_line(out.stderr.trim())}"
  }
  match parse(out.stdout) {
    Ok(found) => Ok(found)
    Err(error) => {
      fail f"cannot read the tailnet: {error.message}"
    }
  }
}

## Whether Tailnet Lock holds back a node of this name because no trusted node has signed it; false when tailscale cannot say.
export proc unsigned(name: Str) [env, process, error] -> Bool {
  let asked = try run.capture --text --timeout=LIMIT tailscale lock status --json
  guard let out = asked else {
    return false
  }
  if !out.status.ok {
    return false
  }
  let peers = check.optional(tables.tabled(json.decode(out.stdout) ?? null), "FilteredPeers")
  match peers {
    found is List[Any] => [peer for peer in found if first_label(text_at(tables.tabled(peer), "Name")) == name].len() > 0
    else => false
  }
}

## A node on one line.
export pure describe(node: Node) -> Str {
  let state = if node.expired { "key expired" } else if node.online { "online" } else { "offline" }
  f"{node.address}  node {node.id}  {node.key.byte_slice(0, length: 20)}  {state}"
}

## The one node that can be enrolled as name. Refuses a name that no node or several nodes have, and a node that is offline, expired or not signed.
export proc joined(net: Tailnet, name: Str) [env, process, error] -> Result[Node, Error] {
  let found = [node for node in net.nodes if node.label == name or node.hostname.lower() == name]
  if found.is_empty() {
    if unsigned(name) {
      fail f"{name}: Tailnet Lock holds this node back until a trusted node signs it: tailscale lock sign"
    }
    fail f"{name}: no node of this name is in the tailnet"
  }
  if found.len() > 1 {
    let all = [f"{node.label} ({describe(node)})" for node in found].join("; ")
    fail f"{name}: several nodes have this name; remove the stale ones in the tailscale admin console: {all}"
  }
  let node = found[0]
  if node.label != name {
    fail f"{name}: the node that calls itself so is {check.quote(node.label)} in MagicDNS; rename it in the tailscale admin console"
  }
  if node.expired {
    fail f"{name}: the node's key has expired; log it in again"
  }
  if !node.online {
    fail f"{name}: the node is offline"
  }
  Ok(node)
}
