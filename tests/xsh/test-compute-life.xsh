use cloud_budget
use compute
use compute_hosts
use compute_lease
use compute_life
use fake_provider

# The real commands, each in a process of its own, against a provider that can lose answers, be slow, full or out of reach, and take machines back.

const NOW = 1766750400
const HOUR = 3600
const WISH = "acquire --spot --arch amd64 --cpus 16 --ttl 2h --max-cost 60USD --campaign manganese"

type Ran = {status: Int, out: Str, err: Str}

proc script() -> Result[List[Str], Error] {
  let root = fs.cwd()?
  Ok(["sh", (root / "bootstrap/pinned").display(), "xsh", (root / "tests/support/leases.xsh").display(), "--"])
}

proc ran(dir: Path, words: Str, stop: Str = "") -> Result[Ran, Error] {
  let argv = script()? + words.split(" ")
  env ({[fake_provider.VARIABLE]: dir.display(), [fake_provider.STOP]: stop}) {
    let out = run.capture --text @argv
    Ran(status: out.status.shell_code()?, out: out.stdout.trim(), err: out.stderr.trim())
  }
}

proc ok(dir: Path, words: Str) -> Result[Str, Error] {
  let found = ran(dir, words)?
  assert found.status == 0, f"{words}: {found.status} {found.out} {found.err}"
  Ok(found.out)
}

# The same command in several processes at once.
proc at_once(dir: Path, words: Str, count: Int) -> Result[List[Int], Error] {
  let argv = script()? + words.split(" ")
  env ({[fake_provider.VARIABLE]: dir.display()}) {
    var started = [
      spawn process.command_argv("sh", argv, stdout: dir / f"out-{index}", stderr: dir / f"err-{index}")?
      for index in range(count)
    ]
    let statuses: List[Int] = collect {
      for child in started {
        let ended = process.wait_timeout([child], 60s)?
        yield if ended == null { -1 } else { ended.status.shell_code()? }
      }
    }
    statuses
  }
}

proc seen(dir: Path) -> Result[fake_provider.State, Error] {
  env ({[fake_provider.VARIABLE]: dir.display()}) { fake_provider.state()? }
}

proc passes(dir: Path, seconds: Int) {
  env ({[fake_provider.VARIABLE]: dir.display()}) { fake_provider.sleep_for(seconds) }
}

proc ledger(dir: Path) -> Result[List[compute_lease.Held], Error] {
  Ok(compute_lease.open(cloud_budget.load(dir / "ledger")?))
}

pure plain() -> fake_provider.State {
  fake_provider.working(NOW, [fake_provider.offer("first", 16, 1000, NOW), fake_provider.offer("second", 16, 1100, NOW), fake_provider.offer("third", 16, 1200, NOW)])
}

# However it went, nothing that exists is unknown, and once its time is over nothing is left of it.
proc nothing_is_left(dir: Path, what: Str) {
  let known = [held.lease.name for held in ledger(dir)?]
  let state = seen(dir)?
  assert fake_provider.up(state).len() <= 1 and [box for box in fake_provider.up(state) if box.machine.lease not in known] == [], f"{what}: a machine that nobody knows"
  for _ in range(4) {
    passes(dir, HOUR)
    let _ = ran(dir, "gc")?
  }
  let after = seen(dir)?
  assert fake_provider.up(after) == [] and after.disks == [] and ledger(dir)? == [], f"{what}: something is left"
}

test release_with_an_unavailable_ledger_ends_tagged_resources_without_reopening_spending { |ctx|
  for corrupt in [false, true] {
    let dir = test.temp_dir(ctx)?
    fake_provider.put(dir, plain())
    let name = ok(dir, WISH)?
    let path = dir / "ledger/ledger.json"
    let backup = path.read_text()?
    if corrupt { path.write("broken")? } else { path.remove()? }
    assert (ran(dir, WISH)?).status != 0 and seen(dir)?.boxes.len() == 1
    assert (ran(dir, f"release {name}")?).status != 0
    assert fake_provider.up(seen(dir)?) == []
    if corrupt {
      assert path.read_text()? == "broken"
      path.remove()?
    } else { assert !path.exists()? }
    let restored = dir / "backup.json"
    restored.write(backup)?
    cloud_budget.restore(dir / "ledger", restored)?
    assert ledger(dir)?.len() == 1
    let _ = ok(dir, "gc")?
    assert ledger(dir)? == []
  }
}

proc inaccessible_machines() [env, fs, net, time, error] -> Result[List[compute.Machine], Error] {
  fail "provider unavailable"
}

test emergency_release_requires_unambiguous_complete_provider_lists { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, plain())
  let name = ok(dir, WISH)?
  (dir / "ledger/ledger.json").remove()?
  env ({[fake_provider.VARIABLE]: dir.display()}) {
    let setup = fake_provider.setup()?
    let provider = setup.providers[0]
    let inaccessible: compute.Provider = {...provider, name: "other", machines: inaccessible_machines}
    let other: compute.Provider = {...provider, name: "other"}
    for providers in [[inaccessible, provider], [provider, inaccessible], [provider, other]] {
      assert compute_life.release(setup.at, setup.world, providers, name, 0) is Err(_)
      assert fake_provider.up(fake_provider.state()?).len() == 1
    }
  }
}

test a_machine_is_leased_and_can_be_reached { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, plain())
  let name = ok(dir, WISH)?
  assert compute_lease.NAME.matches(name)
  let state = seen(dir)?
  let boot = state.boxes[0].boot
  assert boot.schema == 1 and boot.lease == name and boot.ends == NOW + 2 * HOUR and boot.campaign == "manganese" and boot.exit_node == "threadripper" and boot.tailnet_key == f"{fake_provider.KEY}-{name}"
  assert state.boxes[0].machine.offer == "first" and state.boxes[0].machine.until == boot.ends
  let hosts = (dir / "hosts/hosts.json").read_text()?
  assert [host.name for host in json.decode(hosts)?.require(compute_hosts.Hosts)?.hosts] == [name]
  let config = dir / "hosts/ssh_config"
  let used = run.text ssh -G -F $config $name
  for line in ["hostname 100.64.0.0", "user josh", "stricthostkeychecking true", f"hostkeyalias {name}", f"userknownhostsfile {dir}/hosts/known_hosts"] { assert line in used.split("\n"), line }
  assert (dir / "hosts/known_hosts").read_text()? == f"{name} {fake_provider.HOST_KEY}\n"
  assert "manganese" in ok(dir, "costs")?
  assert ok(dir, f"release {name}")? == f"{name} is gone"
  assert (dir / "hosts/known_hosts").read_text()? == "" and fake_provider.up(seen(dir)?) == [] and ledger(dir)? == []
}

test credit_that_no_provider_tells_is_shown_as_recorded_by_hand { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, {...plain(), by_hand: true})
  let refused = ran(dir, WISH)?
  assert refused.status == 75 and "nobody has recorded how much credit is left" in refused.err and seen(dir)?.boxes == []
  assert ran(dir, "credits record --provider aws --amount 90USD --who josh --source portal")?.status == 2
  let _ = ok(dir, "credits record --provider aws --amount 90USD --expires 2026-01-25 --who josh --source portal")?
  passes(dir, 2 * HOUR)
  let says = "$90.00, recorded by hand by josh on 2025-12-26, 2 hours ago (portal); expires in 29 days"
  let offers = WISH.replace("acquire", with: "offers").replace(" --campaign manganese", with: "")
  assert says in ok(dir, "credits")? and says in ok(dir, offers)?
  let machine_readable = ran(dir, f"{offers} --json")?
  assert says in machine_readable.err and json.decode(machine_readable.out) is Ok(_)
  fake_provider.put(dir, {...seen(dir)?, offers: [fake_provider.offer("first", 16, 1000, NOW + 2 * HOUR)]})
  let name = ok(dir, WISH)?
  assert ok(dir, f"renew {name} --ttl 3h")?.starts_with(name)
}

test a_command_that_is_killed_at_any_step_loses_nothing { |ctx|
  for step in ["reserved", "asked", "launched", "made", "reviewed"] {
    let dir = ctx.temp_root / step
    dir.mkdir()
    fake_provider.put(dir, plain())
    assert ran(dir, WISH, stop: step)?.status == 137, step
    nothing_is_left(dir, step)
  }
  for step in ["turned down", "reviewed", "carried out"] {
    let dir = ctx.temp_root / f"gc {step}"
    dir.mkdir()
    fake_provider.put(dir, {...plain(), full: ["first"], stays: true})
    if step == "turned down" { assert ran(dir, WISH, stop: step)?.status == 137 } else {
      let _ = ok(dir, WISH)?
      passes(dir, 3 * HOUR)
      fake_provider.put(dir, {...seen(dir)?, disks: [compute.Leftover(provider: fake_provider.NAME, region: "r", kind: "volume", id: "vol", lease: "w-000000", hourly: 1, since: NOW)]})
      assert ran(dir, "gc", stop: step)?.status == 137, step
    }
    nothing_is_left(dir, step)
  }
}

test an_answer_that_is_lost_never_makes_a_second_machine { |ctx|
  let dir = ctx.temp_root / "once"
  dir.mkdir()
  fake_provider.put(dir, {...plain(), lost: 1, slow: 300})
  let _ = ok(dir, WISH)?
  assert seen(dir)?.boxes.len() == 1
  # The first try is lost on its way, and the next one turned down: it can still arrive.
  let full = ctx.temp_root / "full"
  full.mkdir()
  fake_provider.put(full, {...plain(), unsent: 1, full: ["first"]})
  assert ran(full, WISH)?.status == 75 and seen(full)?.boxes == [] and ledger(full)?[0].worker.life == .Ending
  let _ = ok(full, "gc")?
  assert ledger(full)?.len() == 1
  passes(full, 1200)
  let _ = ok(full, "gc")?
  assert ledger(full)? == []
  # Every answer is lost. A sweep finds the machine, and it is used.
  let never = ctx.temp_root / "never"
  never.mkdir()
  fake_provider.put(never, {...plain(), lost: 9, slow: 300})
  assert ran(never, WISH)?.status == 1 and seen(never)?.boxes.len() == 1
  passes(never, 600)
  let _ = ok(never, "gc")?
  assert ledger(never)?[0].worker.life == .Joined
}

test the_next_offer_is_tried_when_one_is_full_or_too_dear { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, {...plain(), full: ["first"], dear: ["second"]})
  let _ = ok(dir, WISH)?
  assert [box.machine.offer for box in seen(dir)?.boxes] == ["third"]
  fake_provider.put(dir, {...seen(dir)?, full: ["first", "second", "third"]})
  let none = ran(dir, WISH)?
  assert none.status == 75 and "no third is free" in none.err and ledger(dir)?.len() == 1
  # Waiting for a Spot instance never gives one that is dearer.
  assert ran(dir, WISH.replace("--spot", with: "--on-demand"))?.status == 75
}

test what_a_policy_denies_is_not_tried_again { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, {...plain(), refused: ["first"]})
  let found = ran(dir, WISH)?
  assert found.status == 1 and "service control policy" in found.err and seen(dir)?.boxes == [] and ledger(dir)? == []
}

test many_at_once_stay_within_the_credit { |ctx|
  let dir = ctx.temp_root
  # Each can cost 22.50 dollars, and 90 of the 100 dollars may be used.
  fake_provider.put(dir, {...plain(), offers: [fake_provider.offer("big", 16, 10000, NOW)]})
  let statuses = at_once(dir, WISH, 9)?
  assert [status for status in statuses if status == 0].len() == 4 and [status for status in statuses if status == 75].len() == 5, json.encode(statuses)?
  assert fake_provider.up(seen(dir)?).len() == 4
}

test nothing_is_reserved_without_what_is_needed { |ctx|
  let dir = ctx.temp_root
  for broken in [{...plain(), keyless: true}, {...plain(), down: true}, {...plain(), plan: "free, expired"}, {...plain(), nanos: 1000000000}] {
    fake_provider.put(dir, broken)
    assert ran(dir, WISH)?.status in [1, 75] and seen(dir)?.boxes == [] and ledger(dir)? == []
  }
  assert ran(dir, "gc")?.status == 0
  fake_provider.put(dir, {...plain(), down: true})
  assert ran(dir, "gc")?.status == 1
}

test a_lease_gets_more_time { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, plain())
  let name = ok(dir, WISH.replace("60USD", with: "3USD"))?
  assert ran(dir, f"renew {name} --ttl 1h")?.status == 1
  assert ran(dir, f"renew {name} --ttl 8h")?.status == 1
  let _ = ok(dir, f"renew {name} --ttl 8h --max-cost 20USD")?
  let state = seen(dir)?
  assert state.boxes[0].told == state.boxes[0].machine.until and state.boxes[0].told >= NOW + 8 * HOUR
  # Only the ledger was changed. A sweep tells the provider.
  assert ran(dir, f"renew {name} --ttl 10h --max-cost 20USD", stop: "renewed")?.status == 137
  let _ = ok(dir, "gc")?
  let last = seen(dir)?.boxes[0].machine.until ?? 0
  assert last >= NOW + 10 * HOUR and ledger(dir)?[0].worker.ends == last
}

test a_machine_can_finish_its_work { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, {...plain(), stays: true})
  let name = ok(dir, WISH)?
  assert ran(dir, f"release {name} --drain 1h", stop: "let go")?.status == 137
  let _ = ok(dir, "gc")?
  assert fake_provider.up(seen(dir)?).len() == 1 and "\"hosts\": []" in (dir / "hosts/hosts.json").read_text()?
  let state = seen(dir)?
  fake_provider.put(dir, {...state, idle: {[name]: 5}})
  for _ in range(3) { let _ = ok(dir, "gc")? }
  assert fake_provider.up(seen(dir)?) == [] and seen(dir)?.disks == [] and ledger(dir)? == []
}

test a_machine_that_is_taken_back_or_never_joins_or_has_no_work_ends { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, plain())
  let _ = ok(dir, WISH)?
  let state = seen(dir)?
  fake_provider.put(dir, {...state, boxes: [{...state.boxes[0], gone: state.now}]})
  assert "gone" in ok(dir, "gc")? and ledger(dir)? == []
  fake_provider.put(dir, {...seen(dir)?, alone: true})
  assert ran(dir, WISH)?.status == 1 and fake_provider.up(seen(dir)?) == []
  let _ = ok(dir, "gc")?
  fake_provider.put(dir, {...seen(dir)?, alone: false})
  let bored = ok(dir, WISH)?
  fake_provider.put(dir, {...seen(dir)?, idle: {[bored]: 2400}})
  assert "has had no work for 40 minutes" in ok(dir, "gc")? and fake_provider.up(seen(dir)?).len() == 1
  let limited = ok(dir, f"{WISH} --idle 30m")?
  fake_provider.put(dir, {...seen(dir)?, idle: {[bored]: 0, [limited]: 2400}})
  let _ = ok(dir, "gc")?
  assert [box.machine.lease for box in fake_provider.up(seen(dir)?)] == [bored]
}

test a_sweep_ends_what_nobody_knows { |ctx|
  let dir = ctx.temp_root
  fake_provider.put(dir, plain())
  let _ = ok(dir, WISH)?
  let before = cloud_budget.load(dir / "ledger")?
  cloud_budget.saved(dir / "ledger", {...before, leases: []})?
  assert "would end i-0" in ok(dir, "gc --dry-run")? and fake_provider.up(seen(dir)?).len() == 1
  assert at_once(dir, "gc", 3)? == [0, 0, 0]
  assert fake_provider.up(seen(dir)?) == [] and ledger(dir)? == []
}
