from __future__ import annotations

from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .inventory import Inventory
from .lock import ScopeLock
from .plan import Plan, atomic_json, stale

SCHEMA = 1


class ApplyError(Exception):
    pass


class StalePlan(ApplyError):
    def __init__(self, scope: str) -> None:
        super().__init__(f"{scope}: observation or ledger changed since the plan was written")


class NonEmptyPlan(ApplyError):
    def __init__(self, scope: str, changes: int) -> None:
        super().__init__(f"{scope}: plan has {changes} change(s); production apply refuses a non-empty plan")


@dataclass(frozen=True)
class Receipt:
    scope: str
    revision: str
    plan_digest: str
    observations: tuple[dict[str, str], ...]
    resources: tuple[str, ...]
    outcome: str
    applied_at: str

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "scope": self.scope,
            "revision": self.revision,
            "plan_digest": self.plan_digest,
            "observations": list(self.observations),
            "resources": list(self.resources),
            "outcome": self.outcome,
            "applied_at": self.applied_at,
        }


def apply(
    plan: Plan,
    inventory: Inventory,
    observations: Path,
    state_dir: Path,
    *,
    now: datetime | None = None,
) -> Receipt:
    if plan.scope not in inventory.scopes:
        raise ApplyError(f"{plan.scope}: unknown scope")
    if not inventory.scopes[plan.scope].production_apply:
        raise ApplyError(f"{plan.scope}: scope does not allow production apply")
    expected = {
        resource.id for resource in inventory.resources.values() if resource.scope == plan.scope
    }
    if set(plan.resources) != expected:
        raise ApplyError(f"{plan.scope}: plan resources do not match the ledger")
    with ScopeLock(state_dir, plan.scope):
        if stale(plan, inventory, observations):
            raise StalePlan(plan.scope)
        if plan.changes:
            raise NonEmptyPlan(plan.scope, len(plan.changes))
        moment = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
        receipt = Receipt(
            scope=plan.scope,
            revision=plan.revision,
            plan_digest=plan.digest(),
            observations=tuple(asdict(item) for item in plan.observations),
            resources=plan.resources,
            outcome="no-change",
            applied_at=moment.strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
        )
        name = f"{moment.strftime('%Y%m%dT%H%M%S%fZ')}-{plan.scope}.json"
        atomic_json(state_dir / "receipts", name, receipt.to_json())
        return receipt
