from __future__ import annotations

import hashlib
import json
import re
import shlex
import tarfile
from pathlib import Path, PurePosixPath

from .inventory import Host, Inventory
from .transport import Transport

SERVICE = "stats-node.main"
RELEASES = "/opt/stats-node/releases"


class StatsReceiverError(Exception):
    pass


def receiver(inventory: Inventory) -> Host:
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


def check(host: Host, transport: Transport) -> str:
    output = transport.run(
        host,
        "set -eu; . /etc/conf.d/stats-node.main; "
        "rc-service stats-node.main status >&2; wget -q -T 4 -O - \"http://$stats_listen/health\"",
    ).stdout
    return _health_release(output)


def _health_release(output: str) -> str:
    try:
        health = json.loads(output)
    except json.JSONDecodeError as error:
        raise StatsReceiverError("receiver health did not return JSON") from error
    if (
        not isinstance(health, dict)
        or health.get("service") != "stats"
        or health.get("status") not in ("ok", "degraded")
        or not isinstance(health.get("release"), str)
        or re.fullmatch(r"stats-node-[0-9a-f]{12}", health["release"]) is None
    ):
        raise StatsReceiverError("receiver health did not identify a healthy Stats release")
    return health["release"].removeprefix("stats-node-")


def deploy(host: Host, transport: Transport, archive: Path, activator: Path, revision: str) -> str:
    if re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        raise StatsReceiverError("the receiver revision must be a full Git hash")
    release = revision[:12]
    application_code = activator.read_text(encoding="utf-8")
    if not application_code.strip():
        raise StatsReceiverError("the application activator is empty")
    with tarfile.open(archive, "r:") as bundle:
        for entry in bundle:
            path = PurePosixPath(entry.name)
            if path.is_absolute() or ".." in path.parts or not (entry.isfile() or entry.isdir()):
                raise StatsReceiverError(f"unexpected release archive entry {entry.name!r}")
    with archive.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()

    run_root = transport.run(host, f"mktemp -d {RELEASES}/.stage.XXXXXX").stdout.strip()
    if re.fullmatch(re.escape(RELEASES) + r"/\.stage\.[A-Za-z0-9]{6}", run_root) is None:
        raise StatsReceiverError("receiver returned an invalid staging directory")
    temporary = shlex.quote(run_root)
    try:
        transport.upload(host, archive, run_root + "/release.tar")
        activated = transport.run(
            host,
            f"""set -eu
exec 9>/run/stats-node.main.deploy.lock
flock -n 9
cd {temporary}
printf '%s  release.tar\n' '{digest}' | sha256sum -c - >/dev/null
mkdir candidate
tar -xf release.tar -C candidate
(cd candidate && sha256sum -c MANIFEST.sha256 >/dev/null)
release={RELEASES}/{release}
if [ -d "$release" ]; then
    cmp candidate/MANIFEST.sha256 "$release/MANIFEST.sha256"
    (cd "$release" && sha256sum -c MANIFEST.sha256 >/dev/null)
else
    chmod 0755 candidate
    mv candidate "$release"
fi
/usr/bin/node --input-type=module - '{release}' '{revision}' 9>&-
. /etc/conf.d/stats-node.main
wget -q -T 4 -O - "http://$stats_listen/health"
""",
            stdin=application_code,
            timeout=360,
        )
        if _health_release(activated.stdout.strip().rsplit("\n", 1)[-1]) != release:
            raise StatsReceiverError("receiver health reports a different release after activation")
    except (Exception, KeyboardInterrupt) as error:
        try:
            transport.run(
                host, f"exec 9>/run/stats-node.main.deploy.lock; flock -n 9 && rm -rf -- {temporary}",
                timeout=15,
            )
        except (OSError, TransportError) as cleanup_error:
            error.add_note(f"receiver staging cleanup failed for {run_root}: {cleanup_error}")
        raise
    else:
        transport.run(host, f"rm -rf -- {temporary}")
    return digest
