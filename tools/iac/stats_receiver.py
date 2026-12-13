from __future__ import annotations

from .inventory import Host, Inventory

SERVICE = "stats-node.main"


class StatsReceiverError(Exception):
    pass


def receiver(inventory: Inventory) -> Host:
    """The one active Stats receiver guest, for stats-guest."""
    scope = inventory.scopes["stats"]
    candidates = [
        inventory.hosts[resource.host]
        for resource in inventory.resources.values()
        if resource.scope == scope.id and resource.name == SERVICE and resource.kind == "service"
        and resource.state == "active" and resource.writer == "iac"
    ]
    if not scope.production_apply or len(candidates) != 1:
        raise StatsReceiverError("inventory must select exactly one active Stats receiver")
    return candidates[0]
