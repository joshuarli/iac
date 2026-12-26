##! Compare what the cloud engine plans with what OpenTofu and Terraform plan, for the cases in tests/fixtures/cloud/compare.
##!
##! usage: cloud_compare.xsh
##!
##! It downloads the programs once, by the digests in tools/cloud_compare.lock.toml. The comparison itself stays on this machine: the
##! programs read from a pretended Google on 127.0.0.1, and their way to anything else is blocked.

use lib.cloud
use lib.files
use tests.support.cloud_compare
use tests.support.fake_google

type Pins = {provider: Str, archives: List[cloud_compare.Archive]}
# Who makes a program, and the name that the provider goes by in their registry.
type Maker = {name: Str, executable: Str, registry: Str}
const OPENTOFU = Maker(name: "opentofu", executable: "tofu", registry: "registry.opentofu.org")
const TERRAFORM = Maker(name: "terraform", executable: "terraform", registry: "registry.terraform.io")
# A program to compare with: its executable, the directory in which it was set up, one for its sockets, and the state in which every case begins.
type Program = {executable: Path, home: Path, sockets: Path, state: Map[Any]}
# What a program plans: the outcomes, and what the resources will have. Nothing, if it refuses.
type Planned = {outcomes: Map[cloud_compare.Outcome], foreseen: Map[cloud_compare.Foreseen]}
# What the engine plans, and what Google has once it has done that, by the paths in live.json.
type Done = {outcomes: Map[cloud_compare.Outcome], left: Map[Map[Any]]}
type Ran = {ok: Bool, stdout: Str, stderr: Str}
type Places = {work: Path, cache: Path, sockets: Path, port: Int}
# Everything that a case is compared with.
type Bench = {places: Places, schema: Map[Any], version: Str, base: Str, live: Map[Map[Any]], opentofu: Program, terraform: Program}

const PROJECT = "trial-project"
const REQUEST_BYTES = 65536

# Answer reads from DIRECTORY/CASE/live.json for the address /CASE/..., one at a time, and note in DIRECTORY/CASE/refused whatever else is asked.
proc serve(directory: Path) -> Result[Unit, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  (directory / "port.new").write(f"{listener.port}")?
  (directory / "port.new").rename(to: directory / "port")?
  while true {
    # Nobody is left who could end this if the comparison was killed.
    let connection = listener.accept(timeout: 15m)?
    # A connection that its maker gives up is no reason to stop.
    if let Err(failure) = answer(connection, directory) { eprint f"cloud_compare: {failure.message}" }
    connection.close()
  }
  Ok()
}

proc answer(connection: TcpConnection, directory: Path) -> Result[Unit, Error] {
  var request = b""
  while "\r\n\r\n" not in (request.utf8() ?? "") and request.len() < REQUEST_BYTES {
    let piece = connection.recv(REQUEST_BYTES, timeout: 5s)?
    if piece.len() == 0 { return Ok() }
    request = bytes.concat([request, piece])
  }
  let words = request.utf8()?.split("\r\n")[0].split(" ")
  let parts = words[1].split("?")[0].split("/")
  let place = directory / parts[1]
  let target = parts[2..].join("/").split(f"projects/{PROJECT}/")[-1]
  let live = json.decode((place / "live.json").read_text()?)?.require(Map[Any])?
  if words[0] == "GET" and target in live { return reply(connection, "200 OK", json.encode(live.get(target)?)?) }
  if words[0] != "GET" {
    let notes = place / "refused"
    notes.write((if notes.exists()? { notes.read_text()? } else { "" }) + f"{words[0]} {words[1]}\n")?
    return reply(connection, "403 Forbidden", json.encode({error: {code: 403, message: "only reading is allowed here"}})?)
  }
  reply(connection, "404 Not Found", json.encode({error: {code: 404, message: f"{target} was not found"}})?)
}

proc reply(connection: TcpConnection, status: Str, body: Str) -> Result[Unit, Error] {
  connection.send(bytes.from_text(f"HTTP/1.1 {status}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 5s)?
  Ok()
}

# Unpack an archive, downloaded if it is not there yet. What is kept is the archive, and it is compared with its digest each time.
proc unpack(pin: cloud_compare.Archive, cache: Path, place: Path) -> Result[Unit, Error] {
  cache.mkdir(parents: true)?
  let kept = cache / f"{pin.sha256}.archive"
  if !kept.exists()? {
    eprint f"cloud_compare: downloading {pin.url}"
    let part = cache / f"{pin.sha256}.part"
    let _ = net.download({url: pin.url, dest: part, timeout: 600s, redirects: 5, max_body_bytes: pin.size, overwrite: true, fail_status: true})?
    let _ = cloud_compare.verified(pin, part)?
    part.rename(to: kept)?
  }
  let body = cloud_compare.verified(pin, kept)?
  if pin.url.ends_with(".zip") { archive.extract(body, place, .Zip)? } else { archive.extract(body, place, .Tar, compression: .Gzip)? }
  Ok()
}

proc platform() -> Result[Str, Error] {
  let machine = run.text uname -sm ?
  match machine.trim() {
    "Darwin arm64" => Ok("darwin_arm64")
    "Linux x86_64" => Ok("linux_amd64")
    "Linux aarch64" | "Linux arm64" => Ok("linux_arm64")
    other => { fail f"nothing is pinned for {other}" }
  }
}

# Run a program in a directory with nothing of this user's: no sign-in, no settings, and no way out but to this machine.
proc program(one: Program, place: Path, argv: List[Str]) -> Result[Ran, Error] {
  let blocked = "http://127.0.0.1:9"
  let settings = [
    f"HOME={one.home}", "PATH=/usr/bin:/bin", f"TMPDIR={one.sockets}", f"TF_CLI_CONFIG_FILE={one.home / "settings.tfrc"}", f"TF_DATA_DIR={one.home / "data"}",
    "TF_IN_AUTOMATION=1", "CHECKPOINT_DISABLE=1", f"HTTPS_PROXY={blocked}", f"HTTP_PROXY={blocked}", "NO_PROXY=127.0.0.1",
  ]
  let out = run.capture --text env -i @settings ${one.executable} f"-chdir={place}" @argv
  Ok(Ran(ok: out.status.ok, stdout: out.stdout, stderr: out.stderr))
}

proc write_json(target: Path, value: Any) -> Result[Unit, Error] {
  target.write(json.encode(value, pretty: true)?)?
  Ok()
}

# The configuration in which a declaration stands: which provider, and where its Google is.
# The provider asks the last of these addresses for service accounts.
pure provider(version: Str, port: Int, case: Str) -> Map[Any] {
  let google = f"http://127.0.0.1:{port}/{case}"
  {
    terraform: {required_providers: {google: {source: "hashicorp/google", version: f"= {version}"}}},
    provider: {google: {
      project: PROJECT, access_token: "none", add_terraform_attribution_label: false, compute_custom_endpoint: f"{google}/compute/v1/",
      iam_beta_custom_endpoint: f"{google}/v1/",
    }},
  }
}

proc succeeded(one: Program, place: Path, argv: List[Str]) -> Result[Str, Error] {
  let ran = program(one, place, argv)?
  if !ran.ok { fail f"{one.executable.name()} {argv.join(" ")} in {place}:\n{ran.stdout}{ran.stderr}" }
  Ok(ran.stdout)
}

# Set a program up with its own build of the provider, and take over everything that the pretended Google has at the beginning.
proc ready(pins: Pins, maker: Maker, places: Places, beginning: cloud.Declaration) -> Result[Program, Error] {
  let home = places.work / maker.name
  home.mkdir()?
  let here = platform()?
  let found = [pin for wanted in [maker.name, f"{maker.name}-google"] for pin in pins.archives if pin.name == wanted and pin.platform == here]
  if found.len() != 2 { fail f"{maker.name} and its provider are not pinned for {here}" }
  unpack(found[0], places.cache, home / "program")?
  let mirror = home / "providers" / maker.registry / "hashicorp/google" / pins.provider
  mirror.mkdir(parents: true)?
  unpack(found[1], places.cache, mirror / here)?
  (home / "settings.tfrc").write(f"provider_installation {{\n  filesystem_mirror {{\n    path = \"{home / "providers"}\"\n  }}\n}}\n")?
  let begun = Program(executable: home / "program" / maker.executable, home:, sockets: places.sockets, state: {})
  write_json(home / "provider.tf.json", provider(pins.provider, places.port, "beginning"))?
  write_json(home / "main.tf.json", cloud_compare.configuration(beginning, true)?)?
  let _ = succeeded(begun, home, ["init", "-input=false", "-no-color"])?
  let _ = succeeded(begun, home, ["apply", "-input=false", "-no-color", "-auto-approve"])?
  Ok({...begun, state: cloud_compare.remembering(json.decode((home / "terraform.tfstate").read_text()?)?.require(Map[Any])?, beginning)})
}

# What a program plans in a case.
proc judgement(bench: Bench, one: Program, case: cloud_compare.Case, place: Path, wanted: cloud.Declaration) -> Result[Planned, Error] {
  let here = place / one.home.name()
  here.mkdir()?
  write_json(here / "provider.tf.json", provider(bench.version, bench.places.port, place.name()))?
  write_json(here / "main.tf.json", cloud_compare.configuration(wanted, false)?)?
  write_json(here / "terraform.tfstate", cloud_compare.forgetting(one.state, case.created + case.unrecorded))?
  (one.home / ".terraform.lock.hcl").copy(to: here / ".terraform.lock.hcl")?
  let ran = program(one, here, ["plan", "-input=false", "-json", "-out=saved"])?
  if !ran.ok { return Ok(Planned(outcomes: cloud_compare.diagnosed(ran.stdout)?, foreseen: {})) }
  let plan = json.decode(succeeded(one, here, ["show", "-json", "saved"])?)?.require(Map[Any])?
  Ok(Planned(outcomes: cloud_compare.planned(bench.schema, plan)?, foreseen: cloud_compare.foreseen(plan)))
}

# Let the pretended Google of the tests have what is live, and the archives that the declared images are made from.
proc pretend(live: Map[Map[Any]], wanted: cloud.Declaration) -> Result[Unit, Error] {
  var resources: Map[Map[Any]] = {}
  var accounts: Map[Map[Any]] = {}
  for {key: name, value: fields} in live {
    if name.starts_with("serviceAccounts/") { accounts[name.split("/")[1]] = fields } else { resources[f"projects/{PROJECT}/{name}"] = fields }
  }
  var archives: Map[Map[Any]] = {}
  for item in wanted.resources {
    if item.kind != cloud.Image { continue }
    let made = item.archive
    archives[cloud.text(cloud.object(item.fields.get("rawDisk") ?? null).get("source") ?? null)] = if made == null { {} } else { {size: f"{made.bytes}", md5Hash: made.md5} }
  }
  let place = Path(env.get(fake_google.VARIABLE)?)
  place.mkdir(parents: true)?
  write_json(place / "accounts", accounts)?
  write_json(place / "archives", archives)?
  fake_google.know(fake_google.Known(resources:, operations: [], seen: {}, next: 100))
}

proc pause(ms: Int) [env, fs, time, error] -> Result[Unit, Error] { Ok() }
proc after(step: Str) [env, fs, process, error] -> Result[Unit, Error] { Ok() }

# What the engine plans in a case, from a state that it has recorded itself by adopting the beginning, and what it then does.
proc engine(bench: Bench, case: cloud_compare.Case, place: Path, live: Map[Map[Any]], wanted: cloud.Declaration) -> Result[Done, Error] {
  let world = cloud.World(call: fake_google.call, pause:, uptime: fake_google.uptime, after:, admit: fake_google.admit)
  let before = cloud_compare.declared(bench.schema, bench.base, case, true)?
  let directory = place / "engine"
  env ({IAC_FAKE_GOOGLE: place / "google"}) {
    pretend(bench.live, wanted)?
    let _ = cloud.adopt(world, bench.schema, before, directory)?
    pretend(live, wanted)?
    let state = cloud.load(directory, PROJECT)?
    match cloud.plan(bench.schema, wanted, state, cloud.observe(world, wanted, state)?) {
      Ok(found) => {
        if fake_google.writes()? != 0 { fail f"{case.name}: the engine's plan changed something" }
        cloud.apply(world, bench.schema, wanted, directory, found)?
        Done(outcomes: cloud_compare.steps(found), left: fake_google.known()?.resources)
      }
      Err(failure) => Done(outcomes: cloud_compare.refusals(failure.message)?, left: {})
    }
  }
}

# Whether a resource is made or changed, so that its values can be compared.
pure changes(outcome: cloud_compare.Outcome) -> Bool {
  match outcome {
    cloud_compare.Create | cloud_compare.Update(_) | cloud_compare.Replace(_) => true
    else => false
  }
}

proc compared(bench: Bench, case: cloud_compare.Case) -> Result[List[cloud_compare.Verdict], Error] {
  let place = bench.places.work / "cases" / case.name.replace(" ", with: "-")
  place.mkdir()?
  let beginning = cloud.declared(bench.schema, bench.base)?
  var live = bench.live
  for name in case.created + case.gone { live = live.remove(cloud_compare.place(beginning, name)?) }
  for deed in case.deeds {
    var now = live.get(cloud_compare.place(beginning, deed.resource)?)?
    for {key: field, value: inner} in deed.fields { now = now.set(field, inner) }
    live = live.set(cloud_compare.place(beginning, deed.resource)?, now)
  }
  write_json(place / "live.json", live)?
  let wanted = cloud_compare.declared(bench.schema, bench.base, case, false)?
  let ours = engine(bench, case, place, live, wanted)?
  let theirs = [judgement(bench, one, case, place, wanted)? for one in [bench.opentofu, bench.terraform]]
  if (place / "refused").exists()? { fail f"{case.name}: a plan asked for something else:\n{(place / "refused").read_text()?}" }
  var verdicts: List[cloud_compare.Verdict] = []
  for item in beginning.resources {
    let name = f"{item.kind}/{item.name}"
    let plans = [ours.outcomes.get(name) ?? .Nothing, theirs[0].outcomes.get(name) ?? .Nothing, theirs[1].outcomes.get(name) ?? .Nothing]
    var apart: List[Str] = []
    for index, maker in [OPENTOFU, TERRAFORM] {
      if !changes(plans[0]) or !changes(plans[index + 1]) { continue }
      let left = ours.left.get(f"projects/{PROJECT}/{cloud_compare.place(wanted, name)?}")?
      for declared in wanted.resources { if declared.kind == item.kind and declared.name == item.name { apart += [f"{problem} as {maker.name} plans" for problem in cloud_compare.apart(declared, left, theirs[index].foreseen.get(name)?)] } }
    }
    verdicts += [cloud_compare.Verdict(case: case.name, resource: name, engine: plans[0], opentofu: plans[1], terraform: plans[2], apart:)]
  }
  Ok(verdicts)
}

proc compare(root: Path) -> Result[Unit, Error] {
  let place = root / ".work/cloud-compare"
  place.mkdir(parents: true)?
  let _held = fs.lock(place / "lock")?
  let work = place / "run"
  work.remove()?
  (work / "cases/beginning").mkdir(parents: true)?
  let fixtures = root / "tests/fixtures/cloud/compare"
  let table = cloud_compare.table((fixtures / "cases.toml").read_text()?, (fixtures / "differences.toml").read_text()?)?
  let base = (fixtures / "declared.toml").read_text()?
  let live = json.decode((fixtures / "live.json").read_text()?)?.require(Map[Map[Any]])?
  write_json(work / "cases/beginning/live.json", live)?
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let pins = toml.decode((root / "tools/cloud_compare.lock.toml").read_text()?)?.require(Pins)?
  let server = spawn run sh ${root / "bootstrap/pinned"} xsh ${root / "tools/cloud_compare.xsh"} -- serve ${work / "cases"} 2> ${work / "server.log"} ?
  defer { server.cancel()? }
  let port = within 10s { listening(work / "cases/port")? }?
  # A provider makes its socket here, and macOS allows 104 bytes for the path of one.
  let short = Path(env.get("HOME")?) / ".s"
  files.private_directory(short)?
  let sockets = fs.tempdir_in(short)?
  defer { let _ = sockets.close() }
  let places = Places(work:, cache: place / "cache", sockets: sockets.host_path()?, port:)
  let beginning = cloud.declared(schema, base)?
  let bench = Bench(
    places:, schema:, version: pins.provider, base:, live:,
    opentofu: ready(pins, OPENTOFU, places, beginning)?,
    terraform: ready(pins, TERRAFORM, places, beginning)?,
  )
  let found = table.cases |> par-map(jobs: 4) { |case| compared(bench, case) } |> collect()
  let verdicts = [verdict for some in found for verdict in some?]
  let problems = cloud_compare.judged(verdicts, table.reviewed)
  for problem in problems { print (problem) }
  print f"{table.cases.len()} cases, {verdicts.len()} plans for one resource each by three programs, {[item for group in table.reviewed for item in group.differences].len()} reviewed differences, {problems.len()} problems"
  if !problems.is_empty() { fail "the plans differ in ways that nobody has reviewed" }
  Ok()
}

proc listening(source: Path) -> Result[Int, Error] {
  while !source.exists()? { time.sleep(time.millis(20))? }
  source.read_text()?.parse_int()
}

if args.len() == 2 and args[0] == "serve" {
  serve(Path(args[1]))?
  exit 0
}
if !args.is_empty() {
  eprint "usage: cloud_compare.xsh"
  exit 2
}
if let Err(failure) = compare(process.script_path()?.resolve()?.parent().parent()) {
  eprint f"cloud_compare: {failure.message}"
  exit 1
}
