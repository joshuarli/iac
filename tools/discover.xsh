##! The discover scope's effectful replacement drill on threadripper.

use lib.adapters
use lib.adapters.discover
use lib.inventory
use lib.pyjson

const HELP = [
  "usage: discover.xsh [-h] [--drill] [--json] [--root ROOT]",
  "",
  "Discover scope adapter",
  "",
  "options:",
  "  -h, --help   show this help message and exit",
  "  --drill      run the effectful replacement drill on threadripper",
  "  --json       emit stable JSON",
  "  --root ROOT  repository root (default: this checkout)",
  "",
  "examples:",
  "  make discover-drill",
  "  bootstrap/pinned xsh tools/discover.xsh --drill --json",
  "",
  "Read-only acceptance is `iac accept --scope discover`; it never creates a host resource. The --drill command is separate and effectful: on threadripper it creates /home/josh/.work/discover-drill-<nonce> and one wine container, then removes both. Ctrl-C stops the drill and the remote trap removes both.",
]

const TARGET = "threadripper: wine replacement drill (creates and removes a container and directory)"

proc main(...argv: List[Str]) [env, fs, io, process, time, error] {
  var drilling = false
  var json_output = false
  var root = process.script_path()?.resolve()?.parent().parent()
  var index = 0
  while index < argv.len() {
    let word = argv[index]
    index += 1
    if word == "-h" or word == "--help" {
      print (HELP.join("\n"))
      exit 0
    } else if word == "--drill" {
      drilling = true
    } else if word == "--json" {
      json_output = true
    } else if word == "--root" or word.starts_with("--root=") {
      var given = ""
      if word == "--root" {
        if index >= argv.len() or argv[index].starts_with("-") {
          eprint (HELP[0])
          eprint "discover.xsh: error: argument --root: expected one argument"
          exit 2
        }
        given = argv[index]
        index += 1
      } else {
        given = word.byte_slice(7, length: word.byte_len() - 7)
      }
      root = match Path(given).resolve() {
        Ok(found) => found
        Err(error) => {
          eprint f"iac: --root {given}: {error.message}"
          exit 1
        }
      }
    } else {
      eprint (HELP[0])
      eprint f"discover.xsh: error: unrecognized arguments: {word}"
      exit 2
    }
  }
  if !drilling {
    print (HELP.join("\n"))
    exit 0
  }
  let loaded = match inventory.load(root) {
    Ok(found) => found
    Err(error) => {
      eprint f"iac: {error.message}"
      exit 1
    }
  }
  let nonce = hash.sha256(random.bytes(16)?).hex().byte_slice(0, length: 12)
  let outcome = discover.drill(loaded, adapters.remote, nonce)
  if json_output {
    let document: Map[Any] = {ok: outcome.errors.is_empty(), container: outcome.container, health: outcome.health, errors: outcome.errors, target: TARGET}
    print (pyjson.pretty(document)?)
  } else {
    print "discover drill: target threadripper; creates a wine replacement container and /home/josh/.work/discover-drill-<nonce>, removes both on exit"
    for error in outcome.errors {
      eprint f"iac: {error}"
    }
    if outcome.errors.is_empty() {
      print f"discover drill: {outcome.container} healthy"
    }
  }
  exit if outcome.errors.is_empty() { 0 } else { 1 }
}
