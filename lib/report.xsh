##! What a command prints and the status it exits with, kept as data until the entry point writes it.

## The lines a command writes to standard output and standard error, and its exit status.
export type Output = {code: Int, out: List[Str], err: List[Str]}

## Output that succeeded with the given lines on standard output.
export pure printed(lines: List[Str]) -> Output {
  Output(code: 0, out: lines, err: [])
}

## Output that failed with the given status and lines on standard error.
export pure refused(code: Int, lines: List[Str]) -> Output {
  Output(code:, out: [], err: lines)
}

## Write the output to the process streams and return its exit status.
export proc emit(output: Output) [io] -> Int {
  for line in output.out {
    print (line)
  }
  for line in output.err {
    eprint (line)
  }
  output.code
}
