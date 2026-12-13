##! Operator lifecycle commands addressed by workload id.

use check
use inventory
use records

const TARGET = rx"^([a-z][a-z0-9-]*)(:([a-z][a-z0-9-]*))?$"

## A refusal the operator can fix; usage marks a wrong invocation (exit 2).
export error OperateError = Refused(usage: Bool, message: Str)

## A refusal of the command's state.
export pure refused(message: Str) -> OperateError {
  OperateError.Refused(usage: false, message:)
}

## A refusal of the invocation.
export pure misused(message: Str) -> OperateError {
  OperateError.Refused(usage: true, message:)
}

## Resolve WORKLOAD or WORKLOAD:ENVIRONMENT to its workload record; a workload with one environment needs no name.
export proc resolve(root: Path, inv: inventory.Inventory, spec: Str) [fs, error] -> Result[records.Workload, OperateError] {
  if !TARGET.matches(spec) {
    return Err(misused(f"{check.quote(spec)} is not WORKLOAD or WORKLOAD:ENVIRONMENT"))
  }
  let colon = spec.find(":")
  let workload = if colon == null { spec } else { spec.byte_slice(0, length: colon ?? 0) }
  var environment = if colon == null { "" } else { spec.byte_slice((colon ?? 0) + 1, length: spec.byte_len() - (colon ?? 0) - 1) }
  if colon == null {
    let names = match records.workload_environments(root, workload) {
      Ok(found) => found
      Err(error) => {
        return Err(refused(error.message))
      }
    }
    if names.len() != 1 {
      let choices = [f"{workload}:{name}" for name in names].join(", ")
      return Err(misused(f"{workload} has several environments; name one of {choices}"))
    }
    environment = names[0]
  }
  match records.load_workload(root, workload, environment, inv) {
    Ok(found) => Ok(found)
    Err(error) => Err(refused(error.message))
  }
}
