##! Put the archive of a disk image into Cloud Storage, where Compute Engine reads it, and take it away again.
##!
##! Cloud Storage takes no request ID, so nothing is written down here. Each step follows from what Cloud Storage says now, and each
##! request names what it may act on. Both commands can therefore be killed anywhere and simply started again.

use cloud

## An archive on this machine. `name` is the object's, which its SHA-256 decides.
export type Archive = {source: Path, name: Str, size: Int, md5: Str}

## What Cloud Storage answered. `location` and `range` are the headers of these names, or empty.
export type Answer = {status: Int, body: Map[Any], location: Str, range: Str}
## Send one request. An error means that nobody knows whether it arrived.
export type Ask = proc(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[Answer, Error]
## Send part of an archive to the address that an upload was given. Whoever knows that address can write there, so no error may name it.
export type Put = proc(session: Str, data: Bytes, offset: Int, archive: Archive) [env, fs, net, time, error] -> Result[Answer, Error]
## The outside world.
export type World = {ask: Ask, put: Put, after: cloud.AfterStep}

# What a command is to achieve.
enum Goal: Str { Uploaded = "uploaded", Removed = "removed" }
## What changes something in Cloud Storage.
export enum Act: Str { MakeBucket = "make the bucket", Send = "send the archive", DeleteObject = "delete the archive", DeleteBucket = "delete the bucket" }
## What Cloud Storage has. Null means nothing.
export type Seen = {bucket: Map[Any]?, object: Map[Any]?}
## A request that changes something.
export type Request = {method: Str, url: Str, body: Map[Any]?}

const API = "https://storage.googleapis.com/storage/v1/b"
const UPLOADS = "https://storage.googleapis.com/upload/storage/v1/b"
# Every part but the last has to be a multiple of 256 KiB, and Google recommends at least 8 MiB:
# https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#chunked-upload
const PART = 8388608

## Read an archive's size and checksums. Each checksum is a reading of its own, so a file that changes in between is refused: its name would
## not be that of its content.
export proc measured(source: Path, after: cloud.AfterStep) -> Result[Archive, Error] {
  let size = fs.stat(source)?.size
  if size == 0 { return Err(cloud.CloudError.Invalid(f"{source} is empty")) }
  let digest = hash.digest_file(source, "sha256")?.hex()
  after("named")?
  let md5 = hash.digest_file(source, "md5")?.base64()
  if hash.digest_file(source, "sha256")?.hex() != digest or fs.stat(source)?.size != size { return Err(cloud.CloudError.Stale(f"{source} changed while it was read")) }
  Ok(Archive(source:, name: f"{digest}.tar.gz", size:, md5:))
}

## The address that the declaration of an image needs.
export pure address(place: cloud.Upload, archive: Archive) -> Str {
  f"https://storage.googleapis.com/{place.bucket}/{archive.name}"
}

## How a bucket is made. An upload that arrives after everything was removed must disappear by itself, and what is deleted must not go on costing.
export pure settings(place: cloud.Upload) -> Map[Any] {
  {
    location: place.location,
    storageClass: "STANDARD",
    iamConfiguration: {uniformBucketLevelAccess: {enabled: true}, publicAccessPrevention: "enforced"},
    softDeletePolicy: {retentionDurationSeconds: "0"},
    lifecycle: {rule: [{action: {type: "Delete"}, condition: {age: 1}}]},
  }
}

# The same with what would keep an object longer than that. Google leaves it out when it is off.
pure expected(place: cloud.Upload) -> Map[Any] {
  let off: Map[Any] = {versioning: {enabled: false}, defaultEventBasedHold: false, retentionPolicy: {retentionPeriod: ""}, objectRetention: {mode: ""}}
  let all: Map[Any] = {...settings(place), ...off}
  all
}

# What is left to do, or null. An error means that something there is not from here.
pure next(goal: Goal, place: cloud.Upload, archive: Archive, seen: Seen) -> Result[Act?, cloud.CloudError] {
  let bucket = seen.bucket
  if bucket == null { return Ok(if goal == Uploaded { MakeBucket } else { null }) }
  let wrong = cloud.differences(expected(place), bucket, false)
  if !wrong.is_empty() { return Err(cloud.CloudError.Refused(f"the bucket {place.bucket} is not as it is made here: {[change.path for change in wrong].join(", ")}. It was left alone")) }
  let object = seen.object
  if object == null { return Ok(if goal == Uploaded { Send } else { DeleteBucket }) }
  if cloud.text(object.get("size") ?? null) != f"{archive.size}" or cloud.text(object.get("md5Hash") ?? null) != archive.md5 {
    return Err(cloud.CloudError.Refused(f"what {place.bucket} has as {archive.name} is not this archive. It was left alone"))
  }
  Ok(if goal == Uploaded { null } else { DeleteObject })
}

## What is left to do to bring an archive there, or null.
export pure next_to_upload(place: cloud.Upload, archive: Archive, seen: Seen) -> Result[Act?, cloud.CloudError] {
  next(Uploaded, place, archive, seen)
}

## What is left to do to remove an archive and then its bucket, or null.
export pure next_to_remove(place: cloud.Upload, archive: Archive, seen: Seen) -> Result[Act?, cloud.CloudError] {
  next(Removed, place, archive, seen)
}

## The request for a step. A name can be taken again, so each request says what it expects to find.
export pure request(project: Str, place: cloud.Upload, archive: Archive, act: Act, seen: Seen) -> Request {
  let bucket = f"{API}/{place.bucket}"
  match act {
    MakeBucket => Request(method: "POST", url: f"{API}?project={project}", body: settings(place).set("name", place.bucket))
    Send => Request(method: "POST", url: f"{UPLOADS}/{place.bucket}/o?uploadType=resumable&ifGenerationMatch=0&name={archive.name}", body: null)
    DeleteObject => Request(method: "DELETE", url: f"{bucket}/o/{archive.name}?ifGenerationMatch={cloud.text(cloud.object(seen.object).get("generation") ?? null)}", body: null)
    DeleteBucket => Request(method: "DELETE", url: f"{bucket}?ifMetagenerationMatch={cloud.text(cloud.object(seen.bucket).get("metageneration") ?? null)}", body: null)
  }
}

pure reason(reply: Answer) -> Str {
  if reply.status == 0 { return cloud.text(cloud.object(reply.body.get("error") ?? null).get("message") ?? null) }
  cloud.storage_reason(cloud.Response(status: reply.status, body: reply.body, at: 0))
}

# The buckets in a listing, or null if it is not a whole one, so that nothing can be called missing because of it.
pure listed_in(body: Map[Any]) -> List[Map[Any]]? {
  let items = body.get("items") ?? null
  if body.get("kind") != Ok("storage#buckets") or "nextPageToken" in body or !cloud.items_of(body.get("unreachable") ?? null).is_empty() or !(items == null or items is List[Any]) { return null }
  let found = [cloud.object(item) for item in cloud.items_of(items)]
  if "" in [cloud.text(item.get("name") ?? null) for item in found] { null } else { found }
}

# Only the project's own buckets are listed, so one of that name in another project is never taken for this one.
proc look(world: World, project: Str, place: cloud.Upload, archive: Archive) -> Result[Seen, Error] {
  let listed = world.ask("GET", f"{API}?project={project}&prefix={place.bucket}", null)?
  if listed.status != 200 { return Err(cloud.CloudError.Refused(f"looking for the bucket {place.bucket}: {reason(listed)}")) }
  let buckets = listed_in(listed.body)
  if buckets == null { return Err(cloud.CloudError.Refused(f"looking for the bucket {place.bucket}: Cloud Storage did not answer with a whole list, so nobody knows whether it is there")) }
  let found = [item for item in buckets if item.get("name") == Ok(place.bucket)]
  if found.is_empty() { return Ok(Seen(bucket: null, object: null)) }
  let reply = world.ask("GET", f"{API}/{place.bucket}/o/{archive.name}", null)?
  match reply.status {
    200 if reply.body.get("kind") != Ok("storage#object") or reply.body.get("name") != Ok(archive.name) => Err(cloud.CloudError.Refused(f"looking for {archive.name}: what Cloud Storage answered does not describe it"))
    200 => Ok(Seen(bucket: found[0], object: reply.body))
    404 => Ok(Seen(bucket: found[0], object: null))
    else => Err(cloud.CloudError.Refused(f"looking for {archive.name}: {reason(reply)}"))
  }
}

# An answer that did not come says as little as one that reports a failure: what happened is looked up either way.
pure heard(reply: Result[Answer, Error]) -> Answer {
  match reply {
    Ok(answer) => answer
    Err(failure) => unfinished(failure.message)
  }
}

pure unfinished(message: Str) -> Answer {
  let body: Map[Any] = {error: {message: message}}
  Answer(status: 0, body:, location: "", range: "")
}

# How many bytes Cloud Storage has, from a header such as `bytes=0-8388607`.
pure received(range: Str) -> Int {
  if !rx"^bytes=0-[0-9]{1,15}$".matches(range) { return 0 }
  (range.split("-")[1].parse_int() ?? -1) + 1
}

# Send the whole archive in parts. An upload that was interrupted is not continued: its address is kept nowhere.
proc send(world: World, start: Request, archive: Archive) -> Result[Answer, Error] {
  let begun = heard(world.ask(start.method, start.url, start.body))
  if begun.status != 200 { return Ok(begun) }
  world.after("begun")?
  var sent = 0
  while true {
    let data = bytes.read_at(archive.source, sent, if archive.size - sent < PART { archive.size - sent } else { PART })?
    let reply = heard(world.put(begun.location, data, sent, archive))
    world.after("part")?
    # 308 asks for more: https://docs.cloud.google.com/storage/docs/json_api/v1/status-codes#308_Resume_Incomplete
    if reply.status != 308 { return Ok(reply) }
    let now = received(reply.range)
    if now <= sent or now > sent + data.len() or now >= archive.size { return Ok(unfinished("Cloud Storage did not take what was sent")) }
    sent = now
  }
}

## Refuse an archive that may cost something else than its declaration allows.
export pure within_costs(place: cloud.Upload, archive: Archive) -> Result[Unit, Error] {
  let costs = [f"{cloud.gigabytes(archive.size)} GB Cloud Storage in {place.location}"]
  if place.costs == costs { Ok() } else { Err(cloud.CloudError.Refused(f"Google may charge for {json.encode(costs)?}, and upload.costs allows {json.encode(place.costs)?}. Nothing was sent")) }
}

## Bring an archive to Cloud Storage. Returns what Cloud Storage says of it.
export proc upload(world: World, project: Str, place: cloud.Upload, archive: Archive) -> Result[Map[Any], Error] {
  within_costs(place, archive)?
  Ok(cloud.object(reach(world, Uploaded, project, place, archive)?))
}

## Remove an archive from Cloud Storage, and then its bucket.
export proc remove(world: World, project: Str, place: cloud.Upload, archive: Archive) -> Result[Unit, Error] {
  let _ = reach(world, Removed, project, place, archive)?
  Ok()
}

# Do what is left to do, once each. Returns the object, if there is one at the end.
proc reach(world: World, goal: Goal, project: Str, place: cloud.Upload, archive: Archive) -> Result[Map[Any]?, Error] {
  var tried: List[Act] = []
  var answer = ""
  while true {
    let seen = look(world, project, place, archive)?
    let act = next(goal, place, archive, seen)?
    if act == null { return Ok(seen.object) }
    if act in tried {
      let hint = match act {
        MakeBucket => ". The name may be taken in another project"
        DeleteBucket => ". What others put there, or an upload that came late, is deleted some time after a day"
        else => ""
      }
      return Err(cloud.CloudError.Unfinished(f"could not {act}: {answer}{hint}. Run the same command again to go on"))
    }
    tried += [act]
    let step = request(project, place, archive, act, seen)
    let reply = if act == Send { send(world, step, archive)? } else { heard(world.ask(step.method, step.url, step.body)) }
    answer = reason(reply)
    world.after(f"{act}")?
  }
}
