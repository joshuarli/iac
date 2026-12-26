##! Kill the cloud engine at every step of real changes, and check that it recovers. Makes and deletes iac-trial resources.
##! Usage: bootstrap/pinned xsh tools/cloud_drill.xsh -- WORK_DIRECTORY [instance]
##! Access comes from the sign-in, anew for each change, or from GOOGLE_OAUTH_ACCESS_TOKEN if it is set.
##! With `instance` it makes a virtual machine instead, gives it another boot disk and the first one again, replaces it and deletes it with its
##! disks, which costs money.
##! If IAC_FAKE_GOOGLE names a directory, the pretended Google of the tests is used, and no token is needed.

use lib.cloud
use lib.cloud_budget
use lib.cloud_google
use tests.support.cloud_story
use tests.support.crash
use tests.support.fake_google

type At = {schema: Map[Any], work: Path, sources: List[Source]}
type Source = {place: Path, keeps: Bool}

proc no_stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

# Ask the kernel to end this process, which allows no cleanup.
proc die(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if args.len() == 4 and step == args[3] { process.kill(process.current_pid()?, "KILL")? }
  Ok()
}

proc is_pretended() -> Bool {
  (env.get(fake_google.VARIABLE) ?? "") != ""
}

proc world(after: cloud.AfterStep) -> cloud.World {
  cloud.World(call: if is_pretended() { fake_google.call } else { cloud_google.call }, pause: cloud_google.pause, uptime: cloud_google.uptime, after:, admit: if is_pretended() { fake_google.admit } else { cloud_budget.admit })
}

proc schema_of(root: Path) -> Result[Map[Any], Error] {
  json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc declared(schema: Map[Any], source: Path) -> Result[cloud.Declaration, Error] {
  cloud.declared(schema, source.read_text()?)
}

# A read that could not reach Google sent nothing, so it is asked again, as the engine itself does not.
proc observed(wanted: cloud.Declaration, state: cloud.State) -> Result[cloud.Live, Error] {
  var attempt = 0
  loop {
    match cloud.observe(world(no_stop), wanted, state) {
      Ok(found) => return Ok(found)
      Err(failure) => {
        attempt += 1
        if !(failure is cloud.CloudError.Unfinished) or attempt == 6 { return Err(failure) }
        eprint f"drill: {failure.message}; asking again"
        cloud_google.pause(if is_pretended() { 0 } else { 10000 })?
      }
    }
  }
}

proc planned(at: At, source: Path) -> Result[cloud.Plan, Error] {
  let wanted = declared(at.schema, source)?
  let state = cloud.load(at.work / "state", wanted.project)?
  Ok(cloud.plan(at.schema, wanted, state, observed(wanted, state)?)?)
}

# The machine, if there is one: its ID and its address in the network, which it has to keep, and whether it runs.
type Machine = {id: Str, address: Str, status: Str}

proc machine(at: At, source: Path) -> Result[Machine?, Error] {
  let wanted = declared(at.schema, source)?
  let found = observed(wanted, cloud.load(at.work / "state", wanted.project)?)?
  for item in wanted.resources {
    if item.kind != cloud.Instance { continue }
    let live = found.resources.get(f"{item.kind}/{item.name}")?
    let wires = [cloud.text(cloud.object(wire).get("networkIP") ?? null) for wire in cloud.items_of(live.get("networkInterfaces") ?? null)]
    return Ok(Machine(id: cloud.text(live.get("id") ?? null), address: wires.join(","), status: cloud.text(live.get("status") ?? null)))
  }
  Ok(null)
}

# Settle what was interrupted, again while the engine says that it cannot finish it yet.
proc settle(at: At, project: Str) -> Result[Unit, Error] {
  for _ in range(30) {
    match cloud.settle(world(no_stop), at.schema, at.work / "state", project) {
      Ok(_) => return Ok()
      Err(failure) => {
        if !(failure is cloud.CloudError.Unfinished) { return Err(failure) }
        eprint f"drill: {failure.message}"
        cloud_google.pause(10000)?
      }
    }
  }
  fail "the interrupted change was still unfinished after five minutes"
}

# How the next change ended before it was settled: killed, or left unfinished because its connection failed or Google took longer than the engine waits.
enum Ending: Str { Killed = "killed", LeftUnfinished = "left unfinished" }

# Kill the next change of a declaration at a step, and settle it. Returns how it ended, or null if there was none.
proc one_change(at: At, source: Path, step: Str) -> Result[Ending?, Error] {
  let before = planned(at, source)?
  if before.steps.is_empty() { return Ok(null) }
  let ending = if crash.interrupted(process.script_path()?.resolve()?, at.work / "state", source, step)? { Killed } else { LeftUnfinished }
  let project = declared(at.schema, source)?.project
  let pending = cloud.load(at.work / "state", project)?.intent != null
  if pending != (ending == LeftUnfinished or step != "recorded") { fail f"after ending at {step}, an unfinished change was {if pending { "" } else { "not " }}recorded" }
  settle(at, project)?
  let after = planned(at, source)?
  if after.steps.len() != before.steps.len() - 1 { fail f"after dying at {step}, {before.steps.len()} changes became {after.steps.len()}" }
  if !after.drift.is_empty() { fail f"after dying at {step}: {cloud.render(after)}" }
  print f"{step}: {if before.steps[0].verb == "" { f"{before.steps[0].action}" } else { before.steps[0].verb }} {before.steps[0].kind} {ending} and settled"
  Ok(ending)
}

# An access token lasts an hour, and the drill with a machine takes longer, so each change gets one of its own from the sign-in, unless one is given.
proc access(at: At, source: Path) -> Result[Map[Str], Error] {
  if is_pretended() { return Ok({}) }
  Ok({[cloud_google.TOKEN]: cloud_google.access_token(declared(at.schema, source)?.project)?})
}

type Tally = {killed: Int, unfinished: Int}

proc drill(at: At, step: Str) -> Result[Tally, Error] {
  var killed = 0
  var unfinished = 0
  var last: Machine? = null
  for chapter in at.sources {
    let source = chapter.place
    while true {
      let ending = env (access(at, source)?) { one_change(at, source, step)? }?
      if ending == null { break }
      if ending == Killed { killed += 1 } else { unfinished += 1 }
    }
    let now = env (access(at, source)?) { machine(at, source)? }?
    if now != null and now.status != "RUNNING" { fail f"after dying at {step}, the machine is {now.status}" }
    if chapter.keeps and now != last { fail f"after dying at {step}, it is another machine: {json.encode(last)?} became {json.encode(now)?}" }
    last = now
  }
  Ok(Tally(killed:, unfinished:))
}

proc perform() -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let schema = schema_of(root)?
  if args[0] == "crash" {
    let directory = Path(args[1])
    let wanted = declared(schema, Path(args[2]))?
    let state = cloud.load(directory, wanted.project)?
    # The budget admits only what is to end.
    let outcome = cloud.apply(world(die), schema, wanted, directory, {...cloud.plan(schema, wanted, state, observed(wanted, state)?)?, limit: cloud.Limit(nanos: 1000000000, hours: 3)})
    if let Err(failure) = outcome {
      if failure is cloud.CloudError.Unfinished {
        eprint f"drill: {failure.message}"
        exit crash.UNFINISHED
      }
    }
    return outcome
  }
  let work = Path(args[0])
  work.mkdir(parents: true)?
  if is_pretended() { Path(env.get(fake_google.VARIABLE)?).mkdir(parents: true)? }
  let with_machine = args.len() == 2
  let made = (root / "tests/fixtures/cloud" / (if with_machine { "trial-instance.toml" } else { "trial.toml" })).read_text()?
  let chapters = if with_machine { cloud_story.machine_chapters(made) } else { [cloud_story.Chapter(body:, keeps: false) for body in cloud_story.chapters(made)] }
  var sources: List[Source] = []
  for index, chapter in chapters {
    let place = work / f"{index}.toml"
    place.write(chapter.body)?
    sources += [Source(place:, keeps: chapter.keeps)]
  }
  let at = At(schema:, work:, sources:)
  var killed = 0
  var unfinished = 0
  for step in cloud.STEPS + ["midway"] {
    let tally = drill(at, step)?
    killed += tally.killed
    unfinished += tally.unfinished
  }
  print f"{killed} changes killed and {unfinished} left unfinished, all settled; nothing is left"
  Ok()
}

if args.is_empty() or (args[0] != "crash" and (args.len() > 2 or (args.len() == 2 and args[1] != "instance"))) {
  eprint "usage: cloud_drill.xsh WORK_DIRECTORY [instance]"
  exit 2
}
if let Err(failure) = perform() {
  eprint f"drill: {failure.message}"
  exit 1
}
