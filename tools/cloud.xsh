##! Compare Google Cloud resources with a declaration, and change disposable ones to match. An experiment; see docs/cloud-engine.md.

use lib.cloud
use lib.cloud_backup
use lib.cloud_budget
use lib.cloud_google
use lib.cloud_prices
use lib.stamp
use lib.cloud_upload

const USAGE = """usage: cloud.xsh plan DECLARATION STATE_DIRECTORY [DOLLARS HOURS]
       cloud.xsh settle|abandon|adopt|show DECLARATION STATE_DIRECTORY
       cloud.xsh apply DECLARATION STATE_DIRECTORY PLAN
       cloud.xsh upload|remove DECLARATION ARCHIVE
       cloud.xsh costs [--json] [--month YYYY-MM]
       cloud.xsh costs reconcile
       cloud.xsh budget status
       cloud.xsh budget initialize --confirmed-no-prior-commitments
       cloud.xsh budget restore FILE --confirmed-reconciled
       cloud.xsh budget backup FILE PUBLIC_KEY
       cloud.xsh budget open FILE KEY_FILE OUTPUT
       cloud.xsh budget credit WHO DOLLARS EXPIRES SOURCE

  plan    show what would change and what everything declared costs at list prices, save that plan in the state directory, and print
          its digest; with DOLLARS and HOURS, refuse if everything would cost more than that in that time; also refuse if
          the price of something is not known
  apply   carry out exactly the plan with the digest PLAN; refuses if anything has changed since, or if the budget in
          inventory/cloud/budget.toml does not allow what it can cost
  settle  find out what became of an interrupted change, and finish it
  abandon give up an interrupted change that can no longer be settled, after you have looked at what it left in Google
          Cloud. What is known of it is kept in the state directory; changes nothing in Google Cloud
  adopt   record declared resources that were not made here, or that replaced recorded ones, if they are as declared;
          prints what Google reports that the declaration leaves open; changes nothing in Google Cloud
  show    print the recorded state
  upload  put the .tar.gz archive of a disk image into the bucket that the declaration names, making that if needed, and print
          what the image's declaration needs; Cloud Storage deletes the archive some time after a day
  remove  delete that archive from the bucket, and then the bucket; both commands can be repeated after an interruption
  costs   print what a month costs by the prices that were read, the most that it can still cost, and what Google has reported,
          for this month or another one; with --json, in billionths of a dollar. Asks Google nothing
  costs reconcile
          ask Google which of the things that cost money are gone, so that they no longer count, and read what it has charged
          if budget.toml names the export of billing data; changes nothing in Google Cloud
  budget status
          print how much may still be planned, and what is missing before anything can be made
  budget initialize --confirmed-no-prior-commitments
          create an empty ledger only after checking all accounts for prior commitments and charges
  budget backup FILE PUBLIC_KEY
          encrypt the current ledger to a new file with the pinned rage
  budget open FILE KEY_FILE OUTPUT
          decrypt a copy to a new private file for reconciliation
  budget restore FILE --confirmed-reconciled
          install the reviewed ledger only when no ledger exists
  budget credit
          record the credit that WHO sees in Google's console now, the day such as 2027-01-31 on which it EXPIRES, and
          where it was seen

Only resources named iac-trial-... can be changed, and in the project of boxes its instance, disks and SSH rule, which
lib/cloud.xsh lists by exact name. Buckets and images have to be named iac-trial-.... Access comes from GOOGLE_OAUTH_ACCESS_TOKEN if it is set,
and else from the sign-in for the declared project; see tools/cloud_login.xsh.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/cloud.xsh -- plan tests/fixtures/cloud/trial.toml .work/cloud"""

proc nothing(step: Str) [env, fs, process, error] -> Result[Unit, Error] {
  Ok()
}

proc carry(action: Str, root: Path, schema: Map[Any], wanted: cloud.Declaration, source: Path) -> Result[Unit, Error] {
  let place = wanted.upload
  if place == null { return Err(cloud.CloudError.Invalid("the declaration has no [upload]")) }
  let world = cloud_upload.World(ask: cloud_google.ask, put: cloud_google.put, after: nothing)
  let archive = cloud_upload.measured(source, nothing)?
  let ledger = cloud_budget.place()?
  if action == "remove" {
    cloud_upload.remove(world, wanted.project, place, archive)?
    cloud_budget.release_archive(ledger, wanted, stamp.now_seconds())?
    print f"{wanted.project} has no bucket {place.bucket} in Cloud Storage, so nothing of {source} is left there"
    return Ok()
  }
  cloud_upload.within_costs(place, archive)?
  cloud_budget.admit_archive(schema, root, ledger, wanted, stamp.now_seconds())?
  let there = cloud_upload.upload(world, wanted.project, place, archive)?
  print f"uploaded at {cloud.text(there.get("timeCreated") ?? null)}; Cloud Storage deletes it some time after a day, so make the image within one"
  print "declare the image with these two lines, the first beside kind and the second under its fields:"
  print f"archive = {{bytes = {archive.size}, md5 = \"{archive.md5}\"}}"
  print f"rawDisk = {{source = \"{cloud_upload.address(place, archive)}\"}}"
  Ok()
}

# Stopping an instance is the one change that must not be missed, whatever else went wrong.
proc tell_what_is_off(world: cloud.World, directory: Path, project: Str) {
  match cloud.left_off(world, directory, project) {
    Ok(lines) => { for line in lines { eprint (line) } }
    Err(failure) => { eprint f"whether an instance is off now is not known: {failure.message}" }
  }
}

proc perform(action: Str, schema: Map[Any], wanted: cloud.Declaration, directory: Path) -> Result[Unit, Error] {
  let world = cloud.World(call: if action in ["apply", "settle"] { cloud_google.call } else { cloud_google.look }, pause: cloud_google.pause, uptime: cloud_google.uptime, after: nothing, admit: cloud_budget.admit)
  match action {
    "plan" => {
      # This follows from the declaration alone, so it can refuse before Google is asked.
      let most = if args.len() == 5 { cloud_prices.limit(args[3], args[4])? } else { null }
      let cost = cloud_prices.checked(cloud_prices.estimate(schema, wanted), most)?
      let state = cloud.load(directory, wanted.project)?
      let found = cloud.plan(schema, wanted, state, cloud.observe(world, wanted, state)?)?
      print (cloud.render(found))
      print (if found.later.is_empty() { cost } else { cloud_prices.checked(cloud_prices.estimate(schema, wanted, found.later), most)? })
      if cloud.size(found) > 0 { print f"plan {cloud.save_plan(directory, {...found, limit: most})?}" }
    }
    "apply" => {
      let reviewed = cloud.saved_plan(directory, args[3])?
      # The prices known here, or the declaration, can have changed since.
      let _ = cloud_prices.checked(cloud_prices.estimate(schema, wanted, reviewed.later), reviewed.limit)?
      let outcome = cloud.apply(world, schema, wanted, directory, reviewed)
      if outcome is Err(_) { tell_what_is_off(world, directory, wanted.project) }
      outcome?
      print f"{cloud.size(reviewed)} changes made"
    }
    "adopt" => { print (cloud.render_adopted(cloud.adopt(world, schema, wanted, directory)?)) }
    "settle" => {
      let outcome = cloud.settle(world, schema, directory, wanted.project)
      if let Ok(done) = outcome { print (if done == null { "nothing was interrupted" } else { f"finished the interrupted change: {cloud.named(done)}" }) }
      tell_what_is_off(world, directory, wanted.project)
      let _ = outcome?
    }
    "abandon" => {
      let given_up = cloud.abandon(world, directory, wanted.project)?
      let step = given_up.intent.step
      print f"gave up: {step.action} {step.kind} {step.name}; {if given_up.found == "" { "nothing has that name now" } else { f"the one there now has the ID {given_up.found}" }}. Plan again"
    }
    else => { print (json.encode(cloud.load(directory, wanted.project)?, pretty: true)?) }
  }
  Ok()
}

# Ask Google about every lease that is open. One that cannot be asked about goes on counting, and does not keep the others from being asked about.
proc reconciled(ledger: Path) -> Result[Bool, Error] {
  var whole = true
  let open = [lease for lease in cloud_budget.load(ledger)?.leases if lease.released == null and lease.provider == cloud_budget.GOOGLE]
  if open.is_empty() { print "nothing is open" }
  var tokens: Map[Str] = {}
  for lease in open {
    let outcome = try {
      if lease.project not in tokens { tokens[lease.project] = cloud_google.access_token(lease.project)? }
      env ({GOOGLE_OAUTH_ACCESS_TOKEN: tokens.get(lease.project)?}) { cloud_budget.reconcile(cloud_google.look, ledger, lease, stamp.now_seconds())? }?
    }
    match outcome {
      Ok(line) => { print (line) }
      Err(failure) => {
        whole = false
        eprint f"{lease.kind} {lease.name}: {failure.message}"
      }
    }
  }
  Ok(whole)
}

# Read what Google has charged in the last month, which can still change, and in this one.
proc read_reports(ledger: Path, table: Str) -> Result[Unit, Error] {
  let now = stamp.now_seconds()
  let month = cloud_budget.month_of(now)
  let token = cloud_google.access_token(table.split(".")[0])?
  for each in [cloud_budget.month_of(cloud_budget.start_of(month) - 1), month] {
    let asked = cloud_budget.question(table, each)?
    let reply = env ({GOOGLE_OAUTH_ACCESS_TOKEN: token}) { cloud_google.query(asked.url, asked.body)? }?
    let found = cloud_budget.answered(each, reply, now)?
    if found == null { print f"{each}: Google has reported nothing yet" } else {
      cloud_budget.record_report(ledger, found)?
      print f"{each}: read what Google has reported"
    }
  }
  Ok()
}

proc money(words: List[Str]) -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let ledger = cloud_budget.place()?
  if words == ["budget", "initialize", "--confirmed-no-prior-commitments"] { return cloud_budget.initialize(ledger) }
  if words.len() == 4 and words[..2] == ["budget", "restore"] and words[3] == "--confirmed-reconciled" { return cloud_budget.restore(ledger, Path(words[2])) }
  if words.len() == 4 and words[..2] == ["budget", "backup"] { return cloud_budget.backup(ledger, Path(words[2]), words[3], cloud_backup.rage(root / "bootstrap/rage.lock")?) }
  if words.len() == 5 and words[..2] == ["budget", "open"] { return cloud_budget.open_backup(Path(words[2]), Path(words[4]), Path(words[3]), cloud_backup.rage(root / "bootstrap/rage.lock")?) }
  let now = stamp.now_seconds()
  if words[..2] == ["budget", "credit"] {
    let nanos = cloud_prices.limit(words[3], "1")?.nanos
    return cloud_budget.record_credit(ledger, cloud_budget.Credit(provider: cloud_budget.GOOGLE, plan: null, who: words[2], recorded: now, nanos:, expires: cloud_budget.end_of_day(words[4]), source: words[5]))
  }
  let policy = cloud_budget.policy_of(root, json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?)?
  if words == ["costs", "reconcile"] {
    let whole = reconciled(ledger)?
    if policy.export != "" { read_reports(ledger, policy.export)? }
    if !whole { fail "not everything could be asked about; what could not still counts" }
    return Ok()
  }
  let month = if "--month" in words { words[-1] } else { cloud_budget.month_of(now) }
  let found = cloud_budget.costs(policy, cloud_budget.load(ledger)?, month, now)
  print (if "--json" in words { json.encode(found, pretty: true)? } else if words[0] == "budget" { cloud_budget.render_status(found, now) } else { cloud_budget.render(found, now) })
  Ok()
}

pure is_about_money(words: List[Str]) -> Bool {
  if words == ["budget", "initialize", "--confirmed-no-prior-commitments"] { return true }
  if words.len() == 4 and words[..2] == ["budget", "restore"] and words[3] == "--confirmed-reconciled" { return true }
  if words.len() == 4 and words[..2] == ["budget", "backup"] { return true }
  if words.len() == 5 and words[..2] == ["budget", "open"] { return true }
  if words in [["costs"], ["costs", "--json"], ["costs", "reconcile"], ["budget", "status"]] { return true }
  if words.len() == 6 and words[..2] == ["budget", "credit"] { return true }
  words.len() in [3, 4] and cloud_budget.is_month(words[-1]) and words[..-1] in [["costs", "--month"], ["costs", "--json", "--month"]]
}

if is_about_money(args) {
  if let Err(failure) = money(args) {
    eprint f"cloud: {failure.message}"
    exit 1
  }
  exit 0
}
if args.is_empty() or args[0] not in ["plan", "apply", "settle", "abandon", "adopt", "show", "upload", "remove"] or args.len() not in (if args[0] == "apply" { [4] } else if args[0] == "plan" { [3, 5] } else { [3] }) {
  eprint (USAGE)
  exit 2
}
# The commands that can change the state, after which a copy of it is saved.
const CHANGING = ["apply", "settle", "abandon", "adopt"]

# Save a copy of the state where the state directory's setting says, if the command changed the state.
proc backed_up(root: Path, directory: Path, before: Str) -> Result[Unit, Error] {
  let after = cloud_backup.kept(root / "bootstrap/rage.lock", directory, before)?
  if after.name != null { print f"saved a copy of the state: {after.name}" }
  if after.changed and after.name == null { eprint f"the state in {directory} is not backed up; see tools/cloud_backup.xsh enable" }
  Ok()
}

proc with_access() -> Result[Unit, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let wanted = cloud.declared(schema, Path(args[1]).read_text()?)?
  if args[0] == "show" { return perform(args[0], schema, wanted, Path(args[2])) }
  let changing = args[0] in CHANGING
  let before = if changing { cloud_backup.digest(Path(args[2]))? } else { "" }
  let outcome = env ({GOOGLE_OAUTH_ACCESS_TOKEN: cloud_google.access_token(wanted.project)?}) {
    if args[0] in ["upload", "remove"] { carry(args[0], root, schema, wanted, Path(args[2])) } else { perform(args[0], schema, wanted, Path(args[2])) }
  }?
  if changing {
    if let Err(failure) = backed_up(root, Path(args[2]), before) {
      let again = f"Save one with: bootstrap/pinned xsh tools/cloud_backup.xsh -- save {args[2]}"
      if outcome is Ok(_) { fail f"the change was made, but the copy of the state was not saved: {failure.message}. {again}" }
      eprint f"cloud: the state changed, but its copy was not saved: {failure.message}. {again}"
    }
  }
  outcome
}

if let Err(failure) = with_access() {
  eprint f"cloud: {failure.message}"
  exit 1
}
