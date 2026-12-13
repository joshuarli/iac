##! Check the toolchain: print the XSH runtime and jaq versions, or one diagnostic naming the unsupported tool.

use lib.prereqs

proc main(...argv: List[Str]) [io, process, error] {
  match prereqs.report() {
    Ok(line) => print $line
    Err(failure) => {
      eprint f"check-prereqs: {failure.message}"
      exit 1
    }
  }
}
