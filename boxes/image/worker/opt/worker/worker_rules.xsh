##! What a worker decides: whether it accepts what it was told, and when it ends. Nothing here reads a clock or a file.

## Why a worker cannot do what it was told. The message never holds a value, because one of them is a secret.
export error RuleError = Refused(message: Str)

## What the user data holds. `ends` is in seconds since 1970.
export type Boot = {schema: Int, lease: Str, ends: Int, campaign: Str, tailnet_key: Str, exit_node: Str?, ssh_keys: List[Str]}
## What a worker keeps of it on its disk.
export type Lease = {lease: Str, ends: Int, campaign: Str, exit_node: Str?}
## When it ends, by the time of day and by nanoseconds since the machine started, so that setting the clock moves nothing to a later time.
export type End = {ends: Int, boot: Int}

## Why a worker stops working.
export enum Reason: Str { Ended = "ended", Spot = "spot", Rebalance = "rebalance" }
## `off` is when the machine is switched off, in nanoseconds since it started.
export type Drain = {reason: Reason, off: Int}

const FIELDS = ["schema", "lease", "ends", "campaign", "tailnet_key", "exit_node", "ssh_keys"]
const LEASE = rx"^w-[0-9a-z]{6}$"
const CAMPAIGN = rx"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$"
# With the signature that Tailnet Lock needs, or without: https://tailscale.com/docs/features/tailnet-lock
const TAILNET_KEY = rx"^tskey-auth-[A-Za-z0-9-]+(--TL[A-Za-z0-9+/=_-]+)?$"
const NODE = rx"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"
const SSH_KEY = rx"^ssh-ed25519 [A-Za-z0-9+/]{68}( [A-Za-z0-9@._-]+)?$"
const MOST_KEYS = 16
const MOST_AHEAD = 604800
const SECOND = 1000000000

## For how long a worker drains before its lease ends.
export const DRAIN = 120
# A Spot instance has two minutes from its notice, which is seen up to a few seconds later:
# https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html
const NOTICE = 110

pure refused(message: Str) -> RuleError {
  RuleError.Refused(message)
}

## An end that a worker accepts: it lies ahead, by a week at most.
export pure accepted_end(ends: Int, now: Int) -> Result[Int, RuleError] {
  return Err(refused("the end of the lease has passed")) when ends <= now
  return Err(refused("the end of the lease is more than a week ahead")) when ends > now + MOST_AHEAD
  Ok(ends)
}

## Read the user data. `now` is in seconds since 1970.
export pure accepted(text: Str, now: Int) -> Result[Boot, RuleError] {
  guard let value = json.decode(text) else { return Err(refused("the user data is not JSON")) }
  guard let fields = value.require(Map[Any]) else { return Err(refused("the user data is not an object")) }
  guard let boot = value.require(Boot) else { return Err(refused("a field of the user data is missing or of the wrong type")) }
  return Err(refused("the user data has a field that this image does not know")) when [name for name in fields.keys() if name not in FIELDS] != []
  return Err(refused("the user data has another schema than this image")) when boot.schema != 1
  return Err(refused("lease is not a name such as w-7f3k2m")) when !LEASE.matches(boot.lease)
  return Err(refused("campaign is not a name")) when !CAMPAIGN.matches(boot.campaign)
  return Err(refused("tailnet_key is not an auth key")) when !TAILNET_KEY.matches(boot.tailnet_key)
  return Err(refused("exit_node is not the name of a node")) when !NODE.matches(boot.exit_node ?? "none")
  return Err(refused("ssh_keys are not between one and 16 Ed25519 public keys")) when boot.ssh_keys.is_empty() or boot.ssh_keys.len() > MOST_KEYS or [key for key in boot.ssh_keys if !SSH_KEY.matches(key)] != []
  let _ = accepted_end(boot.ends, now)?
  Ok(boot)
}

## The end of a lease, once `now` in milliseconds since 1970 and `boot` in nanoseconds since the start are known.
export pure end_of(ends: Int, now: Int, boot: Int) -> End {
  End(ends:, boot: boot + ends * SECOND - now * 1000000)
}

## The nanoseconds that are left until the end, by whichever clock reaches it first.
export pure left(end: End, now: Int, boot: Int) -> Int {
  let by_day = end.ends * SECOND - now * 1000000
  let by_boot = end.boot - boot
  if by_day < by_boot { by_day } else { by_boot }
}

## Whether a worker drains now, for which reason, and when it is switched off. `before` is what was decided earlier, `until_end` is from `left`,
## and `notice` is what the provider has said. A drain never ends later than was decided first.
export pure drain_of(before: Drain?, until_end: Int, notice: Reason?, boot: Int) -> Drain? {
  var found = before
  if let reason = notice {
    let off = boot + NOTICE * SECOND
    if found == null or found.off > off { found = Drain(reason:, off:) }
  }
  let end = boot + until_end
  if until_end <= DRAIN * SECOND and found == null { found = Drain(reason: .Ended, off: end) }
  if let drain = found { if drain.off > end { return {...drain, off: end} } }
  found
}
