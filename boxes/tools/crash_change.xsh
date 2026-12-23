##! Run one lifecycle change and send this process a signal after a named step. KILL allows no cleanup.
##! For tests. Usage: crash_change.xsh ACTION DATA NAME STEP SIGNAL OPERATION
##! Copies are made of and from NAME: the snapshot `saved`, the environment `restored` and six forks.

use engine
use templates

proc die_at(step: Str) -> Result[Unit, Error] {
  if step == args[3] { process.kill(process.current_pid()?, args[4])? }
  Ok()
}

cli main(action: Str, directory: Path, name: Str, _step: Str, _signal: Str, operation: Str) {
  let data = engine.DataDirectory(path: directory, explicit: true)
  let root = process.script_path()?.resolve()?.parent().parent()
  let programs = engine.programs_in(root / ".tools/bin")
  match action {
    "new" => engine.create(data, name, templates.load(root / "templates", "native")?, programs, operation, die_at)?
    "fork" => { let _ = engine.fork(data, name, engine.Numbered(6), true, programs, operation, die_at)? }
    "save" => engine.save(data, name, "saved", true, programs, operation, die_at)?
    "restore" => engine.restore(data, "restored", "saved", true, programs, operation, die_at)?
    "forget" => engine.forget(data, "saved", programs, operation, die_at)?
    "stop" => engine.stop(data, name, programs, operation, die_at)?
    else => engine.remove(data, name, true, programs, operation, die_at)?
  }
}
