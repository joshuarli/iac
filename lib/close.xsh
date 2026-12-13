##! Static close audit: writers, ownership, cutover entry points, managed paths, the close report and sibling delegation docs.

use adapters
use inventory
use ownership

## The close report document schema.
export const SCHEMA = 1
## The close report, relative to the repository root.
export const REPORT = "docs/report.md"
const DELEGATION_FILE = "docs/delegation.md"
const DELEGATION_LINE = "Historical: host selection now delegates to iac; the application keeps build, activation and rollback."
## The scopes whose sibling repositories carry a delegation document.
export const DELEGATION_SCOPES = ["stats", "stuff", "discover", "usr"]
const REQUIRED_SECTIONS = [
  "ownership boundary", "repositories and resources migrated", "operator commands", "verification evidence",
  "recovery evidence", "remaining blockers", "changed procedures", "review",
]
const OWNERSHIP_FILE = "inventory/ownership.toml"
const CUTOVER = "docs/cutover.md"
const COMMIT = rx"\b[0-9a-f]{7,40}\b"
const DATE = rx"\b\d{4}-\d{2}-\d{2}\b"
const PASS = rx"(?i)no\s+P1\s*(or|/|,|and)\s*P2"
const PENDING = rx"(?i)\bpending\b"
const ULTRAREVIEW = rx"(?i)\bultrareview\b"
const IMPLEMENTATION_DIGEST = rx"(?i)implementation\s+digest\s+`?([0-9a-f]{64})`?"
const COMMITTED = ["render", "units"]
## The top-level paths whose bytes the close review covers.
export const IMPLEMENTATION = [".github", "Makefile", "bin", "bootstrap", "inventory", "lib", "render", "tests", "tools", "units"]

## A path or condition the close audit refuses to read.
export error CloseError = Refused(message: Str)

## One audit finding.
export type Finding = {kind: Str, subject: Str, detail: Str}

## The recorded close review.
export type Review = {state: Str, revision: Str, date: Str, digest: Str}

## One sibling repository's delegation document.
export type Delegation = {scope: Str, path: Str, state: Str, detail: Str}

## The audit outcome.
export type Report = {
  revision: Str,
  scopes: List[Str],
  skipped: List[Str],
  files: Int,
  paths: Int,
  review: Review,
  delegations: List[Delegation],
  findings: List[Finding],
}

## A file a scope renders: the host and path it lands on, its committed source and its digest.
export type Claim = {host: Str, path: Str, source: Str, sha256: Str}

## Render one scope's files, or the adapter's refusal message.
export type Renderer = proc(scope: Str, root: Path, inv: inventory.Inventory) [env, fs, process, time, error] -> Result[List[Claim], adapters.AdapterError]

## How an entry point reaches iac: a script that packages and deploys a workload, a make target with the require-iac preflight, or a script that reads the inventory.
export enum EntryKind {
  Workload,
  Make,
  Script,
}

## One sibling deploy command the audit reads: workload and script entries run iac, make entries the scope preflight.
export type EntryPoint = {scope: Str, command: Str, kind: EntryKind, path: Str, target: Str, via: Str}

## The sibling deploy commands the close audit reads.
export const ENTRY_POINTS = [
  EntryPoint(scope: "stats", command: "make deploy-hosts", kind: Workload, path: "deploy/deploy-host.sh", target: "stats", via: "deploy-hosts"),
  EntryPoint(scope: "stats", command: "make observer-deploy", kind: Workload, path: "deploy/observer/deploy.sh", target: "stats", via: "observer-deploy"),
  EntryPoint(scope: "stats", command: "make recovery-deploy", kind: Workload, path: "deploy/native/recovery-deploy.sh", target: "stats", via: "recovery-deploy"),
  EntryPoint(scope: "stuff", command: "make worker-deploy", kind: Make, path: "Makefile", target: "worker-deploy", via: ""),
  EntryPoint(scope: "stuff", command: "make deploy", kind: Make, path: "Makefile", target: "deploy", via: ""),
  EntryPoint(scope: "discover", command: "make cloud-deploy", kind: Workload, path: "deploy/workerd/deploy.sh", target: "discover", via: "cloud-deploy"),
  EntryPoint(scope: "discover", command: "make cloud-preview", kind: Workload, path: "deploy/workerd/deploy.sh", target: "discover", via: "cloud-preview"),
  EntryPoint(scope: "discover", command: "make deploy", kind: Workload, path: "deploy/workerd/deploy.sh", target: "discover", via: "deploy"),
  EntryPoint(scope: "usr", command: "make -C tailscale apply", kind: Make, path: "tailscale/Makefile", target: "apply", via: ""),
  EntryPoint(scope: "usr", command: "sh host/setup-deploy", kind: Script, path: "host/setup-deploy", target: "", via: ""),
  EntryPoint(scope: "stats", command: "make stats-deploy", kind: Workload, path: "deploy/native/deploy.sh", target: "stats", via: "stats-deploy"),
  EntryPoint(scope: "discover", command: "sh deploy/workerd/deploy.sh wine", kind: Workload, path: "deploy/workerd/deploy.sh", target: "discover", via: ""),
]

## The sibling repository of each delegating scope.
export pure sibling_repository(scope: Str) -> Str {
  match scope {
    "stuff" => "laputa-systems/stuff"
    else => scope
  }
}

pure finding(kind: Str, subject: Str, detail: Str) -> Finding {
  Finding(kind:, subject:, detail:)
}

pure unique(findings: List[Finding]) -> List[Finding] {
  var ordered: List[Finding] = []
  for item in findings {
    if item not in ordered {
      ordered += [item]
    }
  }
  ordered
}

## The JSON form of a report.
export pure report_json(report: Report) -> Map[Any] {
  {
    schema: SCHEMA,
    ok: report.findings.is_empty(),
    revision: report.revision,
    scopes: report.scopes,
    skipped: report.skipped,
    files: report.files,
    paths: report.paths,
    review: {state: report.review.state, revision: report.review.revision, date: report.review.date, digest: report.review.digest},
    delegations: [{scope: item.scope, path: item.path, state: item.state, detail: item.detail} for item in report.delegations],
    findings: [{kind: item.kind, subject: item.subject, detail: item.detail} for item in report.findings],
  }
}

## One finding as text.
export pure finding_text(item: Finding) -> Str {
  f"{item.kind} {item.subject}: {item.detail}"
}

pure review_text(review: Review) -> Str {
  if review.state == "missing" {
    return "review missing"
  }
  let digest = if review.digest != "" { f", digest {review.digest}" } else { "" }
  let revision = if review.revision != "" { review.revision } else { "-" }
  let date = if review.date != "" { review.date } else { "-" }
  f"review {review.state} at {revision} ({date}{digest})"
}

## The text form of a report.
export pure render_text(report: Report) -> Str {
  let revision = if report.revision != "" { report.revision } else { "-" }
  var lines = [f"close: revision {revision}"]
  let rendered = if report.scopes.is_empty() { "-" } else { report.scopes.join(", ") }
  let skipped = if report.skipped.is_empty() { "" } else { "; skipped " + report.skipped.join(", ") }
  lines += [f"close: rendered scopes {rendered}{skipped}"]
  lines += [f"close: {report.paths} managed paths, {report.files} rendered files"]
  lines += ["close: " + review_text(report.review)]
  for item in report.delegations {
    let text = if item.state == "skipped" { f"delegation {item.scope}: skipped" } else { f"delegation {item.scope}: {item.state} {item.path}" }
    lines += [f"close: {text}"]
  }
  lines += [if report.findings.is_empty() { "close: no findings" } else { f"close: {report.findings.len()} findings" }]
  lines.join("\n")
}

## Active resources need a writer, and a legacy writer pairs with its removal item.
export pure audit_writers(inv: inventory.Inventory) -> List[Finding] {
  var findings: List[Finding] = []
  if inv.resources.is_empty() {
    findings += [finding("ledger", "resources", "the resource ledger is empty")]
  }
  for id in inv.resources.keys() |> sort() {
    let resource = inv.resources[id]
    if resource.state != "active" {
      continue
    }
    if resource.writer == "" {
      findings += [finding("writer", id, "no writer")]
    }
    let legacy = resource.legacy_writer ?? ""
    let removal = resource.removal_item ?? ""
    if legacy != "" and removal == "" {
      findings += [finding("writer", id, "legacy writer without a removal item")]
    }
    if removal != "" and legacy == "" {
      findings += [finding("writer", id, "removal item without a legacy writer")]
    }
    if legacy != "" and resource.writer == legacy {
      findings += [finding("writer", id, "writer and legacy writer are identical")]
    }
  }
  findings
}

## Ownership claims need deployment evidence, and a legacy writer stays until iac exercised the scope.
export pure audit_ownership(inv: inventory.Inventory, owned: ownership.Ownership) -> List[Finding] {
  var findings: List[Finding] = []
  for record in owned.scopes {
    if !record.production {
      continue
    }
    if record.operation_exercised and [item for item in record.evidence if item.starts_with("deployment:")].is_empty() {
      findings += [finding("ownership", record.id, "a production scope claims an exercised operation without deployment evidence")]
    }
  }
  for id in inv.resources.keys() |> sort() {
    let resource = inv.resources[id]
    if resource.state != "active" {
      continue
    }
    guard let scope = inv.scopes.get(resource.scope) else {
      continue
    }
    if scope.kind != "deployment" {
      continue
    }
    let records = [record for record in owned.scopes if record.id == resource.scope]
    if records.is_empty() {
      continue
    }
    if !records[0].operation_exercised and (resource.legacy_writer ?? "") == "" {
      findings += [finding("ownership", id, "legacy writer removed before a deployment through iac exercised the scope")]
    }
  }
  unique(findings)
}

pure separator_cell(cell: Str) -> Bool {
  cell.replace("-", with: "").replace(":", with: "") == ""
}

pure strip_pipes(text: Str) -> Str {
  var out = text
  while out.starts_with("|") {
    out = out.byte_slice(1, length: out.byte_len() - 1)
  }
  while out.ends_with("|") {
    out = out.byte_slice(0, length: out.byte_len() - 1)
  }
  out
}

pure table_rows(text: Str) -> List[List[Str]] {
  var rows: List[List[Str]] = []
  for line in text.lines() {
    let stripped = line.trim()
    if !stripped.starts_with("|") {
      continue
    }
    let cells = [cell.trim() for cell in strip_pipes(stripped).split("|")]
    if cells.len() < 5 or [cell for cell in cells if !separator_cell(cell)].is_empty() {
      continue
    }
    rows += [cells]
  }
  rows
}

pure heading_level(line: Str) -> Int {
  var count = 0
  while line.byte_slice(count, length: 1) == "#" {
    count += 1
  }
  let rest = line.byte_slice(count, length: line.byte_len() - count)
  if count == 0 or (rest != "" and !rx"^\s".matches(rest)) {
    return 0
  }
  count
}

## Every entry point is listed in the cutover table with its limit, and the document keeps its current limit section.
export pure audit_cutover_text(text: Str) -> List[Finding] {
  let rows = table_rows(text)
  var findings: List[Finding] = []
  for entry in ENTRY_POINTS {
    let matching = [row for row in rows if "`" + entry.command + "`" in row[1]]
    if matching.is_empty() {
      findings += [finding("entry-point", entry.command, f"not listed in {CUTOVER}")]
      continue
    }
    let row = matching[0]
    if row[3] == "" or row[4] == "" {
      findings += [finding("entry-point", entry.command, f"omits its documented limit in {CUTOVER}")]
    }
  }
  let lines = text.lines()
  var start: Int? = null
  for index in range(lines.len()) {
    let level = heading_level(lines[index])
    if level >= 2 and level <= 6 and rx"(?i)^#+\s+current limit\s*$".matches(lines[index]) {
      start = index
      break
    }
  }
  if start == null {
    findings += [finding("entry-point", CUTOVER, "omits its current limit section")]
  } else {
    var body = ""
    for index in range((start ?? 0) + 1, lines.len()) {
      let level = heading_level(lines[index])
      if level >= 1 and level <= 3 {
        break
      }
      body += lines[index] + "\n"
    }
    if body.trim() == "" {
      findings += [finding("entry-point", CUTOVER, "omits its current limit section")]
    }
  }
  unique(findings)
}

## Audit docs/cutover.md.
export proc audit_cutover(root: Path) [fs, error] -> List[Finding] {
  let source = fp"{root}/{CUTOVER}"
  if !(source.exists() ?? false) {
    return [finding("entry-point", CUTOVER, "missing")]
  }
  match source.read_text() {
    Ok(text) => audit_cutover_text(text)
    Err(error) => [finding("entry-point", CUTOVER, error.message)]
  }
}

## A Makefile target: its prerequisites and its recipe lines with variables expanded.
export type MakeTarget = {prerequisites: List[Str], recipe: List[Str]}

pure expand(line: Str, variables: Map[Str]) -> Str {
  var out = ""
  var rest = line
  while true {
    guard let at = rest.find("$") else {
      return out + rest
    }
    out += rest.byte_slice(0, length: at)
    let after = rest.byte_slice(at, length: rest.byte_len() - at)
    let found = rx"^\$[({]([A-Za-z_][A-Za-z0-9_]*)[)}]".captures(after)
    if found.is_empty() {
      out += "$"
      rest = after.byte_slice(1, length: after.byte_len() - 1)
      continue
    }
    let whole = found[0]
    out += variables.get(found[1]) ?? whole
    rest = after.byte_slice(whole.byte_len(), length: after.byte_len() - whole.byte_len())
  }
  out
}

## Parse a Makefile's explicit targets.
export pure make_targets(text: Str) -> Map[MakeTarget] {
  var variables: Map[Str] = {}
  for line in text.lines() {
    let found = rx"^([A-Za-z_][A-Za-z0-9_]*)\s*(?:\?|:|::)?=(.*)$".captures(line)
    if !found.is_empty() {
      variables[found[1]] = found[2].trim()
    }
  }
  var targets: Map[MakeTarget] = {}
  var current: List[Str] = []
  for line in text.lines() {
    if line.starts_with("\t") {
      for name in current {
        let known = targets.get(name) ?? MakeTarget(prerequisites: [], recipe: [])
        targets[name] = {...known, recipe: known.recipe + [expand(line.trim(), variables)]}
      }
      continue
    }
    current = []
    if line == "" or line.trim().starts_with("#") or ":" not in line {
      continue
    }
    let colon = line.find(":") ?? 0
    let names = line.byte_slice(0, length: colon).words()
    let rest = line.byte_slice(colon + 1, length: line.byte_len() - colon - 1)
    if names.is_empty() or [item for item in names if item.starts_with(".") or !rx"^[A-Za-z0-9_-]+$".matches(item)].len() > 0 {
      continue
    }
    let assignment = rest.trim().starts_with("=") or ":=" in rest or "?=" in rest or "+=" in rest
    let prerequisites = if assignment { [] } else { rest.words() }
    for item in names {
      let known = targets.get(item) ?? MakeTarget(prerequisites: [], recipe: [])
      var merged = known.prerequisites
      for prerequisite in prerequisites {
        if prerequisite not in merged {
          merged += [prerequisite]
        }
      }
      targets[item] = {...known, prerequisites: merged}
    }
    current = names
  }
  targets
}

pure recipe_runs(found: MakeTarget, script: Str) -> Bool {
  [line for line in found.recipe if script in line].len() > 0
}

pure prerequisite_named(found: MakeTarget, name: Str) -> Bool {
  name in found.prerequisites
}

# Whether target, its prerequisites or the make targets its recipe invokes reach a recipe line naming script (by_script) or a require-iac prerequisite.
pure make_reaches(targets: Map[MakeTarget], name: Str, needle: Str, by_script: Bool, seen: List[Str]) -> Bool {
  if name in seen {
    return false
  }
  guard let found = targets.get(name) else {
    return false
  }
  let reached = if by_script { recipe_runs(found, needle) } else { prerequisite_named(found, needle) }
  if reached {
    return true
  }
  let visited = seen + [name]
  for prerequisite in found.prerequisites |> sort() {
    if make_reaches(targets, prerequisite, needle, by_script, visited) {
      return true
    }
  }
  let invoked = [line for line in found.recipe if rx"\$\(MAKE\)|\bmake\b".matches(line)].join(" ")
  for token in rx"[A-Za-z0-9_.-]+".find(invoked) {
    if token.text != name and make_reaches(targets, token.text, needle, by_script, visited) {
      return true
    }
  }
  false
}

## Whether a script reads the iac inventory for its scope before deploying.
export pure script_uses_iac(text: Str, scope: Str) -> Bool {
  "inventory --json" in text and f"iac_scope={scope}" in text and ".schema == 1" in text
}

pure word_byte(text: Str) -> Bool {
  rx"^[A-Za-z0-9_-]$".matches(text)
}

# Whether one line, before any comment, runs "$iac" VERB WORKLOAD as a whole word.
pure line_runs(line: Str, verb: Str, workload: Str) -> Bool {
  let code = match line.find("#") {
    null => line
    else => line.byte_slice(0, length: line.find("#") ?? 0)
  }
  for prefix in ["\"$iac\" " + verb + " ", "\"$iac\" " + verb + " \""] {
    let needle = prefix + workload
    var rest = code
    while true {
      guard let at = rest.find(needle) else {
        break
      }
      let after = at + needle.byte_len()
      if !word_byte(rest.byte_slice(after, length: 1)) {
        return true
      }
      rest = rest.byte_slice(after, length: rest.byte_len() - after)
    }
  }
  false
}

## Whether a script both packages and deploys the workload through iac.
export pure script_deploys(text: Str, workload: Str) -> Bool {
  for verb in ["package", "deploy"] {
    if [line for line in text.lines() if line_runs(line, verb, workload)].is_empty() {
      return false
    }
  }
  true
}

## Whether a Makefile target reaches a recipe that runs the script.
export pure make_runs(text: Str, target: Str, script: Str) -> Bool {
  make_reaches(make_targets(text), target, script, true, [])
}

## Whether a Makefile target depends on a require-iac preflight that reads the iac inventory.
export pure make_uses_iac(text: Str, target: Str) -> Bool {
  let targets = make_targets(text)
  if target not in targets.keys() or "require-iac" not in targets.keys() {
    return false
  }
  if !make_reaches(targets, target, "require-iac", false, []) {
    return false
  }
  let recipe = (targets.get("require-iac") ?? MakeTarget(prerequisites: [], recipe: [])).recipe.join(" ")
  "inventory --json" in recipe and ".schema == 1" in recipe
}

proc home_path(value: Str) [env] -> Path {
  if value == "~" or value.starts_with("~/") {
    return Path((env.get("HOME") ?? "") + value.byte_slice(1, length: value.byte_len() - 1))
  }
  Path(value)
}

proc worktree_of(scope: Str, roots: List[Path], overrides: Map[Str]) [env, fs] -> Path? {
  let override = overrides.get(scope) ?? ""
  if override != "" {
    let found = home_path(override)
    return if found.is_dir() ?? false { found } else { null }
  }
  for root in roots {
    let candidate = fp"{root}/{sibling_repository(scope)}/.work/wt/iac-13-{scope}"
    if candidate.is_dir() ?? false {
      return candidate
    }
  }
  null
}

## Each sibling entry point deploys through iac or runs its preflight.
export proc audit_entry_points(roots: List[Path], overrides: Map[Str]) [env, fs, error] -> List[Finding] {
  var findings: List[Finding] = []
  let scopes = [entry.scope for entry in ENTRY_POINTS].to_set() |> sort()
  var worktrees: Map[Path] = {}
  for scope in scopes {
    let found = worktree_of(scope, roots, overrides)
    if found != null {
      worktrees[scope] = found ?? p"/"
    } else if !roots.is_empty() {
      findings += [finding("entry-point", scope, "delegation worktree is absent; entry points were not audited")]
    }
  }
  for {key: scope, value: worktree} in worktrees {
    for entry in ENTRY_POINTS {
      if entry.scope != scope {
        continue
      }
      let source = fp"{worktree}/{entry.path}"
      if !(source.exists() ?? false) {
        findings += [finding("entry-point", entry.command, f"{source}: entry point file is missing")]
        continue
      }
      let text = match source.read_text() {
        Ok(found) => found
        Err(error) => {
          findings += [finding("entry-point", entry.command, f"{source}: {error.message}")]
          continue
        }
      }
      var ok = false
      if entry.kind == Workload {
        ok = script_deploys(text, entry.target)
        if ok and entry.via != "" {
          match fp"{worktree}/Makefile".read_text() {
            Ok(makefile) => {
              ok = make_runs(makefile, entry.via, entry.path)
            }
            Err(error) => {
              findings += [finding("entry-point", entry.command, f"{worktree}/Makefile: {error.message}")]
              continue
            }
          }
        }
      } else if entry.kind == Script {
        ok = script_uses_iac(text, scope)
      } else {
        ok = make_uses_iac(text, entry.target)
      }
      if !ok {
        findings += [finding("entry-point", entry.command, f"{source}: bypasses iac or omits its inventory check")]
      }
    }
  }
  unique(findings)
}

type Scoped = {scope: Str, claim: Claim}

## What audit_report found: its findings and the recorded review.
export type ReportAudit = {findings: List[Finding], review: Review}

## What audit_paths found: findings, rendered and skipped scopes, the rendered file count and the managed path count.
export type PathAudit = {findings: List[Finding], scopes: List[Str], skipped: List[Str], files: Int, paths: Int}

pure first_part(source: Str) -> Str {
  if source.starts_with("/") {
    return "/"
  }
  let parts = [part for part in source.split("/") if part != "" and part != "."]
  if parts.len() < 2 { "" } else { parts[0] }
}

## Render every scope and refuse a host path or committed source claimed with different bytes or by several scopes.
export proc audit_paths(inv: inventory.Inventory, root: Path, render: Renderer) [env, fs, process, time, error] -> PathAudit {
  var findings: List[Finding] = []
  var scopes: List[Str] = []
  var skipped: List[Str] = []
  var claims: List[Scoped] = []
  for scope in inv.scopes.keys() |> sort() {
    match render(scope, root, inv) {
      Ok(files) => {
        scopes += [scope]
        for item in files {
          claims += [Scoped(scope:, claim: item)]
        }
      }
      Err(adapters.AdapterError.NoRenderer {..}) => {
        skipped += [scope]
      }
      Err(failure) => {
        findings += [finding("render", scope, failure.message)]
      }
    }
  }
  var grouped: Map[List[Scoped]] = {}
  for item in claims {
    let key = item.claim.host + "\u{0}" + item.claim.path
    grouped[key] = (grouped.get(key) ?? []) + [item]
  }
  for key in grouped.keys() |> sort() {
    let items = grouped[key]
    if items.len() == 1 {
      continue
    }
    let claimed = [item.scope for item in items].to_set() |> sort()
    let subject = items[0].claim.host + ":" + items[0].claim.path
    if claimed.len() > 1 {
      findings += [finding("duplicate-path", subject, "claimed by scopes " + claimed.join(", "))]
    }
    let digests = [item.claim.sha256 for item in items].to_set()
    if digests.len() > 1 {
      findings += [finding("duplicate-path", subject, f"{digests.len()} different byte contents from " + claimed.join(", "))]
    }
  }
  var sources: Map[List[Scoped]] = {}
  for item in claims {
    if first_part(item.claim.source) in COMMITTED {
      sources[item.claim.source] = (sources.get(item.claim.source) ?? []) + [item]
    }
  }
  for source in sources.keys() |> sort() {
    let items = sources[source]
    let claimed = [item.scope for item in items].to_set() |> sort()
    let digests = [item.claim.sha256 for item in items].to_set()
    if claimed.len() > 1 and digests.len() > 1 {
      findings += [finding("duplicate-source", source, "referenced by scopes " + claimed.join(", ") + f" with {digests.len()} different byte contents")]
    }
  }
  PathAudit(findings: unique(findings), scopes:, skipped:, files: claims.len(), paths: grouped.len())
}

pure sections(text: Str) -> Map[Str] {
  var found: Map[Str] = {}
  var current: Str? = null
  for line in text.lines() {
    let heading = rx"^##\s+(.+?)\s*$".captures(line)
    if !heading.is_empty() {
      let name = heading[1].lower().words().join(" ")
      current = name
      if name not in found.keys() {
        found[name] = ""
      }
      continue
    }
    if current != null {
      let name = current ?? ""
      let before = found.get(name) ?? ""
      found[name] = if before == "" { line } else { before + "\n" + line }
    }
  }
  found
}

# The first heading in document order that contains the phrase wins; "review" matches only a heading named exactly that.
pure section(text: Str, phrase: Str) -> Str? {
  var order: List[Str] = []
  for line in text.lines() {
    let heading = rx"^##\s+(.+?)\s*$".captures(line)
    if !heading.is_empty() {
      let name = heading[1].lower().words().join(" ")
      if name not in order {
        order += [name]
      }
    }
  }
  let bodies = sections(text)
  for name in order {
    if phrase == "review" {
      if name == "review" {
        return bodies.get("review") ?? ""
      }
      continue
    }
    if phrase in name {
      return bodies.get(name) ?? ""
    }
  }
  null
}

pure first_match(pattern: Regex, text: Str, index: Int) -> Str {
  let found = pattern.captures(text)
  if found.len() > index { found[index] } else { "" }
}

## Audit the close report's sections and its review record against the current implementation digest.
export pure audit_report(text: Str?, implementation: Str?) -> ReportAudit {
  let missing = Review(state: "missing", revision: "", date: "", digest: "")
  guard let body_text = text else {
    return ReportAudit(findings: [finding("report", REPORT, "missing")], review: missing)
  }
  var findings: List[Finding] = []
  for phrase in REQUIRED_SECTIONS {
    if section(body_text, phrase) == null {
      findings += [finding("report", phrase, "missing section")]
    }
  }
  guard let body = section(body_text, "review") else {
    return ReportAudit(findings: unique(findings), review: missing)
  }
  let revision = first_match(COMMIT, body, 0)
  let date = first_match(DATE, body, 0)
  let digest = first_match(IMPLEMENTATION_DIGEST, body, 1)
  if implementation != null {
    if digest == "" {
      findings += [finding("review", "review", "does not name the implementation digest")]
    } else if digest != implementation {
      findings += [finding("review", "review", "the reviewed implementation digest does not match the current tree")]
    }
  }
  if !ULTRAREVIEW.matches(body) {
    findings += [finding("review", "review", "does not name the ultrareview pass")]
  }
  var state = "unstated"
  if PASS.matches(body) {
    state = "recorded"
  } else if PENDING.matches(body) {
    state = "pending"
    findings += [finding("review", "review", "records a pending pass; the ultrareview result is not recorded")]
  } else {
    findings += [finding("review", "review", "states neither no P1 or P2 nor a pending pass")]
  }
  if revision == "" {
    findings += [finding("review", "review", "does not name the covered revision")]
  }
  if date == "" {
    findings += [finding("review", "review", "does not name the covered date")]
  }
  ReportAudit(findings: unique(findings), review: Review(state:, revision:, date:, digest:))
}

type Walked = {kind: Str, path: Path}

type Ordered = {key: Str, file: Path}

proc listing(base: Path) [fs, error] -> Result[List[Walked]] {
  var found: List[Walked] = []
  for item in fs.walk(base, gitignore: false, hidden: true)? {
    found += [Walked(kind: item.kind, path: item.path)]
  }
  Ok(found)
}

proc implementation_files(base: Path) [fs, error] -> Result[List[Path], CloseError] {
  let kind = match fs.stat(base) {
    Ok(found) => found.kind
    Err(failure) => {
      if failure is NotFound {
        return Ok([])
      }
      return Err(CloseError.Refused(message: f"{base}: {failure.message}"))
    }
  }
  if kind == "symlink" {
    return Err(CloseError.Refused(message: f"{base}: implementation path is a symlink"))
  }
  if kind == "file" {
    return Ok([base])
  }
  if kind != "dir" {
    return Err(CloseError.Refused(message: f"{base}: implementation path is not a file or directory"))
  }
  guard let walked = listing(base) else { |error|
    return Err(CloseError.Refused(message: f"{base}: {error.message}"))
  }
  var files: List[Path] = []
  for item in walked {
    if item.kind == "symlink" {
      return Err(CloseError.Refused(message: f"{item.path}: implementation tree contains a symlink"))
    }
    if item.kind == "file" {
      files += [item.path]
    }
  }
  Ok(files)
}

## SHA-256 over every implementation file: its repository path, a NUL, its bytes and a NUL, in path order.
export proc implementation_digest(root: Path) [fs, error] -> Result[Str, CloseError] {
  var parts: List[Bytes] = []
  for top in IMPLEMENTATION {
    let files = implementation_files(fp"{root}/{top}")?
    let ordered = [Ordered(key: file.relative_to(root).display().replace("/", with: "\u{0}"), file:) for file in files] |> sort-by { |e| e.key } |> collect()
    for item in ordered {
      guard let content = item.file.read_bytes() else { |error|
        return Err(CloseError.Refused(message: f"{item.file}: {error.message}"))
      }
      parts += [bytes.from_text(item.file.relative_to(root).display() + "\u{0}"), content, bytes.from_text("\u{0}")]
    }
  }
  Ok(hash.sha256(bytes.concat(parts)).hex())
}

const SIBLINGS = "IAC_SIBLINGS"

pure override_name(scope: Str) -> Str {
  "IAC_SIBLING_" + scope.upper()
}

## Read the close report; null when it is absent.
export proc read_report(root: Path) [fs, error] -> Result[Str?, CloseError] {
  let source = fp"{root}/{REPORT}"
  if !(source.exists() ?? false) {
    return Ok(null)
  }
  match source.read_text() {
    Ok(text) => Ok(text)
    Err(error) => Err(CloseError.Refused(message: f"{REPORT}: {error.message}"))
  }
}

## What audit_delegations found.
export type DelegationAudit = {delegations: List[Delegation], findings: List[Finding]}

## Each sibling's delegation document marks iac's ownership historically or names its iac deploy command.
export proc audit_delegations(roots: List[Path], overrides: Map[Str]) [env, fs, error] -> DelegationAudit {
  var delegations: List[Delegation] = []
  var findings: List[Finding] = []
  for scope in DELEGATION_SCOPES {
    var worktree: Path? = null
    let override = overrides.get(scope) ?? ""
    if override != "" {
      let found = home_path(override)
      if !(found.is_dir() ?? false) {
        let name = override_name(scope)
        delegations += [Delegation(scope:, path: found.display(), state: "absent", detail: f"{name} is not a directory")]
        findings += [finding("delegation", scope, f"{name}={found}: not a directory")]
        continue
      }
      worktree = found
    } else {
      for root in roots {
        let candidate = fp"{root}/{sibling_repository(scope)}/.work/wt/iac-13-{scope}"
        if candidate.is_dir() ?? false {
          worktree = candidate
          break
        }
      }
    }
    guard let tree = worktree else {
      if roots.is_empty() {
        delegations += [Delegation(scope:, path: "", state: "skipped", detail: "IAC_SIBLINGS is empty")]
      } else {
        delegations += [Delegation(scope:, path: "", state: "absent", detail: "delegation worktree is absent")]
      }
      continue
    }
    let source = fp"{tree}/{DELEGATION_FILE}"
    if !(source.exists() ?? false) {
      delegations += [Delegation(scope:, path: tree.display(), state: "absent", detail: f"{DELEGATION_FILE} is absent")]
      continue
    }
    let text = match source.read_text() {
      Ok(found) => found
      Err(error) => {
        findings += [finding("delegation", scope, f"{source}: {error.message}")]
        continue
      }
    }
    if DELEGATION_LINE in text.lines() {
      delegations += [Delegation(scope:, path: tree.display(), state: "historical", detail: source.display())]
    } else if f"iac deploy {scope}" in text {
      delegations += [Delegation(scope:, path: tree.display(), state: "workload", detail: source.display())]
    } else {
      delegations += [Delegation(scope:, path: tree.display(), state: "stale", detail: source.display())]
      findings += [finding("delegation", scope, f"{source}: lacks the historical delegation marker or the iac deploy command")]
    }
  }
  DelegationAudit(delegations:, findings:)
}

## Run every audit over the repository at root.
export proc audit(inv: inventory.Inventory, root: Path, revision: Str, render: Renderer, siblings: List[Path], overrides: Map[Str]) [env, fs, process, time, error] -> Result[Report, CloseError] {
  var findings = audit_writers(inv)
  match ownership.load(root, inv) {
    Ok(owned) => {
      findings += audit_ownership(inv, owned)
    }
    Err(error) => {
      findings += [finding("ownership", OWNERSHIP_FILE, error.message)]
    }
  }
  findings += audit_cutover(root)
  findings += audit_entry_points(siblings, overrides)
  let paths = audit_paths(inv, root, render)
  findings += paths.findings
  var review = Review(state: "missing", revision: "", date: "", digest: "")
  match read_report(root) {
    Ok(text) => {
      let found = audit_report(text, implementation_digest(root)?)
      findings += found.findings
      review = found.review
    }
    Err(error) => {
      findings += [finding("report", REPORT, error.message)]
    }
  }
  let delegated = audit_delegations(siblings, overrides)
  findings += delegated.findings
  Ok(Report(
    revision:,
    scopes: paths.scopes,
    skipped: paths.skipped,
    files: paths.files,
    paths: paths.paths,
    review:,
    delegations: delegated.delegations,
    findings: unique(findings),
  ))
}


const VERSION = "0.1.0"

const USAGE = "usage: iac-close [-h] [--root ROOT] [--siblings SIBLINGS] [--json] [--version]"

const HELP = [
  USAGE,
  "",
  "Static close audit of writers, managed paths, sibling docs and the report",
  "",
  "options:",
  "  -h, --help           show this help message and exit",
  "  --root ROOT          repository root (default: this checkout)",
  "  --siblings SIBLINGS  colon-separated sibling roots for delegation worktrees;",
  "                       an empty value skips them; IAC_SIBLING_<SCOPE>",
  "                       overrides one scope",
  "  --json               emit stable JSON",
  "  --version            show program's version number and exit",
  "",
  "examples:",
  "  make accept-close",
  "  make accept-close IAC_SIBLINGS=",
  "  bootstrap/pinned xsh tools/close.xsh --json",
  "  bootstrap/pinned xsh tools/close.xsh --siblings ~/repos",
  "",
  "Reads committed files only. It contacts no host and reads no credential.",
]

## The parsed close command line.
export type Options = {root: Str?, siblings: Str?, json: Bool}

## What the close command line asks for.
export enum Request {
  Help,
  Version,
  Usage(Str),
  Audit(Options),
}

## Parse the close audit's arguments: -h or --help, --version, --json, and --root and --siblings as a separate or =VALUE argument.
export pure parse(argv: List[Str]) -> Request {
  var root: Str? = null
  var siblings: Str? = null
  var json_output = false
  var unknown: List[Str] = []
  var index = 0
  while index < argv.len() {
    let word = argv[index]
    index += 1
    if word == "-h" or word == "--help" {
      return Help
    }
    if word == "--version" {
      return Version
    }
    if word == "--json" {
      json_output = true
      continue
    }
    var matched = false
    for name in ["--root", "--siblings"] {
      var value: Str? = null
      if word == name {
        if index >= argv.len() or (argv[index].starts_with("-") and argv[index] != "-" and argv[index] != "") {
          return Usage(f"argument {name}: expected one argument")
        }
        value = argv[index]
        index += 1
      } else if word.starts_with(name + "=") {
        value = word.byte_slice(name.byte_len() + 1, length: word.byte_len() - name.byte_len() - 1)
      }
      if value != null {
        matched = true
        if name == "--root" {
          root = value
        } else {
          siblings = value
        }
      }
    }
    if !matched {
      unknown += [word]
    }
  }
  if !unknown.is_empty() {
    return Usage("unrecognized arguments: " + unknown.join(" "))
  }
  Audit(Options(root:, siblings:, json: json_output))
}

proc roots_of(value: Str) [env] -> List[Path] {
  [home_path(item) for item in value.split(":") if item != ""]
}

## The scope overrides set in the environment.
export proc sibling_overrides() [env] -> Map[Str] {
  var found: Map[Str] = {}
  for scope in DELEGATION_SCOPES {
    let value = (env.get(override_name(scope)) ?? "").trim()
    if value != "" {
      found[scope] = value
    }
  }
  found
}

proc revision_of(root: Path) [process] -> Str {
  let out = try run.capture --text git -C $root rev-parse --short=12 HEAD
  match out {
    Ok(found) => if found.status.ok { found.stdout.trim() } else { "unknown" }
    else => "unknown"
  }
}

## Run the close audit command; home is this checkout. Returns the exit status.
export proc command(argv: List[Str], home: Path, render: Renderer) [env, fs, io, process, time, error] -> Int {
  let given = match parse(argv) {
    Help => {
      print (HELP.join("\n"))
      return 0
    }
    Version => {
      print f"iac-close {VERSION} (git {revision_of(home)})"
      return 0
    }
    Usage(message) => {
      eprint $USAGE
      eprint f"iac-close: error: {message}"
      return 2
    }
    Audit(found) => found
  }
  let root = match given.root {
    null => home
    else => {
      let named = home_path(given.root ?? "")
      named.resolve() ?? named
    }
  }
  let siblings = if given.siblings != null {
    roots_of(given.siblings ?? "")
  } else if env.get(SIBLINGS) is Ok(_) {
    roots_of(env.get(SIBLINGS) ?? "")
  } else {
    [fp"{env.get("HOME") ?? ""}/repos"]
  }
  let inv = match inventory.load(root) {
    Ok(found) => found
    Err(error) => {
      eprint f"iac: {error.message}"
      return 1
    }
  }
  let report = match audit(inv, root, revision_of(root), render, siblings, sibling_overrides()) {
    Ok(found) => found
    Err(error) => {
      eprint f"iac: {error.message}"
      return 1
    }
  }
  if given.json {
    match json.encode(report_json(report), pretty: true) {
      Ok(text) => print $text
      Err(error) => {
        eprint f"iac: {error.message}"
        return 1
      }
    }
  } else {
    print (render_text(report))
  }
  if report.findings.is_empty() {
    return 0
  }
  for item in report.findings {
    eprint f"iac: {finding_text(item)}"
  }
  1
}
