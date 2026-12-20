##! Encrypted copies of the state of tools/cloud.xsh. See docs/cloud-engine.md.

use lib.cloud_backup

const USAGE = """usage: cloud_backup.xsh key KEY_FILE
       cloud_backup.xsh save STATE_DIRECTORY DESTINATION PUBLIC_KEY
       cloud_backup.xsh list DESTINATION
       cloud_backup.xsh check DESTINATION
       cloud_backup.xsh restore DESTINATION NAME STATE_DIRECTORY KEY_FILE

  key      make a key pair: write the private key to the new file KEY_FILE, and print the public one
  save     encrypt the state for PUBLIC_KEY on this machine, put that into DESTINATION as a new file, and print its name
  list     print the names of the copies, with the time when the state last changed; the oldest state first
  check    read every copy and compare it with the digest in its name; needs no key
  restore  bring back the copy NAME; refuses if STATE_DIRECTORY has a newer state or one of other resources, and keeps what it replaces
           there under another name

DESTINATION is a directory, or HOST:DIRECTORY on another machine that ssh reaches without a question. Use one for each state
directory. Nothing is ever deleted there. Use the state directory itself only on one machine.
Exit status: 0 success, 1 failure or a damaged copy, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud_backup.xsh -- save .work/cloud backup-host:iac-state age1..."""

proc perform(words: List[Str]) -> Result[Bool, Error] {
  let lock = process.script_path()?.resolve()?.parent().parent() / "bootstrap/rage.lock"
  match words[0] {
    "key" => { print (cloud_backup.new_key(cloud_backup.rage(lock)?, Path(words[1]))?) }
    "save" => { print (cloud_backup.save(cloud_backup.rage(lock)?, Path(words[1]), cloud_backup.destination(words[2])?, words[3])?) }
    "list" => { for name in cloud_backup.list(cloud_backup.destination(words[1])?)? { print $name } }
    "check" => {
      let place = cloud_backup.destination(words[1])?
      let names = cloud_backup.list(place)?
      let wrong = cloud_backup.damaged(place, names)?
      for name in wrong { print f"damaged: {name}" }
      print f"{names.len()} copies, {wrong.len()} damaged"
      return Ok(!names.is_empty() and wrong.is_empty())
    }
    else => {
      let back = cloud_backup.restore(cloud_backup.rage(lock)?, cloud_backup.destination(words[1])?, words[2], Path(words[3]), Path(words[4]))?
      print f"restored {back.state.resources.len()} resources of {back.state.project}. Now plan: it shows what changed since then"
      if back.kept != null { print f"the state that was there is now {back.kept}" }
    }
  }
  Ok(true)
}

let counts: Map[Int] = {key: 2, save: 4, list: 2, check: 2, restore: 5}
if args.is_empty() or args[0] not in counts or args.len() != counts.get(args[0])? {
  eprint (USAGE)
  exit 2
}
match perform(args) {
  Ok(fine) => { exit 1 unless fine }
  Err(failure) => {
    eprint f"cloud-backup: {failure.message}"
    exit 1
  }
}
