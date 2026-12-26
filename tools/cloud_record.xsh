##! Record what Google answers to a fixed series of free changes, for the tests to play back.
##!
##! usage: cloud_record.xsh WORK_DIRECTORY
##!
##! Needs GOOGLE_OAUTH_ACCESS_TOKEN. It makes, changes and deletes one network and one firewall rule, both named iac-trial-...,
##! and writes the recording without IDs, names of people, or the project to tests/fixtures/cloud/recorded.json.

use lib.cloud
use lib.cloud_budget
use lib.cloud_google
use lib.files
use tests.support.cloud_story

const RAW = "IAC_CLOUD_RECORDING"

proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  let reply = cloud_google.call(method, url, body)?
  let raw = Path(env.get(RAW)?)
  let entry = cloud_story.Exchange(method:, url:, body:, status: reply.status, answer: reply.body, at: reply.at)
  raw.write((if raw.exists()? { raw.read_text()? } else { "" }) + json.encode(entry)? + "\n")?
  Ok(reply)
}

proc go_on(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

proc cut(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if step == "sent" { fail "interrupted" }
  Ok()
}

proc record(work: Path) -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  work.mkdir(parents: true)?
  let raw = work / "raw.jsonl"
  if raw.exists()? { raw.remove()? }
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let made = (root / "tests/fixtures/cloud/trial.toml").read_text()?
  let steady = cloud.World(call:, pause: cloud_google.pause, uptime: cloud_google.uptime, after: go_on, admit: cloud_budget.admit)
  env ({IAC_CLOUD_RECORDING: raw}) { cloud_story.tell(steady, {...steady, after: cut}, schema, made, work / "state", cloud.request_id()?)? }?
  let entries = [json.decode(line)?.require(cloud_story.Exchange)? for line in raw.read_text()?.lines() if line != ""]
  # Only the time since the beginning matters.
  let dated = [{...entry, at: entry.at - entries[0].at + 1000} for entry in entries]
  let clean = cloud_story.anonymous(json.encode(dated, pretty: true)?, cloud.declared(schema, made)?.project)
  let left = cloud_story.leaks(clean)
  if !left.is_empty() { fail f"the recording would still tell: {left.join(", ")}" }
  let _ = files.write_atomic(root / "tests/fixtures/cloud", "recorded.json", clean + "\n")?
  print f"{dated.len()} requests recorded"
  Ok()
}

if args.len() != 1 {
  eprint "usage: cloud_record.xsh WORK_DIRECTORY"
  exit 2
}
if let Err(failure) = record(Path(args[0])) {
  eprint f"cloud_record: {failure.message}"
  exit 1
}
