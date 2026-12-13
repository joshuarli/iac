##! Selected artifacts recorded in `inventory/artifacts/`: identity, digest and provenance.

use check
use inventory
use transport

const SHA256 = rx"^[0-9a-f]{64}$"
const ARTIFACT_ID = rx"^[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*$"
const KEYS = ["id", "owner", "kind", "host", "name", "path", "sha256", "source_revision", "provenance", "state", "evidence"]

## One artifact on one host.
export type Artifact = {
  id: Str,
  owner: Str,
  kind: Str,
  host: Str,
  name: Str,
  path: Str,
  sha256: Str,
  source_revision: Str,
  provenance: Str,
  state: Str,
  evidence: Str,
}

## The artifacts and any verification failures.
export type Report = {artifacts: List[Artifact], errors: List[Str]}

pure field(raw: Map[Any], key: Str, location: Str, file: Str) -> Result[Str, check.RecordError] {
  check.string(check.optional(raw, key), f"{location}.{key}", file)
}

pure parse_artifact(raw: Map[Any], location: Str, file: Str, hosts: Map[inventory.Host], known: List[Artifact]) -> Result[Artifact, check.RecordError] {
  for key in KEYS {
    let _ = check.required(raw, key, location, file)?
  }
  check.known(raw, KEYS, location, file)?
  let id = field(raw, "id", location, file)?
  if !ARTIFACT_ID.matches(id) {
    return Err(check.invalid(file, f"{location}.id", "artifact id must be owner/name"))
  }
  if [item for item in known if item.id == id].len() > 0 {
    return Err(check.invalid(file, f"{location}.id", f"duplicate artifact {check.quote(id)}"))
  }
  let owner = field(raw, "owner", location, file)?
  let kind = field(raw, "kind", location, file)?
  if kind not in ["file", "tree"] {
    return Err(check.invalid(file, f"{location}.kind", f"unsupported kind {check.quote(kind)}"))
  }
  let host = field(raw, "host", location, file)?
  guard let target = hosts.get(host) else {
    return Err(check.invalid(file, f"{location}.host", f"unknown host {check.quote(host)}"))
  }
  if !target.managed {
    return Err(check.invalid(file, f"{location}.host", f"host {check.quote(host)} is not managed"))
  }
  let name = field(raw, "name", location, file)?
  let artifact_path = field(raw, "path", location, file)?
  if !artifact_path.starts_with("/") {
    return Err(check.invalid(file, f"{location}.path", "expected an absolute path"))
  }
  let digest = field(raw, "sha256", location, file)?
  if !SHA256.matches(digest) {
    return Err(check.invalid(file, f"{location}.sha256", "expected a 64-hex digest"))
  }
  let revision = field(raw, "source_revision", location, file)?
  if revision != "unknown" and !inventory.REVISION.matches(revision) {
    return Err(check.invalid(file, f"{location}.source_revision", "expected a 40-hex revision or 'unknown'"))
  }
  let provenance = field(raw, "provenance", location, file)?
  if provenance not in ["observed", "verified"] {
    return Err(check.invalid(file, f"{location}.provenance", f"unsupported provenance {check.quote(provenance)}"))
  }
  if provenance == "verified" and revision == "unknown" {
    return Err(check.invalid(file, f"{location}.source_revision", "verified artifacts need a source revision"))
  }
  let state = field(raw, "state", location, file)?
  if state not in ["active", "unverified"] {
    return Err(check.invalid(file, f"{location}.state", f"unsupported state {check.quote(state)}"))
  }
  if revision == "unknown" and state != "unverified" {
    return Err(check.invalid(file, f"{location}.state", "an unknown revision stays unverified"))
  }
  if state == "active" and provenance != "verified" {
    return Err(check.invalid(file, f"{location}.state", "an active artifact needs verified provenance"))
  }
  let evidence = field(raw, "evidence", location, file)?
  if [item for item in known if item.host == host and item.path == artifact_path].len() > 0 {
    return Err(check.invalid(file, f"{location}.path", f"duplicate artifact path on {host}"))
  }
  Ok(Artifact(
    id:, owner:, kind:, host:, name:, path: artifact_path, sha256: digest, source_revision: revision, provenance:, state:, evidence:,
  ))
}

## Validate one artifact file, adding its artifacts to those already known.
export pure parse(data: Map[Any], file: Str, hosts: Map[inventory.Host], known: List[Artifact]) -> Result[List[Artifact], check.RecordError] {
  for key in data.keys() {
    if key not in ["schema", "artifacts"] {
      return Err(check.invalid(file, key, "unknown top-level key"))
    }
  }
  let schema = check.optional(data, "schema")
  let version = match schema {
    number is Int => number
    else => 0
  }
  if version != 1 {
    return Err(check.invalid(file, "schema", f"unsupported schema {check.repr(schema)}"))
  }
  let raw = check.array(check.optional(data, "artifacts"), file, "artifacts", "expected an array")?
  var artifacts = known
  for index in range(raw.len()) {
    let location = f"artifacts[{index}]"
    let table = check.table(raw[index], file, location)?
    artifacts += [parse_artifact(table, location, file, hosts, artifacts)?]
  }
  Ok(artifacts)
}

proc toml_files(directory: Path) [fs, error] -> Result[List[Path]] {
  Ok([entry.path for entry in fs.children(directory)? if entry.kind == "file" and entry.name.ends_with(".toml")] |> sort())
}

## Load every artifact file of the checkout, sorted by id.
export proc load(root: Path, hosts: Map[inventory.Host]) [fs, error] -> Result[List[Artifact], check.RecordError] {
  let directory = fp"{root}/inventory/artifacts"
  if !(directory.is_dir() ?? false) {
    return Ok([])
  }
  guard let files = toml_files(directory) else { |error|
    return Err(check.invalid(directory.display(), "directory", error.message))
  }
  var artifacts: List[Artifact] = []
  for source in files {
    artifacts = parse(check.read_toml(source, source.display())?, source.display(), hosts, artifacts)?
  }
  Ok(artifacts |> sort-by .id)
}

## A report as JSON.
export pure report_json(report: Report) -> Map[Any] {
  {ok: report.errors.is_empty(), artifacts: report.artifacts, errors: report.errors}
}

## A report as text, one artifact per line.
export pure render_text(report: Report) -> Str {
  var lines: List[Str] = []
  for artifact in report.artifacts {
    let revision = if artifact.source_revision == "unknown" { "unknown" } else { artifact.source_revision.byte_slice(0, length: 12) }
    lines += [
      check.pad(artifact.id, 32) + " " + check.pad(artifact.kind, 5) + " " + check.pad(artifact.host, 18) + " "
        + check.pad(artifact.state, 10) + " " + check.pad(artifact.provenance, 8) + " " + artifact.sha256.byte_slice(0, length: 12)
        + " " + revision,
    ]
  }
  lines += ["", f"artifacts: {report.artifacts.len()}"]
  lines.join("\n")
}

# The shell command that prints an artifact's digest lines on its host.
pure digest_command(artifact: Artifact) -> Str {
  let quoted = transport.quote(artifact.path)
  if artifact.kind == "file" {
    return f"sha256sum {quoted}"
  }
  "cd " + quoted + " && find . -type f -exec sha256sum {} \\;"
}

## The digest of a tree: its sha256sum lines sorted, one per line.
export pure tree_digest(lines: List[Str]) -> Str {
  var canonical = ""
  for line in lines |> sort() {
    canonical += line + "\n"
  }
  hash.sha256(bytes.from_text(canonical)).hex()
}

## Hash each artifact on its host and report every mismatch or failure.
export proc verify(selected: List[Artifact], hosts: Map[inventory.Host]) [env, fs, process, time, error] -> Report {
  var errors: List[Str] = []
  for artifact in selected {
    guard let host = hosts.get(artifact.host) else {
      errors += [f"{artifact.id}: unknown host {artifact.host}"]
      continue
    }
    let result = match transport.command(hosts, host, digest_command(artifact)) {
      Ok(found) => found
      Err(error) => {
        errors += [f"{artifact.id}: {error.message}"]
        continue
      }
    }
    let lines = [line for line in result.stdout.lines() if line != ""]
    let actual = if artifact.kind == "file" {
      let fields = if lines.is_empty() { [] } else { lines[0].words() }
      if fields.is_empty() { "" } else { fields[0] }
    } else {
      tree_digest(lines)
    }
    if !SHA256.matches(actual) {
      errors += [f"{artifact.id}: verifier returned no digest"]
      continue
    }
    if actual != artifact.sha256 {
      errors += [f"{artifact.id}: expected {artifact.sha256}, observed {actual}"]
    }
  }
  Report(artifacts: selected, errors:)
}
