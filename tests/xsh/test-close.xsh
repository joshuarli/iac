use adapters
use close
use inventory
use ownership

const FORTY = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const DELEGATION_LINE = "Historical: host selection now delegates to iac; the application keeps build, activation and rollback."
const SECTIONS = [
  "Ownership boundary", "Repositories and resources migrated", "Operator commands", "Verification evidence",
  "Recovery evidence", "Remaining blockers", "Changed procedures",
]
const RECORDED = "Reliability pass covered `dffa3a3` on 2026-11-30 and found no P1 or P2."
const PENDING = "Reliability pass is pending against `dffa3a3` (2026-11-30); its P1/P2 result is not recorded."
const SCOPES_FOUR = ["stats", "stuff", "discover", "usr"]

pure make_host(name: Str) -> inventory.Host {
  inventory.Host(
    id: name, kind: "host", managed: true, transport: "local", init: "openrc", elevate: "none", tailnet: null, placement: null,
    lifecycle: "static",
    retiring: false,
    reconcile: [],
    memory_reserved: null,
    cpu_lanes: null,
    disk_free_min: null,
    provisioner_profile: "server", provisioner_revision: FORTY, ssh: null, ssh_config: null, ssh_host: null, port: null,
    key_reference: null, known_hosts_reference: null, host_key_alias: null, runner: null, jump: null, container: null, cloud: null,
  )
}

pure make_scope(name: Str) -> inventory.Scope {
  inventory.Scope(id: name, kind: "deployment", description: "fixture", hosts: [name], production_apply: true)
}

pure make_resource(id: Str, state = "active", writer = "iac", legacy: Str? = null, removal: Str? = null) -> inventory.Resource {
  let parts = id.split("/")
  inventory.Resource(
    id:, scope: parts[0], kind: "service", host: parts[0], name: parts[1], owner: "owner", writer:, legacy_writer: legacy,
    removal_item: removal, state:, apply: state == "active", evidence: "obs",
  )
}

pure make_inventory(resources: List[inventory.Resource], names: List[Str] = ["alpha"]) -> inventory.Inventory {
  var hosts: Map[inventory.Host] = {}
  var scopes: Map[inventory.Scope] = {}
  var found: Map[inventory.Resource] = {}
  for name in names {
    hosts[name] = make_host(name)
    scopes[name] = make_scope(name)
  }
  for item in resources {
    found[item.id] = item
  }
  inventory.Inventory(root: p".", hosts:, scopes:, resources: found)
}

pure make_record(name: Str = "alpha", exercised = false, evidence: List[Str] = []) -> ownership.Scope {
  let given = if evidence.is_empty() {
    ["inventory:services/core.toml", "receipt:no-change:alpha@20261201T000000000000Z", "sibling:stats/docs/delegation.md"]
  } else {
    evidence
  }
  ownership.Scope(
    id: name, production: true, inventoried: true, parity_verified: true, delegation_integrated: true,
    operation_exercised: exercised, evidence: given,
  )
}

pure make_ownership(records: List[ownership.Scope]) -> ownership.Ownership {
  ownership.Ownership(scopes: if records.is_empty() { [make_record()] } else { records }, operations: [])
}

pure subjects(findings: List[close.Finding]) -> List[Str] {
  [item.subject for item in findings].to_set() |> sort()
}

pure kinds(findings: List[close.Finding]) -> List[Str] {
  [item.kind for item in findings].to_set() |> sort()
}

pure details(findings: List[close.Finding]) -> Str {
  [item.detail for item in findings].join(" ")
}

pure has_detail(findings: List[close.Finding], needle: Str) -> Bool {
  [item for item in findings if needle in item.detail].len() > 0
}

# Renderer fixtures: a scope renders what fake/SCOPE.json lists, refuses with fake/SCOPE.error, or has no renderer.
proc fake_render(scope: Str, root: Path, inv: inventory.Inventory) [env, fs, process, time, error] -> Result[List[close.Claim], adapters.AdapterError] {
  let failure = fp"{root}/fake/{scope}.error"
  if failure.exists() ?? false {
    return Err(adapters.failed(failure.read_text() ?? ""))
  }
  let source = fp"{root}/fake/{scope}.json"
  guard let text = source.read_text() else {
    return Err(adapters.unrendered(scope))
  }
  match json.decode(text) {
    Ok(value) => match value.require(List[close.Claim]) {
      Ok(found) => Ok(found)
      Err(error) => Err(adapters.failed(error.message))
    }
    Err(error) => Err(adapters.failed(error.message))
  }
}

pure claim(host: Str, target: Str, source: Str, content: Str) -> Map[Any] {
  {host: host, path: target, source: source, sha256: hash.sha256(bytes.from_text(content)).hex()}
}

proc render_claims(root: Path, scope: Str, claims: List[Map[Any]]) [fs, error] -> Result[Unit] {
  fp"{root}/fake".mkdir(parents: true)?
  fp"{root}/fake/{scope}.json".write(json.encode(claims)?)?
  Ok()
}

proc render_refusal(root: Path, scope: Str, message: Str) [fs, error] -> Result[Unit] {
  fp"{root}/fake".mkdir(parents: true)?
  fp"{root}/fake/{scope}.error".write(message)?
  Ok()
}

pure report_text(review: Str, drop = "", implementation = "") -> Str {
  let given = if implementation != "" { f"{review} Implementation digest `{implementation}`." } else { review }
  var lines = ["# Close report", ""]
  for heading in SECTIONS {
    if heading == drop {
      continue
    }
    lines += [f"## {heading}", "", f"{heading} content.", ""]
  }
  if drop != "Review" {
    lines += ["## Review", "", given, ""]
  }
  lines.join("\n")
}

const CUTOVER_ROWS = [
  "| Application | Entry point | `iac` query | Taken from `iac` | Stays in the application |",
  "| --- | --- | --- | --- | --- |",
  "| stats | `make deploy-hosts` | `iac package stats:agent-HOST`, `iac deploy stats:agent-HOST` | lifecycle | agent build |",
  "| stats | `make observer-deploy` | `iac package stats:observer`, `iac deploy stats:observer` | lifecycle | observer bundle |",
  "| stats | `make recovery-deploy` | `iac package stats:recovery`, `iac deploy stats:recovery` | lifecycle | watchdog script |",
  "| stuff | `make worker-deploy` (also `make deploy`) | scope `stuff` | scope presence | worker build and activation |",
  "| discover | `make cloud-deploy`, `make cloud-preview` (also `make deploy`) | scope `discover`, host `lisa` | host and scope presence | workerd build and activation |",
  "| usr | `make -C tailscale apply` | scope `usr` | scope presence | policy bytes |",
  "| stats | `make stats-deploy` | `iac package stats`, `iac deploy stats` | lifecycle | receiver build |",
  "| discover | `sh deploy/workerd/deploy.sh wine` | `iac package discover:wine`, `iac deploy discover:wine` | lifecycle | wine build |",
]

pure cutover_text(drop = "", omit_limit = "") -> Str {
  var lines = ["# Cutover", "", "## Per-application boundary", ""]
  for row in CUTOVER_ROWS {
    if drop != "" and drop in row {
      continue
    }
    var line = row
    if omit_limit != "" and omit_limit in row {
      let cells = row.split("|")
      var kept: List[Str] = []
      for index in range(cells.len()) {
        kept += [if index == cells.len() - 2 { " " } else { cells[index] }]
      }
      line = kept.join("|")
    }
    lines += [line]
  }
  lines += ["", "### Current limit", "", "The application still selects its own artifact.", ""]
  lines.join("\n")
}

const STATS_MAKEFILE = "stats-deploy:\n\tdeploy/native/deploy.sh\n\ndeploy-hosts: agent-build\n\t@$(MAKE) --no-print-directory push-hosts\n\npush-hosts:\n\tfor host in $hosts; do deploy/deploy-host.sh \"$host\"; done\n\nobserver-deploy:\n\tdeploy/observer/deploy.sh\n\nrecovery-deploy:\n\tdeploy/native/recovery-deploy.sh\n"

const STATS_SCRIPTS: Map[Str] = {
  "deploy/native/deploy.sh": "\"$iac\" package stats:production --tree t\n\"$iac\" deploy stats:production --yes\n",
  "deploy/deploy-host.sh": "\"$iac\" package \"stats:agent-$name\" --tree t\n\"$iac\" deploy \"stats:agent-$name\" --yes\n",
  "deploy/observer/deploy.sh": "\"$iac\" package stats:observer --tree t\n\"$iac\" deploy stats:observer --yes\n",
  "deploy/native/recovery-deploy.sh": "\"$iac\" package stats:recovery --tree t\n\"$iac\" deploy stats:recovery --yes\n",
}

proc write_text(target: Path, text: Str) [fs, error] -> Result[Unit] {
  target.parent().mkdir(parents: true)?
  target.write(text)?
  Ok()
}

proc write_stats(tree: Path) [fs, error] -> Result[Unit] {
  write_text(fp"{tree}/Makefile", STATS_MAKEFILE)?
  for {key: name, value: text} in STATS_SCRIPTS {
    write_text(fp"{tree}/{name}", "#!/bin/sh\n" + text)?
  }
  Ok()
}

proc checkout(dir: Path, name: Str) [fs, error] -> Result[Path] {
  let tree = fp"{dir}/{name}"
  write_text(fp"{tree}/docs/delegation.md", DELEGATION_LINE)?
  if name == "stats" {
    write_stats(tree)?
  }
  Ok(tree)
}

proc cutover_root(dir: Path, text: Str) [fs, error] -> Result[Path] {
  write_text(fp"{dir}/docs/cutover.md", text)?
  Ok(dir)
}

pure no_overrides() -> Map[Str] {
  {}
}

pure only(scope: Str, tree: Path) -> Map[Str] {
  var found: Map[Str] = {}
  found[scope] = tree.display()
  found
}

proc entry_findings(scope: Str, tree: Path) [env, fs, error] -> List[close.Finding] {
  close.audit_entry_points([], only(scope, tree))
}

# Writers

test writers_clean_writer {
  let items = make_inventory([make_resource("alpha/one", legacy: "app:deploy", removal: "IAC-14")])
  assert close.audit_writers(items).is_empty()
}

test writers_active_without_writer {
  let findings = close.audit_writers(make_inventory([make_resource("alpha/one", writer: "")]))
  assert findings.len() == 1
  assert findings[0].subject == "alpha/one"
  assert "no writer" in findings[0].detail
}

test writers_legacy_without_removal {
  let findings = close.audit_writers(make_inventory([make_resource("alpha/one", legacy: "app:deploy")]))
  assert findings.len() == 1
  assert "without a removal item" in findings[0].detail
}

test writers_removal_without_legacy {
  let findings = close.audit_writers(make_inventory([make_resource("alpha/one", removal: "IAC-14")]))
  assert findings.len() == 1
  assert "without a legacy writer" in findings[0].detail
}

test writers_same_writer_twice {
  let items = make_inventory([make_resource("alpha/one", writer: "app:deploy", legacy: "app:deploy", removal: "owner:merge")])
  let findings = close.audit_writers(items)
  assert findings.len() == 1
  assert "identical" in findings[0].detail
}

test writers_empty_ledger {
  let findings = close.audit_writers(make_inventory([]))
  assert findings.len() == 1
  assert findings[0].kind == "ledger"
  assert findings[0].subject == "resources"
}

test writers_every_offender_is_reported {
  let items = make_inventory(
    [
      make_resource("alpha/one", writer: ""),
      make_resource("alpha/two", legacy: "app:deploy"),
      make_resource("alpha/three", removal: "IAC-14"),
      make_resource("beta/one", writer: ""),
    ],
    ["alpha", "beta"],
  )
  assert subjects(close.audit_writers(items)) == ["alpha/one", "alpha/three", "alpha/two", "beta/one"]
}

test writers_retired_without_writer_is_ignored {
  let items = make_inventory([make_resource("alpha/one", state: "retired", writer: "")])
  assert close.audit_writers(items).is_empty()
}

# Ownership

test ownership_clean_legacy_writers {
  let items = make_inventory([make_resource("alpha/one", legacy: "app:deploy", removal: "owner:deploy")])
  assert close.audit_ownership(items, make_ownership([])).is_empty()
}

test ownership_legacy_writer_removed_before_exercise {
  let findings = close.audit_ownership(make_inventory([make_resource("alpha/one")]), make_ownership([]))
  assert findings.len() == 1
  assert findings[0].kind == "ownership"
  assert "legacy writer removed" in findings[0].detail
}

test ownership_exercised_scope_may_remove_legacy_writer {
  let record = make_record(
    exercised: true,
    evidence: [
      "inventory:services/core.toml",
      "deployment:alpha/example@20261201T000000000000Z",
      "recovery:alpha/example@20261201T000000000000Z",
    ],
  )
  assert close.audit_ownership(make_inventory([make_resource("alpha/one")]), make_ownership([record])).is_empty()
}

test ownership_production_exercise_needs_deployment_evidence {
  let items = make_inventory([make_resource("alpha/one", legacy: "app:deploy", removal: "owner:deploy")])
  let record = make_record(
    exercised: true,
    evidence: ["inventory:services/core.toml", "receipt:no-change:alpha@20261201T000000000000Z"],
  )
  let findings = close.audit_ownership(items, make_ownership([record]))
  assert findings.len() == 1
  assert "without deployment evidence" in findings[0].detail
}

# Cutover

test cutover_complete_table { |ctx|
  let root = cutover_root(test.temp_dir(ctx)?, cutover_text())?
  assert close.audit_cutover(root).is_empty()
}

test cutover_missing_entry_point { |ctx|
  let root = cutover_root(test.temp_dir(ctx)?, cutover_text(drop: "make cloud-preview"))?
  let findings = close.audit_cutover(root)
  assert findings.len() >= 1
  assert kinds(findings) == ["entry-point"]
  assert "make cloud-preview" in subjects(findings)
  assert "make cloud-deploy" in subjects(findings)
}

test cutover_omitted_limit { |ctx|
  let root = cutover_root(test.temp_dir(ctx)?, cutover_text(omit_limit: "make deploy-hosts"))?
  let findings = close.audit_cutover(root)
  assert findings.len() == 1
  assert findings[0].subject == "make deploy-hosts"
  assert "documented limit" in findings[0].detail
}

test cutover_missing_current_limit { |ctx|
  let text = cutover_text().replace("### Current limit", with: "### Boundary").replace("The application still selects its own artifact.", with: "")
  let findings = close.audit_cutover(cutover_root(test.temp_dir(ctx)?, text)?)
  assert findings.len() == 1
  assert "current limit" in findings[0].detail
}

test cutover_missing_table { |ctx|
  let root = cutover_root(test.temp_dir(ctx)?, "# Cutover\n")?
  assert close.audit_cutover(root).len() > 1
}

# Entry points

const DEPLOYS = "\"$iac\" package \"discover:$mode\" --tree t\n\"$iac\" deploy \"discover:$mode\" --yes\n"
const DISCOVER_MAKEFILE = "deploy:\n\t$(MAKE) cloud-deploy\n\ncloud-deploy:\n\tsh deploy/workerd/deploy.sh production\n\ncloud-preview: work-ready\n\tsh deploy/workerd/deploy.sh preview\n"

proc discover(dir: Path, script: Str, makefile: Str) [fs, error] -> Result[Path] {
  let tree = checkout(dir, "discover")?
  write_text(fp"{tree}/deploy/workerd/deploy.sh", script)?
  write_text(fp"{tree}/Makefile", makefile)?
  Ok(tree)
}

pure after_first_blank(text: Str) -> Str {
  let at = text.find("\n\n") ?? 0
  text.byte_slice(at + 2, length: text.byte_len() - at - 2)
}

test entry_points_make_bypass { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stuff")?
  write_text(fp"{tree}/Makefile", "deploy:\n\t@printf 'deployed\\n'\n")?
  let findings = entry_findings("stuff", tree)
  assert "bypasses iac" in details(findings)
  assert "make deploy" in subjects(findings)
  assert "make worker-deploy" in subjects(findings)
}

test entry_points_make_reaches_iac { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stuff")?
  let makefile = "require-iac:\n\t@inventory=$(iac) inventory --json; printf '%s\\n' \"$$inventory\" | jaq -e '.schema == 1'\n\nworker-deploy: require-iac\n\t@printf 'worker\\n'\n\ndeploy: worker-deploy\n\t@printf 'deploy\\n'\n"
  write_text(fp"{tree}/Makefile", makefile)?
  assert entry_findings("stuff", tree).is_empty()
}

test entry_points_current_stats_checkout_passes { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stats")?
  assert entry_findings("stats", tree).is_empty()
}

test entry_points_script_bypass { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stats")?
  write_text(fp"{tree}/deploy/deploy-host.sh", "#!/bin/sh\nprintf 'deployed\\n'\n")?
  let findings = entry_findings("stats", tree)
  assert findings.len() == 1
  assert findings[0].subject == "make deploy-hosts"
  assert "bypasses iac" in findings[0].detail
}

test entry_points_missing_entry_file { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stats")?
  fp"{tree}/deploy/observer/deploy.sh".remove()?
  let findings = entry_findings("stats", tree)
  assert findings.len() == 1
  assert findings[0].subject == "make observer-deploy"
  assert "entry point file is missing" in findings[0].detail
}

test entry_points_missing_workload_entry_file { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stats")?
  fp"{tree}/deploy/native/deploy.sh".remove()?
  let findings = entry_findings("stats", tree)
  assert findings.len() == 1
  assert findings[0].subject == "make stats-deploy"
  assert "entry point file is missing" in findings[0].detail
}

test entry_points_make_target_must_reach_the_agent_script { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stats")?
  write_text(fp"{tree}/Makefile", STATS_MAKEFILE.replace("\t@$(MAKE) --no-print-directory push-hosts", with: "\t@sh deploy/direct.sh"))?
  let found = [item.subject for item in entry_findings("stats", tree)]
  assert found == ["make deploy-hosts"]
}

test entry_points_workload_entry_points_deploy_through_iac { |ctx|
  let tree = discover(test.temp_dir(ctx)?, DEPLOYS, DISCOVER_MAKEFILE)?
  assert entry_findings("discover", tree).is_empty()
}

test entry_points_workload_script_that_skips_iac_deploy_is_a_bypass { |ctx|
  let tree = discover(test.temp_dir(ctx)?, "\"$iac\" package \"discover:$mode\"\nsh activate.sh\n", DISCOVER_MAKEFILE)?
  let findings = entry_findings("discover", tree)
  assert findings.len() == 4
  assert [item for item in findings if "bypasses iac" not in item.detail].is_empty()
}

test entry_points_workload_script_matches_only_live_commands_for_its_workload { |ctx|
  let scripts = [
    "\"$iac\" package \"discover-other:$mode\"\n\"$iac\" deploy \"discover-other:$mode\"\n",
    "# \"$iac\" package \"discover:$mode\"\n# \"$iac\" deploy \"discover:$mode\"\n",
  ]
  let dir = test.temp_dir(ctx)?
  var round = 0
  for script in scripts {
    round += 1
    let tree = discover(fp"{dir}/{round}", script, DISCOVER_MAKEFILE)?
    assert entry_findings("discover", tree).len() == 4, script
  }
}

test entry_points_stats_make_target_reaches_its_script_through_a_variable { |ctx|
  let tree = checkout(test.temp_dir(ctx)?, "stats")?
  let rule = "NATIVE_DEPLOY ?= deploy/native/deploy.sh\nstats-deploy native-deploy: work-ready\n\t$(NATIVE_DEPLOY)\n\n" + after_first_blank(STATS_MAKEFILE)
  write_text(fp"{tree}/Makefile", rule)?
  assert entry_findings("stats", tree).is_empty()
  write_text(fp"{tree}/Makefile", rule.replace("\t$(NATIVE_DEPLOY)", with: "\tsh deploy/direct.sh"))?
  let found = [item.subject for item in entry_findings("stats", tree)]
  assert found == ["make stats-deploy"]
}

test entry_points_make_target_that_skips_the_workload_script_is_a_bypass { |ctx|
  let makefile = DISCOVER_MAKEFILE.replace("sh deploy/workerd/deploy.sh preview", with: "sh deploy/direct.sh preview")
  let tree = discover(test.temp_dir(ctx)?, DEPLOYS, makefile)?
  let found = [item.subject for item in entry_findings("discover", tree)]
  assert found == ["make cloud-preview"]
}

test entry_points_absent_worktree_fails_unless_skipped_explicitly { |ctx|
  let root = test.temp_dir(ctx)?
  let findings = close.audit_entry_points([root], no_overrides())
  assert findings.len() == 4
  assert [item for item in findings if "not audited" not in item.detail].is_empty()
  assert close.audit_entry_points([], no_overrides()).is_empty()
}

# Paths

proc paths_audit(root: Path, names: List[Str]) [env, fs, process, time, error] -> close.PathAudit {
  close.audit_paths(make_inventory([], names), root, fake_render)
}

test paths_distinct_paths_are_clean { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("alpha", "/etc/one", "render/alpha/one", "a")])?
  render_claims(root, "beta", [claim("beta", "/etc/two", "render/beta/two", "b")])?
  let found = paths_audit(root, ["alpha", "beta"])
  assert found.findings.is_empty()
  assert found.scopes == ["alpha", "beta"]
  assert found.skipped.is_empty()
  assert found.files == 2 and found.paths == 2
}

test paths_same_path_same_bytes_across_scopes { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "render/alpha/one", "a")])?
  render_claims(root, "beta", [claim("lisa", "/etc/one", "render/beta/one", "a")])?
  let findings = paths_audit(root, ["alpha", "beta"]).findings
  assert findings.len() == 1
  assert findings[0].kind == "duplicate-path"
  assert findings[0].subject == "lisa:/etc/one"
  assert "alpha, beta" in findings[0].detail
}

test paths_same_path_different_bytes_across_scopes { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "render/alpha/one", "a")])?
  render_claims(root, "beta", [claim("lisa", "/etc/one", "render/beta/one", "b")])?
  let findings = paths_audit(root, ["alpha", "beta"]).findings
  assert "duplicate-path" in kinds(findings)
  assert has_detail(findings, "different byte contents")
}

test paths_same_path_different_bytes_in_one_scope { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "render/alpha/one", "a"), claim("lisa", "/etc/one", "render/alpha/two", "b")])?
  render_claims(root, "beta", [])?
  let findings = paths_audit(root, ["alpha", "beta"]).findings
  assert findings.len() == 1
  assert "different byte contents" in findings[0].detail
}

test paths_committed_source_reused_with_different_bytes { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "units/alpha/one.openrc", "a")])?
  render_claims(root, "beta", [claim("threadripper", "/etc/two", "units/alpha/one.openrc", "b")])?
  let findings = paths_audit(root, ["alpha", "beta"]).findings
  assert findings.len() == 1
  assert findings[0].kind == "duplicate-source"
  assert findings[0].subject == "units/alpha/one.openrc"
}

test paths_committed_source_reused_with_same_bytes { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "render/alpha/one", "a")])?
  render_claims(root, "beta", [claim("threadripper", "/etc/two", "render/alpha/one", "a")])?
  assert paths_audit(root, ["alpha", "beta"]).findings.is_empty()
}

test paths_shared_source_outside_scope_is_not_duplicate { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "inventory/shared/x", "a")])?
  render_claims(root, "beta", [claim("threadripper", "/etc/two", "inventory/shared/x", "b")])?
  assert paths_audit(root, ["alpha", "beta"]).findings.is_empty()
}

test paths_missing_renderer_is_skipped { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("alpha", "/etc/one", "render/alpha/one", "a")])?
  let found = paths_audit(root, ["alpha", "beta"])
  assert found.findings.is_empty()
  assert found.scopes == ["alpha"]
  assert found.skipped == ["beta"]
}

test paths_adapter_error_is_a_finding { |ctx|
  let root = test.temp_dir(ctx)?
  render_claims(root, "alpha", [claim("alpha", "/etc/one", "render/alpha/one", "a")])?
  render_refusal(root, "beta", "beta: render/one: missing")?
  let findings = paths_audit(root, ["alpha", "beta"]).findings
  assert findings.len() == 1
  assert findings[0].kind == "render"
  assert findings[0].subject == "beta"
}

# Implementation digest

test digest_symlink_in_the_implementation_tree_fails { |ctx|
  let root = test.temp_dir(ctx)?
  write_text(fp"{root}/tools/real.py", "x = 1\n")?
  fp"{root}/tools/link.py".symlink(to: fp"{root}/tools/real.py")?
  match close.implementation_digest(root) {
    Ok(_) => test.fail("a symlink in the implementation tree was accepted")
    Err(_) => {}
  }
}

# Report

test report_complete_recorded_report {
  let found = close.audit_report(report_text(RECORDED), null)
  assert found.findings.is_empty()
  assert found.review.state == "recorded"
  assert found.review.revision == "dffa3a3"
  assert found.review.date == "2026-11-30"
}

test report_review_digest_binds_the_implementation {
  let digest = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let found = close.audit_report(report_text(RECORDED, implementation: digest), digest)
  assert found.findings.is_empty()
  assert found.review.digest == digest
}

test report_stale_review_digest_fails {
  let text = report_text(RECORDED, implementation: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
  let found = close.audit_report(text, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
  assert has_detail(found.findings, "does not match the current tree")
}

test report_review_without_a_digest_fails {
  let found = close.audit_report(report_text(RECORDED), "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
  assert has_detail(found.findings, "implementation digest")
}

test report_pending_review_fails {
  let found = close.audit_report(report_text(PENDING), null)
  assert found.review.state == "pending"
  assert has_detail(found.findings, "review result is not recorded")
}

test unreadable_report_is_not_absent { |ctx|
  let root = test.temp_dir(ctx)?
  assert close.read_report(root)? == null
  let docs = fp"{root}/docs"
  docs.symlink(to: docs)?
  assert close.read_report(root) is Err(_)
}

test report_missing_report {
  let found = close.audit_report(null, null)
  assert found.findings.len() == 1
  assert found.findings[0].subject == close.REPORT
  assert found.review.state == "missing"
}

test report_each_required_section_is_named {
  for heading in SECTIONS + ["Review"] {
    let found = close.audit_report(report_text(RECORDED, drop: heading), null)
    assert !found.findings.is_empty(), heading
    assert found.findings[0].kind == "report", heading
    assert found.findings[0].subject == heading.lower(), heading
  }
}

test report_review_must_name_a_pass_or_pending {
  let found = close.audit_report(report_text("Reliability pass covered `dffa3a3` on 2026-11-30; P1 is open."), null)
  assert found.review.state == "unstated"
  assert has_detail(found.findings, "neither")
}

test report_accepts_a_dated_verdict_without_a_named_method {
  let found = close.audit_report(report_text("Covered `dffa3a3` on 2026-11-30 with no P1 or P2."), null)
  assert found.findings == []
}

test report_review_must_name_revision_and_date {
  let found = close.audit_report(report_text("Reliability pass found no P1 or P2."), null)
  let text = details(found.findings)
  assert "covered revision" in text
  assert "covered date" in text
}

# Delegation

proc worktree_of(root: Path, name: Str) [fs, error] -> Result[Path] {
  let repository = if name == "stuff" { "laputa-systems/stuff" } else { name }
  let tree = fp"{root}/{repository}/.work/wt/iac-13-{name}"
  tree.mkdir(parents: true)?
  Ok(tree)
}

proc write_delegation(root: Path, name: Str, text: Str) [fs, error] -> Result[Unit] {
  let tree = worktree_of(root, name)?
  write_text(fp"{tree}/docs/delegation.md", text)
}

pure states(items: List[close.Delegation]) -> List[Str] {
  [item.state for item in items].to_set() |> sort()
}

pure state_of(items: List[close.Delegation], scope: Str) -> Str {
  [item.state for item in items if item.scope == scope][0]
}

test delegation_all_present { |ctx|
  let root = test.temp_dir(ctx)?
  for name in SCOPES_FOUR {
    write_delegation(root, name, DELEGATION_LINE)?
  }
  let found = close.audit_delegations([root], no_overrides())
  assert found.findings.is_empty()
  assert states(found.delegations) == ["historical"]
}

test delegation_absent_worktree_is_recorded_not_failed { |ctx|
  let root = test.temp_dir(ctx)?
  write_delegation(root, "stats", DELEGATION_LINE)?
  let found = close.audit_delegations([root], no_overrides())
  assert found.findings.is_empty()
  assert state_of(found.delegations, "stats") == "historical"
  assert state_of(found.delegations, "stuff") == "absent"
}

test delegation_absent_file_is_recorded_not_failed { |ctx|
  let root = test.temp_dir(ctx)?
  let _ = worktree_of(root, "stats")?
  let found = close.audit_delegations([root], no_overrides())
  assert found.findings.is_empty()
  assert state_of(found.delegations, "stats") == "absent"
}

test delegation_stale_documentation_fails { |ctx|
  let root = test.temp_dir(ctx)?
  for name in SCOPES_FOUR {
    write_delegation(root, name, "The old deploy command is current.\n")?
  }
  let found = close.audit_delegations([root], no_overrides())
  assert found.findings.len() == 4
  assert subjects(found.findings) == ["discover", "stats", "stuff", "usr"]
  assert states(found.delegations) == ["stale"]
}

test delegation_empty_roots_skip { |ctx|
  let root = test.temp_dir(ctx)?
  write_delegation(root, "stats", DELEGATION_LINE)?
  let found = close.audit_delegations([], no_overrides())
  assert found.findings.is_empty()
  assert states(found.delegations) == ["skipped"]
}

test delegation_override_is_used_without_roots { |ctx|
  let root = test.temp_dir(ctx)?
  let tree = fp"{root}/checkouts/stats"
  write_text(fp"{tree}/docs/delegation.md", DELEGATION_LINE)?
  let found = close.audit_delegations([], only("stats", tree))
  assert found.findings.is_empty()
  let stats = [item for item in found.delegations if item.scope == "stats"][0]
  assert stats.state == "historical" and stats.path == tree.display()
  let stuff = [item for item in found.delegations if item.scope == "stuff"][0]
  assert stuff.state == "skipped" and stuff.path == ""
}

test delegation_override_wins_over_roots { |ctx|
  let root = test.temp_dir(ctx)?
  write_delegation(root, "stats", DELEGATION_LINE)?
  let tree = fp"{root}/checkouts/stats"
  write_text(fp"{tree}/docs/delegation.md", "current\n")?
  let found = close.audit_delegations([root], only("stats", tree))
  let stats = [item for item in found.delegations if item.scope == "stats"][0]
  assert stats.state == "stale" and stats.path == tree.display()
  assert [item.subject for item in found.findings] == ["stats"]
}

test delegation_absent_override_is_a_finding { |ctx|
  let root = test.temp_dir(ctx)?
  let found = close.audit_delegations([], only("usr", fp"{root}/absent"))
  assert found.findings.len() == 1
  assert "IAC_SIBLING_USR" in found.findings[0].detail
  assert state_of(found.delegations, "usr") == "absent"
}

test delegation_environment_overrides_are_named_per_scope {
  let overlay = {IAC_SIBLING_STATS: "/checkouts/stats", IAC_SIBLING_STUFF: "", IAC_SIBLING_DISCOVER: "", IAC_SIBLING_USR: "  "}
  let found = env (overlay) { close.sibling_overrides() }?
  let wanted: Map[Str] = {stats: "/checkouts/stats"}
  assert found == wanted
}

# Audit

proc audit_root(dir: Path) [fs, error] -> Result[Path] {
  write_text(fp"{dir}/docs/cutover.md", cutover_text())?
  let record = [
    "schema = 1",
    "",
    "[scopes.alpha]",
    "production = true",
    "inventoried = true",
    "parity_verified = true",
    "delegation_integrated = true",
    "operation_exercised = false",
    "evidence = [",
    "  \"inventory:services/core.toml\",",
    "  \"receipt:no-change:alpha@20261201T000000000000Z\",",
    "  \"sibling:stats/docs/delegation.md\",",
    "]",
    "",
    "[operations]",
    "",
  ].join("\n")
  write_text(fp"{dir}/inventory/ownership.toml", record)?
  let digest = close.implementation_digest(dir)?
  write_text(fp"{dir}/docs/report.md", report_text(RECORDED, implementation: digest))?
  Ok(dir)
}

proc run_audit(items: inventory.Inventory, root: Path, siblings: List[Path], overrides: Map[Str]) [env, fs, process, time, error] -> Result[close.Report, close.CloseError] {
  close.audit(items, root, "test", fake_render, siblings, overrides)
}

test audit_success_path { |ctx|
  let root = audit_root(test.temp_dir(ctx)?)?
  render_claims(root, "alpha", [claim("alpha", "/etc/one", "render/alpha/one", "a")])?
  let items = make_inventory([make_resource("alpha/one", legacy: "app:deploy", removal: "IAC-14")])
  let report = run_audit(items, root, [], no_overrides())?
  assert report.findings.is_empty(), f"{report.findings.len()} findings"
  assert report.paths == 1
  assert report.review.state == "recorded"
  assert report.review.digest == close.implementation_digest(root)?
  assert states(report.delegations) == ["skipped"]
}

test audit_overrides_reach_the_report { |ctx|
  let root = audit_root(test.temp_dir(ctx)?)?
  let tree = fp"{root}/checkouts/stats"
  write_text(fp"{tree}/docs/delegation.md", DELEGATION_LINE)?
  write_stats(tree)?
  render_claims(root, "alpha", [])?
  let items = make_inventory([make_resource("alpha/one", legacy: "app:deploy", removal: "IAC-14")])
  let report = run_audit(items, root, [], only("stats", tree))?
  assert report.findings.is_empty(), f"{report.findings.len()} findings"
  let stats = [item for item in report.delegations if item.scope == "stats"][0]
  assert stats.state == "historical" and stats.path == tree.display()
}

test audit_every_failure_kind_is_aggregated { |ctx|
  let root = audit_root(test.temp_dir(ctx)?)?
  let stale = fp"{root}/stale"
  for name in SCOPES_FOUR {
    write_delegation(stale, name, "current\n")?
  }
  write_text(fp"{root}/docs/report.md", report_text(RECORDED, drop: "Operator commands"))?
  render_claims(root, "alpha", [claim("lisa", "/etc/one", "render/alpha/one", "a"), claim("lisa", "/etc/one", "render/beta/one", "b")])?
  let items = make_inventory([make_resource("alpha/one", writer: "")])
  let report = run_audit(items, root, [stale], no_overrides())?
  assert !report.findings.is_empty()
  let wanted = ["delegation", "duplicate-path", "entry-point", "ownership", "report", "review", "writer"]
  assert kinds(report.findings) == wanted
}

test parse_reads_the_four_options {
  assert close.parse(["-h"]) == close.Help
  assert close.parse(["--version"]) == close.Version
  assert close.parse(["--json", "--root", "r", "--siblings="]) == close.Audit(close.Options(root: "r", siblings: "", json: true))
  assert close.parse([]) == close.Audit(close.Options(root: null, siblings: null, json: false))
  assert close.parse(["--root"]) == close.Usage("argument --root: expected one argument")
  assert close.parse(["--siblings", "--json"]) == close.Usage("argument --siblings: expected one argument")
  assert close.parse(["--bogus", "x"]) == close.Usage("unrecognized arguments: --bogus x")
}
