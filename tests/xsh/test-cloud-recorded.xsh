use cloud
use cloud_story
use fake_google

const STORY = "IAC_CLOUD_STORY"

proc directory() [env, error] -> Result[Path, Error] {
  Ok(Path(env.get(STORY)?))
}

proc recorded() [fs, error] -> Result[Str, Error] {
  (fs.cwd()? / "tests/fixtures/cloud/recorded.json").read_text()
}

# Google as it was recorded: the engine has to send the same requests in the same order.
proc replay(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  let place = directory()? / "next"
  let next = if place.exists()? { place.read_text()?.parse_int()? } else { 0 }
  place.write(f"{next + 1}")?
  let entries = json.decode(recorded()?)?.require(List[cloud_story.Exchange])?
  if next >= entries.len() { fail f"the engine sent more than was recorded: {method} {url}" }
  let entry = entries[next]
  let sent = [method, cloud_story.steady(url), json.encode(body)?]
  let expected = [entry.method, cloud_story.steady(entry.url), json.encode(entry.body)?]
  if sent != expected { fail f"request {next + 1} was {sent.join(" ")} and not {expected.join(" ")}" }
  Ok(cloud.Response(status: entry.status, body: entry.answer, at: entry.at))
}

# The pretended Google, keeping what it answers.
proc pretended(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  let reply = fake_google.call(method, url, body)?
  let place = directory()? / "answers"
  let entry = cloud_story.Exchange(method:, url:, body:, status: reply.status, answer: reply.body, at: reply.at)
  place.write((if place.exists()? { place.read_text()? } else { "" }) + json.encode(entry)? + "\n")?
  Ok(reply)
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] {
  Ok()
}

proc awake() [env, fs, time, error] -> Result[Int, Error] {
  Ok(0)
}

proc go_on(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

proc cut(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if step == "sent" { fail "interrupted" }
  Ok()
}

proc tell(call: cloud.Call, place: Path) [env, fs, net, process, time, error] -> Result[Unit, Error] {
  let schema = json.decode((fs.cwd()? / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let made = cloud_story.anonymous((fs.cwd()? / "tests/fixtures/cloud/trial.toml").read_text()?, "default-512823")
  let world = cloud.World(call:, pause:, uptime: awake, after: go_on, admit: fake_google.admit)
  (place / "google").mkdir(parents: true)?
  env ({IAC_CLOUD_STORY: place, IAC_FAKE_GOOGLE: place / "google"}) { cloud_story.tell(world, {...world, after: cut}, schema, made, place / "state", "01234567-89ab-4def-a123-456789abcdef")? }?
  Ok()
}

test the_engine_understands_what_google_really_answers { |ctx|
  let place = test.temp_dir(ctx)?
  tell(replay, place)?
  assert (place / "next").read_text()?.parse_int()? == json.decode(recorded()?)?.require(List[cloud_story.Exchange])?.len()
}

# What an answer is about, and the names in it. Google says more than the pretended one does, and never less.
pure names(entry: cloud_story.Exchange) -> List[Str] {
  let words = entry.url.split("?")[0].split("/compute/v1/")[1].split("/")
  let about = f"{entry.method} {words[3]}{if words.len() > 4 { "/NAME" } else { "" }} {entry.status}"
  var found = [f"{about}: {name}" for name in entry.answer.keys()]
  for item in match entry.answer.get("items") ?? null {
    items is List[Any] => items
    else => []
  } { found += [f"{about} items: {name}" for name in cloud.object(item).keys()] }
  found
}

test the_pretended_google_says_nothing_that_google_does_not { |ctx|
  let place = test.temp_dir(ctx)?
  tell(pretended, place)?
  let real = [name for entry in json.decode(recorded()?)?.require(List[cloud_story.Exchange])? for name in names(entry)]
  var invented: List[Str] = []
  for line in (place / "answers").read_text()?.lines() {
    for name in names(json.decode(line)?.require(cloud_story.Exchange)?) { if name not in real and name not in invented { invented += [name] } }
  }
  assert invented.is_empty(), invented.join(", ")
}

test a_recording_tells_nobody_whose_it_is { |_ctx|
  assert cloud_story.leaks(recorded()?).is_empty()
  let told = r"""{"user": "someone@example.org", "id": "1234567890123", "name": "operation-1766223148123-6466a8b0c1d2e-1a2b3c4d-5e6f7a8b", "link": "projects/my-project/x", "again": "1234567890123",
    "time": "2026-12-20T01:02:03.456-08:00", "print": "abcDEF12345=", "request": "0123abcd-0123-4abc-a123-0123456789ab", "token": "ya29.secret"}"""
  let clean = cloud_story.anonymous(told, "my-project")
  assert cloud_story.leaks(told).len() >= 8 and cloud_story.leaks(clean).is_empty()
  let expected: Map[Str] = {
    user: "person-1", id: "9001", name: "operation-1", link: "projects/trial-project/x", again: "9001", time: "time-1", print: "fingerprint-1", request: "request-1", token: "token-1",
  }
  assert json.decode(clean)?.require(Map[Str])? == expected
}
