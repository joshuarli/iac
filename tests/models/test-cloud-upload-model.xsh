use cloud
use cloud_upload
use explore
use fake_storage

# An archive and its bucket, as every order of events that can happen to them. What to do next and the requests are the engine's own, and
# what they do is decided by the pretended Cloud Storage. The engine keeps nothing, so being killed is the same as looking again, which it
# may do at any time; and one command may follow the other at any time.

const PROJECT = "trial-project"
const THEIRS = "other-project"
const BUCKET = "iac-trial-box"
const OURS = "b3Vycw=="
const ACTS = 6
# Flaws in how the engine itself makes a bucket.
const MADE_WRONG = ["no rule", "soft delete"]

# What is on its way, and which object and bucket were seen when it was sent.
type Flight = {act: cloud_upload.Act, request: cloud_upload.Request, seen: cloud_upload.Seen}
# half: it has looked for the bucket, but not yet for the archive. acts: how many requests it has sent. deeds: what others may still do.
# tampered: someone else has changed the bucket's settings.
type State = {known: fake_storage.Known, seen: cloud_upload.Seen?, half: Bool, coming: List[Flight], acts: Int, deeds: Int, tampered: Bool, harm: Str}

pure place() -> cloud.Upload {
  cloud.Upload(bucket: BUCKET, location: "US-WEST1", costs: [])
}

pure box_image() -> cloud_upload.Archive {
  cloud_upload.Archive(source: p"unused", name: "0000.tar.gz", size: 1, md5: OURS)
}

pure there(objects: Map[Map[Any]], key: Str) -> Map[Any]? {
  match objects.get(key) {
    Ok(found) => found
    Err(_) => null
  }
}

pure field(of: Map[Any]?, name: Str) -> Str {
  cloud.text(cloud.object(of).get(name) ?? null)
}

pure right_settings() -> Map[Any] {
  cloud_upload.settings(place())
}

# How the engine would see it without one of its comparisons.
pure as_seen(seen: cloud_upload.Seen, flaw: Str) -> cloud_upload.Seen {
  let bucket = seen.bucket
  let object = seen.object
  let trusting = flaw in MADE_WRONG + ["the bucket is not compared"]
  cloud_upload.Seen(
    bucket: if bucket != null and trusting { right_settings().set("metageneration", field(bucket, "metageneration")) } else { bucket },
    object: if object != null and flaw == "the archive is not compared" { object.set("md5Hash", OURS).set("size", "1") } else { object },
  )
}

pure without(request: cloud_upload.Request, act: cloud_upload.Act, flaw: Str) -> cloud_upload.Request {
  if f"{act}" == "send the archive" and flaw == "uploaded over anything" { return {...request, url: request.url.replace("ifGenerationMatch=0&", with: "")} }
  if f"{act}" == "delete the archive" and flaw == "any archive deleted" { return {...request, url: request.url.split("?")[0]} }
  if f"{act}" == "delete the bucket" and flaw == "any bucket deleted" { return {...request, url: request.url.split("?")[0]} }
  if f"{act}" == "make the bucket" and flaw == "no rule" { return {...request, body: cloud.object(request.body).remove("lifecycle")} }
  if f"{act}" == "make the bucket" and flaw == "soft delete" { return {...request, body: cloud.object(request.body).remove("softDeletePolicy")} }
  request
}

# What a request did that it must not do.
pure harm(before: fake_storage.Known, flight: Flight, status: Int) -> Str {
  if status != 204 { return "" }
  let bucket = there(before.buckets, BUCKET)
  let object = there(before.objects, f"{BUCKET}/{box_image().name}")
  if f"{flight.act}" == "delete the archive" {
    if field(object, "generation") != field(flight.seen.object, "generation") or field(object, "md5Hash") != OURS { return "another archive was deleted" }
    if field(cloud.object(cloud.object(bucket).get("softDeletePolicy") ?? null), "retentionDurationSeconds") != "0" { return "what was deleted goes on costing" }
  }
  if f"{flight.act}" == "delete the bucket" {
    if field(bucket, "project") != PROJECT { return "another project's bucket was deleted" }
    if field(bucket, "metageneration") != field(flight.seen.bucket, "metageneration") { return "a changed bucket was deleted" }
  }
  ""
}

pure others(ages: List[Flight], index: Int) -> List[Flight] {
  [ages[other] for other in range(ages.len()) if other != index]
}

# `everywhere`: the account may also change the other project.
pure arrived(now: State, index: Int, everywhere: Bool) -> State {
  let flight = now.coming[index]
  let owner = field(there(now.known.buckets, BUCKET), "project")
  let named = "?project=" not in flight.request.url
  let done = fake_storage.done(now.known, if everywhere and named and owner != "" { owner } else { PROJECT }, flight.request.method, flight.request.url, flight.request.body)
  {...now, known: done.known, coming: others(now.coming, index), harm: harm(now.known, flight, done.answer.status)}
}

pure looked(now: State, flaw: Str) -> State {
  let bucket = there(now.known.buckets, BUCKET)
  let mine = field(bucket, "project") == PROJECT or flaw == "projects are not told apart"
  {...now, seen: cloud_upload.Seen(bucket: if mine { bucket } else { null }, object: null), half: bucket != null and mine}
}

pure sent(now: State, seen: cloud_upload.Seen, next: Result[cloud_upload.Act?, cloud.CloudError], flaw: Str) -> List[explore.Event] {
  match next {
    Err(_) => []
    Ok(act) => {
      if act == null { return [] }
      let request = without(cloud_upload.request(PROJECT, place(), box_image(), act, seen), act, flaw)
      [explore.Event(name: f"it is asked to {act}", then: {...now, seen: null, half: false, acts: now.acts + 1, coming: now.coming + [Flight(act:, request:, seen:)]})]
    }
  }
}

# Everything that can happen next. A flaw leaves out one thing that the engine does.
pure events(now: State, flaw: Str, everywhere: Bool) -> List[explore.Event] {
  var found: List[explore.Event] = []
  for index in range(now.coming.len()) {
    found += [explore.Event(name: f"arrives: {now.coming[index].act}", then: arrived(now, index, everywhere))]
    found += [explore.Event(name: f"is lost: {now.coming[index].act}", then: {...now, coming: others(now.coming, index)})]
  }
  # The data of an upload that was begun can come at any time, or never.
  for id in now.known.sessions.keys() {
    let replaced = f"{BUCKET}/{box_image().name}" in now.known.objects
    let done = fake_storage.finished(now.known, id, 1, OURS)
    found += [explore.Event(name: "the last of the archive arrives", then: {...now, known: done.known, harm: if replaced and done.answer.status == 200 { "another archive was replaced" } else { "" }})]
  }
  let seen = now.seen
  if now.acts < ACTS and seen == null { found += [explore.Event(name: "it looks for the bucket", then: looked(now, flaw))] }
  if seen != null and now.half {
    found += [explore.Event(name: "it looks for the archive", then: {...now, half: false, seen: {...seen, object: there(now.known.objects, f"{BUCKET}/{box_image().name}")}})]
  }
  if seen != null and !now.half {
    let shown = as_seen(seen, flaw)
    found += sent(now, seen, cloud_upload.next_to_upload(place(), box_image(), shown), flaw) + sent(now, seen, cloud_upload.next_to_remove(place(), box_image(), shown), flaw)
    found += [explore.Event(name: "it is killed", then: {...now, seen: null})]
  }
  let bucket = there(now.known.buckets, BUCKET)
  if now.deeds > 0 {
    let rest = {...now, deeds: now.deeds - 1}
    if bucket == null { found += [explore.Event(name: "another project takes the name", then: {...rest, known: fake_storage.with_bucket(now.known, THEIRS, BUCKET, right_settings())})] }
    if bucket != null and field(bucket, "project") == PROJECT {
      found += [explore.Event(name: "someone puts another archive there", then: {...rest, known: fake_storage.with_object(now.known, BUCKET, box_image().name, 2, "dGhlaXJz")})]
      let changed = bucket.remove("lifecycle").set("metageneration", "2")
      found += [explore.Event(name: "someone changes the bucket", then: {...rest, tampered: true, known: {...now.known, buckets: now.known.buckets.set(BUCKET, changed)}})]
    }
  }
  found
}

pure wrong(now: State) -> Str {
  if now.harm != "" { return now.harm }
  let object = there(now.known.objects, f"{BUCKET}/{box_image().name}")
  if field(object, "md5Hash") == OURS and !now.tampered and "lifecycle" not in cloud.object(there(now.known.buckets, BUCKET)) { return "an archive would stay for good" }
  ""
}

# everywhere: the account may change the other project too.
type Setting = {flaw: Str, everywhere: Bool}

proc look(setting: Any, state: Any) [error] -> Result[explore.Look, Error] {
  let {flaw, everywhere} = setting.require(Setting)?
  let now = state.require(State)?
  Ok(explore.Look(problem: wrong(now), over: false, next: events(now, flaw, everywhere)))
}

# The name is free at first, or another project has it, or the project has it with other settings.
proc search(flaw: Str, everywhere: Bool, deeds: Int) [error] -> Result[explore.Search, Error] {
  let free = State(known: fake_storage.empty(), seen: null, half: false, coming: [], acts: 0, deeds:, tampered: false, harm: "")
  let starts: List[Any] = [
    free,
    {...free, known: fake_storage.with_bucket(free.known, THEIRS, BUCKET, right_settings())},
  ] + (if flaw in MADE_WRONG { [] } else { [{...free, known: fake_storage.with_bucket(free.known, PROJECT, BUCKET, right_settings().remove("lifecycle"))}] })
  explore.explore(starts, look, Setting(flaw:, everywhere:))
}

test no_order_of_events_harms_an_archive_or_keeps_one { |_ctx|
  let found = search("", false, 1)?
  assert found.complete and found.states > 10000, explore.told(found)
}

# The model is worth something only if it finds what each rule of the engine is there for.
test each_rule_of_an_upload_is_needed { |_ctx|
  for case in [
    {flaw: "uploaded over anything", problem: "another archive was replaced"},
    {flaw: "any archive deleted", problem: "another archive was deleted"},
    {flaw: "any bucket deleted", problem: "a changed bucket was deleted"},
    {flaw: "no rule", problem: "an archive would stay for good"},
    {flaw: "soft delete", problem: "what was deleted goes on costing"},
    {flaw: "the bucket is not compared", problem: "an archive would stay for good"},
    {flaw: "the archive is not compared", problem: "another archive was deleted"},
  ] {
    let found = search(case.flaw, false, 1)?
    assert found.problem == case.problem, f"{case.flaw}: {explore.told(found)}"
  }
}

# The account may be allowed to change the other project too. Then only the list of the project's own buckets tells them apart.
test a_bucket_of_another_project_is_safe_unless_the_name_is_taken_meanwhile { |_ctx|
  assert search("", true, 0)?.complete
  assert search("projects are not told apart", true, 0)?.problem == "another project's bucket was deleted"
  # No request can name a bucket other than by its name, so a deletion that comes late can meet an empty one that was just made.
  assert search("", true, 1)?.problem == "another project's bucket was deleted"
}
