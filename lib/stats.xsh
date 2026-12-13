##! The Stats deployment: its one active receiver guest.

use inventory

## The service that marks a host as the Stats receiver.
export const RECEIVER_SERVICE = "stats-node.main"

## The one active Stats receiver guest, or why the inventory does not select one.
export pure receiver(inv: inventory.Inventory) -> Result[inventory.Host, Str] {
  let refusal = "inventory must select exactly one active Stats receiver"
  guard let scope = inv.scopes.get("stats") else {
    return Err(refusal)
  }
  let candidates = [
    resource.host for resource in inv.resources.values()
    if resource.scope == scope.id and resource.name == RECEIVER_SERVICE and resource.kind == "service" and resource.state == "active" and resource.writer == "iac"
  ]
  if !scope.production_apply or candidates.len() != 1 {
    return Err(refusal)
  }
  match inv.hosts.get(candidates[0]) {
    Ok(host) => Ok(host)
    Err(_) => Err(refusal)
  }
}
