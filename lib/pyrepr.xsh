##! The text Python's repr gives a decoded JSON value, for messages that quote what a host reported.

use check
use tables

## The repr of a decoded JSON value: None, True, quoted strings, lists and dicts in insertion order.
export pure show(value: Any) -> Str {
  match value {
    items is List[Any] => "[" + [show(item) for item in items].join(", ") + "]"
    table_raw is Map[Any] => {
      let table = tables.tabled(table_raw)
      "{" + [check.quote(key) + ": " + show(check.optional(table, key)) for key in table.keys()].join(", ") + "}"
    }
    else => check.repr(value)
  }
}
