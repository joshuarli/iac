##! JSON text as iac writes it to files and output, byte for byte as Python's json.dumps writes it with ensure_ascii: ASCII only, every character outside printable ASCII (DEL included) escaped as \uXXXX. This is the only JSON encoder iac uses for text it writes or hashes.

const HEX = "0123456789abcdef"
const NON_ASCII = rx"[^\x00-\x7e]+"

pure hex_digit(value: Int) -> Str {
  HEX.byte_slice(value % 16, length: 1)
}

pure unit(code: Int) -> Str {
  "\\u" + hex_digit(code / 4096) + hex_digit(code / 256) + hex_digit(code / 16) + hex_digit(code)
}

# The \uXXXX escapes of one run of non-ASCII text, with surrogate pairs above the basic plane.
pure escape_run(chunk: Str) -> Str {
  let data = bytes.from_text(chunk)
  var out = ""
  var index = 0
  while index < data.len() {
    let lead = data.byte_at(index) ?? 0
    var width = 1
    var code = lead
    if lead >= 240 {
      width = 4
      code = lead - 240
    } else if lead >= 224 {
      width = 3
      code = lead - 224
    } else if lead >= 192 {
      width = 2
      code = lead - 192
    }
    for step in range(1, width) {
      code = code * 64 + ((data.byte_at(index + step) ?? 128) - 128)
    }
    index += width
    if code >= 65536 {
      let offset = code - 65536
      out += unit(55296 + offset / 1024) + unit(56320 + offset % 1024)
    } else {
      out += unit(code)
    }
  }
  out
}

## Escape every character of encoded JSON text outside printable ASCII as \uXXXX, with a surrogate pair above U+FFFF.
export pure ascii(text: Str) -> Str {
  var out = ""
  var from = 0
  for found in NON_ASCII.find(text) {
    out += text.byte_slice(from, length: found.start - from) + escape_run(found.text)
    from = found.end
  }
  out + text.byte_slice(from, length: text.byte_len() - from)
}

## JSON indented by two spaces per level, with sorted keys.
export pure pretty(value: Any) -> Result[Str, Error] {
  Ok(ascii(json.encode(value, pretty: true)?))
}

## JSON on one line with sorted keys and no space after "," or ":".
export pure compact(value: Any) -> Result[Str, Error] {
  Ok(ascii(json.encode(value)?))
}

# A JSON value as an object, or null.
pure table_of(value: Any) -> Map[Any]? {
  if value is Map[Any] {
    match value.require(Map[Any]) {
      Ok(found) => {
        return found
      }
      Err(_) => {
        return null
      }
    }
  }
  null
}

## JSON text with ", " between items and ": " after keys, in the value's own key order, as json.dumps writes it with its default separators.
export pure spaced(value: Any) -> Str {
  if let table = table_of(value) {
    let pairs = [f"{ascii(json.encode(key) ?? "")}: {spaced(item)}" for {key, value: item} in table]
    return "{" + pairs.join(", ") + "}"
  }
  match value {
    entries is List[Any] => {
      if !entries.is_empty() {
        return "[" + [spaced(item) for item in entries].join(", ") + "]"
      }
    }
    else => {}
  }
  ascii(json.encode(value) ?? "null")
}
