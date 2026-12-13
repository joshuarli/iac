##! Shell-style name patterns: `*`, `?`, `[...]` and `[!...]`; a `[` without a closing `]` matches itself.

const OPEN = 91
const CLOSE = 93
const STAR = 42
const QUERY = 63
const BANG = 33

pure literal(text: Str) -> Str {
  var out = text.replace("\\", with: "\\\\")
  for special in [".", "^", "$", "+", "{", "}", "(", ")", "|", "]"] {
    out = out.replace(special, with: "\\" + special)
  }
  out
}

pure byte(pattern: Str, index: Int) -> Int {
  pattern.byte_at(index) ?? 0
}

# The regular expression body that matches what a pattern matches.
pure translate(pattern: Str) -> Str {
  var out = ""
  var pending = 0
  var index = 0
  let total = pattern.byte_len()
  while index < total {
    let current = byte(pattern, index)
    if current == STAR or current == QUERY or current == OPEN {
      out += literal(pattern.byte_slice(pending, length: index - pending))
      if current == STAR {
        out += ".*"
        index += 1
      } else if current == QUERY {
        out += "."
        index += 1
      } else {
        var end = index + 1
        if byte(pattern, end) == BANG {
          end += 1
        }
        if byte(pattern, end) == CLOSE {
          end += 1
        }
        while end < total and byte(pattern, end) != CLOSE {
          end += 1
        }
        if end >= total {
          out += "\\["
          index += 1
        } else {
          var members = pattern.byte_slice(index + 1, length: end - index - 1).replace("\\", with: "\\\\")
          if members.starts_with("!") {
            members = "^" + members.byte_slice(1, length: members.byte_len() - 1)
          } else if members.starts_with("^") or members.starts_with("[") {
            members = "\\" + members
          }
          out += "[" + members + "]"
          index = end + 1
        }
      }
      pending = index
    } else {
      index += 1
    }
  }
  out + literal(pattern.byte_slice(pending, length: total - pending))
}

## Whether a name matches a pattern, with case significant.
export pure case(name: Str, pattern: Str) -> Bool {
  match regex.compile("^(?s:" + translate(pattern) + ")$") {
    Ok(compiled) => compiled.matches(name)
    Err(_) => false
  }
}
