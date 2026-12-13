"""Operator lifecycle commands addressed by workload id: deploy, rollback and status."""

from __future__ import annotations

import hashlib
import contextlib
import dataclasses
import json
import re
import secrets
import shutil
import sys
import tomllib
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from . import deploy as contract
from . import lifecycle
from .deploy import ContainerDesired, DeployError, Descriptor, Desired
from .inventory import Host, Inventory
from .plan import atomic_bytes
from .transport import Transport

TARGET = re.compile(r"^([a-z][a-z0-9-]*)(?::([a-z][a-z0-9-]*))?$")
MARKER_TIMEOUT = 10
CREDENTIALS = Path("~/.config/iac/stats")


DEPLOYED = frozenset({"deployed", "no-op", "recovered"})
ROLLED_BACK = frozenset({"rolled-back"})


class OperateError(Exception):
    """A refusal the operator can fix; usage marks a wrong invocation (exit 2)."""

    def __init__(self, message: str, *, usage: bool = False) -> None:
        self.usage = usage
        super().__init__(message)


@dataclass(frozen=True)
class Outcome:
    receipt: lifecycle.Receipt
    notes: tuple[str, ...]
    succeeded: frozenset[str]

    @property
    def ok(self) -> bool:
        return self.receipt.result in self.succeeded


def resolve(root: Path, inventory: Inventory, spec: str) -> Desired | ContainerDesired:
    match = TARGET.fullmatch(spec)
    if match is None:
        raise OperateError(f"{spec!r} is not WORKLOAD or WORKLOAD:ENVIRONMENT", usage=True)
    workload, environment = match.group(1), match.group(2)
    try:
        if environment is None:
            names = contract.workload_environments(root, workload)
            if len(names) != 1:
                choices = ", ".join(f"{workload}:{name}" for name in names)
                raise OperateError(f"{workload} has several environments; name one of {choices}", usage=True)
            environment = names[0]
        return contract.load_workload(root, workload, environment, inventory)
    except DeployError as error:
        raise OperateError(str(error)) from error


def _confirm(desired: Desired | ContainerDesired, yes: bool) -> None:
    if not desired.target.disposable and not yes:
        raise OperateError(f"{desired.target.label} is a production target; pass --yes to confirm", usage=True)


def _store(state: Path) -> Path:
    return state / "artifacts"


def _entry(state: Path, sha256: str, workload: str, environment: str) -> Path:
    return _store(state) / sha256 / f"{workload}.{environment}"


def _archive_of(descriptor: Descriptor) -> Path:
    return descriptor.descriptor_path.parent / descriptor.archive_path


def descriptor_sha256(descriptor: Descriptor) -> str:
    return hashlib.sha256(descriptor.descriptor_path.read_bytes()).hexdigest()


def selection_line(descriptor: Descriptor) -> str:
    return (
        f'artifact = {{ release = "{descriptor.release}", sha256 = "{descriptor.archive_sha256}", '
        f'descriptor = "{descriptor_sha256(descriptor)}" }}'
    )


def _verify(descriptor: Descriptor, archive: Path) -> None:
    data = archive.read_bytes()
    try:
        contract.verify_archive(descriptor, hashlib.sha256(data).hexdigest(), len(data))
    except DeployError as error:
        raise OperateError(f"artifact {descriptor.release} failed verification: {error}") from error


def import_artifact(state: Path, path: Path) -> Descriptor:
    """Copy a verified descriptor and archive into the content-addressed store; return the stored descriptor."""
    descriptor_path = path / "artifact.json" if path.is_dir() else path
    try:
        source = contract.load_descriptor(descriptor_path)
    except (DeployError, OSError) as error:
        raise OperateError(str(error)) from error
    _verify(source, _archive_of(source))
    selected = contract.Selected(
        release=source.release, sha256=source.archive_sha256, descriptor=descriptor_sha256(source)
    )
    destination = _entry(state, source.archive_sha256, source.workload, source.environment)
    if destination.is_dir():
        try:
            existing = hashlib.sha256((destination / "artifact.json").read_bytes()).hexdigest()
            stored = stored_artifact(
                state, dataclasses.replace(selected, descriptor=existing), source.workload, source.environment
            )
        except (OperateError, OSError):
            shutil.rmtree(destination)
        else:
            return _refresh_descriptor(state, stored, source, descriptor_path, selected)
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = destination.parent / f".{destination.name}.{secrets.token_hex(4)}"
    try:
        atomic_bytes(staging, "artifact.json", descriptor_path.read_bytes())
        archive = staging / source.archive_path
        atomic_bytes(archive.parent, archive.name, _archive_of(source).read_bytes())
        try:
            staging.rename(destination)
        except OSError:
            if not destination.is_dir():
                raise
    finally:
        shutil.rmtree(staging, ignore_errors=True)
        with contextlib.suppress(OSError):
            # rmdir removes the digest directory only while it is empty, so a concurrent import keeps it.
            destination.parent.rmdir()
    return stored_artifact(state, selected, source.workload, source.environment)


def _refresh_descriptor(
    state: Path, stored: Descriptor, source: Descriptor, descriptor_path: Path, selected: contract.Selected
) -> Descriptor:
    """Keep the stored descriptor equal to the one being imported; the archive bytes are the same by digest."""
    document = descriptor_path.read_bytes()
    if stored.descriptor_path.read_bytes() == document:
        return stored
    directory = stored.descriptor_path.parent
    archive = directory / source.archive_path
    if not archive.is_file():
        atomic_bytes(archive.parent, archive.name, _archive_of(source).read_bytes())
    atomic_bytes(directory, "artifact.json", document)
    print(
        f"iac: replaced the stored descriptor of {source.workload}:{source.environment} {source.release} "
        f"({source.archive_sha256[:12]}); the archive bytes are unchanged",
        file=sys.stderr,
    )
    return stored_artifact(state, selected, source.workload, source.environment)


def stored_artifact(state: Path, selected: contract.Selected, workload: str, environment: str) -> Descriptor:
    """Return the stored descriptor of an archive packaged for workload:environment.

    The same archive bytes can be packaged for several environments, so each
    environment keeps its own descriptor under the archive digest.
    """
    path = _entry(state, selected.sha256, workload, environment) / "artifact.json"
    if not path.is_file():
        raise OperateError(
            f"selected artifact {selected.release} ({selected.sha256[:12]}) is not in the local store; "
            "import it with --artifact PATH"
        )
    try:
        descriptor = contract.load_descriptor(path)
    except DeployError as error:
        raise OperateError(str(error)) from error
    if descriptor.release != selected.release or descriptor.archive_sha256 != selected.sha256:
        raise OperateError(f"stored artifact {selected.sha256[:12]} does not match the selected release {selected.release}")
    if descriptor_sha256(descriptor) != selected.descriptor:
        raise OperateError(
            f"the stored descriptor of {workload}:{environment} {selected.release} ({descriptor_sha256(descriptor)[:12]}) "
            f"is not the selected descriptor {selected.descriptor[:12]}; import the selected artifact with --artifact PATH "
            "or commit the new selection"
        )
    _verify(descriptor, _archive_of(descriptor))
    return descriptor


def _selected_artifact(state: Path, desired: Desired | ContainerDesired, host: Host, transport: Transport) -> Descriptor:
    """The selected artifact from the local store, fetched first from the target's retained copy when this controller lacks it."""
    selected = desired.selected
    assert selected is not None
    workload, environment = desired.target.workload, desired.target.environment
    if not (_entry(state, selected.sha256, workload, environment) / "artifact.json").is_file():
        fetched = state / "fetched" / f"{selected.release}.{secrets.token_hex(4)}"
        try:
            lifecycle.fetch_artifact(host, transport, _lock_root(desired), selected.release, fetched)
            import_artifact(state, fetched)
        except lifecycle.LifecycleError as error:
            raise OperateError(
                f"selected artifact {selected.release} ({selected.sha256[:12]}) is not in the local store and "
                f"could not be fetched from {host.id}: {error.message}; import it with --artifact PATH"
            ) from error
        finally:
            shutil.rmtree(fetched, ignore_errors=True)
    return stored_artifact(state, selected, workload, environment)


def _lock_root(desired: Desired | ContainerDesired) -> str:
    return desired.install_root if isinstance(desired, ContainerDesired) else desired.root


def _stats_origin(root: Path) -> str:
    path = root / "inventory" / "shared" / "stats.toml"
    try:
        document = tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError) as error:
        raise OperateError(f"{path}: {error}") from error
    origin = document.get("origin")
    if not isinstance(origin, str) or not re.fullmatch(r"https?://[A-Za-z0-9.-]+(?::[0-9]+)?", origin):
        raise OperateError(f"{path}: origin must be an http(s) origin")
    return origin


def credential_path(service: str) -> Path:
    return CREDENTIALS.expanduser() / f"{service}-deploy.json"


def emitter(root: Path, desired: Desired | ContainerDesired) -> lifecycle.Emit | None:
    """Post markers to Stats with the service deploy credential; a failure leaves the marker pending."""
    service = desired.marker_service
    if service is None:
        return None
    origin = _stats_origin(root)

    def emit(marker: lifecycle.Marker) -> None:
        path = credential_path(service)
        try:
            credential = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError as error:
            raise RuntimeError(f"Stats deploy credential {path} is missing") from error
        token = credential.get("deployToken") if isinstance(credential, dict) else None
        hosts = credential.get("hostIds") if isinstance(credential, dict) else None
        if not isinstance(token, str) or not isinstance(hosts, list) or not hosts:
            raise RuntimeError(f"Stats deploy credential {path} has no deployToken and hostIds")
        body = json.dumps(
            {"markerId": marker.id, "version": marker.version, "message": marker.message, "hostIds": hosts, "atMs": marker.at_ms}
        ).encode()
        request = urllib.request.Request(
            f"{origin}/ingest/services/{service}/deployments",
            data=body,
            method="POST",
            headers={"authorization": f"Bearer {token}", "content-type": "application/json", "accept": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=MARKER_TIMEOUT) as response:
                if response.status not in {200, 201}:
                    raise RuntimeError(f"Stats answered {response.status}")
        except urllib.error.HTTPError as error:
            error.close()
            if 400 <= error.code < 500 and error.code not in {408, 429}:
                raise lifecycle.MarkerRejected(f"Stats refused the marker with {error.code}") from error
            raise RuntimeError(f"Stats answered {error.code}") from error
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            raise RuntimeError(f"Stats is unreachable: {error}") from error

    return emit


def _lifecycle_state(state: Path) -> Path:
    return state / "lifecycle"


def deploy(
    root: Path,
    inventory: Inventory,
    spec: str,
    state: Path,
    *,
    artifact: Path | None,
    yes: bool,
    transport: Transport,
) -> Outcome:
    desired = resolve(root, inventory, spec)
    _confirm(desired, yes)
    notes: list[str] = []
    if artifact is not None:
        descriptor = import_artifact(state, artifact)
        selected = desired.selected
        if selected is None or (selected.sha256, selected.descriptor) != (
            descriptor.archive_sha256, descriptor_sha256(descriptor)
        ):
            notes.append(
                f"{desired.target.label} deploys {descriptor.release} by explicit --artifact; record it in "
                f"inventory/workloads/{desired.target.workload}.toml as {selection_line(descriptor)}"
            )
    elif desired.selected is not None:
        descriptor = _selected_artifact(state, desired, inventory.hosts[desired.target.host], transport)
    else:
        raise OperateError(f"{desired.target.label} has no selected artifact; pass --artifact PATH", usage=True)
    host = inventory.hosts[desired.target.host]
    life = _lifecycle_state(state)
    emit = emitter(root, desired)
    lifecycle.settle(host, transport, desired, life)
    run = lifecycle.new_run()
    archive = _archive_of(descriptor)
    if isinstance(desired, ContainerDesired):
        plan = lifecycle.ContainerPlan(
            target=desired.target, descriptor=descriptor, run=run,
            observed=lifecycle.observe_container(host, transport, desired.container),
            mode=desired.mode, container=desired.container, port=desired.port, health_host=desired.health_host,
            install_root=desired.install_root, staging_root=desired.staging_root, activator=desired.activator,
            mounts=desired.mounts, probe=desired.probe,
        )
        receipt = lifecycle.deploy_container(host, transport, plan, archive, life, emit=emit)
    else:
        native = lifecycle.Plan(
            target=desired.target, descriptor=descriptor, root=desired.root, run=run,
            observed=lifecycle.observe(host, transport, desired.root, desired.config),
            services=desired.services, config=desired.config, probe=desired.probe, retain=desired.retain,
            restart=desired.restart, restart_on_release=desired.restart_on_release,
            account=desired.account, secrets=desired.secrets,
        )
        receipt = lifecycle.deploy(host, transport, native, archive, life, emit=emit)
    return Outcome(receipt, tuple(notes), DEPLOYED)


def rollback(
    root: Path,
    inventory: Inventory,
    spec: str,
    state: Path,
    *,
    release: str | None,
    yes: bool,
    transport: Transport,
) -> Outcome:
    desired = resolve(root, inventory, spec)
    _confirm(desired, yes)
    host = inventory.hosts[desired.target.host]
    life = _lifecycle_state(state)
    emit = emitter(root, desired)
    lifecycle.settle(host, transport, desired, life)
    run = lifecycle.new_run()
    if isinstance(desired, ContainerDesired):
        receipt = lifecycle.rollback_container(
            host, transport, desired, life, run=run,
            observed=lifecycle.observe_container(host, transport, desired.container), release=release, emit=emit,
        )
    else:
        receipt = lifecycle.rollback(
            host, transport, desired, life, run=run,
            observed=lifecycle.observe(host, transport, desired.root, desired.config), release=release, emit=emit,
        )
    return Outcome(receipt, (), ROLLED_BACK)


@dataclass(frozen=True)
class Settled:
    result: str | None
    kept: str | None


def settle(
    root: Path, inventory: Inventory, spec: str, state: Path, *, takeover: str | None, yes: bool, transport: Transport
) -> Settled:
    """Settle the target's interrupted run and give the target the selected artifact this controller holds.

    takeover names a run whose original controller the operator knows is gone.
    """
    if takeover is not None and not lifecycle.RUN.fullmatch(takeover):
        raise OperateError(f"{takeover!r} is not a run identity", usage=True)
    desired = resolve(root, inventory, spec)
    _confirm(desired, yes)
    host = inventory.hosts[desired.target.host]
    result = lifecycle.settle(host, transport, desired, _lifecycle_state(state), takeover=takeover)
    selected, kept = desired.selected, None
    if selected is not None and (
        _entry(state, selected.sha256, desired.target.workload, desired.target.environment) / "artifact.json"
    ).is_file():
        descriptor = stored_artifact(state, selected, desired.target.workload, desired.target.environment)
        if lifecycle.keep_artifact(host, transport, _lock_root(desired), descriptor, _archive_of(descriptor)):
            kept = descriptor.release
    return Settled(result, kept)


def _observe(host: Host, transport: Transport, desired: Desired | ContainerDesired) -> lifecycle.Observed | lifecycle.ContainerObserved:
    if isinstance(desired, ContainerDesired):
        return lifecycle.observe_container(host, transport, desired.container)
    return lifecycle.observe(host, transport, desired.root, desired.config)


def backup(root: Path, inventory: Inventory, spec: str, state: Path, *, yes: bool, transport: Transport) -> lifecycle.BackupRecord:
    desired = resolve(root, inventory, spec)
    _confirm(desired, yes)
    if desired.backup is None:
        raise OperateError(f"{desired.target.label} declares no backup in inventory/workloads/{desired.target.workload}.toml")
    host = inventory.hosts[desired.target.host]
    life = _lifecycle_state(state)
    lifecycle.settle(host, transport, desired, life)
    return lifecycle.backup(host, transport, desired, life, run=lifecycle.new_run(), observed=_observe(host, transport, desired))


def restore(
    root: Path, inventory: Inventory, spec: str, state: Path, *, digest: str, yes: bool, transport: Transport
) -> str:
    if not contract.SHA256.fullmatch(digest):
        raise OperateError(f"{digest!r} is not a 64-hex backup digest", usage=True)
    desired = resolve(root, inventory, spec)
    _confirm(desired, yes)
    if desired.backup is None:
        raise OperateError(f"{desired.target.label} declares no backup in inventory/workloads/{desired.target.workload}.toml")
    host = inventory.hosts[desired.target.host]
    life = _lifecycle_state(state)
    lifecycle.settle(host, transport, desired, life)
    return lifecycle.restore(
        host, transport, desired, life, run=lifecycle.new_run(), observed=_observe(host, transport, desired), digest=digest
    )


def status(root: Path, inventory: Inventory, spec: str, state: Path, *, transport: Transport) -> dict[str, Any]:
    """Live release and health, the local journal, activations, pending markers and retained releases."""
    desired = resolve(root, inventory, spec)
    host = inventory.hosts[desired.target.host]
    store = lifecycle.attach(
        lifecycle.Store(_lifecycle_state(state), desired.target.label), host, transport, _lock_root(desired), push=False
    )
    if isinstance(desired, ContainerDesired):
        observed = lifecycle.observe_container(host, transport, desired.container).to_json()
        live = lifecycle.probe_release(host, transport, desired.probe)
    else:
        found = lifecycle.observe(host, transport, desired.root, desired.config)
        observed = found.to_json()
        live = found.current
    health = lifecycle.probe_error(host, transport, desired.probe, live)
    preparation = (
        [] if isinstance(desired, ContainerDesired)
        else lifecycle.prepare(host, transport, desired.account, desired.secrets, apply=False)
    )
    activations = store.activations()
    journal = store.journal()
    retained = store.recorded_releases()
    selected = desired.selected
    return {
        "target": desired.target.label,
        "kind": desired.kind,
        "production": not desired.target.disposable,
        "release": live,
        "healthy": health is None,
        "health_error": health,
        "preparation": preparation,
        "observed": observed,
        "selected": None if selected is None else {"release": selected.release, "sha256": selected.sha256, "descriptor": selected.descriptor},
        "in_progress": None
        if journal.get("result") in lifecycle.SETTLED or not journal.get("run") or journal.get("schema") != lifecycle.SCHEMA
        else {"run": journal["run"], "steps": journal.get("steps", [])},
        "activations": activations[-5:],
        "pending_markers": sum(1 for item in activations if item.get("marker") == "pending"),
        "marker_service": desired.marker_service,
        "rollback_to": lifecycle.previous_release(store, live),
        "recorded_releases": retained,
        "backups": lifecycle.backups(_lifecycle_state(state), desired.target.label)[-3:] if desired.backup else None,
    }


def render_status(document: dict[str, Any]) -> str:
    lines = [
        f"{document['target']} ({document['kind']}{', production' if document['production'] else ''})",
        f"  release   {document['release'] or 'unknown'} ({'healthy' if document['healthy'] else 'unhealthy: ' + str(document['health_error'])})",
    ]
    selected = document["selected"]
    if selected is not None:
        state = "running" if selected["release"] == document["release"] else "not running"
        lines.append(f"  selected  {selected['release']} ({state})")
    else:
        lines.append("  selected  none recorded")
    for problem in document.get("preparation") or []:
        lines.append(f"  prepare   {problem}")
    if document["in_progress"]:
        lines.append(f"  interrupted run {document['in_progress']['run']}: {', '.join(document['in_progress']['steps'])}")
    lines.append(f"  rollback  {document['rollback_to'] or 'no verified previous release'}")
    if document["marker_service"]:
        lines.append(f"  markers   {document['pending_markers']} pending for Stats service {document['marker_service']}")
    if document.get("backups") is not None:
        if document["backups"]:
            for item in reversed(document["backups"]):
                lines.append(f"  backup    {item['digest']} of {item['release']} ({item['run']})")
        else:
            lines.append("  backup    none taken")
    for item in reversed(document["activations"]):
        lines.append(f"  {item.get('id')}  {item.get('kind')} {item.get('result')} {item.get('release')} marker {item.get('marker')}")
    return "\n".join(lines)
