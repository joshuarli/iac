##! A pretended Cloud Storage. What it makes of a request depends on nothing but what it knows, so that a model can ask it too. It answers as
##! these pages say:
##! https://docs.cloud.google.com/storage/docs/request-preconditions
##! https://docs.cloud.google.com/storage/docs/json_api/v1/status-codes
##! https://docs.cloud.google.com/storage/docs/json_api/v1/buckets/delete
##! https://docs.cloud.google.com/storage/docs/performing-resumable-uploads

use cloud
use cloud_upload

## The variable naming the directory that it keeps everything in.
export const VARIABLE = "IAC_FAKE_STORAGE"

## An upload that was begun. `made` is the bucket's, so that the upload ends with that bucket.
export type Session = {bucket: Str, made: Int, name: Str, precondition: Str, size: Int, md5: Str}
## Everything it knows: buckets by name, with the project of each; objects by BUCKET/NAME; uploads by their IDs.
export type Known = {buckets: Map[Map[Any]], objects: Map[Map[Any]], sessions: Map[Session], next: Int}
## What it knows after a request, and what it answers.
export type Done = {known: Known, answer: cloud_upload.Answer}

## It knows nothing.
export pure empty() -> Known {
  Known(buckets: {}, objects: {}, sessions: {}, next: 1)
}

pure said(known: Known, status: Int, body: Map[Any], location: Str = "", range: Str = "") -> Done {
  Done(known:, answer: cloud_upload.Answer(status:, body:, location:, range:))
}

pure refusal(known: Known, status: Int, message: Str) -> Done {
  said(known, status, {error: {code: status, message: message}})
}

# Whether the object that a request is about is the one it expects. Zero expects none. Without a precondition, any will do.
pure as_expected(precondition: Str, object: Map[Any]?) -> Bool {
  precondition == "" or precondition == (if object == null { "0" } else { cloud.text(object.get("generation") ?? null) })
}

## Make a bucket, as a client of a project does.
export pure with_bucket(known: Known, project: Str, name: Str, fields: Map[Any]) -> Known {
  let made: Map[Any] = {...fields, name: name, project: project, made: known.next, metageneration: "1"}
  {...known, buckets: known.buckets.set(name, made), next: known.next + 1}
}

## Make or replace an object.
export pure with_object(known: Known, bucket: Str, name: Str, size: Int, md5: Str) -> Known {
  let made: Map[Any] = {kind: "storage#object", name: name, bucket: bucket, size: f"{size}", md5Hash: md5, generation: f"{known.next}", timeCreated: "2026-12-20T11:00:00.000Z"}
  {...known, objects: known.objects.set(f"{bucket}/{name}", made), next: known.next + 1}
}

pure found(objects: Map[Map[Any]], key: Str) -> Map[Any]? {
  match objects.get(key) {
    Ok(object) => object
    Err(_) => null
  }
}

## What a request makes of what it knows, when a client with access to one project sends it.
export pure done(known: Known, project: Str, method: Str, url: Str, body: Map[Any]?) -> Done {
  let parts = url.split("?")
  var query: Map[Str] = {}
  if parts.len() == 2 { for item in parts[1].split("&") { query[item.split("=")[0]] = item.split("=")[1] } }
  let words = parts[0].split("/storage/v1/b")[1].split("/")
  if words.len() == 1 {
    let asked = query.get("project") ?? ""
    if asked != project { return refusal(known, 403, "The caller does not have access to this project.") }
    if method == "GET" {
      let prefix = query.get("prefix") ?? ""
      return said(known, 200, {kind: "storage#buckets", items: [bucket.remove("project").remove("made") for {key: name, value: bucket} in known.buckets if name.starts_with(prefix) and bucket.get("project") == Ok(project)]})
    }
    let fields = cloud.object(body)
    let name = cloud.text(fields.get("name") ?? null)
    if name in known.buckets { return refusal(known, 409, "The requested bucket name is not available. The bucket namespace is shared by all users of the system.") }
    let after = with_bucket(known, project, name, fields)
    return said(after, 200, after.buckets.get(name) ?? {})
  }
  let bucket = words[1]
  let there = found(known.buckets, bucket)
  if there == null { return refusal(known, 404, "The specified bucket does not exist.") }
  if there.get("project") != Ok(project) { return refusal(known, 403, "The caller does not have access to the bucket.") }
  if words.len() == 2 {
    let expected = query.get("ifMetagenerationMatch") ?? ""
    if expected != "" and there.get("metageneration") != Ok(expected) { return refusal(known, 412, "At least one of the pre-conditions you specified did not hold.") }
    if true in [key.starts_with(f"{bucket}/") for key in known.objects.keys()] { return refusal(known, 409, "The bucket you tried to delete is not empty.") }
    return said({...known, buckets: known.buckets.remove(bucket)}, 204, {})
  }
  let precondition = query.get("ifGenerationMatch") ?? ""
  let name = if words.len() == 4 { words[3] } else { query.get("name") ?? "" }
  let key = f"{bucket}/{name}"
  let object = found(known.objects, key)
  if method == "GET" { return if object == null { refusal(known, 404, f"No such object: {key}") } else { said(known, 200, object) } }
  if method == "DELETE" and object == null { return refusal(known, 404, f"No such object: {key}") }
  if !as_expected(precondition, object) { return refusal(known, 412, "At least one of the pre-conditions you specified did not hold.") }
  if method == "DELETE" { return said({...known, objects: known.objects.remove(key)}, 204, {}) }
  let session = Session(bucket:, made: there.get("made")?.require(Int) ?? 0, name:, precondition:, size: 0, md5: "")
  let id = f"upload-{known.next}"
  said({...known, sessions: known.sessions.set(id, session), next: known.next + 1}, 200, {}, location: f"{parts[0]}?uploadType=resumable&name={name}&upload_id={id}")
}

## The last part of an upload arrives. Nothing of it can be seen before.
export pure finished(known: Known, id: Str, size: Int, md5: Str) -> Done {
  match known.sessions.get(id) {
    Err(_) => refusal(known, 410, "The upload session is gone.")
    Ok(session) => {
      let closed = {...known, sessions: known.sessions.remove(id)}
      let there = found(known.buckets, session.bucket)
      if there == null or there.get("made") != Ok(session.made) { return refusal(closed, 404, "The specified bucket does not exist.") }
      let key = f"{session.bucket}/{session.name}"
      if !as_expected(session.precondition, found(known.objects, key)) { return refusal(closed, 412, "At least one of the pre-conditions you specified did not hold.") }
      let after = with_object(closed, session.bucket, session.name, size, md5)
      said(after, 200, after.objects.get(key) ?? {})
    }
  }
}

proc directory() [env] -> Path {
  Path(env.get(VARIABLE) ?? "")
}

## Read what it knows.
export proc known() [env, fs, error] -> Result[Known, Error] {
  let source = directory() / "known.json"
  if !source.exists()? { return Ok(empty()) }
  json.decode(source.read_text()?)?.require(Known)
}

## Replace what it knows, as someone else would.
export proc know(next: Known) [env, fs, error] -> Result[Unit, Error] {
  (directory() / "known.json").write(json.encode(next)?)?
  Ok()
}

# Keep a line for each request that changes something.
proc noted(line: Str) [env, fs, error] -> Result[Unit, Error] {
  let log = directory() / "writes"
  log.write((if log.exists()? { log.read_text()? } else { "" }) + line + "\n")?
  Ok()
}

# The file `fault` says what goes wrong with the next request that has a word in its line, as "WORD FAULT": `request` loses it, `answer` loses
# its answer, and `late` keeps it until `deliver`.
proc fault(line: Str) [env, fs, error] -> Result[Str, Error] {
  let source = directory() / "fault"
  if !source.exists()? { return Ok("") }
  let words = source.read_text()?.split(" ")
  if words[0] not in line { return Ok("") }
  source.remove()?
  Ok(words[1])
}

type Late = {method: Str, url: Str, body: Map[Any]?, data: Str, offset: Int, size: Int}

proc lost() -> Error {
  cloud.CloudError.Unfinished("connection reset")
}

## Answer one request.
export proc ask(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  let before = known()?
  if method == "GET" { return Ok(done(before, project(), method, url, body).answer) }
  let line = f"{method} {url}"
  noted(line)?
  let wrong = fault(line)?
  if wrong == "late" { (directory() / "late.json").write(json.encode(Late(method:, url:, body:, data: "", offset: 0, size: 0))?)? }
  if wrong in ["request", "late"] { return Err(lost()) }
  let after = done(before, project(), method, url, body)
  know(after.known)?
  if wrong == "answer" { return Err(lost()) }
  Ok(after.answer)
}

## The project that the pretended client has access to.
export proc project() [env] -> Str {
  env.get("IAC_FAKE_PROJECT") ?? "trial-project"
}

## Take part of an archive.
export proc put(session: Str, data: Bytes, offset: Int, archive: cloud_upload.Archive) [env, fs, net, time, error] -> Result[cloud_upload.Answer, Error] {
  let line = f"PUT {offset} {data.len()} {archive.size}"
  noted(line)?
  let wrong = fault(line)?
  if wrong == "late" { (directory() / "late.json").write(json.encode(Late(method: "PUT", url: session, body: null, data: data.base64(), offset:, size: archive.size))?)? }
  if wrong in ["request", "late"] { return Err(lost()) }
  let reply = taken(session, data, offset, archive.size, if wrong == "half" { data.len() / 2 } else { data.len() }, archive.md5)?
  if wrong == "answer" { Err(lost()) } else { Ok(reply) }
}

# Keep the first bytes of a part. The last part ends the upload, if the whole has the checksum that came with it.
proc taken(session: Str, data: Bytes, offset: Int, size: Int, keep: Int, md5: Str) [env, fs, error] -> Result[cloud_upload.Answer, Error] {
  let id = session.split("upload_id=")[1]
  let before = known()?
  if id not in before.sessions { return Ok(finished(before, id, size, "").answer) }
  let store = directory() / id
  let have = if store.exists()? { store.read_bytes()? } else { b"" }
  if have.len() != offset { fail f"{offset} does not follow the {have.len()} bytes that are there" }
  let now = bytes.concat([have, data.slice(0, keep)])
  if now.len() < size {
    if now.len() % 262144 != 0 { fail "a part that is not the last must be a multiple of 256 KiB" }
    store.write(now)?
    return Ok(cloud_upload.Answer(status: 308, body: {}, location: "", range: f"bytes=0-{now.len() - 1}"))
  }
  if hash.md5(now).base64() != md5 { return Ok(refusal(before, 400, "Provided MD5 hash doesn't match calculated MD5 hash.").answer) }
  let after = finished(before, id, size, md5)
  know(after.known)?
  Ok(after.answer)
}

## Let the request arrive that was kept on its way.
export proc deliver(md5: Str) [env, fs, error] -> Result[Int, Error] {
  let source = directory() / "late.json"
  let late = json.decode(source.read_text()?)?.require(Late)?
  source.remove()?
  if late.method == "PUT" { return Ok(taken(late.url, late.data.base64_decode()?, late.offset, late.size, late.size, md5)?.status) }
  let after = done(known()?, project(), late.method, late.url, late.body)
  know(after.known)?
  Ok(after.answer.status)
}
