##! Kill the cloud engine at every step of real changes, and check that it recovers. Makes and deletes iac-trial resources.
##! Usage: GOOGLE_OAUTH_ACCESS_TOKEN=... bootstrap/pinned xsh tools/cloud_drill.xsh -- WORK_DIRECTORY [instance]
##! With `instance` it also makes, replaces and deletes a virtual machine and its disk, which costs money.

use lib.cloud
use lib.cloud_google

type At = {schema: Map[Any], work: Path, sources: List[Path]}

proc no_stop(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

# Ask the kernel to end this process, which allows no cleanup.
proc die(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  if args.len() == 4 and step == args[3] { process.kill(process.current_pid()?, "KILL")? }
  Ok()
}

proc world(after: cloud.AfterStep) -> cloud.World {
  cloud.World(call: cloud_google.call, pause: cloud_google.pause, uptime: cloud_google.uptime, after:)
}

proc schema_of(root: Path) -> Result[Map[Any], Error] {
  json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])
}

proc declared(schema: Map[Any], source: Path) -> Result[cloud.Declaration, Error] {
  cloud.declared(schema, source.read_text()?)
}

proc planned(at: At, source: Path) -> Result[cloud.Plan, Error] {
  let wanted = declared(at.schema, source)?
  let state = cloud.load(at.work / "state", wanted.project)?
  Ok(cloud.plan(at.schema, wanted, state, cloud.observe(world(no_stop), wanted, state)?)?)
}

# Let another process make the next change and die at a step, or at a moment while its request is on its way.
proc interrupted(at: At, source: Path, step: Str) -> Result[Unit, Error] {
  let script = process.script_path()?.resolve()?
  let state = at.work / "state"
  let runner = script.parent().parent() / "bootstrap/pinned"
  if step != "midway" {
    let out = run.capture --text sh $runner xsh $script -- crash $state $source $step
    if out.status.ok { fail f"nothing died at {step}: {out.stdout}{out.stderr}" }
    return Ok()
  }
  let watch = r"""sh "$0" xsh "$1" -- crash "$2" "$3" never & p=$!
while ! grep -q '"request"' "$2/state.json" 2>/dev/null; do kill -0 $p || exit 1; sleep 0.01; done
sleep 0.15; kill -KILL $p; wait $p; exit 0"""
  let out = run.capture --text sh -c $watch $runner $script $state $source
  if !out.status.ok { fail f"the change ended before it could be killed: {out.stdout}{out.stderr}" }
  Ok()
}

proc drill(at: At, step: Str) -> Result[Int, Error] {
  var killed = 0
  for source in at.sources {
    while true {
      let before = planned(at, source)?
      if before.steps.is_empty() { break }
      interrupted(at, source, step)?
      killed += 1
      let project = declared(at.schema, source)?.project
      let pending = cloud.load(at.work / "state", project)?.intent != null
      if pending != (step != "recorded") { fail f"after dying at {step}, an unfinished change was {if pending { "" } else { "not " }}recorded" }
      let _ = cloud.settle(world(no_stop), at.schema, at.work / "state", project)?
      let after = planned(at, source)?
      if after.steps.len() != before.steps.len() - 1 { fail f"after dying at {step}, {before.steps.len()} changes became {after.steps.len()}" }
      if !after.drift.is_empty() { fail f"after dying at {step}: {cloud.render(after)}" }
      print f"{step}: {before.steps[0].action} {before.steps[0].kind} killed and settled"
    }
  }
  Ok(killed)
}

proc perform() -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let schema = schema_of(root)?
  if args[0] == "crash" {
    let directory = Path(args[1])
    let wanted = declared(schema, Path(args[2]))?
    let state = cloud.load(directory, wanted.project)?
    return cloud.apply(world(die), schema, wanted, directory, cloud.plan(schema, wanted, state, cloud.observe(world(no_stop), wanted, state)?)?)
  }
  let work = Path(args[0])
  work.mkdir(parents: true)?
  let fixture = root / "tests/fixtures/cloud" / (if args.len() == 2 { "trial-instance.toml" } else { "trial.toml" })
  let made = fixture.read_text()?
  let changed = if args.len() == 2 { made.replace("e2-micro", with: "e2-small").replace("purpose = \"drill\"", with: "purpose = \"drilled\"") } else { made.replace("REGIONAL", with: "GLOBAL").replace("\"22\"", with: "\"22\", \"2222\"") }
  # What keeps an instance from being replaced is switched on, and off again, before it is replaced.
  let held = if args.len() == 2 { [made.replace("autoDelete = false", with: "autoDelete = true").replace("deletionProtection = false", with: "deletionProtection = true"), made] } else { [] }
  let project = declared(schema, fixture)?.project
  var sources: List[Path] = []
  for index, body in [made] + held + [changed, f"project = \"{project}\"\nresources = []\n"] {
    let source = work / f"{index}.toml"
    source.write(body)?
    sources += [source]
  }
  let at = At(schema:, work:, sources:)
  var killed = 0
  for step in cloud.STEPS + ["midway"] { killed += drill(at, step)? }
  print f"{killed} changes killed, all settled; nothing is left"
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
