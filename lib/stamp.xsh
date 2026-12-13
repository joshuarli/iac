##! UTC timestamps in the form `2026-11-30T12:00:00Z`.

const SHAPE = rx"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$"

## Whether text has the shape of a timestamp, before its fields are checked.
export pure shaped(text: Str) -> Bool {
  SHAPE.matches(text)
}

## Seconds since the epoch of a well-formed timestamp, or null when its fields are not a real UTC time.
export proc parse(text: Str) [time] -> Int? {
  if !SHAPE.matches(text) {
    return null
  }
  let year = text.byte_slice(0, length: 4).parse_int() ?? 0
  let month = text.byte_slice(5, length: 2).parse_int() ?? 0
  let day = text.byte_slice(8, length: 2).parse_int() ?? 0
  let hour = text.byte_slice(11, length: 2).parse_int() ?? 0
  let minute = text.byte_slice(14, length: 2).parse_int() ?? 0
  let second = text.byte_slice(17, length: 2).parse_int() ?? 0
  if year < 1 or hour > 23 or minute > 59 or second > 59 {
    return null
  }
  match time.from_calendar(year, month, day, hour, minute, second, utc: true) {
    Ok(nanoseconds) => nanoseconds / 1000000000
    Err(_) => null
  }
}

## The timestamp of an instant given in nanoseconds since the epoch.
export proc format(nanoseconds: Int) [time] -> Result[Str, Error] {
  time.format(nanoseconds, "%Y-%m-%dT%H:%M:%SZ", utc: true)
}

## The current time in seconds since the epoch.
export proc now_seconds() [time] -> Int {
  time.now() / 1000
}

## The current time as a timestamp.
export proc now() [time] -> Result[Str, Error] {
  format(time.now() * 1000000)
}
