use cloud
use cloud_compare

proc schema() -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc fixture(name: Str) -> Result[Str, Error] {
  (fs.cwd()? / "tests/fixtures/cloud/compare" / name).read_text()
}

pure unchanged() -> cloud_compare.Case {
  cloud_compare.Case(name: "a case", edits: [], deeds: [], created: [], unrecorded: [], undeclared: [], gone: [])
}

pure agreed() -> cloud_compare.Verdict {
  cloud_compare.Verdict(case: "a case", resource: "disk/d", engine: .Create, opentofu: .Create, terraform: .Create, apart: [])
}

pure failed(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

test a_difference_passes_only_as_it_was_reviewed { |_ctx|
  let differs = {...agreed(), engine: cloud_compare.Refuse("it is protected")}
  let entry = cloud_compare.Difference(case: "a case", resource: "disk/d", plans: ["refuse: it is protected", "create", "create"])
  let reviewed = [cloud_compare.Reviewed(reason: "as it should be", differences: [entry])]
  assert cloud_compare.judged([agreed()], []).is_empty() and cloud_compare.judged([differs], reviewed).is_empty()
  for case in [
    {verdicts: [differs], reviewed: [], says: ["not reviewed"]},
    {verdicts: [{...agreed(), terraform: cloud_compare.Delete}], reviewed: [], says: ["not reviewed"]},
    {verdicts: [agreed()], reviewed: reviewed, says: ["reviewed, but does not occur"]},
    {verdicts: [{...differs, opentofu: cloud_compare.Update(["labels"])}], reviewed: reviewed, says: ["not reviewed", "reviewed, but does not occur"]},
    {verdicts: [differs], reviewed: reviewed + reviewed, says: ["reviewed twice"]},
    {verdicts: [differs], reviewed: [{...reviewed[0], reason: " "}], says: ["no reason given"]},
    {verdicts: [{...differs, apart: ["size: 10, not 12"]}], reviewed: reviewed, says: ["other values"]},
  ] { assert [problem.split(":")[0] for problem in cloud_compare.judged(case.verdicts, case.reviewed)] == case.says }
}

test every_case_can_be_declared_and_every_reviewed_difference_belongs_to_one { |_ctx|
  let known = schema()?
  let base = fixture("declared.toml")?
  let table = cloud_compare.table(fixture("cases.toml")?, fixture("differences.toml")?)?
  let names = [case.name for case in table.cases]
  for index, case in table.cases {
    assert case.name not in names[..index], f"two cases are named {case.name}"
    for before in [true, false] { let _ = cloud_compare.declared(known, base, case, before)? }
  }
  for group in table.reviewed { for item in group.differences { assert item.case in names, item.case } }
  # A name that is not declared would be a case that compares nothing.
  for lost in [
    {...unchanged(), edits: [cloud_compare.Edit(resource: "disk/none", fields: {}, without: [], beside: {})]}, {...unchanged(), deeds: [cloud_compare.Deed(resource: "disk/none", fields: {})]},
    {...unchanged(), created: ["disk/none"]}, {...unchanged(), unrecorded: ["disk/none"]}, {...unchanged(), undeclared: ["disk/none"]}, {...unchanged(), gone: ["disk/none"]},
  ] { for before in [true, false] { assert failed(cloud_compare.declared(known, base, lost, before)) == "a case: disk/none is not declared" } }
}

test a_declaration_is_told_to_the_others_in_their_words { |_ctx|
  let wanted = cloud_compare.declared(schema()?, fixture("declared.toml")?, unchanged(), false)?
  let told = cloud_compare.configuration(wanted, false)?.get("resource")?.require(Map[Map[Map[Any]]])?
  let machine = told.get("google_compute_instance")?.get("iac-trial-vm")?
  let boot: Map[Any] = {source: r"${google_compute_disk.iac-trial-disk.self_link}", auto_delete: false}
  let metadata: Map[Any] = {"enable-oslogin": "FALSE", "user-data": "first"}
  assert machine.get("boot_disk")? == boot and machine.get("metadata")? == metadata and machine.get("tags")?.require(List[Str])? == ["iac-trial"]
  assert machine.get("zone")? == "us-west1-b" and "lifecycle" not in machine
  let data = told.get("google_compute_disk")?.get("iac-trial-data")?
  assert data.get("size")? == "20" and json.encode(data.get("lifecycle")?)? == "{\"prevent_destroy\":true}"
  assert told.get("google_compute_network")?.get("iac-trial-net")?.get("routing_mode")? == "REGIONAL"
  assert told.get("google_service_account")?.get("iac-trial-account")?.get("account_id")? == "iac-trial-account"
}

# One resource in a plan, as both programs print it.
pure entry(actions: List[Str], before: Map[Any], after: Map[Any], unknown: Map[Any], replace_paths: List[List[Str]]) -> Map[Any] {
  {resource_changes: [{type: "google_compute_disk", name: "d", change: {actions: actions, before: before, after: after, after_unknown: unknown, replace_paths: replace_paths}}]}
}

test what_the_others_plan_is_read_with_googles_names { |_ctx|
  let known = schema()?
  let old: Map[Any] = {size: 10, terraform_labels: {a: "1"}, type: "pd-standard"}
  let larger: Map[Any] = {size: 12, terraform_labels: {a: "2"}, type: "pd-standard"}
  let none: Map[Any] = {}
  for case in [
    {plan: entry(["no-op"], old, old, none, []), says: "nothing"},
    {plan: entry(["update"], old, larger, none, []), says: "update: labels, sizeGb"},
    {plan: entry(["update"], old, old.remove("type"), {type: true}, []), says: "update: type"},
    {plan: entry(["update"], old, old.set("owner", "me"), none, []), says: "update: the provider's own owner"},
    {plan: entry(["delete", "create"], old, larger, {id: true}, [["size"]]), says: "replace: sizeGb"},
    {plan: entry(["create", "delete"], old, larger, none, [["type"]]), says: "replace: type"},
    {plan: entry(["create"], none, old, none, []), says: "create"},
    {plan: entry(["delete"], old, none, none, []), says: "delete"},
  ] { assert cloud_compare.said(cloud_compare.planned(known, case.plan)?.get("disk/d")?) == case.says }
  assert "unknown actions" in failed(cloud_compare.planned(known, entry(["forget"], old, none, none, [])))
}

type Left = {left: Map[Any], says: List[Str]}

test other_values_are_found_where_something_is_declared { |_ctx|
  let wanted = cloud_compare.declared(schema()?, fixture("declared.toml")?, unchanged(), false)?
  let machine = [item for item in wanted.resources if item.kind == cloud.Instance][0]
  let link = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/disks/iac-trial-disk"
  let labels: Map[Any] = {purpose: "trial", theirs: "yes"}
  let disk: Map[Any] = {source: link, boot: true, index: 0}
  let pair: Map[Any] = {key: "a", value: "1"}
  let other: Map[Any] = {key: "b", value: "2"}
  let left: Map[Any] = {
    machineType: "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/machineTypes/e2-micro", labels: labels, tags: {items: ["a", "b"]},
    metadata: {items: [pair]}, disks: [disk],
  }
  # Google adds details that nobody declared.
  let item = {...machine, fields: left.set("disks", [disk.remove("index")])}
  let open: Map[Any] = {machine_type: true}
  let boot: Map[Any] = {source: link, auto_delete: false}
  let after: Map[Any] = {name: "iac-trial-vm", zone: "us-west1-b", machine_type: "e2-micro", effective_labels: labels, tags: ["b", "a"], metadata: {a: "1"}, boot_disk: [boot]}
  let none: Map[Any] = {}
  assert cloud_compare.apart(item, left, cloud_compare.Foreseen(after:, unknown: none)) == []
  for case in [
    Left(left: left.set("machineType", "e2-small"), says: ["machine_type: e2-small, not e2-micro"]),
    Left(left: left.set("tags", {items: ["a"]}), says: ["tags: a, not a, b"]),
    Left(left: left.remove("tags"), says: ["tags: , not a, b"]),
    # Also where nobody declared anything.
    Left(left: left.set("labels", {purpose: "trial"}), says: ["labels.theirs: , not yes"]),
    Left(left: left.set("metadata", {items: [pair, other]}), says: ["metadata.b: 2, not "]),
    Left(left: left.set("disks", [disk.set("autoDelete", true)]), says: []),
    Left(left: left.set("disks", [disk.set("source", "other")]), says: ["boot_disk.source: other, not projects/trial-project/zones/us-west1-b/disks/iac-trial-disk"]),
  ] { assert cloud_compare.apart(item, case.left, cloud_compare.Foreseen(after:, unknown: none)) == case.says }
  # What the other program does not know yet cannot be compared.
  let later: Map[Any] = after.remove("machine_type")
  assert cloud_compare.apart(item, left.set("machineType", "e2-small"), cloud_compare.Foreseen(after: later, unknown: open)) == []
}

test only_the_pinned_archive_is_used { |ctx|
  let source = test.temp_dir(ctx)? / "archive"
  source.write("pinned")?
  let pin = cloud_compare.Archive(name: "a", platform: "p", url: "https://example.com/a.zip", size: 6, sha256: hash.sha256(b"pinned").hex())
  assert cloud_compare.verified(pin, source)? == b"pinned"
  source.write("forged")?
  assert "are not what is pinned for https://example.com/a.zip" in failed(cloud_compare.verified(pin, source))
}

# The words of OpenTofu 1.13.12 and Terraform 1.17.3.
const OPENTOFU = "Resource instance google_compute_disk.iac-trial-data has prevent_destroy set, but the plan calls for it to be destroyed.\n\nTo proceed, either disable"
const TERRAFORM = "Resource google_compute_disk.iac-trial-data has lifecycle.prevent_destroy set, but the plan calls for this resource to be destroyed. To avoid this"

pure complaint(detail: Str) -> Result[Str, Error] {
  let told: Map[Any] = {"@level": "error", diagnostic: {detail: detail}}
  Ok("{\"@level\":\"info\"}\n" + json.encode(told)?)
}

test a_refusal_is_understood_or_stops_the_comparison { |_ctx|
  for words in [OPENTOFU, TERRAFORM] { assert cloud_compare.said(cloud_compare.diagnosed(complaint(words)?)?.get("disk/iac-trial-data")?) == "refuse: prevent_destroy" }
  assert "a plan failed: " in failed(cloud_compare.diagnosed(complaint("Unsupported argument")?))
  assert "without saying why" in failed(cloud_compare.diagnosed("{}"))
  let both = cloud_compare.refusals("disk d: type cannot change\ndisk d: it is protected\nnetwork n exists")?
  assert cloud_compare.said(both.get("disk/d")?) == "refuse: type cannot change; it is protected" and cloud_compare.said(both.get("network/n")?) == "refuse: exists"
  assert "not known here" in failed(cloud_compare.refusals("the resources link to each other in a circle"))
}
