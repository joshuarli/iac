use check
use inventory
use observe
use observe_linux
use options
use report

const VALID = "tests/fixtures/obs/valid.json"
const DIGEST = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const IMAGE = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const OBSERVED_AT = "2026-11-30T00:00:00Z"
const SCRIPT_SHA256 = "2349ad20ffd34b168cba8324abb4e17e6fa9cf197a2beea758e2e84c52586002"

pure records() -> Str {
  [
    "S\thostname\talpha",
    "S\tkernel\t6.18.0",
    "S\tos\tAlpine Linux v3.24",
    "S\tinit\topenrc",
    "S\tboot_id\t00000000-0000-0000-0000-000000000000",
    "S\tuptime_seconds\t120",
    "S\tuid\t0",
    "V\tsshd\tdefault\tstarted",
    f"F\t/etc/init.d/sshd\t755\troot\troot\t1024\t{DIGEST}",
    "E\t/etc/alpha.env\t600\troot\troot",
    "e\t/etc/alpha.env\tALPHA_TOKEN",
    f"C|/alpha|example/alpha:1|{IMAGE}|running|2026-11-29T23:00:00Z|",
    "M|/alpha|/srv/alpha|/data|true",
    "N|/alpha|ALPHA_TOKEN",
    "P|alpha|127.0.0.1:8080->8080/tcp",
  ].join("\n")
}

proc parse_refusal(stdout: Str) [time, error] -> Result[Str] {
  match observe.parse("alpha", "ssh", stdout, OBSERVED_AT, "doas") {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message)
  }
}

proc validation_refusal(text: Str, name: Str) [time, error] -> Result[Str] {
  match observe.validate(json.decode(text)?, name) {
    Ok(_) => Ok("")
    Err(error) => Ok(error.message)
  }
}

type Listed = {ok: Bool, snapshots: List[observe.Summary]}

proc replaced(text: Str, old: Str, new: Str) -> Str {
  assert old in text, f"fixture lacks {old}"
  let at = text.find(old) ?? 0
  text.byte_slice(0, length: at) + new + text.byte_slice(at + old.byte_len(), length: text.byte_len() - at - old.byte_len())
}

proc args_of(arguments: List[Str]) -> options.Args {
  match options.parse(arguments) {
    options.Run(parsed) => parsed
    else => {
      assert false, "expected a command"
      options.Args(
        command: "", target: null, release: null, root: null, json: false, host: [], out: null, obs: null, check: false, verify: false,
        scope: null, plan: null, artifact: null, yes: false, takeover: null, revision: null, tree: null, executable: null, image: null,
        user: null, var: [], secret: [], guest_command: null, state: null,
        profile: null, memory_reserved: null, cpu_lanes: null, disk_free_min: null, dry_run: false,
      )
    }
  }
}

test parse_records {
  let snapshot = observe.parse("alpha", "ssh", records(), OBSERVED_AT, "doas")?
  assert snapshot.system.hostname == "alpha"
  assert snapshot.system.uptime_seconds == 120
  assert snapshot.system.elevation == "doas"
  assert snapshot.services[0].name == "sshd"
  assert snapshot.files[0].mode == "0755"
  assert snapshot.secret_files[0].names == ["ALPHA_TOKEN"]
  assert snapshot.containers[0].name == "alpha"
  assert snapshot.containers[0].mounts[0].destination == "/data"
  assert snapshot.containers[0].ports == ["127.0.0.1:8080->8080/tcp"]
  assert observe.summary(snapshot).containers == 1
}

test linux_script_needs_no_python_and_forks_no_pair_per_file {
  assert "python" not in observe_linux.SCRIPT
  assert "stat -c" in observe_linux.SCRIPT
  assert "stat -f" not in observe_linux.SCRIPT
  assert "cut -d' '" not in observe_linux.SCRIPT
  assert hash.sha256(bytes.from_text(observe_linux.SCRIPT)).hex() == SCRIPT_SHA256
}

test env_value_is_rejected {
  let leaked = records().replace("e\t/etc/alpha.env\tALPHA_TOKEN", with: "e\t/etc/alpha.env\tALPHA_TOKEN=canary-value")
  let message = parse_refusal(leaked)?
  assert message == "alpha: secret_files[0].names[0]: expected an environment variable name"
  assert "canary-value" not in message
}

test unknown_record_is_rejected {
  let typed = parse_refusal(records() + "\n" + "Z\tALPHA_TOKEN=canary-value")?
  assert typed == "alpha: record: unknown record type 'Z'"
  let untagged = parse_refusal(records() + "\n" + "ALPHA_TOKEN=canary-value")?
  assert untagged == "alpha: record: unknown record type '<redacted>'"
  assert "canary-value" not in typed + untagged
}

test malformed_records_are_rejected {
  assert parse_refusal("S\thostname")? == "alpha: system: malformed observation record (2 fields)"
  assert parse_refusal("V\tsshd\tdefault")? == "alpha: service sshd: malformed observation record (3 fields)"
  assert parse_refusal("S\thostname\ta\nS\thostname\tb")? == "alpha: system: duplicate hostname"
  assert parse_refusal("F\t/etc/x\t644\troot\troot\tbig\t" + DIGEST)? == "alpha: file: invalid file size"
  assert parse_refusal("e\t/etc/x.env\tNAME")? == "alpha: secret name: no secret file record for '/etc/x.env'"
  assert parse_refusal("M|/gone|/a|/b|true")? == "alpha: mount: unknown container '/gone'"
  assert parse_refusal("P|gone|80/tcp")? == "alpha: ports: unknown container 'gone'"
  assert parse_refusal(records().replace("S\tuid\t0", with: ""))? == "alpha: system: missing uid"
  assert parse_refusal(records().replace("S\tuid\t0", with: "S\tuid\troot"))? == "alpha: system: uid is not an integer"
  assert parse_refusal(records().replace("S\tkernel\t6.18.0\n", with: ""))? == "alpha: system.kernel: missing required field"
}

test valid_fixture {
  let snapshot = observe.read(fp"{VALID}")?
  assert snapshot.host == "alpha"
  assert snapshot.secret_files[0].names == ["ALPHA_TOKEN"]
}

test invalid_utf8 { |ctx|
  let dir = test.temp_dir(ctx)?
  fp"{dir}/bad.json".write(bytes.from_ints([255, 254])?)?
  match observe.read(fp"{dir}/bad.json") {
    Ok(_) => assert false, "expected a refusal"
    Err(error) => assert error.message == f"{dir}/bad.json: file: snapshot is not UTF-8"
  }
  match observe.read(fp"{dir}/missing.json") {
    Ok(_) => assert false, "expected a refusal"
    Err(error) => assert error.message == f"{dir}/missing.json: file: missing snapshot"
  }
}

test invalid_documents {
  let text = fp"{VALID}".read_text()?
  let cases = [
    ["schema", replaced(text, "\"schema\": 1", "\"schema\": 2"), "schema: schema: unsupported schema 2"],
    [
      "secret-value",
      replaced(text, "\"path\": \"/etc/alpha.env\",", "\"path\": \"/etc/alpha.env\", \"value\": \"canary-value\","),
      "secret-value: secret_files[0].value: unknown key",
    ],
    ["digest", replaced(text, DIGEST, "abc"), "digest: files[0].sha256: expected a 64-hex digest"],
    [
      "env-value",
      replaced(text, "\"ALPHA_TOKEN\"", "\"ALPHA_TOKEN=canary-value\""),
      "env-value: secret_files[0].names[0]: expected an environment variable name",
    ],
    ["image-id", replaced(text, IMAGE, "sha256:abc"), "image-id: containers[0].image_id: expected a sha256 image id"],
    ["missing-kernel", replaced(text, "\"kernel\": \"6.18.0\",", ""), "missing-kernel: system.kernel: missing required field"],
    ["timestamp", replaced(text, "\"observed_at\": \"2026-11-30T00:00:00Z\"", "\"observed_at\": \"2026-11-30\""), "timestamp: observed_at: expected a UTC timestamp like 2026-11-30T12:00:00Z"],
    ["date", replaced(text, "\"observed_at\": \"2026-11-30T00:00:00Z\"", "\"observed_at\": \"2026-02-30T00:00:00Z\""), "date: observed_at: invalid timestamp"],
    ["state", replaced(text, "\"started\"", "\"flying\""), "state: services[0].state: unsupported state 'flying'"],
    ["mode", replaced(text, "\"0755\"", "\"755\""), "mode: files[0].mode: expected a four-digit octal mode"],
    ["relative", replaced(text, "\"/etc/init.d/sshd\"", "\"etc/init.d/sshd\""), "relative: files[0].path: expected an absolute path"],
    ["host", replaced(text, "\"host\": \"alpha\"", "\"host\": \"Alpha\""), "host: host: expected a host id"],
    ["transport", replaced(text, "\"transport\": \"ssh\"", "\"transport\": \"ftp\""), "transport: transport: unsupported transport 'ftp'"],
  ]
  for case in cases {
    let message = validation_refusal(case[1], case[0])?
    assert message == case[2], f"{case[0]}: {message}"
    assert "canary-value" not in message
  }
}

test write_stays_under_work { |ctx|
  let root = test.temp_dir(ctx)?
  fp"{root}/.work".mkdir()?
  let snapshot = observe.read(fp"{VALID}")?
  let written = observe.write(root, fp"{root}/.work/obs", snapshot)?
  assert observe.read(written)?.host == "alpha"
  assert written.metadata()?.mode % 512 == 384
  assert fp"{root}/.work/obs".metadata()?.mode % 512 == 448
  match observe.write(root, fp"{root}/obs", snapshot) {
    Ok(_) => assert false, "expected a refusal"
    Err(error) => assert error.message == f"{root}/obs: out: snapshots must stay under .work/"
  }
  match observe.work_directory(root, fp"{root}/.work-escape/obs") {
    Ok(_) => assert false, "expected a refusal"
    Err(error) => assert "must stay under .work/" in error.message
  }
  assert observe.work_directory(root, fp"{root}/.work")? == fp"{root}/.work".resolve()?
}

test summaries_keep_their_field_order {
  let snapshot = observe.read(fp"{VALID}")?
  let body = observe.summaries_json([observe.summary(snapshot)])?
  assert body == "{\n  \"ok\": true,\n  \"snapshots\": [\n    {\n      \"host\": \"alpha\",\n      \"services\": 1,\n      \"files\": 1,\n      \"secret_files\": 1,\n      \"containers\": 1\n    }\n  ]\n}"
  assert observe.summaries_json([])? == "{\n  \"ok\": true,\n  \"snapshots\": []\n}"
}

proc fixture_root(dir: Path, hosts: List[Str]) [env, fs, process, time, error] -> Result[Path] {
  let _ = fs.copy_tree("tests/fixtures/valid/inventory", fp"{dir}/inventory", parents: true)?
  let valid = observe.read(fp"{VALID}")?
  for name in hosts {
    let kind = if name == "beta" { "guest_ssh" } else { "ssh" }
    let _ = observe.write(dir, fp"{dir}/.work/obs", {...valid, host: name, transport: kind})?
  }
  Ok(dir)
}

test check_command { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?, ["alpha", "beta"])?
  let loaded = inventory.load(root)?
  let listed = observe.command(loaded, root, args_of(["observe", "--check", "--json"]))
  assert listed.code == 0 and listed.err.is_empty()
  let data = json.decode(listed.out[0])?.require(Listed)?
  assert data.ok
  assert [item.host for item in data.snapshots] == ["alpha", "beta"]
  let text = observe.command(loaded, root, args_of(["observe", "--check", "--host", "beta"]))
  assert text.out == ["beta: 1 services, 1 files, 1 secret files, 1 containers"]

  fp"{root}/.work/obs/beta.json".remove()?
  let missing = observe.command(loaded, root, args_of(["observe", "--check"]))
  assert missing.code == 1
  assert missing.err == [f"{root}/.work/obs/beta.json: file: missing snapshot"]

  let outside = observe.command(loaded, root, args_of(["observe", "--check", "--out", f"{root}/obs"]))
  assert outside.code == 1
  assert outside.err == [f"{root}/obs: out: snapshots must stay under .work/"]
}

test observe_refuses_hosts_and_flags { |ctx|
  let root = fixture_root(test.temp_dir(ctx)?, [])?
  let loaded = inventory.load(root)?
  let unknown = observe.command(loaded, root, args_of(["observe", "--check", "--host", "ghost"]))
  assert unknown.code == 2
  assert unknown.err == ["iac: error: unknown host 'ghost'\nRun 'iac -h' for usage."]
  let real = inventory.load(fs.cwd()?)?
  let unmanaged = observe.command(real, fs.cwd()?, args_of(["observe", "--check", "--host", "sentry"]))
  assert unmanaged.code == 2
  assert "not managed" in unmanaged.err[0]
  assert observe.misuse(args_of(["observe", "--check", "--obs", ".work/obs"])) == "only --host, --out, --check and --json are valid with observe"
  assert observe.misuse(args_of(["observe", "--check", "--obs", ""])) == null
  assert observe.misuse(args_of(["observe", "--verify"])) == "only --host, --out, --check and --json are valid with observe"
}

test duplicate_service_records_are_refused {
  let first = records()
  for row in ["V\tsshd\tdefault\tstarted", "V\tsshd\tdefault\tstopped"] {
    let message = parse_refusal(first + "\n" + row)?
    assert message == "alpha: service: duplicate service record", message
  }
  let snapshot = observe.parse("alpha", "ssh", first, OBSERVED_AT)?
  let duplicated = {...snapshot, services: snapshot.services + snapshot.services}
  assert "duplicate service" in validation_refusal(json.encode(duplicated)?, "snapshot")?
}

test duplicate_file_records_are_refused {
  let first = records()
  for row in [
    f"F\t/etc/init.d/sshd\t755\troot\troot\t1024\t{DIGEST}",
    f"F\t/etc/init.d/sshd\t644\troot\troot\t1025\t{DIGEST}",
  ] {
    let message = parse_refusal(first + "\n" + row)?
    assert message == "alpha: file: duplicate file record", message
  }
  let snapshot = observe.parse("alpha", "ssh", first, OBSERVED_AT)?
  let duplicated = {...snapshot, files: snapshot.files + snapshot.files}
  assert "duplicate path" in validation_refusal(json.encode(duplicated)?, "snapshot")?
}

test duplicate_container_records_are_refused {
  let first = records()
  for row in [
    f"C|/alpha|example/alpha:1|{IMAGE}|running|2026-11-29T23:00:00Z|",
    f"C|alpha|example/alpha:1|{IMAGE}|exited|2026-11-29T23:00:00Z|canary-value",
  ] {
    let message = parse_refusal(first + "\n" + row)?
    assert message == "alpha: container: duplicate container record", message
    assert "canary-value" not in message
  }
  let snapshot = observe.parse("alpha", "ssh", first, OBSERVED_AT)?
  let duplicated = {...snapshot, containers: snapshot.containers + snapshot.containers}
  assert "duplicate container" in validation_refusal(json.encode(duplicated)?, "snapshot")?
}

test different_record_identities_still_parse {
  let stdout = records() + "\n" + [
    "V\tsshd\tboot\tstarted",
    f"F\t/etc/init.d/other\t755\troot\troot\t1024\t{DIGEST}",
    f"C|/other|example/alpha:1|{IMAGE}|running|2026-11-29T23:00:00Z|",
    "M|/other|/srv/other|/data|true",
    "N|/other|ALPHA_TOKEN",
    "P|other|127.0.0.1:8081->8080/tcp",
  ].join("\n")
  let snapshot = observe.parse("alpha", "ssh", stdout, OBSERVED_AT)?
  assert snapshot.services.len() == 2 and snapshot.files.len() == 2 and snapshot.containers.len() == 2
  for entry in snapshot.containers {
    assert entry.mounts.len() == 1 and entry.env_names == ["ALPHA_TOKEN"] and entry.ports.len() == 1
  }
}
