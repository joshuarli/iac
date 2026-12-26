##! Count a declaration against a budget at a given time, for a test that lets several processes do so at once.
##! usage: reserve.xsh DECLARATION LEDGER STATE_DIRECTORY SECONDS HOURS

use lib.cloud
use lib.cloud_budget

proc perform() -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent().parent()
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let wanted = cloud.declared(schema, Path(args[0]).read_text()?)?
  let due = [cloud.Billable(resource: item, why: cloud.Adds) for item in wanted.resources]
  cloud_budget.reserve(root, Path(args[1]), Path(args[2]), wanted.project, due, args[4].parse_int()?, args[3].parse_int()?)
}

if let Err(failure) = perform() {
  eprint (failure.message)
  exit 1
}
