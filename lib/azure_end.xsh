##! The end that Azure itself gives a machine, whether or not this computer runs. Azure then releases the processor, and only the disk still costs.
##!
##! An auto-shutdown knows a time of the day, not a day, and a change in the last half hour before it counts only from the next day on:
##! https://learn.microsoft.com/en-us/azure/virtual-machines/auto-shutdown-vm
##! So it is only the net under a new machine, which Azure makes together with it. The end itself is a scheduled action, which has a date:
##! https://learn.microsoft.com/en-us/rest/api/computeschedule/scheduled-actions/virtual-machines-submit-deallocate
##!
##! Azure cannot list scheduled actions, so each is noted in a tag of the machine's group: when it ends the machine, and its ID, or a question mark
##! as long as Azure's answer is not known.

use aws_xml
use azure_api
use azure_deploy
use stamp

const NOTE = "iac-end-"
const UNKNOWN = "?"
const SCHEDULE = "Microsoft.DevTestLab/schedules"
const MACHINE = "Microsoft.Compute/virtualMachines"
const PENDING = ["PendingScheduling", "Scheduled", "PendingExecution", "Executing"]
const DAY = 86400
const SECOND = 1000000000
# Azure takes a new time only if it is more than half an hour ahead.
const SOONEST_NET = 2700
const LATEST_NET = 82800
## How far ahead an end may be, in seconds: https://pkg.go.dev/github.com/Azure/azure-sdk-for-go/sdk/resourcemanager/computeschedule/armcomputeschedule
export const LONGEST = 14 * DAY

# One end that was asked for. `tag` is where it is noted, and `id` what Azure calls it, or empty if nobody knows.
type Noted = {tag: Str, at: Int, id: Str}
# The ends that Azure still has, and those of which nobody knows whether it does.
type Ends = {pending: List[Noted], unknown: List[Noted], over: List[Noted]}

pure schedule_name(machine: Str) -> Str {
  f"shutdown-computevm-{machine}"
}

proc clock(at: Int) -> Result[Str, Error] {
  time.format_ms(at * 1000, "%H%M", utc: true)
}

## The net under a machine that is to end at `last`, as a part of what is made with it. A lease of more than a day has it a day ahead, and one that
## ends soon after its end.
export proc net_under(access: azure_api.Access, group: Str, machine: Str, region: Str, last: Int, now: Int) -> Result[Map[Any], Error] {
  let id = azure_deploy.id(access, group, MACHINE, machine)
  let ahead = last - now
  let at = now + (if ahead < SOONEST_NET { SOONEST_NET } else if ahead > LATEST_NET { LATEST_NET } else { ahead })
  # Only whole minutes can be said, and it must not be early.
  Ok(azure_deploy.resource(SCHEDULE, schedule_name(machine), region, "lease", [id], {properties: net_fields(id, clock(at + 59)?, "Enabled")}))
}

pure net_fields(machine: Str, at: Str, status: Str) -> Map[Any] {
  {
    status: status, taskType: "ComputeVmShutdownTask", dailyRecurrence: {time: at}, timeZoneId: "UTC", targetResourceId: machine,
    notificationSettings: {status: "Disabled"},
  }
}

pure noted(tags: Any) -> List[Noted] {
  guard let all = tags.require(Map[Str]) else { return [] }
  collect {
    for {key, value} in all {
      continue unless key.starts_with(NOTE)
      let words = [@value.split(" "), UNKNOWN]
      yield Noted(tag: key, at: words[0].parse_int() ?? 0, id: if words[1] == UNKNOWN { "" } else { words[1] })
    }
  }
}

proc note(place: azure_api.Place, group: Str, operation: Str, tags: Map[Str]) {
  let path = f"{azure_api.group_path(place.access, group)}/providers/Microsoft.Resources/tags/default"
  let _ = azure_api.begin(place, f"noting the end of {group}", "PATCH", path, body: {operation: operation, properties: {tags: tags}})?
}

pure trace(group: Str, at: Int) -> Str {
  azure_api.id_of(f"{group} {at}")
}

proc act(place: azure_api.Place, region: Str, what: Str, action: Str, body: Map[Any], again = true) -> Result[List[Any], Error] {
  let path = f"/subscriptions/{place.access.subscription}/providers/Microsoft.ComputeSchedule/locations/{region}/{action}"
  Ok(aws_xml.list_at(azure_api.decoded(what, azure_api.begin(place, what, "POST", path, body:, again:)?.body)?, "results"))
}

# What Azure has of the ends that are noted.
proc seen(place: azure_api.Place, region: Str, group: Str, tags: Any, now: Int) -> Result[Ends, Error] {
  let all = noted(tags)
  let asked = [one for one in all if one.id != ""]
  let answers = if asked.is_empty() { [] } else {
    act(place, region, f"reading when {group} ends", "virtualMachinesGetOperationStatus", {operationIds: [one.id for one in asked], correlationid: trace(group, now)})?
  }
  let waiting = [aws_xml.text_at(answer, "operation/operationId") for answer in answers if aws_xml.text_at(answer, "operation/state") in PENDING]
  Ok(Ends(
    pending: [one for one in asked if one.id in waiting], unknown: [one for one in all if one.id == "" and one.at > now],
    over: [one for one in all if (one.id != "" and one.id not in waiting) or (one.id == "" and one.at <= now)],
  ))
}

proc net_of(place: azure_api.Place, group: Str, machine: Str) -> Result[Any, Error] {
  azure_api.look(place, f"reading the auto-shutdown of {group}", azure_deploy.id(place.access, group, SCHEDULE, schedule_name(machine)))
}

# When a time of the day comes next, or null if it is off.
proc next_net(found: Any, now: Int) -> Int? {
  let at = aws_xml.text_at(found, "properties/dailyRecurrence/time")
  return null when aws_xml.text_at(found, "properties/status") != "Enabled" or at.byte_len() != 4
  let today = now / DAY * DAY + (at.byte_slice(0, length: 2).parse_int() ?? 0) * 3600 + (at.byte_slice(2).parse_int() ?? 0) * 60
  if today > now { today } else { today + DAY }
}

## When Azure will end a machine at the earliest, or null if it will not. `tags` are those of its group.
export proc earliest(place: azure_api.Place, region: Str, group: Str, machine: Str, tags: Any, now: Int) -> Result[Int?, Error] {
  let found = seen(place, region, group, tags, now)?
  let shutdown = next_net(net_of(place, group, machine)?, now)
  let all = [@[one.at for one in [@found.pending, @found.unknown]], @if shutdown == null { [] } else { [shutdown] }] |> sort
  Ok(if all.is_empty() { null } else { all[0] })
}

# Ask for one more end. The question mark is written first, so that no end is forgotten that Azure may have.
proc submit(place: azure_api.Place, region: Str, group: Str, machine: Str, at: Int) {
  let what = f"asking Azure to end {group}"
  let tag = f"{NOTE}{random.bytes(4)?.hex()}"
  note(place, group, "Merge", {[tag]: f"{at} {UNKNOWN}"})
  let body: Map[Any] = {
    schedule: {deadline: stamp.format(at * SECOND)?, timezone: "UTC", deadlineType: "InitiateAt"}, executionParameters: {retryPolicy: {retryCount: 3, retryWindowInMinutes: 60}},
    resources: {ids: [azure_deploy.id(place.access, group, MACHINE, machine)]}, correlationid: trace(group, at),
  }
  # Asking twice would make two ends, one of which nobody knows.
  let answers = act(place, region, what, "virtualMachinesSubmitDeallocate", body, again: false) ?? { |failure|
    if failure is azure_api.AzureError.Refused { note(place, group, "Delete", {[tag]: f"{at} {UNKNOWN}"}) }
    return Err(failure)
  }
  return Err(azure_api.AzureError.Unsure(f"{what}: the answer says nothing about it")) when answers.is_empty()
  let answer = answers[0]
  let code = aws_xml.text_at(answer, "errorCode")
  let id = aws_xml.text_at(answer, "operation/operationId")
  if code != "" or id == "" {
    note(place, group, "Delete", {[tag]: f"{at} {UNKNOWN}"})
    return Err(azure_api.AzureError.Refused(f"{what}: {code}: {aws_xml.text_at(answer, "errorDetails")}", codes: [code], status: 0, doubt: false))
  }
  note(place, group, "Merge", {[tag]: f"{at} {id}"})
}

## Let Azure end a machine at a time, and at no other. The new end is there before an old one is taken away, so that at no moment there is none.
export proc put(place: azure_api.Place, region: Str, group: Str, machine: Str, at: Int, now: Int) -> Result[Unit, Error] {
  let there = azure_api.read(place, f"reading {group}", azure_api.group_path(place.access, group))?
  let found = seen(place, region, group, aws_xml.at(there, "tags"), now)?
  submit(place, region, group, machine, at) unless at in [one.at for one in found.pending]
  let shutdown = net_of(place, group, machine)?
  if aws_xml.text_at(shutdown, "properties/status") == "Enabled" {
    let id = azure_deploy.id(place.access, group, MACHINE, machine)
    let fields: Map[Any] = {location: region, tags: {[azure_api.TAG]: "lease"}, properties: net_fields(id, aws_xml.text_at(shutdown, "properties/dailyRecurrence/time"), "Disabled")}
    let _ = azure_api.change(place, f"switching off the auto-shutdown of {group}", "PUT", azure_deploy.id(place.access, group, SCHEDULE, schedule_name(machine)), body: fields)?
  }
  let old = [one for one in found.pending if one.at != at]
  if !old.is_empty() {
    let what = f"taking back an earlier end of {group}"
    for answer in act(place, region, what, "virtualMachinesCancelOperations", {operationIds: [one.id for one in old], correlationid: trace(group, now)})? {
      let state = aws_xml.text_at(answer, "operation/state")
      return Err(azure_api.AzureError.Unsure(f"{what}: Azure says {aws_xml.text_at(answer, "errorCode")} {state}")) when state in PENDING or aws_xml.text_at(answer, "errorCode") != ""
    }
  }
  let done = [@old, @found.over]
  if !done.is_empty() { note(place, group, "Delete", {[one.tag]: if one.id == "" { f"{one.at} {UNKNOWN}" } else { f"{one.at} {one.id}" } for one in done}) }
  let early = [one.at for one in found.unknown if one.at < at] |> sort
  return Err(azure_api.AzureError.Invalid(f"Azure may still end {group} at {stamp.format(early[0] * SECOND)?}: its answer to that request was lost, and what has no ID cannot be taken back")) unless early.is_empty()
}
