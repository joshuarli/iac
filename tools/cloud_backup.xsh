##! Encrypted copies of the state of tools/cloud.xsh. See docs/cloud-engine.md.

use lib.cloud_backup
use lib.cloud_budget

const USAGE = """usage: cloud_backup.xsh key KEY_FILE
       cloud_backup.xsh enable STATE_DIRECTORY DESTINATION PUBLIC_KEY
       cloud_backup.xsh save STATE_DIRECTORY [DESTINATION PUBLIC_KEY]
       cloud_backup.xsh enable-ledger DESTINATION PUBLIC_KEY
       cloud_backup.xsh save-ledger [DESTINATION PUBLIC_KEY]
       cloud_backup.xsh restore-ledger DESTINATION NAME RECOVERY_DIRECTORY KEY_FILE
       cloud_backup.xsh list DESTINATION
       cloud_backup.xsh check DESTINATION
       cloud_backup.xsh restore DESTINATION NAME STATE_DIRECTORY KEY_FILE

  enable-ledger   save the shared budget now if present and after commands that change it
  save-ledger     encrypt the shared budget ledger and verify the saved copy
  restore-ledger  recover a ledger into a directory without a ledger, for offline reconciliation
  key      make a key pair: write the private key to the new file KEY_FILE, and print the public one
  enable   check that DESTINATION can be reached, write it and PUBLIC_KEY into STATE_DIRECTORY, and save a first copy if there is
           a state; from then on tools/cloud.xsh saves a copy after every command that changes the state
  save     encrypt the state for PUBLIC_KEY on this machine, put that into DESTINATION as a new file, and print its name;
           without them, use those that enable wrote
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
    "enable" => {
      let directory = Path(words[1])
      cloud_backup.enable(directory, words[2], words[3])?
      if cloud_backup.digest(directory)? == "" { print "there is no state yet; the first change saves a copy" } else {
        print (cloud_backup.save(cloud_backup.rage(lock)?, directory, cloud_backup.destination(words[2])?, words[3])?)
      }
    }
    "save" => {
      let directory = Path(words[1])
      let wanted = if words.len() == 4 { cloud_backup.Setting(destination: words[2], public_key: words[3]) } else { cloud_backup.setting(directory)? }
      if wanted == null { return Err(cloud_backup.BackupError.Invalid(f"nothing says where copies of {directory} go; use enable, or give DESTINATION and PUBLIC_KEY")) }
      print (cloud_backup.save(cloud_backup.rage(lock)?, directory, cloud_backup.destination(wanted.destination)?, wanted.public_key)?)
    }
    "enable-ledger" | "save-ledger" => {
      let directory = cloud_budget.place()?
      let wanted = if words.len() == 3 { cloud_backup.Setting(destination: words[1], public_key: words[2]) } else { cloud_backup.setting(directory)? }
      if wanted == null { fail "use enable-ledger or supply DESTINATION and PUBLIC_KEY" }
      if words[0] == "enable-ledger" {
        cloud_backup.enable(directory, wanted.destination, wanted.public_key)?
        if cloud_backup.digest(directory, ledger: true)? == "" {
          print "there is no ledger yet; the first change saves a copy"
          return Ok(true)
        }
      }
      print (cloud_backup.save_ledger(cloud_backup.rage(lock)?, directory, cloud_backup.destination(wanted.destination)?, wanted.public_key)?)
    }
    "restore-ledger" => {
      cloud_backup.restore_ledger(cloud_backup.rage(lock)?, cloud_backup.destination(words[1])?, words[2], Path(words[3]), Path(words[4]))?
      print "Recovered the budget. Reconcile open leases and charges before admitting new work."
    }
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

let counts: Map[List[Int]] = {key: [2], enable: [4], save: [2, 4], list: [2], check: [2], restore: [5], "enable-ledger": [3], "save-ledger": [1, 3], "restore-ledger": [5]}
if args.is_empty() or args[0] not in counts or args.len() not in counts.get(args[0])? {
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
