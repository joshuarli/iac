use lifecycle
use pyjson

type Context = {core_dir: Path, file: Path, name: Str, temp_root: Path, xsh_bin: Path}

# A document with ASCII, DEL, two-byte, three-byte and astral characters in keys and values, and every escape JSON needs.
pure corpus() -> Map[Any] {
  let nested: List[Any] = [3]
  let listed: List[Any] = [1, "two", nested]
  var out: Map[Any] = {plain: "ascii only", n: 3, t: true, z: null, list: listed, del: "a\u{7f}b", emoji: "\u{1f600} ok", edge: "\u{7f}\u{80}\u{ffff}\u{10ffff}", quote: "q\"b\\s\n\t\u{1}"}
  out["caf\u{e9}"] = "caf\u{e9}"
  out["\u{65e5}\u{672c}"] = "\u{8a9e}"
  out
}

const COMPACT = r"""{"caf\u00e9":"caf\u00e9","del":"a\u007fb","edge":"\u007f\u0080\uffff\udbff\udfff","emoji":"\ud83d\ude00 ok","list":[1,"two",[3]],"n":3,"plain":"ascii only","quote":"q\"b\\s\n\t\u0001","t":true,"z":null,"\u65e5\u672c":"\u8a9e"}"""

const PRETTY = r"""{
  "caf\u00e9": "caf\u00e9",
  "del": "a\u007fb",
  "edge": "\u007f\u0080\uffff\udbff\udfff",
  "emoji": "\ud83d\ude00 ok",
  "list": [
    1,
    "two",
    [
      3
    ]
  ],
  "n": 3,
  "plain": "ascii only",
  "quote": "q\"b\\s\n\t\u0001",
  "t": true,
  "z": null,
  "\u65e5\u672c": "\u8a9e"
}"""

test every_json_writer_escapes_as_python_does {
  let document = corpus()
  assert pyjson.compact(document)? == COMPACT
  assert pyjson.pretty(document)? == PRETTY
  assert lifecycle.compact(document)? == COMPACT + "\n"
  assert lifecycle.pretty(document)? == PRETTY + "\n"
  assert pyjson.ascii("\u{7f}") == "\\u007f"
}

test ascii_input_passes_through_unchanged {
  let inner: Map[Any] = {c: "d"}
  let items: List[Any] = [1, 2, inner]
  let document: Map[Any] = {a: "plain text", b: items}
  assert pyjson.compact(document)? == "{\"a\":\"plain text\",\"b\":[1,2,{\"c\":\"d\"}]}"
  assert lifecycle.compact(document)? == pyjson.compact(document)? + "\n"
}
