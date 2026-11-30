from __future__ import annotations

import hashlib
import re
import shlex
import tomllib
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

from .inventory import REVISION, Host, toml_error
from .transport import Transport, TransportError

SCHEMA = 1
SHA256 = re.compile(r"^[0-9a-f]{64}$")
ARTIFACT_ID = re.compile(r"^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*$")
KINDS = {"file", "tree"}
PROVENANCES = {"observed", "verified"}
STATES = {"active", "unverified"}
KEYS = {
    "id",
    "owner",
    "kind",
    "host",
    "name",
    "path",
    "sha256",
    "source_revision",
    "provenance",
    "state",
    "evidence",
}


class ArtifactError(Exception):
    def __init__(self, path: str, location: str, message: str) -> None:
        self.path = path
        self.location = location
        self.message = message
        super().__init__(f"{path}: {location}: {message}")


@dataclass(frozen=True)
class Artifact:
    id: str
    owner: str
    kind: str
    host: str
    name: str
    path: str
    sha256: str
    source_revision: str
    provenance: str
    state: str
    evidence: str

    def to_json(self) -> dict[str, Any]:
        return asdict(self)


@dataclass(frozen=True)
class Report:
    artifacts: tuple[Artifact, ...]
    errors: tuple[str, ...]

    @property
    def ok(self) -> bool:
        return not self.errors

    def to_json(self) -> dict[str, object]:
        return {
            "ok": self.ok,
            "artifacts": [artifact.to_json() for artifact in self.artifacts],
            "errors": list(self.errors),
        }

    def render_text(self) -> str:
        lines = []
        for artifact in self.artifacts:
            revision = artifact.source_revision[:12] if artifact.source_revision != "unknown" else "unknown"
            lines.append(
                f"{artifact.id:<32} {artifact.kind:<5} {artifact.host:<18} {artifact.state:<10} "
                f"{artifact.provenance:<8} {artifact.sha256[:12]} {revision}"
            )
        lines.append("")
        lines.append(f"artifacts: {len(self.artifacts)}")
        return "\n".join(lines)


def _fail(path: Path, location: str, message: str) -> None:
    raise ArtifactError(str(path), location, message)


def _required(table: dict[str, Any], key: str, location: str, path: Path) -> Any:
    if key not in table:
        _fail(path, f"{location}.{key}", "missing required field")
    return table[key]


def _text(value: Any, location: str, path: Path) -> str:
    if not isinstance(value, str) or not value:
        _fail(path, location, "expected a non-empty string")
    return value


def load(root: Path, hosts: dict[str, Host]) -> dict[str, Artifact]:
    directory = root / "inventory" / "artifacts"
    if not directory.is_dir():
        return {}
    artifacts: dict[str, Artifact] = {}
    identities: set[tuple[str, str]] = set()
    for path in sorted(directory.glob("*.toml")):
        try:
            data = tomllib.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            _fail(path, "file", "missing")
        except UnicodeDecodeError:
            _fail(path, "file", "not UTF-8")
        except OSError as error:
            _fail(path, "file", error.strerror or str(error))
        except tomllib.TOMLDecodeError as error:
            location, detail = toml_error(error)
            _fail(path, location, detail)
        if not isinstance(data, dict):
            _fail(path, "document", "expected a table")
        for key in data:
            if key not in {"schema", "artifacts"}:
                _fail(path, key, "unknown top-level key")
        if data.get("schema") != SCHEMA:
            _fail(path, "schema", f"unsupported schema {data.get('schema')!r}")
        raw_artifacts = data.get("artifacts")
        if not isinstance(raw_artifacts, list):
            _fail(path, "artifacts", "expected an array")
        for index, raw in enumerate(raw_artifacts):
            location = f"artifacts[{index}]"
            if not isinstance(raw, dict):
                _fail(path, location, "expected a table")
            for key in KEYS:
                _required(raw, key, location, path)
            for key in raw:
                if key not in KEYS:
                    _fail(path, f"{location}.{key}", "unknown key")
            ident = _text(raw["id"], f"{location}.id", path)
            if not ARTIFACT_ID.fullmatch(ident):
                _fail(path, f"{location}.id", "artifact id must be owner/name")
            if ident in artifacts:
                _fail(path, f"{location}.id", f"duplicate artifact {ident!r}")
            owner = _text(raw["owner"], f"{location}.owner", path)
            kind = _text(raw["kind"], f"{location}.kind", path)
            if kind not in KINDS:
                _fail(path, f"{location}.kind", f"unsupported kind {kind!r}")
            host = _text(raw["host"], f"{location}.host", path)
            if host not in hosts:
                _fail(path, f"{location}.host", f"unknown host {host!r}")
            if not hosts[host].managed:
                _fail(path, f"{location}.host", f"host {host!r} is not managed")
            name = _text(raw["name"], f"{location}.name", path)
            artifact_path = _text(raw["path"], f"{location}.path", path)
            if not artifact_path.startswith("/"):
                _fail(path, f"{location}.path", "expected an absolute path")
            digest = _text(raw["sha256"], f"{location}.sha256", path)
            if not SHA256.fullmatch(digest):
                _fail(path, f"{location}.sha256", "expected a 64-hex digest")
            revision = _text(raw["source_revision"], f"{location}.source_revision", path)
            if revision != "unknown" and not REVISION.fullmatch(revision):
                _fail(path, f"{location}.source_revision", "expected a 40-hex revision or 'unknown'")
            provenance = _text(raw["provenance"], f"{location}.provenance", path)
            if provenance not in PROVENANCES:
                _fail(path, f"{location}.provenance", f"unsupported provenance {provenance!r}")
            if provenance == "verified" and revision == "unknown":
                _fail(path, f"{location}.source_revision", "verified artifacts need a source revision")
            state = _text(raw["state"], f"{location}.state", path)
            if state not in STATES:
                _fail(path, f"{location}.state", f"unsupported state {state!r}")
            if revision == "unknown" and state != "unverified":
                _fail(path, f"{location}.state", "an unknown revision stays unverified")
            if state == "active" and provenance != "verified":
                _fail(path, f"{location}.state", "an active artifact needs verified provenance")
            evidence = _text(raw["evidence"], f"{location}.evidence", path)
            identity = (host, artifact_path)
            if identity in identities:
                _fail(path, f"{location}.path", f"duplicate artifact path on {host}")
            identities.add(identity)
            artifacts[ident] = Artifact(
                id=ident,
                owner=owner,
                kind=kind,
                host=host,
                name=name,
                path=artifact_path,
                sha256=digest,
                source_revision=revision,
                provenance=provenance,
                state=state,
                evidence=evidence,
            )
    return artifacts


def _digest_command(artifact: Artifact) -> str:
    path = shlex.quote(artifact.path)
    if artifact.kind == "file":
        return f"sha256sum {path}"
    return f"cd {path} && find . -type f -exec sha256sum {{}} \\;"


def _tree_digest(lines: list[str]) -> str:
    canonical = "".join(f"{line}\n" for line in sorted(lines))
    return hashlib.sha256(canonical.encode()).hexdigest()


def verify(artifacts: dict[str, Artifact], hosts: dict[str, Host], transport: Transport) -> Report:
    errors: list[str] = []
    ordered = tuple(artifacts[name] for name in sorted(artifacts))
    for artifact in ordered:
        try:
            result = transport.run(hosts[artifact.host], _digest_command(artifact))
        except (TransportError, OSError) as error:
            errors.append(f"{artifact.id}: {error}")
            continue
        lines = [line for line in result.stdout.splitlines() if line]
        if artifact.kind == "file":
            fields = lines[0].split() if lines else []
            actual = fields[0] if fields else ""
        else:
            actual = _tree_digest(lines)
        if not SHA256.fullmatch(actual):
            errors.append(f"{artifact.id}: verifier returned no digest")
            continue
        if actual != artifact.sha256:
            errors.append(f"{artifact.id}: expected {artifact.sha256}, observed {actual}")
    return Report(artifacts=ordered, errors=tuple(errors))
