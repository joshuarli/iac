##! Read the small part of XML that EC2, STS and IAM answer with: elements, text and the five named entities. Anything else is refused, so that an
##! answer which is not one of theirs is never half understood.

use stamp

## What is not such an answer.
export error XmlError = Malformed

# An element that is open. `fields` are its children by name, and `items` those of a list.
type Open = {name: Str, fields: Map[Any], items: List[Any], text: Str}

const TOKEN = rx"<[^>]*>|[^<]+"
const DECLARATION = rx"^<[?]xml [^<>]*[?]>$"
const START = rx"""^<[A-Za-z_][A-Za-z0-9_.-]*(\s+[A-Za-z_][A-Za-z0-9_.:-]*="[^"<&]*")*\s*/?>$"""
const NAME = rx"^</?[A-Za-z_][A-Za-z0-9_.-]*"
const END = rx"^</[A-Za-z_][A-Za-z0-9_.-]*\s*>$"
const REFERENCE = rx"&[^;&]*;?"
const ENTITIES: Map[Str] = {"&lt;": "<", "&gt;": ">", "&amp;": "&", "&quot;": "\"", "&apos;": "'", "&#xD;": "\r", "&#13;": "\r", "&#xA;": "\n", "&#10;": "\n", "&#39;": "'", "&#34;": "\""}
# What the elements of a list are called: by EC2, and by STS and IAM.
const ITEMS = ["item", "member"]
const DEPTH = 40

pure wrong(message: Str) -> XmlError {
  .Malformed(f"not an answer of AWS's: {message}")
}

pure plain(raw: Str) -> Result[Str, XmlError] {
  return Ok(raw) when "&" not in raw
  var out = ""
  var done = 0
  for found in REFERENCE.find(raw) {
    guard let value = ENTITIES.get(found.text) else { return Err(wrong("it has an entity that is not known here")) }
    out += raw.byte_slice(done, length: found.start - done) + value
    done = found.end
  }
  Ok(out + raw.byte_slice(done))
}

pure opened(name: Str) -> Open {
  Open(name:, fields: {}, items: [], text: "")
}

# What an element holds: a list, its children by name, or its text.
pure value_of(element: Open) -> Result[Any, XmlError] {
  return Err(wrong(f"{element.name} is a list and something else")) unless element.fields.is_empty() or element.items.is_empty()
  return Ok(plain(element.text)?) when element.fields.is_empty() and element.items.is_empty()
  return Err(wrong(f"{element.name} has text between its elements")) when element.text.trim() != ""
  Ok(if element.items.is_empty() { element.fields } else { element.items })
}

pure joined(parent: Open, name: Str, value: Any) -> Result[Open, XmlError] {
  return Ok({...parent, items: parent.items + [value]}) when name in ITEMS
  return Err(wrong(f"{parent.name} has {name} twice")) when name in parent.fields
  Ok({...parent, fields: parent.fields.set(name, value)})
}

## The root of an answer: a map with its name and what it holds. An element is a list if its children are called `item` or `member`, a map if they have other
## names, and otherwise its text. So an empty list is an empty text, which `list_at` takes for what it is.
export pure read(document: Str) -> Result[Map[Any], XmlError] {
  let tokens = TOKEN.find(document)
  var length = 0
  var above: List[Open] = []
  var current = opened("")
  for index, token in tokens {
    length += token.text.byte_len()
    let piece = token.text
    if !piece.starts_with("<") {
      return Err(wrong("it has text outside its root")) when above.is_empty() and piece.trim() != ""
      current = {...current, text: current.text + piece}
    } else if index == 0 and DECLARATION.matches(piece) {
      continue
    } else if END.matches(piece) {
      return Err(wrong(f"{piece} ends nothing")) when above.is_empty() or NAME.find(piece)[0].text != f"</{current.name}"
      let value = value_of(current)?
      current = joined(above[-1], current.name, value)?
      above = above[0..above.len() - 1]
    } else if START.matches(piece) {
      return Err(wrong("it has two roots")) when above.is_empty() and !current.fields.is_empty()
      return Err(wrong("it is too deep")) when above.len() >= DEPTH
      let name = NAME.find(piece)[0].text.byte_slice(1)
      if piece.ends_with("/>") {
        current = joined(current, name, "")?
      } else {
        above += [current]
        current = opened(name)
      }
    } else {
      return Err(wrong("it has markup that is not known here"))
    }
  }
  # A "<" without its ">" is in no token.
  return Err(wrong("it is not whole")) when length != document.byte_len() or !above.is_empty() or current.fields.is_empty()
  Ok(current.fields)
}

pure step(value: Any, name: Str) -> Any {
  if let fields is Map[Any] = value { fields.get(name) ?? null } else { null }
}

## What a value holds at a path such as `state/name`, or null.
export pure at(value: Any, path: Str) -> Any {
  path.split("/") |> fold(value) { |found, name| step(found, name) }
}

## The text at a path, or an empty one.
export pure text_at(value: Any, path: Str) -> Str {
  if let found is Str = at(value, path) { found } else { "" }
}

## The list at a path, or an empty one.
export pure list_at(value: Any, path: Str) -> List[Any] {
  if let found is List[Any] = at(value, path) { found } else { [] }
}

## The whole number at a path, or zero.
export pure number_at(value: Any, path: Str) -> Int {
  text_at(value, path).parse_int() ?? 0
}

## The time at a path, in seconds since 1970, or zero.
export proc seconds_at(value: Any, path: Str) [time] -> Int {
  stamp.parse(text_at(value, path).split(".")[0].replace("Z", with: "") + "Z") ?? 0
}

## The value of a resource's tag, or an empty text.
export pure tag_at(value: Any, name: Str) -> Str {
  for tag in list_at(value, "tagSet") { return text_at(tag, "value") when text_at(tag, "key") == name }
  ""
}

## Whether a path holds `true`.
export pure flag_at(value: Any, path: Str) -> Bool {
  text_at(value, path) == "true"
}
