from __future__ import annotations

import base64
import hashlib
import json
import re
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

from ..inventory import Inventory, toml_error
from ..transport import Transport, TransportError
from . import AdapterError, RenderedFile

SCHEMA = 1
SHARED = "inventory/shared/cloudflare.toml"
RELEASE = "native-db5c4ad01313"
SOURCE_REVISION = "bb011147f1a99281dedbddc2c0217ef6482f1c50"
ARTIFACT_SHA256 = "db5c4ad013138adb4bb666884f63c68a3f6eac518b66bb21a7a331b29552f8b6"
ARTIFACT_PATH = "/opt/stuff-native/releases/db5c4ad01313/native/artifact.json"
BUCKETS = (
    "stuff-mycrates",
    "stuff-mynpm",
    "stuff-mypypi",
    "stuff-oci",
    "stuff-mirror",
    "stuff-oci-blobs",
)
BLOB_BUCKET = "stuff-oci-blobs"
CONTROL = ((8095, "publisher"), (8091, "reader"), (8093, "reader"))
HEALTH_TIMEOUT = 10
BODY_TIMEOUT = 180
OCI_ACCEPT = (
    "application/vnd.oci.image.index.v1+json, "
    "application/vnd.oci.image.manifest.v1+json, "
    "application/vnd.docker.distribution.manifest.list.v2+json, "
    "application/vnd.docker.distribution.manifest.v2+json"
)

FILES = (
    ("lisa", "/etc/init.d/stuff-reader-tunnel", "units/stuff/lisa/reader-tunnel.openrc", 0o755),
    ("lisa", "/etc/init.d/stuff-replica-sync", "units/stuff/lisa/replica-sync.openrc", 0o755),
    ("lisa", "/etc/init.d/stuff-store", "units/stuff/lisa/store.openrc", 0o755),
    ("lisa", "/etc/init.d/stuff-store-tunnel", "units/stuff/lisa/store-tunnel.openrc", 0o755),
    ("stuff-primary", "/etc/init.d/stuff-native", "units/stuff/stuff-primary/native.openrc", 0o755),
    ("stuff-primary", "/etc/init.d/stuff-store", "units/stuff/stuff-primary/store.openrc", 0o755),
    (
        "stuff-primary",
        "/etc/conf.d/stuff-native.publisher",
        "render/stuff/stuff-primary/stuff-native.publisher",
        0o640,
    ),
    (
        "stuff-primary",
        "/etc/conf.d/stuff-native.reader-a",
        "render/stuff/stuff-primary/stuff-native.reader-a",
        0o640,
    ),
    (
        "stuff-primary",
        "/etc/conf.d/stuff-native.reader-b",
        "render/stuff/stuff-primary/stuff-native.reader-b",
        0o640,
    ),
    ("threadripper", "/etc/init.d/stuff-primary-vm", "units/stuff/threadripper/primary-vm.openrc", 0o755),
    (
        "threadripper",
        "/etc/init.d/stuff-primary-vm-watchdog",
        "units/stuff/threadripper/primary-vm-watchdog.openrc",
        0o755,
    ),
    ("threadripper", "/etc/conf.d/stuff-primary-vm", "render/stuff/threadripper/stuff-primary-vm", 0o644),
)

HOST_KEYS = ("unified", "cargo", "cargo_blobs", "npm", "pypi", "oci", "oci_blobs", "mirror")


@dataclass(frozen=True)
class Cloudflare:
    zone: str
    zone_id: str
    account: str
    tunnel: str
    worker: str
    publication_host: str
    routes: tuple[str, ...]
    buckets: tuple[str, ...]
    hosts: dict[str, str]


@dataclass(frozen=True)
class Response:
    status: int
    headers: dict[str, str]
    body: bytes


class Live:
    def __init__(self, transport: Transport) -> None:
        self.transport = transport

    def http(self, url: str, *, method: str = "GET", headers: dict[str, str] | None = None) -> Response:
        request = urllib.request.Request(url, method=method, headers=headers or {})
        try:
            with urllib.request.urlopen(request, timeout=BODY_TIMEOUT) as result:
                return Response(
                    result.status,
                    {name.lower(): value for name, value in result.headers.items()},
                    result.read(),
                )
        except urllib.error.HTTPError as error:
            with error:
                return Response(
                    error.code,
                    {name.lower(): value for name, value in error.headers.items()},
                    error.read(),
                )
        except (urllib.error.URLError, OSError) as error:
            raise AdapterError(f"{url}: {getattr(error, 'reason', error)}") from error

    def ssh(self, host: str, script: str) -> str:
        try:
            return self.transport.run(self.transport.hosts[host], script).stdout
        except TransportError as error:
            raise AdapterError(str(error)) from error


def _read(root: Path, relative: str) -> bytes:
    path = root / relative
    try:
        if not path.is_file():
            raise AdapterError(f"{relative}: missing")
        return path.read_bytes()
    except OSError as error:
        raise AdapterError(f"{relative}: {error.strerror or error}") from error


def render(root: Path, inventory: Inventory) -> tuple[RenderedFile, ...]:
    load_cloudflare(root)
    files = []
    for host, path, relative, mode in FILES:
        if host not in inventory.hosts:
            raise AdapterError(f"{host}: host is not in the inventory")
        if not inventory.hosts[host].managed:
            raise AdapterError(f"{host}: host is not managed")
        files.append(
            RenderedFile(
                host=host,
                path=path,
                source=relative,
                mode=mode,
                owner="root",
                group="root",
                content=_read(root, relative),
            )
        )
    return tuple(files)


def _string(table: dict[str, Any], key: str, location: str) -> str:
    value = table.get(key)
    if not isinstance(value, str) or not value:
        raise AdapterError(f"{SHARED}: {location}.{key}: expected a non-empty string")
    return value


def _strings(table: dict[str, Any], key: str, location: str) -> tuple[str, ...]:
    value = table.get(key)
    if not isinstance(value, list) or not value:
        raise AdapterError(f"{SHARED}: {location}.{key}: expected a non-empty array")
    for index, item in enumerate(value):
        if not isinstance(item, str) or not item:
            raise AdapterError(f"{SHARED}: {location}.{key}[{index}]: expected a non-empty string")
    if len(set(value)) != len(value):
        raise AdapterError(f"{SHARED}: {location}.{key}: duplicate entry")
    return tuple(value)


def load_cloudflare(root: Path) -> Cloudflare:
    path = root / SHARED
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise AdapterError(f"{SHARED}: missing") from None
    except UnicodeDecodeError:
        raise AdapterError(f"{SHARED}: not UTF-8") from None
    except OSError as error:
        raise AdapterError(f"{SHARED}: {error.strerror or error}") from error
    except tomllib.TOMLDecodeError as error:
        location, detail = toml_error(error)
        raise AdapterError(f"{SHARED}: {location}: {detail}") from None
    if not isinstance(data, dict):
        raise AdapterError(f"{SHARED}: expected a table")
    unknown = set(data) - {"schema", "zone", "tunnel", "worker", "hosts"}
    for key in sorted(unknown):
        raise AdapterError(f"{SHARED}: {key}: unknown top-level key")
    schema = data.get("schema")
    if not isinstance(schema, int) or isinstance(schema, bool) or schema != SCHEMA:
        raise AdapterError(f"{SHARED}: schema: expected {SCHEMA}")
    zone = data.get("zone")
    tunnel = data.get("tunnel")
    worker = data.get("worker")
    hosts = data.get("hosts")
    for name, value in (("zone", zone), ("tunnel", tunnel), ("worker", worker), ("hosts", hosts)):
        if not isinstance(value, dict):
            raise AdapterError(f"{SHARED}: {name}: expected a table")
    for name, table, keys in (
        ("zone", zone, {"name", "id"}),
        ("tunnel", tunnel, {"account", "id"}),
        ("worker", worker, {"name", "publication_host", "routes", "buckets"}),
        ("hosts", hosts, set(HOST_KEYS)),
    ):
        extra = set(table) - keys
        for key in sorted(extra):
            raise AdapterError(f"{SHARED}: {name}.{key}: unknown key")
        missing = keys - set(table)
        for key in sorted(missing):
            raise AdapterError(f"{SHARED}: {name}.{key}: missing required field")
    publication_host = _string(worker, "publication_host", "worker")
    routes = _strings(worker, "routes", "worker")
    buckets = _strings(worker, "buckets", "worker")
    if publication_host in routes:
        raise AdapterError(f"{SHARED}: worker.publication_host: must not be a routed host")
    mapped = {key: _string(hosts, key, "hosts") for key in HOST_KEYS}
    if len(set(mapped.values())) != len(mapped):
        raise AdapterError(f"{SHARED}: hosts: duplicate hostname")
    return Cloudflare(
        zone=_string(zone, "name", "zone"),
        zone_id=_string(zone, "id", "zone"),
        account=_string(tunnel, "account", "tunnel"),
        tunnel=_string(tunnel, "id", "tunnel"),
        worker=_string(worker, "name", "worker"),
        publication_host=publication_host,
        routes=routes,
        buckets=buckets,
        hosts=mapped,
    )


def _json(text: str, location: str) -> Any:
    try:
        return json.loads(text)
    except (json.JSONDecodeError, UnicodeDecodeError) as error:
        raise AdapterError(f"{location}: invalid JSON: {error}") from error


def _document(text: str, location: str) -> dict[str, Any]:
    document = _json(text, location)
    if not isinstance(document, dict):
        raise AdapterError(f"{location}: expected a JSON object")
    return document


def _body(live: Live, url: str) -> bytes:
    response = live.http(url)
    if response.status != 200:
        raise AdapterError(f"{url}: HTTP {response.status}")
    return response.body


def _text(live: Live, url: str) -> str:
    try:
        return _body(live, url).decode("utf-8")
    except UnicodeDecodeError:
        raise AdapterError(f"{url}: not UTF-8") from None


def _fetch(live: Live, url: str) -> dict[str, Any]:
    return _document(_text(live, url), url)


def _first_package(catalog: dict[str, Any], location: str) -> dict[str, Any]:
    packages = catalog.get("packages")
    if not isinstance(packages, list):
        raise AdapterError(f"{location}: packages is missing")
    for package in packages:
        if not isinstance(package, dict):
            continue
        versions = package.get("versions")
        if isinstance(versions, list) and any(isinstance(item, dict) and not item.get("yanked") for item in versions):
            return package
    raise AdapterError(f"{location}: no package with a live version")


def _first_version(package: dict[str, Any], location: str) -> str:
    versions = package.get("versions")
    for item in versions if isinstance(versions, list) else ():
        if isinstance(item, dict) and not item.get("yanked"):
            version = item.get("version")
            if isinstance(version, str) and version:
                return version
    raise AdapterError(f"{location}: package has no live version")


def _crate_index(name: str) -> str:
    lower = name.lower()
    if len(lower) == 1:
        return f"1/{lower}"
    if len(lower) == 2:
        return f"2/{lower}"
    if len(lower) == 3:
        return f"3/{lower[0]}/{lower}"
    return f"{lower[:2]}/{lower[2:4]}/{lower}"


def _generation(catalog: dict[str, Any], location: str) -> str:
    generation = catalog.get("generation")
    if not isinstance(generation, str) or not generation:
        raise AdapterError(f"{location}: generation is missing")
    return generation


def _digest(body: bytes, algorithm: str) -> str:
    return hashlib.new(algorithm, body).hexdigest()


def _probe_cargo(live: Live, cloudflare: Cloudflare) -> list[str]:
    base = f"https://{cloudflare.hosts['cargo']}"
    catalog = _fetch(live, f"{base}/current/catalog.json")
    package = _first_package(catalog, "cargo catalog")
    name = str(package.get("name", ""))
    version = _first_version(package, "cargo catalog")
    index = _text(live, f"{base}/generations/{_generation(catalog, 'cargo catalog')}/crates-io/{_crate_index(name)}")
    entry = None
    for line in index.splitlines():
        if not line.strip():
            continue
        record = _document(line, f"cargo index {name}")
        if record.get("vers") == version:
            entry = record
            break
    if entry is None:
        raise AdapterError(f"cargo index {name}: version {version} is missing")
    digest = entry.get("cksum")
    if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise AdapterError(f"cargo index {name}: invalid cksum")
    url = f"https://{cloudflare.hosts['cargo_blobs']}/blobs/{digest}.crate"
    if _digest(_body(live, url), "sha256") != digest:
        return [f"{url}: digest does not match the index cksum"]
    return []


def _probe_npm(live: Live, cloudflare: Cloudflare) -> list[str]:
    base = f"https://{cloudflare.hosts['npm']}"
    catalog = _fetch(live, f"{base}/current/catalog.json")
    name = str(_first_package(catalog, "npm catalog").get("name", ""))
    encoded = urllib.parse.quote(name, safe="@")
    packument = _fetch(live, f"{base}/generations/{_generation(catalog, 'npm catalog')}/{encoded}")
    tags = packument.get("dist-tags")
    versions = packument.get("versions")
    if not isinstance(tags, dict) or not isinstance(versions, dict):
        raise AdapterError(f"npm packument {name}: tags or versions are missing")
    latest = tags.get("latest")
    version = versions.get(latest) if isinstance(latest, str) else None
    dist = version.get("dist") if isinstance(version, dict) else None
    tarball = dist.get("tarball") if isinstance(dist, dict) else None
    if not isinstance(tarball, str) or not tarball:
        raise AdapterError(f"npm packument {name}: latest tarball is missing")
    body = _body(live, tarball)
    integrity = dist.get("integrity")
    if isinstance(integrity, str) and integrity.startswith("sha512-"):
        actual = base64.b64encode(hashlib.sha512(body).digest()).decode()
        if f"sha512-{actual}" != integrity:
            return [f"{tarball}: digest does not match dist.integrity"]
        return []
    shasum = dist.get("shasum")
    if not isinstance(shasum, str) or _digest(body, "sha1") != shasum:
        return [f"{tarball}: digest does not match dist.shasum"]
    return []


def _probe_pypi(live: Live, cloudflare: Cloudflare) -> list[str]:
    base = f"https://{cloudflare.hosts['pypi']}"
    catalog = _fetch(live, f"{base}/current/catalog.json")
    name = str(_first_package(catalog, "pypi catalog").get("name", ""))
    page = f"{base}/generations/{_generation(catalog, 'pypi catalog')}/simple/{urllib.parse.quote(name, safe='')}/"
    html = _text(live, page)
    match = re.search(r'href="([^"]+#sha256=[0-9a-f]{64})"', html)
    if match is None:
        raise AdapterError(f"{page}: no wheel with a sha256 digest")
    href, _, fragment = match.group(1).partition("#")
    expected = fragment.split("=", 1)[1]
    url = urllib.parse.urljoin(page, href)
    if _digest(_body(live, url), "sha256") != expected:
        return [f"{url}: digest does not match the simple page"]
    return []


def _oci_manifest(live: Live, url: str) -> dict[str, Any]:
    response = live.http(url, headers={"Accept": OCI_ACCEPT})
    if response.status != 200:
        raise AdapterError(f"{url}: HTTP {response.status}")
    return _document(response.body.decode("utf-8"), url)


def _probe_oci(live: Live, cloudflare: Cloudflare) -> list[str]:
    base = f"https://{cloudflare.hosts['oci']}"
    catalog = _fetch(live, f"{base}/current/catalog.json")
    package = _first_package(catalog, "oci catalog")
    name = str(package.get("name", ""))
    tag = package.get("latest")
    if not isinstance(tag, str) or not tag:
        raise AdapterError(f"oci catalog: package {name} has no tag")
    reference = f"{base}/v2/{urllib.parse.quote(name, safe='/')}/manifests/{urllib.parse.quote(tag, safe='')}"
    manifest = _oci_manifest(live, reference)
    manifests = manifest.get("manifests")
    if isinstance(manifests, list):
        if not manifests or not isinstance(manifests[0], dict):
            raise AdapterError(f"{reference}: empty index")
        digest = manifests[0].get("digest")
        if not isinstance(digest, str):
            raise AdapterError(f"{reference}: index entry has no digest")
        manifest = _oci_manifest(live, f"{base}/v2/{urllib.parse.quote(name, safe='/')}/manifests/{digest}")
    config = manifest.get("config")
    digests = []
    layers = manifest.get("layers")
    for layer in layers if isinstance(layers, list) else ():
        if isinstance(layer, dict) and isinstance(layer.get("digest"), str):
            digests.append(layer["digest"])
    if isinstance(config, dict) and isinstance(config.get("digest"), str):
        digests.append(config["digest"])
    if not digests:
        raise AdapterError(f"{reference}: manifest has no config or layer digest")
    digest = digests[0]
    if not digest.startswith("sha256:"):
        raise AdapterError(f"{reference}: unsupported blob digest {digest!r}")
    expected = digest.split(":", 1)[1]
    url = f"https://{cloudflare.hosts['oci_blobs']}/sha256/{expected}"
    if _digest(_body(live, url), "sha256") != expected:
        return [f"{url}: digest does not match the manifest"]
    return []


def _probe_mirror(live: Live, cloudflare: Cloudflare) -> list[str]:
    base = f"https://{cloudflare.hosts['mirror']}"
    catalog = _fetch(live, f"{base}/current/catalog.json")
    generation = _generation(catalog, "mirror catalog")
    artifacts = catalog.get("artifacts")
    if not isinstance(artifacts, list) or not artifacts:
        raise AdapterError(f"{base}/current/catalog.json: artifacts are missing")
    chosen = max(
        (item for item in artifacts if isinstance(item, dict) and isinstance(item.get("bytes"), int)),
        key=lambda item: item["bytes"],
        default=None,
    )
    if chosen is None:
        raise AdapterError(f"{base}/current/catalog.json: no sized artifact")
    name = chosen.get("file")
    expected = chosen.get("sha256")
    if not isinstance(name, str) or not isinstance(expected, str):
        raise AdapterError(f"{base}/current/catalog.json: artifact has no file or sha256")
    sums = _text(live, f"{base}/generations/{generation}/SHA256SUMS")
    listed = {}
    for line in sums.splitlines():
        fields = line.split()
        if len(fields) == 2:
            listed[fields[1]] = fields[0]
    if listed.get(name) != expected:
        return [f"{base}/generations/{generation}/SHA256SUMS: {name} does not match the catalog"]
    url = f"{base}/generations/{generation}/{urllib.parse.quote(name, safe='')}"
    if _digest(_body(live, url), "sha256") != expected:
        return [f"{url}: digest does not match SHA256SUMS"]
    return []


def _declared(cloudflare: Cloudflare) -> list[str]:
    errors = []
    expected_routes = {
        cloudflare.hosts[key]
        for key in ("cargo", "cargo_blobs", "npm", "pypi", "unified", "oci", "oci_blobs", "mirror")
    }
    if set(cloudflare.routes) != expected_routes:
        errors.append(f"{SHARED}: worker.routes do not match the registry hosts")
    if set(cloudflare.buckets) != set(BUCKETS):
        errors.append(f"{SHARED}: worker.buckets do not match the replica buckets")
    return errors


def _reader_health(live: Live, cloudflare: Cloudflare) -> list[str]:
    url = f"https://{cloudflare.hosts['unified']}/healthz"
    document = _fetch(live, url)
    errors = []
    for key, expected in (("status", "ok"), ("service", "stuff"), ("role", "reader"), ("release", RELEASE)):
        if document.get(key) != expected:
            errors.append(f"{url}: {key} is {document.get(key)!r}, expected {expected!r}")
    return errors


def _publisher_health(live: Live, cloudflare: Cloudflare) -> list[str]:
    url = f"https://{cloudflare.publication_host}/healthz"
    text = live.ssh("lisa", f"curl -fsS --max-time {HEALTH_TIMEOUT} {url}")
    document = _document(text, url)
    errors = []
    for key, expected in (("status", "ok"), ("service", "stuff"), ("role", "publisher"), ("release", RELEASE)):
        if document.get(key) != expected:
            errors.append(f"{url}: {key} is {document.get(key)!r}, expected {expected!r}")
    checks = document.get("checks")
    authority = checks.get("authority") if isinstance(checks, dict) else None
    detail = authority.get("detail") if isinstance(authority, dict) else None
    if detail != "native":
        errors.append(f"{url}: authority is {detail!r}, expected 'native'")
    return errors


def _instances(live: Live) -> list[str]:
    queries = "; ".join(
        f'printf %s "{port} "; curl -fsS --max-time {HEALTH_TIMEOUT} "http://127.0.0.1:{port}/identity"; printf "\\n"'
        for port, _ in CONTROL
    )
    text = live.ssh("stuff-primary", f"{queries}; sha256sum {ARTIFACT_PATH}")
    records: dict[int, dict[str, Any]] = {}
    artifact = None
    for line in text.splitlines():
        if not line.strip():
            continue
        port_text, _, payload = line.partition(" ")
        if port_text in {str(port) for port, _ in CONTROL}:
            records[int(port_text)] = _document(payload, f"stuff-primary:{port_text}/identity")
        else:
            fields = line.split()
            if len(fields) == 2 and fields[1] == ARTIFACT_PATH:
                artifact = fields[0]
    errors = []
    for port, role in CONTROL:
        document = records.get(port)
        if document is None:
            errors.append(f"stuff-primary:{port}/identity: missing")
            continue
        for key, expected in (
            ("role", role),
            ("release", RELEASE),
            ("sourceCommit", SOURCE_REVISION),
            ("artifactSha256", ARTIFACT_SHA256),
        ):
            if document.get(key) != expected:
                errors.append(f"stuff-primary:{port}/identity: {key} is {document.get(key)!r}, expected {expected!r}")
        if role == "publisher":
            authority = document.get("authority")
            publication = authority.get("publication") if isinstance(authority, dict) else None
            if publication != "native":
                errors.append(f"stuff-primary:{port}/identity: authority is {publication!r}, expected 'native'")
    if artifact != ARTIFACT_SHA256:
        errors.append(f"{ARTIFACT_PATH}: digest is {artifact!r}, expected {ARTIFACT_SHA256}")
    return errors


def _tunnel(live: Live, cloudflare: Cloudflare) -> list[str]:
    script = "\n".join(
        (
            ". /etc/stuff-native/tunnel.env",
            'printf %s "$TUNNEL_TOKEN" | python3 -c \'import base64,json,sys; t=sys.stdin.read().strip(); '
            'd=json.loads(base64.urlsafe_b64decode(t + "=" * (-len(t) % 4))); print(d["a"]); print(d["t"])\'',
            "curl -fsS --max-time 5 http://127.0.0.1:18486/metrics | "
            "sed -n 's/^cloudflared_tunnel_ha_connections //p'",
        )
    )
    lines = [line for line in live.ssh("lisa", script).splitlines() if line.strip()]
    if len(lines) < 3:
        raise AdapterError("lisa: tunnel identity or metrics are missing")
    errors = []
    if lines[0] != cloudflare.account:
        errors.append(f"lisa: tunnel account is {lines[0]!r}, expected {cloudflare.account!r}")
    if lines[1] != cloudflare.tunnel:
        errors.append(f"lisa: tunnel id is {lines[1]!r}, expected {cloudflare.tunnel!r}")
    try:
        connections = int(lines[2])
    except ValueError:
        connections = 0
    if connections < 1:
        errors.append("lisa: cloudflared has no active tunnel connections")
    return errors


def _dns_records(text: str, location: str) -> dict[str, tuple[str, str, bool]]:
    decoder = json.JSONDecoder()
    records: dict[str, tuple[str, str, bool]] = {}
    index = 0
    while True:
        while index < len(text) and text[index].isspace():
            index += 1
        if index >= len(text):
            return records
        try:
            document, index = decoder.raw_decode(text, index)
        except json.JSONDecodeError as error:
            raise AdapterError(f"{location}: invalid JSON: {error}") from error
        if not isinstance(document, dict) or not document.get("success"):
            raise AdapterError(f"{location}: Cloudflare rejected the DNS read")
        for record in document.get("result") or ():
            if not isinstance(record, dict):
                continue
            name = record.get("name")
            kind = record.get("type")
            content = record.get("content")
            proxied = record.get("proxied")
            if isinstance(name, str) and isinstance(kind, str) and isinstance(content, str):
                records[name] = (kind, content, proxied is True)


def _dns(live: Live, cloudflare: Cloudflare, inventory: Inventory) -> list[str]:
    names = (*cloudflare.routes, cloudflare.publication_host)
    quoted = " ".join("'" + name + "'" for name in names)
    script = "\n".join(
        (
            ". /etc/stuff-native/cloudflare-dns.env",
            f"for name in {quoted}; do",
            "  printf 'header = \"Authorization: Bearer %s\"\\n' \"$CF_API_TOKEN\" | "
            "curl -fsS --config - --max-time 10 "
            f'"https://api.cloudflare.com/client/v4/zones/{cloudflare.zone_id}/dns_records?name=$name" '
            '|| printf \'{"success":false,"result":[]}\\n\'',
            "done",
        )
    )
    records = _dns_records(live.ssh("lisa", script), "lisa: Cloudflare DNS")
    expected_tunnel = f"{cloudflare.tunnel}.cfargotunnel.com"
    errors = []
    for name in cloudflare.routes:
        record = records.get(name)
        if record is None:
            errors.append(f"{name}: DNS record is missing")
            continue
        kind, content, proxied = record
        if kind != "CNAME" or content != expected_tunnel or not proxied:
            errors.append(f"{name}: DNS is {kind} {content} proxied={proxied}, expected the tunnel CNAME")
    lisa = inventory.hosts.get("lisa")
    record = records.get(cloudflare.publication_host)
    if record is None:
        errors.append(f"{cloudflare.publication_host}: DNS record is missing")
    else:
        kind, content, proxied = record
        if kind != "A" or lisa is None or content != lisa.tailnet or proxied:
            errors.append(
                f"{cloudflare.publication_host}: DNS is {kind} {content} proxied={proxied}, "
                "expected the direct tailnet address"
            )
    return errors


def _buckets(live: Live, cloudflare: Cloudflare) -> list[str]:
    quoted = " ".join(cloudflare.buckets)
    script = "\n".join(
        (
            "set -a; . /etc/stuff-native/replica-sync.env; set +a",
            f"for bucket in {quoted}; do",
            "  credentials=$(printf 'user = \"%s:%s\"\\n' "
            '"$STUFF_COPY_DEST_S3_ACCESS_KEY_ID" "$STUFF_COPY_DEST_S3_SECRET_ACCESS_KEY")',
            "  list=$(printf '%s\\n' \"$credentials\" | curl -sS --config - --max-time 10 "
            "-o /dev/null -w '%{http_code}' --aws-sigv4 'aws:amz:auto:s3' "
            '"${STUFF_COPY_DEST_S3_ENDPOINT%/}/$bucket?list-type=2&max-keys=1")',
            "  current=$(printf '%s\\n' \"$credentials\" | curl -sS --config - --max-time 10 "
            "-o /dev/null -w '%{http_code}' --aws-sigv4 'aws:amz:auto:s3' "
            '"${STUFF_COPY_DEST_S3_ENDPOINT%/}/$bucket/current")',
            '  printf "%s %s %s\\n" "$bucket" "$list" "$current"',
            "done",
        )
    )
    errors = []
    seen = set()
    for line in live.ssh("lisa", script).splitlines():
        fields = line.split()
        if len(fields) != 3:
            continue
        bucket, listing, current = fields
        seen.add(bucket)
        if listing != "200":
            errors.append(f"{bucket}: replica bucket read returned {listing}")
        elif bucket != BLOB_BUCKET and current != "200":
            errors.append(f"{bucket}: replica current pointer returned {current}")
    for bucket in cloudflare.buckets:
        if bucket not in seen:
            errors.append(f"{bucket}: replica bucket probe returned no result")
    return errors


def verify(inventory: Inventory, transport: Transport, live: Live | None = None) -> tuple[str, ...]:
    root = inventory.root
    cloudflare = load_cloudflare(root)
    probe = live or Live(transport)
    errors = _declared(cloudflare)
    steps: tuple[Callable[[], list[str]], ...] = (
        lambda: _reader_health(probe, cloudflare),
        lambda: _publisher_health(probe, cloudflare),
        lambda: _instances(probe),
        lambda: _tunnel(probe, cloudflare),
        lambda: _dns(probe, cloudflare, inventory),
        lambda: _buckets(probe, cloudflare),
        lambda: _probe_cargo(probe, cloudflare),
        lambda: _probe_npm(probe, cloudflare),
        lambda: _probe_pypi(probe, cloudflare),
        lambda: _probe_oci(probe, cloudflare),
        lambda: _probe_mirror(probe, cloudflare),
    )
    for step in steps:
        try:
            errors.extend(step())
        except AdapterError as error:
            errors.append(str(error))
    return tuple(errors)
