from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import stat
import sys
from dataclasses import dataclass
from enum import Enum
from pathlib import Path, PurePosixPath
from typing import Any, Callable, Iterable, Mapping, Sequence

from .adapters import AdapterError, RenderedFile, render_scope
from .cli import VERSION
from .inventory import Inventory, InventoryError
from .status import Ownership, OwnershipError, load_ownership

try:
    from ._version import REVISION
except ImportError:
    REVISION = "unknown"

SCHEMA = 1
REPORT = "docs/report.md"
DELEGATION_FILE = "docs/delegation.md"
DELEGATION_LINE = (
    "Historical: host selection now delegates to iac; the application keeps "
    "build, activation and rollback."
)
DELEGATION_SCOPES = ("stats", "stuff", "discover", "usr")
SIBLING_OVERRIDE = "IAC_SIBLING_{}"
SIBLING_REPOSITORIES = {
    "stats": "stats",
    "stuff": "laputa-systems/stuff",
    "discover": "discover",
    "usr": "usr",
}
REQUIRED_SECTIONS = (
    "ownership boundary",
    "repositories and resources migrated",
    "operator commands",
    "verification evidence",
    "recovery evidence",
    "remaining blockers",
    "changed procedures",
    "review",
)
OWNERSHIP = "inventory/ownership.toml"
CUTOVER = "docs/cutover.md"
NO_CHANGE = "receipt:no-change:"
HEADING = re.compile(r"^##\s+(.+?)\s*$")
COMMIT = re.compile(r"\b[0-9a-f]{7,40}\b")
DATE = re.compile(r"\b\d{4}-\d{2}-\d{2}\b")
PASS = re.compile(r"no\s+P1\s*(?:or|/|,|and)\s*P2", re.IGNORECASE)
PENDING = re.compile(r"\bpending\b", re.IGNORECASE)
ULTRAREVIEW = re.compile(r"\bultrareview\b", re.IGNORECASE)
COMMITTED = ("render", "units")


class CloseError(Exception):
    pass


class EntryKind(Enum):
    WORKLOAD = "workload"
    SCRIPT = "script"
    MAKE = "make"


@dataclass(frozen=True)
class EntryPoint:
    """A sibling deploy command the close audit reads.

    `script` and `make` entries run the scope preflight; a `workload` entry's
    script packages and deploys `target` through `iac`, and `via`, when set,
    names the Makefile target that must reach that script.
    """

    scope: str
    command: str
    kind: EntryKind
    path: str
    target: str = ""
    via: str = ""


ENTRY_POINTS = (
    EntryPoint("stats", "make deploy-hosts", EntryKind.WORKLOAD, "deploy/deploy-host.sh", "stats", "deploy-hosts"),
    EntryPoint("stats", "make observer-deploy", EntryKind.WORKLOAD, "deploy/observer/deploy.sh", "stats", "observer-deploy"),
    EntryPoint("stats", "make recovery-deploy", EntryKind.WORKLOAD, "deploy/native/recovery-deploy.sh", "stats", "recovery-deploy"),
    EntryPoint("stuff", "make worker-deploy", EntryKind.MAKE, "Makefile", "worker-deploy"),
    EntryPoint("stuff", "make deploy", EntryKind.MAKE, "Makefile", "deploy"),
    EntryPoint("discover", "make cloud-deploy", EntryKind.WORKLOAD, "deploy/workerd/deploy.sh", "discover", "cloud-deploy"),
    EntryPoint("discover", "make cloud-preview", EntryKind.WORKLOAD, "deploy/workerd/deploy.sh", "discover", "cloud-preview"),
    EntryPoint("discover", "make deploy", EntryKind.WORKLOAD, "deploy/workerd/deploy.sh", "discover", "deploy"),
    EntryPoint("usr", "make -C tailscale apply", EntryKind.MAKE, "tailscale/Makefile", "apply"),
    EntryPoint("usr", "sh host/setup-deploy", EntryKind.SCRIPT, "host/setup-deploy"),
    EntryPoint("stats", "make stats-deploy", EntryKind.WORKLOAD, "deploy/native/deploy.sh", "stats", "stats-deploy"),
    EntryPoint("discover", "sh deploy/workerd/deploy.sh wine", EntryKind.WORKLOAD, "deploy/workerd/deploy.sh", "discover"),
)

IMPLEMENTATION = (
    ".github",
    "Makefile",
    "inventory",
    "render",
    "tests",
    "tools",
    "units",
)
IMPLEMENTATION_DIGEST = re.compile(
    r"implementation\s+digest\s+`?([0-9a-f]{64})`?", re.IGNORECASE
)
GENERATED = frozenset({"_version.py"})


@dataclass(frozen=True)
class Finding:
    kind: str
    subject: str
    detail: str

    def to_json(self) -> dict[str, str]:
        return {"kind": self.kind, "subject": self.subject, "detail": self.detail}

    def render_text(self) -> str:
        return f"{self.kind} {self.subject}: {self.detail}"


@dataclass(frozen=True)
class Review:
    state: str
    revision: str
    date: str
    digest: str = ""

    def to_json(self) -> dict[str, str]:
        return {
            "state": self.state,
            "revision": self.revision,
            "date": self.date,
            "digest": self.digest,
        }

    def render_text(self) -> str:
        if self.state == "missing":
            return "review missing"
        digest = f", digest {self.digest}" if self.digest else ""
        return (
            f"review {self.state} at {self.revision or '-'} "
            f"({self.date or '-'}{digest})"
        )


@dataclass(frozen=True)
class Delegation:
    scope: str
    path: str
    state: str
    detail: str

    def to_json(self) -> dict[str, str]:
        return {
            "scope": self.scope,
            "path": self.path,
            "state": self.state,
            "detail": self.detail,
        }

    def render_text(self) -> str:
        if self.state == "skipped":
            return f"delegation {self.scope}: skipped"
        return f"delegation {self.scope}: {self.state} {self.path}"


@dataclass(frozen=True)
class Report:
    revision: str
    scopes: tuple[str, ...]
    skipped: tuple[str, ...]
    files: int
    paths: int
    review: Review
    delegations: tuple[Delegation, ...]
    findings: tuple[Finding, ...]

    @property
    def ok(self) -> bool:
        return not self.findings

    def to_json(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA,
            "ok": self.ok,
            "revision": self.revision,
            "scopes": list(self.scopes),
            "skipped": list(self.skipped),
            "files": self.files,
            "paths": self.paths,
            "review": self.review.to_json(),
            "delegations": [item.to_json() for item in self.delegations],
            "findings": [finding.to_json() for finding in self.findings],
        }

    def render_text(self) -> str:
        lines = [f"close: revision {self.revision or '-'}"]
        rendered = ", ".join(self.scopes) or "-"
        skipped = f"; skipped {', '.join(self.skipped)}" if self.skipped else ""
        lines.append(f"close: rendered scopes {rendered}{skipped}")
        lines.append(f"close: {self.paths} managed paths, {self.files} rendered files")
        lines.append(f"close: {self.review.render_text()}")
        for item in self.delegations:
            lines.append(f"close: {item.render_text()}")
        lines.append(
            f"close: {len(self.findings)} findings"
            if self.findings
            else "close: no findings"
        )
        return "\n".join(lines)


def _unique(findings: Iterable[Finding]) -> tuple[Finding, ...]:
    seen: set[Finding] = set()
    ordered: list[Finding] = []
    for finding in findings:
        if finding in seen:
            continue
        seen.add(finding)
        ordered.append(finding)
    return tuple(ordered)


def audit_writers(inventory: Inventory) -> tuple[Finding, ...]:
    findings = []
    if not inventory.resources:
        findings.append(Finding("ledger", "resources", "the resource ledger is empty"))
    for resource_id in sorted(inventory.resources):
        resource = inventory.resources[resource_id]
        if resource.state != "active":
            continue
        if not resource.writer:
            findings.append(Finding("writer", resource_id, "no writer"))
        if resource.legacy_writer and not resource.removal_item:
            findings.append(
                Finding("writer", resource_id, "legacy writer without a removal item")
            )
        if resource.removal_item and not resource.legacy_writer:
            findings.append(
                Finding("writer", resource_id, "removal item without a legacy writer")
            )
        if resource.legacy_writer and resource.writer == resource.legacy_writer:
            findings.append(
                Finding("writer", resource_id, "writer and legacy writer are identical")
            )
    return tuple(findings)


def audit_ownership(inventory: Inventory, ownership: Ownership) -> tuple[Finding, ...]:
    findings: list[Finding] = []
    for record in ownership.scopes:
        if not record.production:
            continue
        if record.operation_exercised and not any(
            item.startswith("deployment:") for item in record.evidence
        ):
            findings.append(
                Finding(
                    "ownership",
                    record.id,
                    "a production scope claims an exercised operation without deployment evidence",
                )
            )
    for resource_id in sorted(inventory.resources):
        resource = inventory.resources[resource_id]
        if resource.state != "active":
            continue
        scope = inventory.scopes.get(resource.scope)
        if scope is None or scope.kind != "deployment":
            continue
        record = ownership.scope(resource.scope)
        if record is None:
            continue
        if not record.operation_exercised and not resource.legacy_writer:
            findings.append(
                Finding(
                    "ownership",
                    resource_id,
                    "legacy writer removed before a deployment through iac exercised the scope",
                )
            )
    return _unique(findings)


def _table_rows(text: str) -> list[list[str]]:
    rows: list[list[str]] = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped.startswith("|"):
            continue
        cells = [cell.strip() for cell in stripped.strip("|").split("|")]
        if len(cells) < 5 or all(set(cell) <= {"-", ":"} for cell in cells):
            continue
        rows.append(cells)
    return rows


def audit_cutover(root: Path) -> tuple[Finding, ...]:
    path = root / CUTOVER
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return (Finding("entry-point", CUTOVER, "missing"),)
    except (OSError, UnicodeDecodeError) as error:
        return (Finding("entry-point", CUTOVER, getattr(error, "strerror", None) or str(error)),)
    rows = _table_rows(text)
    findings: list[Finding] = []
    for entry in ENTRY_POINTS:
        row = next((item for item in rows if f"`{entry.command}`" in item[1]), None)
        if row is None:
            findings.append(
                Finding("entry-point", entry.command, f"not listed in {CUTOVER}")
            )
            continue
        if not row[3] or not row[4]:
            findings.append(
                Finding(
                    "entry-point",
                    entry.command,
                    f"omits its documented limit in {CUTOVER}",
                )
            )
    heading = re.search(r"^#{2,6}\s+current limit\s*$", text, re.IGNORECASE | re.MULTILINE)
    if heading is None:
        findings.append(
            Finding("entry-point", CUTOVER, "omits its current limit section")
        )
    else:
        body = text[heading.end() :]
        next_heading = re.search(r"^#{1,3}\s+", body, re.MULTILINE)
        if next_heading is not None:
            body = body[: next_heading.start()]
        if not body.strip():
            findings.append(
                Finding("entry-point", CUTOVER, "omits its current limit section")
            )
    return _unique(findings)


def _make_targets(text: str) -> dict[str, tuple[set[str], list[str]]]:
    targets: dict[str, tuple[set[str], list[str]]] = {}
    variables = {
        match.group(1): match.group(2).strip()
        for match in re.finditer(r"^([A-Za-z_][A-Za-z0-9_]*)\s*(?:\?|:|::)?=(.*)$", text, re.MULTILINE)
    }

    def expand(line: str) -> str:
        return re.sub(r"\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]", lambda found: variables.get(found.group(1), found.group(0)), line)

    current: list[str] = []
    for line in text.splitlines():
        if line.startswith("\t"):
            for name in current:
                targets[name][1].append(expand(line.strip()))
            continue
        current = []
        if not line or line.lstrip().startswith("#") or ":" not in line:
            continue
        name, rest = line.split(":", 1)
        names = name.split()
        if not names or any(item.startswith(".") or re.fullmatch(r"[A-Za-z0-9_-]+", item) is None for item in names):
            continue
        if rest.lstrip().startswith("=") or any(
            marker in rest for marker in (":=", "?=", "+=")
        ):
            prerequisites: set[str] = set()
        else:
            prerequisites = set(rest.split())
        for item in names:
            existing = targets.get(item, (set(), []))
            targets[item] = (existing[0] | prerequisites, existing[1])
        current = names
    return targets


def _make_reaches(
    targets: Mapping[str, tuple[set[str], list[str]]],
    name: str,
    reached: Callable[[set[str], list[str]], bool],
    seen: frozenset[str] = frozenset(),
) -> bool:
    if name in seen or name not in targets:
        return False
    prerequisites, recipe = targets[name]
    if reached(prerequisites, recipe):
        return True
    seen = seen | {name}
    for prerequisite in prerequisites:
        if _make_reaches(targets, prerequisite, reached, seen):
            return True
    invoked = " ".join(line for line in recipe if re.search(r"\$\(MAKE\)|\bmake\b", line))
    for token in re.findall(r"[A-Za-z0-9_.-]+", invoked):
        if token != name and _make_reaches(targets, token, reached, seen):
            return True
    return False


def _script_uses_iac(text: str, scope: str) -> bool:
    return (
        "inventory --json" in text
        and f"iac_scope={scope}" in text
        and ".schema == 1" in text
    )


def _script_deploys(text: str, workload: str) -> bool:
    return all(
        re.search(rf'^[^#]*"\$iac" {verb} "?{re.escape(workload)}(?![\w-])', text, re.MULTILINE) is not None
        for verb in ("package", "deploy")
    )


def _make_runs(text: str, target: str, script: str) -> bool:
    return _make_reaches(_make_targets(text), target, lambda _, recipe: any(script in line for line in recipe))


def _make_uses_iac(text: str, target: str) -> bool:
    targets = _make_targets(text)
    if target not in targets or "require-iac" not in targets:
        return False
    if not _make_reaches(targets, target, lambda prerequisites, _: "require-iac" in prerequisites):
        return False
    recipe = " ".join(targets["require-iac"][1])
    return "inventory --json" in recipe and ".schema == 1" in recipe


def _worktrees(
    roots: Sequence[Path], overrides: Mapping[str, str] | None = None
) -> dict[str, Path]:
    selected = dict(overrides or {})
    found: dict[str, Path] = {}
    for scope in sorted({entry.scope for entry in ENTRY_POINTS}):
        override = selected.get(scope, "")
        if override:
            path = Path(override).expanduser()
            if path.is_dir():
                found[scope] = path
            continue
        for root in roots:
            candidate = (
                root
                / SIBLING_REPOSITORIES[scope]
                / ".work"
                / "wt"
                / f"iac-13-{scope}"
            )
            if candidate.is_dir():
                found[scope] = candidate
                break
    return found


def audit_entry_points(
    roots: Sequence[Path], overrides: Mapping[str, str] | None = None
) -> tuple[Finding, ...]:
    findings: list[Finding] = []
    worktrees = _worktrees(roots, overrides)
    if roots:
        for scope in sorted({entry.scope for entry in ENTRY_POINTS}):
            if scope not in worktrees:
                findings.append(
                    Finding(
                        "entry-point",
                        scope,
                        "delegation worktree is absent; entry points were not audited",
                    )
                )
    for scope, worktree in sorted(worktrees.items()):
        for entry in ENTRY_POINTS:
            if entry.scope != scope:
                continue
            path = worktree / entry.path
            try:
                text = path.read_text(encoding="utf-8")
            except FileNotFoundError:
                findings.append(
                    Finding(
                        "entry-point",
                        entry.command,
                        f"{path}: entry point file is missing",
                    )
                )
                continue
            except (OSError, UnicodeDecodeError) as error:
                findings.append(
                    Finding(
                        "entry-point",
                        entry.command,
                        f"{path}: {getattr(error, 'strerror', None) or error}",
                    )
                )
                continue
            if entry.kind is EntryKind.WORKLOAD:
                ok = _script_deploys(text, entry.target)
                if ok and entry.via:
                    try:
                        makefile = (worktree / "Makefile").read_text(encoding="utf-8")
                    except (OSError, UnicodeDecodeError):
                        makefile = ""
                    ok = _make_runs(makefile, entry.via, entry.path)
            elif entry.kind is EntryKind.SCRIPT:
                ok = _script_uses_iac(text, scope)
            else:
                ok = _make_uses_iac(text, entry.target)
            if not ok:
                findings.append(
                    Finding(
                        "entry-point",
                        entry.command,
                        f"{path}: bypasses iac or omits its inventory check",
                    )
                )
    return _unique(findings)


def _no_renderer(scope: str, error: AdapterError) -> bool:
    return str(error) == f"{scope}: no renderer for this scope"


def audit_paths(
    inventory: Inventory,
    root: Path | None = None,
    *,
    render: Callable[[str, Path, Inventory], tuple[RenderedFile, ...]] = render_scope,
) -> tuple[tuple[Finding, ...], tuple[str, ...], tuple[str, ...], int, int]:
    root = (root or inventory.root).resolve()
    findings: list[Finding] = []
    scopes: list[str] = []
    skipped: list[str] = []
    claims: list[tuple[str, RenderedFile]] = []
    for scope in sorted(inventory.scopes):
        try:
            files = render(scope, root, inventory)
        except AdapterError as error:
            if _no_renderer(scope, error):
                skipped.append(scope)
            else:
                findings.append(Finding("render", scope, str(error)))
            continue
        except OSError as error:
            findings.append(Finding("render", scope, str(error)))
            continue
        scopes.append(scope)
        claims.extend((scope, item) for item in files)

    grouped: dict[tuple[str, str], list[tuple[str, RenderedFile]]] = {}
    for scope, item in claims:
        grouped.setdefault((item.host, item.path), []).append((scope, item))
    for (host, path), items in sorted(grouped.items()):
        if len(items) == 1:
            continue
        scopes_claimed = sorted({scope for scope, _ in items})
        subject = f"{host}:{path}"
        if len(scopes_claimed) > 1:
            findings.append(
                Finding(
                    "duplicate-path",
                    subject,
                    "claimed by scopes " + ", ".join(scopes_claimed),
                )
            )
        digests = {item.sha256 for _, item in items}
        if len(digests) > 1:
            findings.append(
                Finding(
                    "duplicate-path",
                    subject,
                    f"{len(digests)} different byte contents from "
                    + ", ".join(scopes_claimed),
                )
            )

    sources: dict[str, list[tuple[str, RenderedFile]]] = {}
    for scope, item in claims:
        parts = PurePosixPath(item.source).parts
        if len(parts) < 2 or parts[0] not in COMMITTED:
            continue
        sources.setdefault(item.source, []).append((scope, item))
    for source, items in sorted(sources.items()):
        scopes_claimed = sorted({scope for scope, _ in items})
        digests = {item.sha256 for _, item in items}
        if len(scopes_claimed) > 1 and len(digests) > 1:
            findings.append(
                Finding(
                    "duplicate-source",
                    source,
                    "referenced by scopes "
                    + ", ".join(scopes_claimed)
                    + f" with {len(digests)} different byte contents",
                )
            )

    return (
        _unique(findings),
        tuple(scopes),
        tuple(skipped),
        len(claims),
        len(grouped),
    )


def _sections(text: str) -> dict[str, str]:
    sections: dict[str, list[str]] = {}
    current: str | None = None
    for line in text.splitlines():
        match = HEADING.match(line)
        if match is not None:
            current = " ".join(match.group(1).lower().split())
            sections.setdefault(current, [])
            continue
        if current is not None:
            sections[current].append(line)
    return {name: "\n".join(lines) for name, lines in sections.items()}


def _section(sections: dict[str, str], phrase: str) -> str | None:
    for name, body in sections.items():
        if phrase == "review":
            if name == "review":
                return body
            continue
        if phrase in name:
            return body
    return None


def audit_report(
    text: str | None,
    implementation: str | None = None,
) -> tuple[tuple[Finding, ...], Review]:
    if text is None:
        return (
            (Finding("report", REPORT, "missing"),),
            Review("missing", "", ""),
        )
    sections = _sections(text)
    findings = []
    for phrase in REQUIRED_SECTIONS:
        if _section(sections, phrase) is None:
            findings.append(Finding("report", phrase, "missing section"))
    body = _section(sections, "review")
    if body is None:
        return _unique(findings), Review("missing", "", "")
    revision = COMMIT.search(body)
    date = DATE.search(body)
    digest = IMPLEMENTATION_DIGEST.search(body)
    if implementation is not None:
        if digest is None:
            findings.append(
                Finding("review", "review", "does not name the implementation digest")
            )
        elif digest.group(1) != implementation:
            findings.append(
                Finding(
                    "review",
                    "review",
                    "the reviewed implementation digest does not match the current tree",
                )
            )
    if not ULTRAREVIEW.search(body):
        findings.append(
            Finding("review", "review", "does not name the ultrareview pass")
        )
    if PASS.search(body):
        state = "recorded"
    elif PENDING.search(body):
        state = "pending"
        findings.append(
            Finding(
                "review",
                "review",
                "records a pending pass; the ultrareview result is not recorded",
            )
        )
    else:
        state = "unstated"
        findings.append(
            Finding(
                "review",
                "review",
                "states neither no P1 or P2 nor a pending pass",
            )
        )
    if not revision:
        findings.append(Finding("review", "review", "does not name the covered revision"))
    if not date:
        findings.append(Finding("review", "review", "does not name the covered date"))
    return _unique(findings), Review(
        state,
        revision.group(0) if revision else "",
        date.group(0) if date else "",
        digest.group(1) if digest else "",
    )


def _implementation_files(base: Path) -> list[Path]:
    try:
        mode = base.lstat().st_mode
    except FileNotFoundError:
        return []
    if stat.S_ISLNK(mode):
        raise CloseError(f"{base}: implementation path is a symlink")
    if stat.S_ISREG(mode):
        return [base]
    if not stat.S_ISDIR(mode):
        raise CloseError(f"{base}: implementation path is not a file or directory")
    files: list[Path] = []
    for current, directories, names in os.walk(base, followlinks=False):
        kept: list[str] = []
        for name in sorted(directories):
            path = Path(current) / name
            if path.is_symlink():
                raise CloseError(f"{path}: implementation tree contains a symlink")
            if name != "__pycache__":
                kept.append(name)
        directories[:] = kept
        for name in sorted(names):
            path = Path(current) / name
            if path.is_symlink():
                raise CloseError(f"{path}: implementation tree contains a symlink")
            if name in GENERATED:
                continue
            observed = path.lstat().st_mode
            if stat.S_ISREG(observed):
                files.append(path)
    return files


def implementation_digest(root: Path) -> str:
    digest = hashlib.sha256()
    for top in IMPLEMENTATION:
        for path in sorted(_implementation_files(root / top)):
            digest.update(path.relative_to(root).as_posix().encode("utf-8"))
            digest.update(b"\0")
            descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
            with os.fdopen(descriptor, "rb") as source:
                digest.update(source.read())
            digest.update(b"\0")
    return digest.hexdigest()


def _read_report(root: Path) -> str | None:
    path = root / REPORT
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    except (OSError, UnicodeDecodeError) as error:
        raise CloseError(f"{REPORT}: {getattr(error, 'strerror', None) or error}") from error


def _sibling_roots(value: str | None) -> tuple[Path, ...]:
    if value is not None:
        return tuple(Path(item).expanduser() for item in value.split(":") if item)
    return (Path.home() / "repos",)


def _sibling_overrides() -> dict[str, str]:
    overrides = {}
    for scope in DELEGATION_SCOPES:
        value = os.environ.get(SIBLING_OVERRIDE.format(scope.upper()), "").strip()
        if value:
            overrides[scope] = value
    return overrides


def audit_delegations(
    roots: Sequence[Path],
    overrides: Mapping[str, str] | None = None,
) -> tuple[tuple[Delegation, ...], tuple[Finding, ...]]:
    selected = dict(overrides or {})
    delegations = []
    findings = []
    for scope in DELEGATION_SCOPES:
        worktree = None
        override = selected.get(scope, "")
        if override:
            worktree = Path(override).expanduser()
            if not worktree.is_dir():
                name = SIBLING_OVERRIDE.format(scope.upper())
                delegations.append(
                    Delegation(scope, str(worktree), "absent", f"{name} is not a directory")
                )
                findings.append(
                    Finding("delegation", scope, f"{name}={worktree}: not a directory")
                )
                continue
        else:
            for root in roots:
                candidate = root / SIBLING_REPOSITORIES[scope] / ".work" / "wt" / f"iac-13-{scope}"
                if candidate.is_dir():
                    worktree = candidate
                    break
        if worktree is None:
            if not roots:
                delegations.append(Delegation(scope, "", "skipped", "IAC_SIBLINGS is empty"))
            else:
                delegations.append(
                    Delegation(scope, "", "absent", "delegation worktree is absent")
                )
            continue
        path = worktree / DELEGATION_FILE
        try:
            text = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            delegations.append(
                Delegation(scope, str(worktree), "absent", f"{DELEGATION_FILE} is absent")
            )
            continue
        except (OSError, UnicodeDecodeError) as error:
            findings.append(
                Finding("delegation", scope, f"{path}: {getattr(error, 'strerror', None) or error}")
            )
            continue
        if DELEGATION_LINE in text.splitlines():
            delegations.append(Delegation(scope, str(worktree), "historical", str(path)))
        elif f"iac deploy {scope}" in text:
            delegations.append(Delegation(scope, str(worktree), "workload", str(path)))
        else:
            delegations.append(Delegation(scope, str(worktree), "stale", str(path)))
            findings.append(
                Finding(
                    "delegation",
                    scope,
                    f"{path}: lacks the historical delegation marker or the iac deploy command",
                )
            )
    return tuple(delegations), tuple(findings)


def audit(
    inventory: Inventory,
    root: Path | None = None,
    *,
    render: Callable[[str, Path, Inventory], tuple[RenderedFile, ...]] = render_scope,
    siblings: Sequence[Path] | None = None,
    overrides: Mapping[str, str] | None = None,
) -> Report:
    root = (root or inventory.root).resolve()
    findings = list(audit_writers(inventory))
    try:
        ownership = load_ownership(root, inventory)
    except OwnershipError as error:
        findings.append(Finding("ownership", OWNERSHIP, str(error)))
    else:
        findings.extend(audit_ownership(inventory, ownership))
    findings.extend(audit_cutover(root))
    findings.extend(
        audit_entry_points(
            (Path.home() / "repos",) if siblings is None else siblings,
            overrides,
        )
    )
    path_findings, scopes, skipped, files, paths = audit_paths(
        inventory, root, render=render
    )
    findings.extend(path_findings)
    try:
        text = _read_report(root)
    except CloseError as error:
        findings.append(Finding("report", REPORT, str(error)))
        review = Review("missing", "", "")
    else:
        report_findings, review = audit_report(
            text, implementation=implementation_digest(root)
        )
        findings.extend(report_findings)
    delegations, delegation_findings = audit_delegations(
        (Path.home() / "repos",) if siblings is None else siblings,
        overrides,
    )
    findings.extend(delegation_findings)
    return Report(
        revision=REVISION,
        scopes=scopes,
        skipped=skipped,
        files=files,
        paths=paths,
        review=review,
        delegations=delegations,
        findings=_unique(findings),
    )


def _parser() -> argparse.ArgumentParser:
    examples = "\n".join(
        f"  {example}"
        for example in (
            "make accept-close",
            "make accept-close IAC_SIBLINGS=",
            "python -m tools.iac.close --json",
            "python -m tools.iac.close --siblings ~/repos",
        )
    )
    parser = argparse.ArgumentParser(
        prog="iac-close",
        description="Static close audit of writers, managed paths, sibling docs and the report",
        epilog=(
            "examples:\n"
            + examples
            + "\n\nReads committed files only. It contacts no host and reads no credential."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--root", help="repository root (default: this checkout)")
    parser.add_argument(
        "--siblings",
        help=(
            "colon-separated sibling roots for delegation worktrees; an empty value "
            "skips them; IAC_SIBLING_<SCOPE> overrides one scope"
        ),
    )
    parser.add_argument("--json", action="store_true", help="emit stable JSON")
    parser.add_argument(
        "--version",
        action="version",
        version=f"iac-close {VERSION} (git {REVISION})",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    root = Path(args.root).resolve() if args.root else Path(__file__).resolve().parents[2]
    if args.siblings is not None:
        siblings = _sibling_roots(args.siblings)
    elif "IAC_SIBLINGS" in os.environ:
        siblings = _sibling_roots(os.environ["IAC_SIBLINGS"])
    else:
        siblings = _sibling_roots(None)
    try:
        inventory = Inventory.load(root)
        report = audit(
            inventory,
            root,
            siblings=siblings,
            overrides=_sibling_overrides(),
        )
    except (CloseError, InventoryError, OSError) as error:
        print(f"iac: {error}", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(report.to_json(), indent=2, sort_keys=True))
    else:
        print(report.render_text())
    if not report.ok:
        for finding in report.findings:
            print(f"iac: {finding.render_text()}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
