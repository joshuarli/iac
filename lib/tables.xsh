##! Decoded JSON and TOML tables as maps a function can take.

## A decoded table as a map; a value that is not a table gives an empty map.
export pure tabled(value: Any) -> Map[Any] {
  let none: Map[Any] = {}
  if value is Map[Any] {
    guard let found = value.require(Map[Any]) else {
      return none
    }
    return found
  }
  none
}

## A decoded table as a map, or null for any other value.
export pure table_of(value: Any) -> Map[Any]? {
  if value is Map[Any] {
    guard let found = value.require(Map[Any]) else {
      return null
    }
    return found
  }
  null
}
