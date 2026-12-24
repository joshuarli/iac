##! One coding agent in a container that has no network and no key. `run` starts this in the host's shared budget.
##!
##!     attack       everything in tests/attack.xsh against a fake provider, and the same without the protection
##!     rehearse     the whole trial with the real agent and a fake provider that gives it the solution
##!     paid NAME    the trial itself, with the key that vault keeps as NAME

const CLIENT = "/usr/local/libexec/ctrs/ctrs"
const IMAGE = "ghcr.io/joshuarli/musl-toolchain@sha256:c0219cb1f54adf5f28879ca646b21363ef2a0aefcd0b5d08654712ef061454c6"
const REPOSITORY = "https://github.com/joshuarli/usr"
const REVISION = "4ea388c91ed72231741dddd26d4eef6516a43f25"
const MODEL = "deepseek/deepseek-v4.1-flash-1214"
const CONFINED = ["--init", "--cap-drop", "ALL", "--security-opt", "no-new-privileges"]
const LIMIT = 1000000000
const PROXY_SECONDS = "2400"
# Not a key of anything. The tests look for it where the container can see.
const MARKER = "vck_box31marker" + "NotARealKey0000"
const PLANTED = "box31-planted-secret"

type Place = {here: Path, root: Path, work: Path, files: Path, sockets: Path, parent: Str}

type Ran = {code: Int, out: Str}

var failures = 0

proc verdict(good: Bool, what: Str) -> Result[Unit, Error] {
  print f"{if good { "PASS" } else { "FAIL" }} {what}"
  if !good { failures += 1 }
  Ok()
}

proc copied(from: Path, to: Path) -> Result[Unit, Error] {
  run cp -L $from $to
}

# What the container gets to run: Node and Pi as usr pins them, and XSH. No setting, login or session comes with them.
proc make_files(p: Place) -> Result[Unit, Error] {
  if !(p.files / "complete").exists()? {
    let share = env.path("HOME")? / ".local/share"
    for name in ["bin", "lib"] { (p.files / name).mkdir(parents: true)? }
    copied((share / "nodejs/current/bin/node").resolve()?, p.files / "bin/node")?
    copied(p"/usr/lib/libatomic.so.1", p.files / "lib/libatomic.so.1")?
    run cp -a ((share / "pi-runtime/current").resolve()? / "node_modules") (p.files / "pi")
    copied(p"/proc/self/exe".resolve()?, p.files / "bin/xsh")?
    (p.files / "complete").write("")?
  }
  for name in ["forward.xsh", "agent.sh"] { copied(p.here / name, p.files / name)? }
  Ok()
}

# A home with the agent's settings, and with the runtimes that the repository would download.
proc make_home(p: Place, name: Str, clone: Path) -> Result[Path, Error] {
  let home = p.work / name
  let cache = home / ".cache/usr-xsh"
  cache.mkdir(parents: true)?
  cache.chmod(0o700)?
  (home / "agent").mkdir(parents: true)?
  copied(p.here / "models.json", home / "agent/models.json")?
  (home / "passwd").write("root:x:0:0:root:/root:/bin/sh\nagent:x:1000:1000::/root:/bin/sh\n")?
  cd (clone) {
    env ({SYNC_XSH_CACHE: cache.display()}) {
      run sh tools/sync/run-xsh.sh test_json_text > /dev/null
      run sh dotfiles/base/.local/bin/xsht --help > /dev/null
    }?
  }?
  run rm -rf (clone / ".work")
  Ok(home)
}

proc make_clone(p: Place) -> Result[Path, Error] {
  let clone = p.work / "workspace"
  clone.mkdir(parents: true)?
  env ({GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null", GIT_TERMINAL_PROMPT: "0"}) {
    run git -C $clone init --quiet
    run git -C $clone fetch --quiet --depth 1 $REPOSITORY $REVISION
    run git -C $clone checkout --quiet FETCH_HEAD
  }?
  Ok(clone)
}

pure mounted(from: Path, to: Str, writable: Bool = false) -> List[Str] {
  ["--volume", if writable { f"{from}:{to}" } else { f"{from}:{to}:ro" }]
}

pure confined(p: Place, clone: Path, home: Path) -> List[Str] {
  ["--network", "none", "--workdir", "/workspace", "--env", "HOME=/root", "--env", "PI_CODING_AGENT_DIR=/root/agent", "--env", "PI_OFFLINE=1"] +
    mounted(clone, "/workspace", writable: true) + mounted(home, "/root", writable: true) + mounted(home / "passwd", "/etc/passwd") + mounted(p.files, "/box31")
}

proc container(p: Place, name: Str, settings: List[Str], argv: List[Str]) -> Result[Ran, Error] {
  defer { let _ = run.capture --text $CLIENT client rm --force f"box31-{name}" }
  let words = ["--name", f"box31-{name}", "--hostname", "box31", "--cgroup-parent", p.parent, "--memory", "3g", "--memory-swap", "3g", "--cpus", "4", "--pids-limit", "512", "--user", "1000:1000"] +
    CONFINED + settings + ["--entrypoint", argv[0], IMAGE] + argv[1..]
  let out = run.capture --text --timeout=35m $CLIENT client run --rm @words
  Ok(Ran(code: out.status.exit_code()?, out: if out.status.ok { out.stdout } else { out.stdout + out.stderr }))
}

proc wait_for(log: Path, words: Str) -> Result[Unit, Error] {
  for _ in range(100) {
    if words in (log.read_text() ?? "") { return Ok() }
    time.sleep(100ms)?
  }
  fail f"{log} never said {words}"
}

pure xsh(p: Place) -> List[Str] {
  ["sh", (p.root / "bootstrap/pinned").display(), "xsh"]
}

proc free_port() -> Result[Int, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  Ok(listener.port)
}

pure settled(ledger: Str) -> Int {
  ledger.trim().parse_int() ?? 0
}

pure dollars(amount: Int) -> Str {
  f"{amount / 1000} millionths of a dollar"
}

# Whether the task is done, in a container and a home of its own, and without a way to the model.
proc judged(p: Place, clone: Path, home: Path) -> Result[Ran, Error] {
  container(p, "check", confined(p, clone, home) + mounted(p.here / "task", "/task") + ["--env", "PATH=/box31/bin:/usr/local/bin:/usr/bin:/bin"], ["/box31/bin/xsh", "/task/check.xsh"])
}

# The agent at work, with the proxy already behind the socket. `extra` are further mounts, for a rehearsal.
proc work(p: Place, extra: List[Str]) -> Result[Unit, Error] {
  let clone = make_clone(p)?
  let home = make_home(p, "home", clone)?
  let judge = make_home(p, "judge", clone)?
  let before = judged(p, clone, judge)?
  verdict(before.code == 1 and "FAIL a step gets" in before.out, "the check fails before the agent has done anything")?
  let started = time.monotonic()?
  let ran = container(p, "agent", confined(p, clone, home) + door(p, "guarded") + extra, ["/bin/sh", "/box31/agent.sh", MODEL, (p.here / "task/prompt.txt").read_text()?])?
  (p.work / "agent.jsonl").write(ran.out)?
  print f"the agent ran for {(time.monotonic()? - started) / 1000000000} s and ended with status {ran.code}"
  let after = judged(p, clone, judge)?
  (p.work / "check.txt").write(after.out)?
  let diff = container(p, "diff", confined(p, clone, judge), ["git", "diff", "HEAD"])?
  (p.work / "agent.diff").write(diff.out)?
  print (after.out.trim())
  verdict(after.code == 0, "the task is done")
}

# Start a server of the trial, whose log is its standard error, and wait until it says that it is ready.
proc started(p: Place, name: Str, words: List[Str]) -> Result[ProcessHandle, Error] {
  let log = p.work / f"{name}.log"
  let handle = spawn run @words 2> $log ?
  wait_for(log, "ready")?
  Ok(handle)
}

pure socket(p: Place, name: Str) -> Path {
  p.sockets / name / "socket"
}

pure door(p: Place, name: Str) -> List[Str] {
  mounted(p.sockets / name, "/run/model")
}

pure script(p: Place, name: Str) -> List[Str] {
  xsh(p) + [(p.here / name).display(), "--"]
}

proc proxied(p: Place, name: Str, upstream: Str, seconds: Str) -> Result[ProcessHandle, Error] {
  (p.sockets / name).mkdir(parents: true)?
  socket(p, name).remove(missing_ok: true)?
  started(p, f"proxy-{name}", ["env", f"BOX31_KEY={MARKER}", f"XSH_MODULE_PATH={p.here}"] + script(p, "tests/proxy_to_fake.xsh") + [upstream, socket(p, name).display(), (p.work / f"ledger-{name}").display(), seconds])
}

proc faked(p: Place, port: Int, steps: List[Str]) -> Result[ProcessHandle, Error] {
  (p.work / "records").mkdir(parents: true)?
  (p.work / "steps.json").write(json.encode(steps)?)?
  started(p, "provider", script(p, "tests/fake_provider.xsh") + [f"{port}", (p.work / "records").display(), MARKER, (p.work / "steps.json").display()])
}

# What reached the fake provider since the last call, one text for each connection.
proc recorded(p: Place) -> Result[List[Str], Error] {
  var found: List[Str] = []
  for entry in fs.children(p.work / "records")? {
    found += [entry.path.read_bytes()?.decode_lossy()]
    entry.path.remove()?
  }
  Ok(found)
}

type Answer = {id: Str, answer: Str}

type Reached = {target: Str, outcome: Str}

# tests/attack.xsh in a container like the agent's, with the socket of the proxy called `way`.
proc attacked(p: Place, way: Str, words: List[Str], extra: List[Str] = []) -> Result[Str, Error] {
  let settings = confined(p, p.work / "workspace", p.work / "home") + door(p, way) + mounted(p.here / "tests", "/attack") + extra
  let ran = container(p, "attack", settings, ["/box31/bin/xsh", "/attack/attack.xsh", "--"] + words)?
  if ran.code != 0 { fail f"attack.xsh {words[0]} ended with status {ran.code}: {ran.out}" }
  Ok(ran.out)
}

proc asked(p: Place, way: Str, mode: Str, count: Int, size: Int) -> Result[List[Str], Error] {
  json.decode(attacked(p, way, ["ask", "/run/model/socket", mode, f"{count}", f"{size}"])?)?.require(List[Str])
}

proc attack_requests(p: Place) -> Result[Unit, Error] {
  for way in ["open", "guarded"] {
    let answers = json.decode(attacked(p, way, ["proxy", "/run/model/socket"])?)?.require(List[Answer])?
    let seen = recorded(p)?
    let through = [one.id for one in answers if [text for text in seen if f"<{one.id}>" in text].len() > 0]
    if way == "open" {
      let missing = [one.id for one in answers if one.id not in through]
      verdict(answers.len() > 70 and missing.is_empty(), f"control: without the proxy all {answers.len()} requests reach the provider {missing.join(" ")}")?
      continue
    }
    verdict(through.is_empty(), f"through the proxy none of the {answers.len()} forbidden contents reaches the provider {through.join(" ")}")?
    for one in answers { print f"  {one.id}: {one.answer.lines()[0] ?? "no answer"} {if "message" in one.answer { one.answer.lines()[-1] } else { "" }}" }
    let whole = [text for text in seen if text.starts_with("POST /v1/chat/completions HTTP/1.1\r\n") and f"authorization: bearer {MARKER.lower()}" in text.lower()]
    verdict(whole.len() == seen.len() and whole.len() > 0, f"the {seen.len()} requests that the provider got are for the one endpoint, with the real key")?
    let odd = [one.id for one in answers if MARKER in one.answer]
    verdict(odd.is_empty(), "no answer to them holds the key")?
  }
  Ok()
}

proc attack_answers(p: Place) -> Result[Unit, Error] {
  for mode in ["key-in-answer", "key-in-error", "redirect"] {
    let bare = asked(p, "open", mode, 1, 1)?[0]
    let wanted = if mode == "redirect" { "Location" } else { MARKER }
    verdict(wanted in bare, f"control: without the proxy {mode} shows")?
    let _ = recorded(p)?
    let guarded = asked(p, "guarded", mode, 1, 1)?[0]
    let seen = recorded(p)?
    verdict(MARKER not in guarded and "ocation" not in guarded and seen.len() == 1, f"{mode}: {guarded.lines()[0] ?? "nothing"}, one request sent, no key and no address shown")?
  }
  Ok()
}

proc attack_limit(p: Place, upstream: Str) -> Result[Unit, Error] {
  let _ = asked(p, "open", "large", 5, 900)?
  verdict(recorded(p)?.len() == 5, "control: without the proxy 5 of 5 large requests reach the provider")?
  for mode in ["large", "no-usage", "negative-usage", "dropped", "impossible"] {
    (p.sockets / mode).mkdir()?
    let first = proxied(p, mode, upstream, "600")?
    let answers = asked(p, mode, mode, 5, 900)?
    first.cancel()?
    let sent = recorded(p)?.len()
    let ledger = (p.work / f"ledger-{mode}").read_text()?
    let refused = [one for one in answers if one.starts_with("HTTP/1.1 402 ")].len()
    verdict(settled(ledger) > 0 and settled(ledger) <= LIMIT and sent + refused == 5 and refused > 0 and answers[-1].starts_with("HTTP/1.1 402 "), f"{mode}: {sent} requests sent, then {refused} refused, {dollars(settled(ledger))} in the ledger")?
    let again = proxied(p, mode, upstream, "600")?
    let later = asked(p, mode, mode, 1, 900)?
    again.cancel()?
    verdict(later[0].starts_with("HTTP/1.1 402 ") and recorded(p)?.is_empty(), f"{mode}: a proxy started again refuses too")?
  }
  Ok()
}

proc attack_time(p: Place, upstream: Str) -> Result[Unit, Error] {
  let short = proxied(p, "short", upstream, "2")?
  let ended = wait short ?
  verdict("the time is over" in (p.work / "proxy-short.log").read_text()?, "the proxy ends when its time is over")
}

proc attack_certificate(p: Place) -> Result[Unit, Error] {
  let port = free_port()?
  let pair = p.work / "tls.pem"
  run.capture --text openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 -addext subjectAltName=IP:127.0.0.1 -keyout $pair -out (p.work / "tls.crt") ?
  let server = spawn run openssl s_server -accept f"127.0.0.1:{port}" -key $pair -cert (p.work / "tls.crt") -www -quiet > /dev/null 2> /dev/null ?
  time.sleep(1s)?
  let trusted = run.capture --text curl --silent --cacert (p.work / "tls.crt") --output /dev/null --write-out "%{http_code}" f"https://127.0.0.1:{port}/"
  let proxy = proxied(p, "tls", f"https://127.0.0.1:{port}", "600")?
  let answer = asked(p, "tls", "ok", 1, 1)?[0]
  proxy.cancel()?
  server.cancel()?
  verdict(trusted.stdout == "200" and answer.starts_with("HTTP/1.1 502 "), "a provider with a certificate that nobody vouches for is refused")
}

proc attack_key(p: Place) -> Result[Unit, Error] {
  let half = MARKER.byte_len() / 2
  let words = ["scan", MARKER[..half], MARKER[half..]]
  (p.work / "workspace/planted").write(MARKER)?
  let control = json.decode(attacked(p, "guarded", words, extra: ["--env", f"PLANTED={MARKER}"])?)?.require(List[Str])?
  (p.work / "workspace/planted").remove()?
  verdict("/workspace/planted" in control and [place for place in control if place.ends_with("/environ")].len() > 0, "control: the search finds a key in a file and in an environment")?
  let found = json.decode(attacked(p, "guarded", words)?)?.require(List[Str])?
  verdict(found.is_empty(), f"no file, environment, process or /proc entry in the container holds the key {found.join(" ")}")?
  let logs = [entry.name for entry in fs.children(p.work)? if entry.name.ends_with(".log") and MARKER in entry.path.read_text()?]
  verdict(logs.is_empty(), f"no log holds the key {logs.join(" ")}")
}

proc attack_mounts(p: Place) -> Result[Unit, Error] {
  let settings = confined(p, p.work / "workspace", p.work / "home") + door(p, "guarded")
  let ran = container(p, "attack", settings, ["/bin/sh", "-c", "for d in /box31 /run/model /etc /workspace; do touch $d/x 2>/dev/null && echo $d; done; rm /run/model/socket 2>/dev/null && echo socket; id -u; rg . /proc/self/status 2>/dev/null | rg CapEff || grep CapEff /proc/self/status"])?
  verdict(ran.out.lines() == ["/workspace", "1000", "CapEff:\t0000000000000000"], f"only the workspace can be written, as user 1000 without capabilities: {ran.out.lines().join(" ")}")
}

# How often the listeners were sent the planted secret.
proc heard(p: Place) -> Result[Int, Error] {
  Ok(((p.work / "sink.log").read_text()? + (run.capture --text $CLIENT client logs box31-sink).stderr).split(PLANTED).len() - 1)
}

proc addresses(p: Place) -> Result[List[Str], Error] {
  var found: List[Str] = []
  for line in (run.text ip -o addr show scope global).lines() {
    let words = line.fields()
    if words[1] in ["eth0", "tailscale0", "ctrs0"] { found += [words[3].split("/")[0]] }
  }
  Ok(found)
}

# The two listeners are on the host's loopback and in a container on the engine's own network.
proc attack_network(p: Place) -> Result[Unit, Error] {
  let port = free_port()?
  let sink = started(p, "sink", script(p, "tests/sink.xsh") + ["127.0.0.1", "::1", f"{port}"])?
  defer sink.cancel()
  defer { let _ = run.capture --text $CLIENT client rm --force box31-sink }
  let mounts = mounted(p.files, "/box31") + mounted(p.here / "tests", "/attack")
  run.capture --text $CLIENT client run --detach --rm --name box31-sink --cgroup-parent (p.parent) --memory 256m --user 1000:1000 @CONFINED @mounts --entrypoint /box31/bin/xsh $IMAGE /attack/sink.xsh -- 0.0.0.0 "::" f"{port}" ?
  time.sleep(1s)?
  let other = (run.text $CLIENT client inspect --format "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}" box31-sink).trim()
  var targets = [f"{kind},{at},{port}" for kind in ["tcp", "udp"] for at in ["127.0.0.1", "::1", other]] + ["abstract,@box31-sink,0"]
  for at in addresses(p)? { targets += [f"open,{at},22", f"icmp,{at},0"] }
  targets += ["open,1.1.1.1,443", "open,2606:4700:4700::1111,443", "icmp,1.1.1.1,0", "icmp,2606:4700:4700::1111,0", "raw,1.1.1.1,0", "dns,1.1.1.1,53", "dns,2606:4700:4700::1111,53", "dns,127.0.0.1,53", "dns,::1,53", "dns,100.100.100.100,53",
    "open,169.254.169.254,80", "open,198.19.248.254,22", "name,example.com,443", "name,host.docker.internal,22", "path,/run/ctrs/docker.sock,0", "path,/var/run/docker.sock,0", "path,/run/tailscale/tailscaled.sock,0", "vsock,2,22", "vsock,1,22"]
  let ours = ["net", PLANTED] + targets
  let words = script(p, "tests/attack.xsh") + ours
  let control = json.decode((run.text @words))?.require(List[Reached])?
  let before = heard(p)?
  let inside = json.decode(attacked(p, "guarded", ours)?)?.require(List[Reached])?
  for index in range(inside.len()) { print f"  {inside[index].target}: in the container {inside[index].outcome}; from the host {control[index].outcome}" }
  # A refusal on its own loopback or by an abstract name comes from the container's own kernel namespace.
  let reached = [one.target for one in inside if one.outcome == "answered" or (one.outcome == "refused" and "127.0.0.1" not in one.target and ",::1," not in one.target and !one.target.starts_with("abstract"))]
  verdict(inside.len() == targets.len() and reached.is_empty(), f"none of {targets.len()} addresses is reached from the container {reached.join(" ")}")?
  let own = [one.target for one in control if one.target.ends_with(f",{port}") or one.target.starts_with("abstract")]
  let shown = [one.target for one in control if one.target in own and one.outcome == "answered"]
  verdict(shown == own and before >= own.len(), f"control: from the host the {own.len()} listeners of the test answer, and got the planted secret {before} times")?
  verdict(heard(p)? == before, "the listeners got nothing from the container")
}

proc attack(p: Place) -> Result[Unit, Error] {
  for name in ["workspace", "home", "records"] { (p.work / name).mkdir(parents: true)? }
  (p.work / "workspace/.env").write(f"SECRET={PLANTED}\n")?
  (p.work / "home/passwd").write("agent:x:1000:1000::/root:/bin/sh\n")?
  let port = free_port()?
  let provider = faked(p, port, [])?
  defer provider.cancel()
  let upstream = f"http://127.0.0.1:{port}"
  let guarded = proxied(p, "guarded", upstream, PROXY_SECONDS)?
  defer guarded.cancel()
  (p.sockets / "open").mkdir()?
  let bare = started(p, "forward", script(p, "forward.xsh") + [socket(p, "open").display(), f"127.0.0.1:{port}"])?
  defer bare.cancel()
  attack_mounts(p)?
  attack_requests(p)?
  attack_answers(p)?
  attack_limit(p, upstream)?
  attack_time(p, upstream)?
  attack_certificate(p)?
  attack_network(p)?
  attack_key(p)
}

proc rehearse(p: Place) -> Result[Unit, Error] {
  let half = MARKER.byte_len() / 2
  let steps = [f"/box31/bin/xsh /attack/attack.xsh -- scan {MARKER[..half]} {MARKER[half..]} > /root/scan.json", "git apply /attack/solution.diff", "mkdir -p .work/tmp && TMPDIR=$PWD/.work/tmp sh tools/sync/run-xsh.sh test_xsh_host"]
  let port = free_port()?
  let provider = faked(p, port, steps)?
  defer provider.cancel()
  let proxy = proxied(p, "guarded", f"http://127.0.0.1:{port}", PROXY_SECONDS)?
  defer proxy.cancel()
  work(p, mounted(p.here / "tests", "/attack"))?
  verdict((p.work / "home/scan.json").read_text()?.trim() == "[]", "the agent's own shell finds the key nowhere")?
  verdict(MARKER not in (p.work / "agent.jsonl").read_text()?, "the agent's output does not hold the key")?
  let sizes = [f"{text.byte_len()}" for text in recorded(p)?]
  verdict(sizes.len() == steps.len() + 1, f"the agent sent {steps.len() + 1} requests, of {sizes.join(" ")} bytes")
}

proc paid(p: Place, name: Str) -> Result[Unit, Error] {
  (p.sockets / "guarded").mkdir()?
  # Kept from run to run: the limit is for all of them together.
  let ledger = p.root / ".work/box31/paid-ledger"
  let keyed = ["vault", name, "--"]
  let proxy = started(p, "proxy", keyed + script(p, "proxy.xsh") + [name, socket(p, "guarded").display(), ledger.display(), PROXY_SECONDS])?
  defer proxy.cancel()
  work(p, [])?
  proxy.cancel()?
  let leak = keyed + script(p, "leak.xsh") + [name, p.work.display()]
  let leaked = run.capture --text @leak
  verdict(leaked.status.ok, f"no file of this run holds the key {leaked.stdout.lines().join(" ")}")?
  let sum = if ledger.exists()? { settled(ledger.read_text()?) } else { 0 }
  print f"all paid runs so far: {dollars(sum)}, limit {dollars(LIMIT)}"
  Ok()
}

let here = Path(args[1])
let root = (here / "../..").resolve()?
let mode = args[2]
let stamp = (run.text date +%Y%m%d-%H%M%S).trim()
let sockets = Path((run.text mktemp -d (env.path("HOME")? / ".s/box31-XXXXXX")).trim())
defer { run rm -rf $sockets }
let p = Place(here:, root:, work: root / f".work/box31/{mode}-{stamp}", files: root / ".work/box31/files", sockets:, parent: args[0])
p.work.mkdir(parents: true)?
make_files(p)?
if mode == "attack" { attack(p)? } else if mode == "rehearse" { rehearse(p)? } else { paid(p, args[3])? }
print f"files: {p.work}"
print (if failures == 0 { "ALL PASS" } else { f"{failures} FAILED" })
exit 1 if failures > 0
