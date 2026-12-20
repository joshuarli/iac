use cloud
use cloud_google
use cloud_upload
use fake_google
use fake_storage

const PROJECT = "trial-project"
const PLACE = cloud.Upload(bucket: "iac-trial-box", location: "US-WEST1", costs: ["1 GB Cloud Storage in US-WEST1"])
const STOP = "IAC_FAKE_STOP"
# Every step at which a command can be killed.
const STEPS = ["make the bucket", "begun", "part", "send the archive", "delete the archive", "delete the bucket"]

type Trial = {storage: Path, archive: cloud_upload.Archive}

# Nothing after this runs, as when the process is killed: lib/cloud_upload.xsh cleans up nothing on the way out.
proc stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if (env.get(STOP) ?? "") == step { fail "killed" }
  Ok()
}

proc trial(dir: Path, body: Bytes = b"a disk image") -> Result[Trial, Error] {
  let storage = dir / "storage"
  storage.mkdir(parents: true)?
  let source = dir / "image.tar.gz"
  source.write(body)?
  Ok(Trial(storage:, archive: cloud_upload.measured(source)?))
}

proc without_token(method: Str, url: Str, body: Map[Any]?) -> Result[cloud_upload.Answer, Error] {
  env ({GOOGLE_OAUTH_ACCESS_TOKEN: ""}) { cloud_google.ask(method, url, body)? }
}

# Every request must be one that would be let through to Google.
proc ask(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  let found = problem(without_token(method, url, body))
  if found != "GOOGLE_OAUTH_ACCESS_TOKEN is not set" { fail found }
  fake_storage.ask(method, url, body)
}

pure world() -> cloud_upload.World {
  cloud_upload.World(ask:, put: fake_storage.put, after: stop)
}

proc uploaded(at: Trial, stop_at: Str = "", place: cloud.Upload = PLACE) -> Result[Map[Any], Error] {
  env ({IAC_FAKE_STORAGE: at.storage, IAC_FAKE_STOP: stop_at}) { cloud_upload.upload(world(), PROJECT, place, at.archive)? }
}

proc removed(at: Trial, stop_at: Str = "") -> Result[Unit, Error] {
  env ({IAC_FAKE_STORAGE: at.storage, IAC_FAKE_STOP: stop_at}) { cloud_upload.remove(world(), PROJECT, PLACE, at.archive)? }
}

proc known(at: Trial) -> Result[fake_storage.Known, Error] {
  env ({IAC_FAKE_STORAGE: at.storage}) { fake_storage.known()? }
}

proc know(at: Trial, next: fake_storage.Known) -> Result[Unit, Error] {
  env ({IAC_FAKE_STORAGE: at.storage}) { fake_storage.know(next)? }
}

# A request that was held back arrives. Returns the status of the answer that nobody hears.
proc arrives(at: Trial) -> Result[Int, Error] {
  env ({IAC_FAKE_STORAGE: at.storage}) { fake_storage.deliver(at.archive.md5)? }
}

proc writes(at: Trial) -> Result[List[Str], Error] {
  let source = at.storage / "writes"
  if !source.exists()? { return Ok([]) }
  Ok([line.split(" ")[0] for line in source.read_text()?.lines()])
}

pure problem(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "accepted"
    Err(failure) => failure.message
  }
}

proc object(at: Trial) -> Result[Map[Any], Error] {
  known(at)?.objects.get(f"{PLACE.bucket}/{at.archive.name}")
}

proc is_empty(at: Trial) -> Result[Bool, Error] {
  let now = known(at)?
  Ok(now.buckets.is_empty() and now.objects.is_empty())
}

test a_large_archive_is_sent_in_parts_and_removed_again { |ctx|
  # Two parts of 8 MiB and a rest.
  let body = random.bytes(2 * 8388608 + 12345)?
  let at = trial(test.temp_dir(ctx)?, body:)?
  let there = uploaded(at)?
  assert at.archive.name == f"{hash.sha256(body).hex()}.tar.gz" and there.get("size")? == "16789561" and there.get("md5Hash")? == hash.md5(body).base64()
  assert cloud_upload.address(PLACE, at.archive) == f"https://storage.googleapis.com/iac-trial-box/{at.archive.name}"
  assert writes(at)? == ["POST", "POST", "PUT", "PUT", "PUT"]
  let bucket = known(at)?.buckets.get("iac-trial-box")?
  assert json.encode(bucket.get("softDeletePolicy")?)? == json.encode({retentionDurationSeconds: "0"})? and json.encode(bucket.get("lifecycle")?)? == json.encode({rule: [{action: {type: "Delete"}, condition: {age: 1}}]})?
  # Doing it again does nothing.
  let _ = uploaded(at)?
  assert writes(at)?.len() == 5
  removed(at)?
  removed(at)?
  assert is_empty(at)? and writes(at)?.len() == 7
}

test a_command_killed_anywhere_is_simply_repeated { |ctx|
  for step in STEPS {
    let at = trial(test.temp_dir(ctx)? / step.replace(" ", with: "-"))?
    let going_up = step not in ["delete the archive", "delete the bucket"]
    let killed = problem(uploaded(at, stop_at: step)) == "killed"
    assert killed == going_up
    let first = object(at) ?? {}
    let _ = uploaded(at)?
    # What was there is not sent again.
    assert first.is_empty() or first == object(at)?
    assert problem(removed(at, stop_at: step)) == (if going_up { "accepted" } else { "killed" })
    removed(at)?
    assert is_empty(at)?
    # And removing is enough after a killed upload.
    let half = trial(test.temp_dir(ctx)? / "half" / step.replace(" ", with: "-"))?
    let _ = uploaded(half, stop_at: step)
    removed(half)?
    assert is_empty(half)?
  }
}

test a_lost_request_or_answer_leaves_nothing_undone { |ctx|
  for request in ["POST /storage/v1/b?", "POST /upload/", "PUT", "/o/", "DELETE"] {
    for fault in ["request", "answer"] {
      let at = trial(test.temp_dir(ctx)? / hash.sha256(bytes.from_text(request + fault)).hex()[0..12])?
      let word = request.split(" ")[-1]
      if request in ["/o/", "DELETE"] {
        let _ = uploaded(at)?
        if request == "DELETE" { assert problem(removed(at, stop_at: "delete the archive")) == "killed" }
      }
      (at.storage / "fault").write(f"{word} {fault}")?
      let result = if request in ["/o/", "DELETE"] { problem(removed(at)) } else { problem(uploaded(at)) }
      assert !(at.storage / "fault").exists()?, request
      # An answer that was lost after everything was done is as good as one that came.
      let fine = result == "accepted"
      assert fine == (fault == "answer" and request != "POST /upload/"), f"{request} {fault}: {result}"
      if result != "accepted" { assert "connection reset" in result and "Run the same command again" in result, result }
      if request not in ["/o/", "DELETE"] { let _ = uploaded(at)? }
      removed(at)?
      assert is_empty(at)?
    }
  }
}

test a_part_that_is_only_half_kept_is_continued_from_there { |ctx|
  let at = trial(test.temp_dir(ctx)?, body: random.bytes(2 * 8388608)?)?
  (at.storage / "fault").write("PUT half")?
  let there = uploaded(at)?
  assert there.get("md5Hash")? == at.archive.md5 and [line.split(" ")[1] for line in (at.storage / "writes").read_text()?.lines() if line.starts_with("PUT")] == ["0", "4194304", "12582912"]
}

test what_arrives_late_harms_nothing { |ctx|
  # The last of an upload comes when the same archive was already sent again, and when everything is gone.
  let at = trial(test.temp_dir(ctx)?)?
  (at.storage / "fault").write("PUT late")?
  assert "could not send the archive" in problem(uploaded(at))
  let late = (at.storage / "late.json").read_text()?
  let there = uploaded(at)?
  assert arrives(at)? == 412 and object(at)? == there
  removed(at)?
  (at.storage / "late.json").write(late)?
  assert arrives(at)? in [404, 410] and is_empty(at)?
  # A deletion comes after the archive was sent again: it names the generation of the old one.
  let _ = uploaded(at)?
  (at.storage / "fault").write("/o/ late")?
  assert "could not delete the archive" in problem(removed(at))
  removed(at)?
  let again = uploaded(at)?
  assert arrives(at)? == 412 and object(at)? == again
  # The deletion of the bucket comes when there is something in it again.
  assert problem(removed(at, stop_at: "delete the archive")) == "killed"
  (at.storage / "fault").write("DELETE late")?
  assert "could not delete the bucket" in problem(removed(at))
  let _ = uploaded(at)?
  assert arrives(at)? == 409
  # A bucket that is made late has the rule that empties it, and can be removed.
  removed(at)?
  (at.storage / "fault").write("project= late")?
  assert "could not make the bucket" in problem(uploaded(at))
  assert arrives(at)? == 200 and "lifecycle" in known(at)?.buckets.get("iac-trial-box")?
  removed(at)?
  assert is_empty(at)?
}

test a_bucket_that_is_not_from_here_is_left_alone { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let right = cloud_upload.settings(PLACE)
  # Another project has the name, with the very same settings.
  know(at, fake_storage.with_bucket(fake_storage.empty(), "other-project", "iac-trial-box", right))?
  let before = known(at)?
  assert "The requested bucket name is not available" in problem(uploaded(at)) and "another project" in problem(uploaded(at))
  removed(at)?
  assert known(at)? == before and "DELETE" not in writes(at)?
  let sent = writes(at)?.len()
  for wrong in [
    {change: r"""{"location": "US"}""", says: "location"},
    {change: r"""{"iamConfiguration": {"uniformBucketLevelAccess": {"enabled": true}, "publicAccessPrevention": "inherited"}}""", says: "iamConfiguration.publicAccessPrevention"},
    {change: r"""{"iamConfiguration": {"publicAccessPrevention": "enforced"}}""", says: "iamConfiguration.uniformBucketLevelAccess.enabled"},
    {change: r"""{"softDeletePolicy": {"retentionDurationSeconds": "604800"}}""", says: "softDeletePolicy.retentionDurationSeconds"},
    {change: r"""{"lifecycle": null}""", says: "lifecycle.rule"},
    {change: r"""{"lifecycle": {"rule": [{"action": {"type": "Delete"}, "condition": {"age": 1, "matchesPrefix": ["x"]}}]}}""", says: "lifecycle.rule"},
    {change: r"""{"storageClass": "ARCHIVE"}""", says: "storageClass"},
    {change: r"""{"versioning": {"enabled": true}}""", says: "versioning.enabled"},
    {change: r"""{"retentionPolicy": {"retentionPeriod": "86400"}}""", says: "retentionPolicy.retentionPeriod"},
  ] {
    let fields: Map[Any] = {...right, ...json.decode(wrong.change)?.require(Map[Any])?}
    know(at, fake_storage.with_bucket(fake_storage.empty(), PROJECT, "iac-trial-box", fields))?
    let there = known(at)?
    for result in [problem(uploaded(at)), problem(removed(at))] { assert result == f"the bucket iac-trial-box is not as it is made here: {wrong.says}. It was left alone", result }
    assert known(at)? == there
  }
  assert writes(at)?.len() == sent
}

test another_archive_under_the_same_name_is_left_alone { |ctx|
  for case in [{size: 12, md5: "dGhlaXJz"}, {size: 13, md5: ""}] {
    let at = trial(test.temp_dir(ctx)? / f"{case.size}")?
    let _ = uploaded(at)?
    let sent = writes(at)?.len()
    know(at, fake_storage.with_object(known(at)?, "iac-trial-box", at.archive.name, case.size, if case.md5 == "" { at.archive.md5 } else { case.md5 }))?
    let before = known(at)?
    for result in [problem(uploaded(at)), problem(removed(at))] { assert "is not this archive. It was left alone" in result }
    assert known(at)? == before and writes(at)?.len() == sent
  }
}

test a_bucket_with_something_else_in_it_stays { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let _ = uploaded(at)?
  know(at, fake_storage.with_object(known(at)?, "iac-trial-box", "theirs", 1, "dGhlaXJz"))?
  let said = problem(removed(at))
  assert "not empty" in said and "deleted a day after it arrived" in said, said
  assert known(at)?.objects.keys() == ["iac-trial-box/theirs"]
}

test nothing_is_sent_unless_its_costs_are_declared { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  assert problem(uploaded(at, place: {...PLACE, costs: []})) == "Google may charge for [\"1 GB Cloud Storage in US-WEST1\"], and upload.costs allows []. Nothing was sent"
  let large: Trial = {...at, archive: {...at.archive, size: 1073741825}}
  assert "2 GB Cloud Storage in US-WEST1" in problem(uploaded(large))
  assert writes(at)?.is_empty()
}

test an_archive_that_changes_while_it_is_sent_makes_no_object { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  at.archive.source.write("another one!")?
  assert "MD5 hash doesn't match" in problem(uploaded(at)) and known(at)?.objects.is_empty()
}

test where_archives_go_is_checked_without_google { |_ctx|
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let body = "project = \"trial-project\"\n[upload]\nbucket = \"iac-trial-box\"\nlocation = \"US-WEST1\"\ncosts = [\"1 GB Cloud Storage in US-WEST1\"]\n"
  assert cloud.declared(schema, body)?.upload == PLACE
  for wrong in [{from: "iac-trial-box", to: "boxes-images", says: "upload.bucket: this experiment changes only what is named iac-trial-..."}, {from: "\"US-WEST1\"", to: "\"us-west1\"", says: "upload.location: must be written as Google reports it, such as US-WEST1"}] {
    match cloud.declared(schema, body.replace(wrong.from, with: wrong.to)) {
      Ok(_) => test.fail(f"accepted {wrong.to}")
      Err(failure) => { assert failure.message == wrong.says }
    }
  }
}

test only_the_requests_that_are_needed_reach_cloud_storage { |_ctx|
  let name = f"{hash.sha256(b"").hex()}.tar.gz"
  let archive = cloud_upload.Archive(source: p"unused", name:, size: 1, md5: "")
  let bucket = "https://storage.googleapis.com/storage/v1/b/iac-trial-box"
  for wrong in [
    ["DELETE", f"{bucket}/o/{name}"], ["DELETE", bucket], ["DELETE", f"{bucket}/o/{name}?ifGenerationMatch="], ["PATCH", bucket], ["GET", "https://storage.googleapis.com/storage/v1/b/boxes"], ["DELETE", "https://storage.googleapis.com/storage/v1/b/boxes?ifMetagenerationMatch=1"],
    ["POST", f"https://storage.googleapis.com/upload/storage/v1/b/iac-trial-box/o?uploadType=resumable&name={name}"], ["GET", "https://compute.googleapis.com/compute/v1/projects/p/global/networks"],
  ] { assert "not a request that is needed here" in problem(without_token(wrong[0], wrong[1], null)), wrong[1] }
  let boxes: Map[Any] = {name: "boxes"}
  assert "not a request that is needed here" in problem(without_token("POST", "https://storage.googleapis.com/storage/v1/b?project=trial-project", boxes))
  for elsewhere in ["https://storage.googleapis.com.example.com/upload/storage/v1/b/iac-trial-box/o?upload_id=x", "http://storage.googleapis.com/upload/storage/v1/b/iac-trial-box/o?upload_id=x", ""] {
    assert "not one of Cloud Storage's" in problem(cloud_google.put(elsewhere, b"x", 0, archive))
  }
}

# The runtime treats 308 as a redirect unless it is told to hand it back, and Cloud Storage says it without naming another address.
test sending_a_part_hears_that_more_is_wanted { |_ctx|
  let listener = net.listen("127.0.0.1", 0)?
  let archive = cloud_upload.Archive(source: p"unused", name: "x", size: 8, md5: "c3Vt")
  let job = net.start({...cloud_google.part_request(f"http://127.0.0.1:{listener.port}/", b"abcd", 0, archive), timeout: 5s})?
  let connection = listener.accept(timeout: 5s)?
  let heard = connection.recv(65536, timeout: 5s)?.utf8()?
  connection.send(b"HTTP/1.1 308 Resume Incomplete\r\nRange: bytes=0-3\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", timeout: 5s)?
  connection.close()
  assert job.wait()?.status == 308
  assert "Content-Range: bytes 0-3/8\r\n" in heard and "Content-Length: 4\r\n" in heard and "X-Goog-Hash" not in heard and "Authorization" not in heard, heard
  assert [item.value for item in cloud_google.part_request("", b"abcd", 4, archive).headers] == ["bytes 4-7/8", "md5=c3Vt"]
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

test an_image_outlives_the_archive_it_was_made_from { |ctx|
  let at = trial(test.temp_dir(ctx)?)?
  let _ = uploaded(at)?
  let google = test.temp_dir(ctx)? / "google"
  google.mkdir()?
  let source = cloud_upload.address(PLACE, at.archive)
  (google / "archives").write(source + "\n")?
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let body = (fs.cwd()? / "tests/fixtures/cloud/trial-image.toml").read_text()?
  let address = [line for line in body.lines() if line.starts_with("rawDisk")][0].split("\"")[1]
  let wanted = cloud.declared(schema, body.replace(address, with: source))?
  let compute = cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after: stop)
  let state = google / "state"
  let nothing = cloud.load(state, wanted.project)?
  env ({IAC_FAKE_GOOGLE: google}) {
    let plan = cloud.plan(schema, wanted, nothing, cloud.observe(compute, wanted, nothing)?)?
    assert "Google may charge for: image storage in us-west1" in cloud.render(plan)
    cloud.apply(compute, schema, wanted, state, plan)?
  }?
  removed(at)?
  (google / "archives").write("")?
  let made = cloud.load(state, wanted.project)?
  env ({IAC_FAKE_GOOGLE: google}) { assert cloud.render(cloud.plan(schema, wanted, made, cloud.observe(compute, wanted, made)?)?) == "nothing to change" }?
}

test the_commands_refuse_before_anything_is_sent { |ctx|
  let dir = test.temp_dir(ctx)?
  let archive = dir / "image.tar.gz"
  archive.write("x")?
  let declaration = dir / "here.toml"
  let runner = fs.cwd()? / "bootstrap/pinned"
  let tool = fs.cwd()? / "tools/cloud.xsh"
  for case in [
    {body: "project = \"trial-project\"\n", says: "cloud: the declaration has no [upload]"},
    {body: "project = \"trial-project\"\n[upload]\nbucket = \"iac-trial-box\"\nlocation = \"US-WEST1\"\ncosts = []\n", says: "cloud: Google may charge for"},
  ] {
    declaration.write(case.body)?
    let out = env ({GOOGLE_OAUTH_ACCESS_TOKEN: "none"}) { run.capture --text sh $runner xsh $tool -- upload $declaration $archive }?
    assert !out.status.ok and out.stderr.starts_with(case.says), out.stderr
  }
}
