use cloud
use cloud_prices
use files

const DISK = """
[[resources]]
kind = "disk"
location = "zones/us-west1-b"
name = "iac-trial-disk"
costs = ["10 GB pd-standard"]
[resources.fields]
type = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/diskTypes/pd-standard"
sizeGb = "10"

"""
const MACHINE = """
[[resources]]
kind = "instance"
location = "zones/us-west1-b"
name = "iac-trial-vm"
costs = ["e2-micro"]
external_ipv4 = "a test"
[resources.fields]
machineType = "https://www.googleapis.com/compute/v1/projects/trial-project/zones/us-west1-b/machineTypes/e2-micro"
networkInterfaces = [{stackType = "IPV4_ONLY", accessConfigs = [{type = "ONE_TO_ONE_NAT"}]}]

"""
const IMAGE = """
[upload]
bucket = "iac-trial-box"
location = "US-WEST1"
costs = []

[[resources]]
kind = "image"
location = "global"
name = "iac-trial-image"
archive = {bytes = 1073741825, md5 = "AAAAAAAAAAAAAAAAAAAAAA=="}
costs = ["image storage in us-west1"]
[resources.fields]
rawDisk = {source = "https://storage.googleapis.com/iac-trial-box/1111111111111111111111111111111111111111111111111111111111111111.tar.gz"}
storageLocations = ["us-west1"]

"""
const RULE = """
[[resources]]
kind = "firewall"
location = "global"
name = "iac-trial-ssh"
[resources.fields]
logConfig = {enable = true}
"""

proc described() -> Result[Map[Any], Error] {
  json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc declared(body: Str) -> Result[cloud.Declaration, Error] {
  cloud.declared(described()?, if body.starts_with("project") or body.starts_with("#") { body } else { f"project = \"trial-project\"\n{body}" })
}

proc estimated(body: Str) -> Result[cloud_prices.Estimate, Error] {
  Ok(cloud_prices.estimate(described()?, declared(body)?))
}

proc committed(name: Str) -> Result[Str, Error] {
  (fs.cwd()? / name).read_text()
}

test everything_declared_is_counted { |_ctx|
  let found = estimated(IMAGE + DISK + MACHINE)?
  assert found.unknown.is_empty() and ([f"{line.name}: {line.cost}: {line.nanos}" for line in found.lines] |> sort) == [
    "disk iac-trial-disk: 10 GB pd-standard: 547950", "image iac-trial-image: image storage in us-west1: 136986", "instance iac-trial-vm: e2-micro: 8376428",
    "instance iac-trial-vm: external IPv4 address: 5000000", "upload: archives in Cloud Storage: 54794",
  ]
  assert cloud_prices.total(found, 1) == 14116158 and cloud_prices.total(found, 744) == 10502421552
  let text = cloud_prices.checked(found, null)?
  assert text.starts_with("all that is declared costs at most $10.51 for each month of 744 hours, at list prices\n") and "\n  $6.24 instance iac-trial-vm: e2-micro\n" in text, text
  assert "not subtracted: one e2-micro, 30 GB pd-standard" in text and "not counted: traffic to the internet" in text
  assert cloud_prices.checked(estimated("resources = []\n")?, null)? == "nothing declared costs anything by itself"
}

test what_is_committed_has_a_price { |_ctx|
  let boxes = estimated(committed("inventory/cloud/boxes.toml")?)?
  assert boxes.unknown == [] and cloud_prices.total(boxes, 1) == 8376428 + 5000000 + (10 + 20) * 54795
  let trial = committed("tests/fixtures/cloud/trial-instance.toml")?
  for body in [committed("tests/fixtures/cloud/trial.toml")?, trial, trial.replace("e2-micro", with: "e2-small"), committed("tests/fixtures/cloud/trial-worker.toml")?] { assert estimated(body)?.unknown == [] }
}

# An archive is uploaded before its image can be declared.
test an_upload_without_an_image_is_counted_at_its_declared_size { |_ctx|
  let upload = IMAGE.split("[[resources]]")[0] + "[[resources]]" + DISK.split("[[resources]]")[1]
  let says = "upload: how much Cloud Storage there will be is not declared, so its cost is not known; add costs = [\"N GB Cloud Storage in US-WEST1\"] under [upload]"
  for costs in ["[]", "[\"1 GB Cloud Storage in US-EAST1\"]", "[\"some GB Cloud Storage in US-WEST1\"]"] { assert says in estimated(upload.replace("costs = []", with: f"costs = {costs}"))?.unknown.join("\n"), costs }
  let sized = "costs = [\"3 GB Cloud Storage in US-WEST1\"]"
  let found = estimated(upload.replace("costs = []", with: sized))?
  assert found.unknown.is_empty() and 3 * 27397 in [line.nanos for line in found.lines if line.name == "upload"]
  # With an image the larger of the two counts.
  for case in [{body: IMAGE.replace("costs = []", with: sized), gigabytes: 3}, {body: IMAGE.replace("costs = []", with: sized.replace("3", with: "1")), gigabytes: 2}] {
    assert [line.nanos for line in estimated(case.body)?.lines if line.name == "upload"] == [case.gigabytes * 27397]
  }
}

# A disk that a plan keeps although nobody declares it any more.
proc kept() -> Result[List[cloud.Later], Error] {
  let old = declared(DISK.replace("iac-trial-disk", with: "iac-trial-old"))?.resources[0]
  Ok([cloud.Later(disk: old, why: "an instance may have to go back to it")])
}

test a_disk_that_is_kept_for_now_is_counted { |_ctx|
  let found = cloud_prices.estimate(described()?, declared(DISK)?, later: kept()?)
  assert found.unknown.is_empty() and [line.name for line in found.lines] == ["disk iac-trial-disk", "disk iac-trial-old"]
  let once = cloud_prices.total(estimated(DISK)?, 24)
  assert cloud_prices.total(found, 24) == 2 * once and cloud_prices.checked(found, {nanos: once, hours: 24}) is Err(_)
}

test what_has_no_price_is_refused { |_ctx|
  for case in [
    {body: DISK.replace("us-west1", with: "us-east5"), says: "disk iac-trial-disk: the price of pd-standard in us-east5 is not known here"},
    {body: DISK.replace("pd-standard", with: "pd-ssd"), says: "the price of pd-ssd in us-west1 is not known here"},
    {body: DISK.replace("\"10\"", with: "\"ten\""), says: "how much pd-standard there will be is not declared"},
    {body: DISK.replace("sizeGb =", with: "sourceImage = \"https://www.googleapis.com/compute/v1/projects/windows-cloud/global/images/w\"\nsizeGb ="), says: "the price of image of windows-cloud in us-west1 is not known here"},
    {body: DISK.replace("sizeGb =", with: "provisionedIops = \"9\"\nsizeGb ="), says: "disk iac-trial-disk: provisionedIops: whether this costs something is not known here"},
    {body: MACHINE.replace("e2-micro", with: "n2-standard-2"), says: "the price of n2-standard-2 in us-west1 is not known here"},
    {body: IMAGE.replace("[\"us-west1\"]", with: "[\"us\"]"), says: "the price of image storage in us is not known here"},
    {body: IMAGE.replace("archive = {", with: "# archive = {"), says: "image iac-trial-image: how much image storage there will be is not declared"},
    {body: IMAGE.replace("archive = {", with: "# archive = {"), says: "upload: how much Cloud Storage there will be is not declared"},
    {body: IMAGE.replace("US-WEST1", with: "US"), says: "upload: the price of Cloud Storage in us is not known here"},
    {body: RULE, says: "firewall iac-trial-ssh: how much firewall logs there will be is not declared"},
  ] {
    match cloud_prices.checked(estimated(case.body)?, null) {
      Ok(text) => test.fail(f"accepted {case.body}: {text}")
      Err(failure) => { assert case.says in failure.message, failure.message }
    }
  }
}

test a_limit_holds_to_the_last_billionth { |_ctx|
  let found = estimated(DISK)?
  let due = cloud_prices.total(found, 24)
  assert due == 13150800 and cloud_prices.checked(found, {nanos: due, hours: 24}) is Ok(_)
  assert cloud_prices.checked(found, {nanos: due - 1, hours: 24}) is Err(_) and cloud_prices.checked(found, {nanos: due, hours: 25}) is Err(_)
  assert cloud_prices.limit("0.02", "24")? == {nanos: 20000000, hours: 24} and cloud_prices.limit("5", "744")? == {nanos: 5000000000, hours: 744}
  for wrong in [["", "1"], ["-1", "1"], ["1.5", "1"], ["1.005", "1"], ["1e3", "1"], ["1,00", "1"], ["0.50", "0"], ["0.50", "1.5"], ["0.50", "24h"], ["0.50", ""]] { assert cloud_prices.limit(wrong[0], wrong[1]) is Err(_), wrong.join(" ") }
  assert [cloud_prices.dollars(nanos) for nanos in [0, 1, 10000000, 10000001, 999999999, 12050000000]] == ["$0.00", "$0.01", "$0.01", "$0.02", "$1.00", "$12.05"]
}

test each_price_says_where_it_is_from { |_ctx|
  let names = [f"{price.what} {price.region}" for price in cloud_prices.PRICES]
  for index, price in cloud_prices.PRICES {
    assert price.nanos > 0 and rx"^202[0-9]-[01][0-9]-[0-3][0-9]$".matches(price.read) and price.page.starts_with("https://cloud.google.com/") and names[index] not in names[..index], names[index]
  }
}

pure hyperdisk(iops: Str, throughput: Str) -> Str {
  DISK.replace("pd-standard", with: "hyperdisk-balanced").replace("sizeGb =", with: f"provisionedIops = \"{iops}\"\nprovisionedThroughput = \"{throughput}\"\nsizeGb =")
}

test a_hyperdisk_costs_more_beyond_what_every_volume_has { |_ctx|
  let plain = estimated(hyperdisk("3000", "140"))?
  assert plain.unknown.is_empty() and [line.nanos for line in plain.lines] == [10 * 109589]
  let fast = estimated(hyperdisk("3010", "142"))?
  assert fast.unknown.is_empty() and [f"{line.cost}: {line.nanos}" for line in fast.lines] == ["10 GB hyperdisk-balanced: 1095890", "10 more IOPS hyperdisk-balanced: 68490", "2 more MBps hyperdisk-balanced: 109590"]
  for body in [hyperdisk("3000", "140").replace("provisionedIops", with: "# "), hyperdisk("3000", "140").replace("provisionedThroughput", with: "# "), hyperdisk("many", "140")] {
    assert "provisionedIops and provisionedThroughput must be declared, because they decide the cost" in estimated(body)?.unknown.join("\n")
  }
}

test a_spot_instance_has_a_price_of_its_own { |_ctx|
  let bare = MACHINE.replace("e2-micro", with: "n4a-standard-8").replace("networkInterfaces = [{stackType = \"IPV4_ONLY\", accessConfigs = [{type = \"ONE_TO_ONE_NAT\"}]}]", with: "scheduling = {}").replace("external_ipv4 = \"a test\"\n", with: "")
  for case in [{rules: "", nanos: 308000000}, {rules: "provisioningModel = \"STANDARD\"", nanos: 308000000}, {rules: "provisioningModel = \"SPOT\", preemptible = true", nanos: 110448000}] {
    let found = estimated(bare.replace("scheduling = {}", with: f"scheduling = {{{case.rules}}}"))?
    assert found.unknown.is_empty() and [line.nanos for line in found.lines] == [case.nanos], case.rules
  }
  for rules in ["provisioningModel = \"FLEX_START\"", "provisioningModel = \"RESERVATION_BOUND\"", "preemptible = true"] {
    assert "the price is known only for provisioningModel SPOT and STANDARD" in estimated(bare.replace("scheduling = {}", with: f"scheduling = {{{rules}}}"))?.unknown.join("\n"), rules
  }
}

# Refused with nothing but the declaration: the token is not one, so any answer of Google would be another message.
test a_plan_above_its_limit_is_not_saved { |ctx|
  let dir = test.temp_dir(ctx)?
  let declaration = dir / "here.toml"
  let state = dir / "state"
  let runner = fs.cwd()? / "bootstrap/pinned"
  let tool = fs.cwd()? / "tools/cloud.xsh"
  for case in [
    {body: DISK, most: ["0.01", "24"], says: "that is $0.02 for 24 hours, and the limit is $0.01"}, {body: DISK, most: ["0.01", "a"], says: "not a number of hours"},
    {body: DISK.replace("us-west1", with: "us-east5"), most: [], says: "the price of pd-standard in us-east5 is not known here"},
  ] {
    declaration.write(f"project = \"trial-project\"\n{case.body}")?
    let most = case.most
    let out = env ({GOOGLE_OAUTH_ACCESS_TOKEN: "none"}) { run.capture --text sh $runner xsh $tool -- plan $declaration $state @most }?
    assert !out.status.ok and case.says in out.stderr and !state.exists()?, out.stderr
  }
}

# The same for applying. The plan is empty, so nothing but the limit can refuse it before Google is asked.
test a_plan_is_held_against_its_limit_again_when_it_is_applied { |ctx|
  let dir = test.temp_dir(ctx)?
  let declaration = dir / "here.toml"
  let state = dir / "state"
  files.private_directory(state)?
  let runner = fs.cwd()? / "bootstrap/pinned"
  let tool = fs.cwd()? / "tools/cloud.xsh"
  let nothing = declared("resources = []\n")?
  let plan = cloud.plan(described()?, nothing, cloud.load(state, "trial-project")?, cloud.Live(resources: {}, unseen: []))?
  let none: List[cloud.Later] = []
  for case in [
    {body: DISK, later: none, most: cloud_prices.limit("0.01", "24")?, says: "that is $0.02 for 24 hours, and the limit is $0.01"},
    {body: DISK, later: kept()?, most: cloud_prices.limit("0.02", "24")?, says: "that is $0.03 for 24 hours, and the limit is $0.02"},
    {body: DISK.replace("us-west1", with: "us-east5"), later: none, most: cloud_prices.limit("9", "24")?, says: "the price of pd-standard in us-east5 is not known here"},
  ] {
    let digest = cloud.save_plan(state, {...plan, limit: case.most, later: case.later})?
    declaration.write(f"project = \"trial-project\"\n{case.body}")?
    let out = env ({GOOGLE_OAUTH_ACCESS_TOKEN: "none"}) { run.capture --text sh $runner xsh $tool -- apply $declaration $state $digest }?
    assert !out.status.ok and case.says in out.stderr, out.stderr
  }
}
