##! Located validation of decoded TOML records: every failure names its file and location.

## A record that breaks its schema, with the file and location it was read from.
export error RecordError = Invalid(file: Str, location: Str, detail: Str, message: Str)

## Build the error for one location of one file.
export pure invalid(file: Str, location: Str, detail: Str) -> RecordError {
  RecordError.Invalid(file:, location:, detail:, message: f"{file}: {location}: {detail}")
}

## Quote a string for a message: in single quotes, or in double quotes when it holds a ' and no ", escaping backslashes, newlines, tabs, carriage returns and a single quote inside single quotes.
export pure quote(text: Str) -> Str {
  let double = "'" in text and "\"" not in text
  let escaped = text.replace("\\", with: "\\\\").replace("\n", with: "\\n").replace("\t", with: "\\t").replace("\r", with: "\\r")
  if double { f"\"{escaped}\"" } else { "'" + escaped.replace("'", with: "\\'") + "'" }
}

## Pad text on the right with spaces to a width in characters; longer text is unchanged.
export pure pad(text: Str, width: Int) -> Str {
  var out = text
  var count = text.count_chars()
  while count < width {
    out += " "
    count += 1
  }
  out
}

## Read a document as a table.
export pure table(value: Any, file: Str, location: Str, detail = "expected a table") -> Result[Map[Any], RecordError] {
  if value is Map[Any] {
    guard let found = value.require(Map[Any]) else {
      return Err(invalid(file, location, detail))
    }
    return Ok(found)
  }
  Err(invalid(file, location, detail))
}

## Read an array.
export pure array(value: Any, file: Str, location: Str, detail: Str) -> Result[List[Any], RecordError] {
  match value {
    found is List[Any] => Ok(found)
    else => Err(invalid(file, location, detail))
  }
}

## Read a required key of a table.
export pure required(raw: Map[Any], key: Str, location: Str, file: Str) -> Result[Any, RecordError] {
  if key not in raw.keys() {
    return Err(invalid(file, f"{location}.{key}", "missing required field"))
  }
  Ok(raw.get(key) ?? null)
}

## Read an optional key of a table, or null.
export pure optional(raw: Map[Any], key: Str) -> Any {
  raw.get(key) ?? null
}

## Whether a table declares a key.
export pure has(raw: Map[Any], key: Str) -> Bool {
  key in raw.keys()
}

## Refuse any key outside the allowed set.
export pure known(raw: Map[Any], allowed: List[Str], location: Str, file: Str) -> Result[Unit, RecordError] {
  for key in raw.keys() {
    if key not in allowed {
      return Err(invalid(file, f"{location}.{key}", "unknown key"))
    }
  }
  Ok()
}

## Read a non-empty string.
export pure string(value: Any, location: Str, file: Str) -> Result[Str, RecordError] {
  match value {
    text is Str => if text == "" { Err(invalid(file, location, "expected a non-empty string")) } else { Ok(text) }
    else => Err(invalid(file, location, "expected a non-empty string"))
  }
}

## Read a boolean.
export pure boolean(value: Any, location: Str, file: Str) -> Result[Bool, RecordError] {
  match value {
    flag is Bool => Ok(flag)
    else => Err(invalid(file, location, "expected a boolean"))
  }
}

## Read an integer; booleans are not integers.
export pure integer(value: Any, location: Str, file: Str, detail = "expected an integer") -> Result[Int, RecordError] {
  match value {
    number is Int => Ok(number)
    else => Err(invalid(file, location, detail))
  }
}

## Check the schema key and that no other top-level key appears.
export pure schema(data: Map[Any], allowed: List[Str], file: Str, version = 1) -> Result[Unit, RecordError] {
  for key in data.keys() {
    if key != "schema" and key not in allowed {
      return Err(invalid(file, key, "unknown top-level key"))
    }
  }
  if !has(data, "schema") {
    return Err(invalid(file, "schema", "missing required field"))
  }
  let found = integer(optional(data, "schema"), "schema", file)?
  if found != version {
    return Err(invalid(file, "schema", f"unsupported schema {found}"))
  }
  Ok()
}

## The strerror part of a host error: "Is a directory" from "PATH: Is a directory (os error 21)".
export pure os_detail(message: Str) -> Str {
  var detail = message
  let colon = detail.find(": ")
  if colon != null {
    detail = detail.byte_slice(colon + 2, length: detail.byte_len() - colon - 2)
  }
  let suffix = detail.find(" (os error ")
  if suffix != null {
    detail = detail.byte_slice(0, length: suffix)
  }
  detail
}

## Read and decode a TOML file, locating syntax errors.
export proc read_toml(source: Path, file: Str) [fs, error] -> Result[Map[Any], RecordError] {
  if !(source.exists() ?? false) {
    return Err(invalid(file, "file", "missing"))
  }
  guard let raw = source.read_bytes() else { |error|
    return Err(invalid(file, "file", os_detail(error.message)))
  }
  guard let text = raw.utf8() else {
    return Err(invalid(file, "file", "not UTF-8"))
  }
  let decoded = toml.decode(text)
  let data = match decoded {
    Ok(found) => found
    Err(CodecError.Syntax {line, column, message, ..}) => {
      if line != null and column != null {
        return Err(invalid(file, f"line {line}, column {column}", f"invalid TOML: {message}"))
      }
      return Err(invalid(file, "invalid TOML", message))
    }
    Err(error) => {
      return Err(invalid(file, "invalid TOML", error.message))
    }
  }
  Ok(table(data, file, "document")?)
}

## A decoded scalar as messages show it: a quoted string, True or False, an integer, None for null, anything else as JSON.
export pure repr(value: Any) -> Str {
  match value {
    text is Str => quote(text)
    flag is Bool => if flag { "True" } else { "False" }
    number is Int => f"{number}"
    else => if value == null { "None" } else { json.encode(value) ?? "?" }
  }
}

## A decoded scalar as text: a string unquoted, anything else as repr shows it.
export pure python_str(value: Any) -> Str {
  match value {
    text is Str => text
    else => repr(value)
  }
}

## Read a UTF-8 text file, naming a missing, unreadable or undecodable file.
export proc read_text(source: Path, file: Str) [fs, error] -> Result[Str, RecordError] {
  if !(source.exists() ?? false) {
    return Err(invalid(file, "file", "missing"))
  }
  guard let raw = source.read_bytes() else { |error|
    return Err(invalid(file, "file", os_detail(error.message)))
  }
  guard let text = raw.utf8() else {
    return Err(invalid(file, "file", "not UTF-8"))
  }
  Ok(text)
}
