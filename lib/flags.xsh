##! Command-line values as the Python tools tested them: an empty value counts as absent.

## Whether an option was given with a non-empty value.
export pure given(value: Str?) -> Bool {
  value != null and value != ""
}
