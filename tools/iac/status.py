from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from .inventory import Inventory, Resource
from .observe import ObservationError, read

BASE_SERVICES = {
    "acpid",
    "bootmisc",
    "cgroups",
    "chronyd",
    "cloud-config",
    "cloud-final",
    "cloud-init",
    "cloud-init-hotplugd",
    "cloud-init-local",
    "containerd",
    "crond",
    "ctrs",
    "devfs",
    "dmesg",
    "docker",
    "earlyoom",
    "fsck",
    "hostname",
    "hwclock",
    "hwdrivers",
    "killprocs",
    "loadkmap",
    "local",
    "localmount",
    "mdev",
    "modules",
    "mount-ro",
    "net-online",
    "netmount",
    "networking",
    "ntpd",
    "numlock",
    "osclock",
    "procfs",
    "rdate",
    "rfkill",
    "root",
    "rsyncd",
    "runsvdir",
    "s6-svscan",
    "save-keymaps",
    "save-termencoding",
    "savecache",
    "seedrng",
    "sshd",
    "staticroute",
    "swap",
    "swclock",
    "sysctl",
    "sysfs",
    "sysfsconf",
    "syslog",
    "tailscale",
    "termencoding",
    "unbound",
    "user",
    "watchdog",
}


@dataclass(frozen=True)
class Report:
    resources: tuple[Resource, ...]
    legacy: tuple[Resource, ...]
    errors: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return not self.errors

    def to_json(self) -> dict[str, object]:
        return {
            "ok": self.ok,
            "resources": len(self.resources),
            "legacy_writers": len(self.legacy),
            "errors": list(self.errors),
        }

    def render_text(self) -> str:
        lines = []
        for scope in sorted({resource.scope for resource in self.resources}):
            lines.append(f"{scope}:")
            for resource in sorted(self.resources, key=lambda item: item.id):
                if resource.scope != scope:
                    continue
                legacy = f" legacy {resource.legacy_writer} ({resource.removal_item})" if resource.legacy_writer else ""
                lines.append(
                    f"  {resource.id:<40} {resource.kind:<9} {resource.host:<18} "
                    f"{resource.state:<10} {resource.writer}{legacy}"
                )
        lines.append("")
        lines.append(f"resources: {len(self.resources)}; legacy writers: {len(self.legacy)}")
        return "\n".join(lines)


def _evidence(resource: Resource) -> tuple[str, str, str]:
    parts = resource.evidence.split(":", 3)
    if len(parts) != 4 or parts[0] != "obs":
        raise ObservationError(resource.id, "evidence", "expected obs:HOST:KIND:NAME")
    return parts[1], parts[2], parts[3]


def _is_build_container(container: dict[str, object]) -> bool:
    name = str(container.get("name", ""))
    image = str(container.get("image", ""))
    if name.startswith("buildx_buildkit_") or "moby/buildkit" in image:
        return True
    mounts = container.get("mounts")
    return isinstance(mounts, list) and any(
        isinstance(mount, dict) and str(mount.get("source", "")).startswith("/home/") for mount in mounts
    )


def ledger(inventory: Inventory) -> Report:
    resources = tuple(inventory.resources[name] for name in sorted(inventory.resources))
    legacy = tuple(resource for resource in resources if resource.legacy_writer)
    return Report(resources=resources, legacy=legacy, errors=())


def inspect(inventory: Inventory, observations: Path) -> Report:
    errors: list[str] = []
    resources = tuple(inventory.resources[name] for name in sorted(inventory.resources))
    legacy = tuple(resource for resource in resources if resource.legacy_writer)
    recorded: set[tuple[str, str, str]] = set()
    for resource in resources:
        try:
            host, kind, name = _evidence(resource)
        except ObservationError as error:
            errors.append(str(error))
            continue
        if (host, kind, name) != (resource.host, resource.kind, resource.name):
            errors.append(f"{resource.id}: evidence {resource.evidence!r} does not match the record")
        recorded.add((resource.host, resource.kind, resource.name))

    snapshots: dict[str, dict[str, object]] = {}
    for name in sorted({resource.host for resource in resources} | set(inventory.hosts)):
        host = inventory.hosts[name]
        if not host.managed:
            continue
        path = observations / f"{name}.json"
        try:
            snapshots[name] = read(path)
        except ObservationError as error:
            errors.append(str(error))
    for host, document in snapshots.items():
        services = document["services"]
        containers = document["containers"]
        if not isinstance(services, list) or not isinstance(containers, list):
            errors.append(f"{host}: snapshot services or containers is not an array")
            continue
        names: dict[str, set[str]] = {"service": set(), "container": set()}
        for service in services:
            if not isinstance(service, dict) or "name" not in service:
                errors.append(f"{host}: malformed service record")
                continue
            names["service"].add(str(service["name"]))
        for container in containers:
            if not isinstance(container, dict) or "name" not in container:
                errors.append(f"{host}: malformed container record")
                continue
            names["container"].add(str(container["name"]))
        for resource in resources:
            if resource.host != host:
                continue
            try:
                _, kind, name = _evidence(resource)
            except ObservationError:
                continue
            if name not in names.get(kind, set()):
                errors.append(f"{resource.id}: {kind} {name!r} is absent from the {host} snapshot")
        for service_name in names["service"]:
            if service_name in BASE_SERVICES:
                continue
            if (host, "service", service_name) not in recorded:
                errors.append(f"{host}: service {service_name!r} has no ledger entry")
        for container in containers:
            if not isinstance(container, dict) or "name" not in container:
                continue
            container_name = str(container["name"])
            if (host, "container", container_name) in recorded:
                continue
            if _is_build_container(container):
                continue
            errors.append(f"{host}: container {container_name!r} has no ledger entry")

    return Report(resources=resources, legacy=legacy, errors=tuple(errors))
