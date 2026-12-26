##! The end of an instance that AWS keeps to by itself: a schedule that ends it once, and then deletes itself.
##! https://docs.aws.amazon.com/scheduler/latest/UserGuide/managing-schedule-delete.html

use aws_api
use aws_xml
use stamp

## The role that a schedule ends instances with.
export const ROLE = "iac-compute-end"
const GROUP = "default"
const PREFIX = "iac-"
const TARGET = "arn:aws:scheduler:::aws-sdk:ec2:terminateInstances"
const AT = rx"^at[(]([0-9T:-]{19})[)]$"
const PAGES = 100

pure address(lease: Str) -> Str {
  f"/schedules/{PREFIX}{lease}"
}

# The scheduler refuses a change without one of these, although its reference calls it optional.
proc token() -> Result[Str, Error] {
  Ok(random.bytes(16)?.hex())
}

pure input(id: Str) -> Str {
  json.encode({InstanceIds: [id]}) ?? ""
}

proc sent(place: aws_api.Place, what: Str, method: Str, lease: Str, id: Str, ends: Int) {
  let body: Map[Any] = {
    ClientToken: token()?, GroupName: GROUP, ScheduleExpression: f"at({time.format_ms(ends * 1000, "%Y-%m-%dT%H:%M:%S", utc: true)?})", ScheduleExpressionTimezone: "UTC",
    FlexibleTimeWindow: {Mode: "OFF"}, ActionAfterCompletion: "DELETE", State: "ENABLED",
    Target: {
      Arn: TARGET, RoleArn: f"arn:aws:iam::{place.access.account}:role/{ROLE}", Input: input(id), RetryPolicy: {MaximumRetryAttempts: 185, MaximumEventAgeInSeconds: 86400},
    },
  }
  let _ = aws_api.rest(place, .Scheduler, what, method, address(lease), {}, body)?
  Ok()
}

## Let AWS end an instance at a time, in seconds since 1970. There may be a schedule for its lease already.
export proc put(place: aws_api.Place, lease: Str, id: Str, ends: Int) -> Result[Unit, Error] {
  match sent(place, "CreateSchedule", "POST", lease, id, ends) {
    Ok(_) => Ok()
    Err(failure) => if aws_api.code_of(failure) == "ConflictException" { sent(place, "UpdateSchedule", "PUT", lease, id, ends) } else { Err(failure) }
  }
}

## The same for an instance that should have one. It is changed first, because an account near its limit may still do that when it can make none.
export proc move(place: aws_api.Place, lease: Str, id: Str, ends: Int) -> Result[Unit, Error] {
  match sent(place, "UpdateSchedule", "PUT", lease, id, ends) {
    Ok(_) => Ok()
    Err(failure) => if aws_api.code_of(failure) == "ResourceNotFoundException" { put(place, lease, id, ends) } else { Err(failure) }
  }
}

## Delete the schedule of a lease, if there is one.
export proc drop(place: aws_api.Place, lease: Str) -> Result[Unit, Error] {
  match aws_api.rest(place, .Scheduler, "DeleteSchedule", "DELETE", address(lease), {clientToken: token()?, groupName: GROUP}, null) {
    Ok(_) => Ok()
    Err(failure) => if aws_api.code_of(failure) == "ResourceNotFoundException" { Ok() } else { Err(failure) }
  }
}

## When AWS will end an instance, or null if it will not.
export proc ending(place: aws_api.Place, lease: Str, id: Str) -> Result[Int?, Error] {
  match aws_api.rest(place, .Scheduler, "GetSchedule", "GET", address(lease), {groupName: GROUP}, null) {
    Ok(found) => {
      let expression = aws_xml.text_at(found, "ScheduleExpression")
      let holds = aws_xml.text_at(found, "State") == "ENABLED" and aws_xml.text_at(found, "Target/Input") == input(id) and AT.matches(expression)
      if holds { Ok(stamp.parse(f"{expression.byte_slice(3, length: 19)}Z")) } else { Ok(null) }
    }
    Err(failure) => if aws_api.code_of(failure) == "ResourceNotFoundException" { Ok(null) } else { Err(failure) }
  }
}

## The leases that have a schedule.
export proc leases(place: aws_api.Place) -> Result[List[Str], Error] {
  var found = []
  var asked: Map[Str] = {ScheduleGroup: GROUP, NamePrefix: PREFIX, MaxResults: "100"}
  for _ in range(PAGES) {
    let page = aws_api.rest(place, .Scheduler, "ListSchedules", "GET", "/schedules", asked, null)?
    found += [aws_xml.text_at(item, "Name").byte_slice(PREFIX.byte_len()) for item in aws_xml.list_at(page, "Schedules")]
    let next = aws_xml.text_at(page, "NextToken")
    return Ok(found) when next == ""
    asked = asked.set("NextToken", next)
  }
  Err(aws_api.AwsError.Unsure(f"scheduler ListSchedules in {place.region}: the list does not end"))
}
