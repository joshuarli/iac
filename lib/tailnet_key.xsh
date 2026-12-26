##! How a leased machine gets into the tailnet, and how this one knows that it is the right machine.
##!
##! A machine is given one key. It works once, for ten minutes, only for an ephemeral node with `TAG`, and is signed for Tailnet Lock here. So nothing
##! that stays on a machine lets anyone in later. The OAuth client that makes such keys stays in this machine's vault, and may do nothing else.

use cloud
use compute_lease
use files
use stamp
use tailnet

const API = "https://api.tailscale.com/api/v2"
const TAG = "tag:cloud-worker"
const LIFETIME = 600
const LIMIT = 30s
## What the vault calls the secret of the OAuth client.
export const CLIENT = "TS_WORKER_CLIENT_SECRET"
const SECRET = rx"^tskey-client-([A-Za-z0-9]+)-[A-Za-z0-9]+$"
const KEY = rx"^tskey-auth-[A-Za-z0-9-]+$"
# A key as `tailscale lock sign` prints it: https://tailscale.com/docs/features/tailnet-lock
const SIGNED = rx"^tskey-auth-[A-Za-z0-9-]+--TL[A-Za-z0-9+/=_-]+$"
const HOST_KEY = rx"^ssh-ed25519 [A-Za-z0-9+/]{68}$"

type Header = {name: Str, value: Str}
type Access = {access_token: Str}
type Made = {key: Str}
type Peer = {ID: Str, DNSName: Str, Tags: List[Str]?, TailscaleIPs: List[Str]?, Created: Str, Online: Bool}
type Tailnet = {BackendState: Str, Peer: Map[Peer]?}

pure refused(message: Str) -> cloud.CloudError {
  cloud.CloudError.Refused(message)
}

# Tailscale's answer. An error must not show the request, because that holds a secret.
proc posted(address: Str, headers: List[Header], body: Str) -> Result[Any, Error] {
  match net.request({method: "POST", url: f"{API}/{address}", headers: headers, body: bytes.from_text(body), timeout: LIMIT, max_body_bytes: 65536, redirects: 0}) {
    Ok(reply) if reply.status == 200 => json.decode(reply.body as Str)
    Ok(reply) => Err(refused(f"Tailscale answered {reply.status} to {address}"))
    Err(_) => Err(cloud.CloudError.Unfinished(f"Tailscale could not be asked for {address}"))
  }
}

## Access to Tailscale's API for an hour: https://tailscale.com/docs/features/oauth-clients
export proc access() -> Result[Str, Error] {
  let missing = refused(f"there is no OAuth client for the keys of leased machines. In Tailscale's admin console, under Settings, Trust credentials, make an OAuth client with the scope auth_keys and only {TAG}, and put its secret into this machine's vault: vault set {CLIENT}")
  let asked = try run.capture --text --timeout=LIMIT vault get $CLIENT
  guard let out = asked else { return Err(missing) }
  let secret = out.stdout.trim()
  return Err(missing) when ! out.status.ok or secret == ""
  if !SECRET.matches(secret) { return Err(refused(f"{CLIENT} in the vault is not the secret of an OAuth client, which begins with tskey-client-")) }
  let form = [Header(name: "Content-Type", value: "application/x-www-form-urlencoded")]
  Ok(posted("oauth/token", form, f"client_id={secret.split("-")[2]}&client_secret={secret}")?.require(Access)?.access_token)
}

## What is asked for: https://tailscale.com/api#tag/keys/post/tailnet/{tailnet}/keys
export pure wanted(lease: Str) -> Map[Any] {
  {description: lease, expirySeconds: LIFETIME, capabilities: {devices: {create: {reusable: false, ephemeral: true, preauthorized: true, tags: [TAG]}}}}
}

## A key for one machine, signed for Tailnet Lock.
export proc key(lease: Str) -> Result[Str, Error] {
  let headers = [Header(name: "Authorization", value: f"Bearer {access()?}"), Header(name: "Content-Type", value: "application/json")]
  let made = posted("tailnet/-/keys", headers, json.encode(wanted(lease))?)?.require(Made)?.key
  return Err(refused("Tailscale gave no key")) unless KEY.matches(made)
  signed(made)
}

# Everybody on this machine can read a program's arguments, so the key goes into a file that only this user can.
proc signed(made: Str) -> Result[Str, Error] {
  tempdir directory {
    let _ = files.write_atomic(directory, "key", made)?
    let source = f"file:{directory}/key"
    let out = run.capture --text --timeout=LIMIT tailscale lock sign $source
    let found = out.stdout.trim()
    if !out.status.ok or !SIGNED.matches(found) { return Err(refused("tailscale lock sign did not sign the key; is this machine a signer, and this user its operator?")) }
    found
  }
}

## The leased machines in what "tailscale status --json" prints.
export proc parse(text: Str) [time, error] -> Result[List[compute_lease.Node], Error] {
  let status = json.decode(text)?.require(Tailnet)?
  if status.BackendState != "Running" { return Err(refused("tailscale is not connected here")) }
  let none: Map[Peer] = {}
  var found: List[compute_lease.Node] = []
  for peer in (status.Peer ?? none).values() {
    let addresses = peer.TailscaleIPs ?? []
    continue when peer.Tags != [TAG] or addresses.is_empty()
    # Such as 2026-12-22T17:42:27.332189053Z.
    let created = stamp.parse(f"{peer.Created.byte_slice(0, length: 19)}Z") ?? 0
    found += [compute_lease.Node(id: peer.ID, name: tailnet.first_label(peer.DNSName), address: addresses[0], created:, online: peer.Online)]
  }
  Ok(found)
}

## The leased machines in the tailnet.
export proc nodes() -> Result[List[compute_lease.Node], Error] {
  let out = run.capture --text --timeout=LIMIT tailscale status --json
  return Err(refused("tailscale status failed")) unless out.status.ok
  parse(out.stdout)
}

## The key of the SSH server at a node, if this machine can sign in there as `user`. The connection goes through this machine's tailscaled, which
## gives it to the node with that address and to nobody else, so what answers is the machine that used the key made for it. That is why the first
## key that is shown there can be believed, and only that one is believed afterwards.
export proc host_key(name: Str, address: Str, user: Str, identity: Path) -> Result[Str, Error] {
  tempdir directory {
    let known = directory / "known_hosts"
    let options = ["-F", "none", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "IdentitiesOnly=yes", "-o", f"UserKnownHostsFile={known}", "-o", "GlobalKnownHostsFile=none", "-o", "StrictHostKeyChecking=accept-new",
      "-o", "HashKnownHosts=no", "-o", "HostKeyAlgorithms=ssh-ed25519", "-o", f"HostKeyAlias={name}", "-o", "ProxyCommand=tailscale nc %h %p", "-i", identity.display(), f"{user}@{address}", "true"]
    let out = run.capture --text --timeout=LIMIT ssh @options
    if !out.status.ok { return Err(cloud.CloudError.Unfinished(f"{name} does not let this machine in yet")) }
    let lines = [line for line in known.read_text()?.split("\n") if line != ""]
    let shown = if lines.len() == 1 and lines[0].starts_with(f"{name} ") { lines[0].byte_slice(name.byte_len() + 1) } else { "" }
    return Err(refused(f"{name} showed no Ed25519 host key")) unless HOST_KEY.matches(shown)
    shown
  }
}
