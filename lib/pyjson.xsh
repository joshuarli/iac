##! JSON text as Python's `json.dumps` writes it: sorted keys and ASCII only.

const HEX = "0123456789abcdef"
const NON_ASCII = rx"[^\x00-\x7f]+"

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

## Escape every non-ASCII character of encoded JSON text, as Python's default `ensure_ascii` does.
export pure ascii(text: Str) -> Str {
  var out = ""
  var from = 0
  for found in NON_ASCII.find(text) {
    out += text.byte_slice(from, length: found.start - from) + escape_run(found.text)
    from = found.end
  }
  out + text.byte_slice(from, length: text.byte_len() - from)
}

## Indented JSON with sorted keys, equal to `json.dumps(value, indent=2, sort_keys=True)`.
export pure pretty(value: Any) -> Result[Str, Error] {
  Ok(ascii(json.encode(value, pretty: true)?))
}

## Compact JSON with sorted keys, equal to `json.dumps(value, sort_keys=True, separators=(",", ":"))`.
export pure compact(value: Any) -> Result[Str, Error] {
  Ok(ascii(json.encode(value)?))
}
