use prereqs
use workflow

const FIXTURE = "tests/fixtures/delegation/integration.toml"
const STEM = "jaq-x86_64-unknown-linux-musl"
const REVISION = rx"^[0-9a-f]{40}$"

pure message_of(result: Result[Unit, prereqs.PrereqError]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

pure workflow_message(result: Result[Unit, workflow.WorkflowError]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

pure contract_message(result: Result[List[workflow.Contract], workflow.WorkflowError]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

pure checkout_name(call: Str) -> Str {
  let words = call.split(" ")
  let parts = words[1].split("/")
  parts[parts.len() - 1]
}

pure jaq_message(result: Result[workflow.JaqAsset, workflow.WorkflowError]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

pure sibling_message(result: Result[List[workflow.Exported], workflow.WorkflowError]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

pure install_message(result: Result[Str, workflow.WorkflowError]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

pure names(exported: List[workflow.Exported]) -> List[Str] {
  [entry.name for entry in exported]
}

proc fixture() [fs, error] -> Result[Str] {
  Ok(f"{fs.cwd()?}/{FIXTURE}")
}

test parse_version {
  assert prereqs.parse_version("3.12.0")? == [3, 12, 0]
  assert prereqs.parse_version("3.2.0\n")? == [3, 2, 0]
  match prereqs.parse_version("jaq") {
    Ok(_) => assert false, "a word is not a version"
    Err(failure) => assert failure.message == "cannot read a version from 'jaq'"
  }
}

test at_least_pads_short_versions {
  assert prereqs.at_least([3, 12], [3, 12])
  assert prereqs.at_least([3, 12, 0, 1], [3, 12])
  assert !prereqs.at_least([3, 11, 9], [3, 12])
  assert prereqs.at_least([3, 13], [3, 12])
}

test python_floor {
  assert message_of(prereqs.check_python([3, 12, 0])) == ""
  let refused = message_of(prereqs.check_python([3, 11, 9]))
  assert "3.12" in refused
  assert refused == "Python 3.11.9 is not supported; Python 3.12 or newer is required"
}

test jaq_floor {
  assert message_of(prereqs.check_jaq([3, 0, 0])) == ""
  assert message_of(prereqs.check_jaq([3, 2, 0])) == ""
  let refused = message_of(prereqs.check_jaq([2, 1, 0]))
  assert "3.0.0" in refused
  assert refused == "jaq 2.1.0 is not supported; jaq 3.0.0 or newer is required (pinned 3.2.0)"
}

test known_machines {
  assert workflow.jaq_asset("x86_64")?.name == "jaq-x86_64-unknown-linux-musl.tar.xz"
  assert workflow.jaq_asset("amd64")?.name == workflow.jaq_asset("x86_64")?.name
  assert workflow.jaq_asset("arm64")?.name == workflow.jaq_asset("aarch64")?.name
  assert workflow.jaq_asset("aarch64")?.checksum == "JAQ_SHA256_AARCH64"
}

test unknown_machine_fails {
  let refused = jaq_message(workflow.jaq_asset("riscv64"))
  assert "riscv64" in refused
  assert refused == "no pinned jaq asset for riscv64"
}

test path_spelling_follows_python {
  assert workflow.py_path("/a//b/./c/") == "/a/b/c"
  assert workflow.py_path("//a") == "//a"
  assert workflow.py_path("///a") == "/a"
  assert workflow.py_path("./a/../b") == "a/../b"
  assert workflow.py_path("") == "."
  assert workflow.py_path("/") == "/"
  assert workflow.py_join("/rt", "siblings") == "/rt/siblings"
  assert workflow.py_join("/rt", "/abs/x") == "/abs/x"
  assert workflow.py_join(".", "x") == "x"
  assert workflow.py_parent("/rt/bin/jaq") == "/rt/bin"
  assert workflow.py_parent("/jaq") == "/"
  assert workflow.py_parent("jaq") == "."
}

test python_error_spelling {
  assert workflow.os_message("/x/env", "/x/env: No such file or directory (os error 2)") == "[Errno 2] No such file or directory: '/x/env'"
  assert workflow.launch_message("git", "executable not found: \"git\"") == "[Errno 2] No such file or directory: 'git'"
  assert workflow.tuple_repr(["jaq", "--version"]) == "('jaq', '--version')"
  assert workflow.tuple_repr(["jaq"]) == "('jaq',)"
}

test fixture_pins_four_scopes {
  let contracts = workflow.load_contract(fixture()?)?
  assert [contract.scope for contract in contracts] == ["stats", "stuff", "discover", "usr"]
  for contract in contracts {
    assert REVISION.matches(contract.revision), f"{contract.scope} revision"
    assert contract.remote.starts_with("https://github.com/"), f"{contract.scope} remote"
  }
}

test fixture_refusals { |ctx|
  let dir = test.temp_dir(ctx)?
  let stats = "[scopes.stats]\nrepository = \"stats\"\nremote = \"https://github.com/x/stats.git\"\nrevision = \"101c68b995ba65f12a8052797e84f827116386b9\"\n"
  fp"{dir}/schema.toml".write("schema = 2\n")?
  assert contract_message(workflow.load_contract(f"{dir}/schema.toml")) == f"{dir}/schema.toml: schema is not 1"
  fp"{dir}/scopes.toml".write("schema = 1\n" + stats)?
  assert contract_message(workflow.load_contract(f"{dir}/scopes.toml")) == f"{dir}/scopes.toml: scopes must name stats, stuff, discover, usr"
  let missing = f"{dir}/nope.toml"
  assert contract_message(workflow.load_contract(missing)) == f"[Errno 2] No such file or directory: '{missing}'"
}

test commands_fetch_the_pinned_revision {
  let contract = workflow.load_contract(fixture()?)?[2]
  assert contract.scope == "discover"
  let commands = workflow.sibling_commands("/tmp/checkout", contract.remote, contract.revision)
  assert commands[0] == ["init", "--quiet", "/tmp/checkout"]
  assert ["-C", "/tmp/checkout", "remote", "add", "origin", contract.remote] in commands
  assert contract.revision in commands[2]
  assert commands[3][commands[3].len() - 1] == "FETCH_HEAD"
}

proc fake_git(dir: Path, scopes: List[workflow.Contract], zeros: Bool) [fs, error] -> Result[List[Str]] {
  let heads = fp"{dir}/heads"
  heads.mkdir(parents: true)?
  for contract in scopes {
    let head = if zeros { "0000000000000000000000000000000000000000" } else { contract.revision }
    fp"{heads}/{workflow.py_name(contract.repository)}".write(head + "\n")?
  }
  let script = fp"{dir}/git.sh"
  script.write("dir=$(dirname \"$0\")\nprintf '%s\\n' \"$*\" >> \"$dir/calls\"\nif [ -f \"$dir/forbid\" ]; then\n  for word in \"$@\"; do\n    [ \"$(basename \"$word\")\" = \"$(cat \"$dir/forbid\")\" ] && exit 9\n  done\nfi\nif [ \"$3\" = rev-parse ]; then\n  cat \"$dir/heads/$(basename \"$2\")\"\nfi\n")?
  Ok(["sh", f"{script}"])
}

test checkout_exports_per_scope_paths { |ctx|
  let dir = test.temp_dir(ctx)?
  let git = fake_git(dir, workflow.load_contract(fixture()?)?, false)?
  let exported = workflow.checkout_siblings(fixture()?, f"{dir}/out", git, false)?
  assert names(exported) == ["IAC_SIBLING_STATS", "IAC_SIBLING_STUFF", "IAC_SIBLING_DISCOVER", "IAC_SIBLING_USR"]
  assert exported[1].value.ends_with("laputa-systems/stuff")
  assert exported[1].value == f"{dir}/out/laputa-systems/stuff"
  assert fp"{dir}/calls".read_lines()?.len() == 20
}

test wrong_revision_fails { |ctx|
  let dir = test.temp_dir(ctx)?
  let git = fake_git(dir, workflow.load_contract(fixture()?)?, true)?
  let refused = sibling_message(workflow.checkout_siblings(fixture()?, f"{dir}/out", git, false))
  assert "expected" in refused
  assert refused == f"stats: {dir}/out/stats is at 0000000000000000000000000000000000000000, expected 101c68b995ba65f12a8052797e84f827116386b9"
}

test failing_git_names_the_command { |ctx|
  let dir = test.temp_dir(ctx)?
  let git = ["sh", "-c", "exit 3", "git"]
  let refused = sibling_message(workflow.checkout_siblings(fixture()?, f"{dir}/out", git, false))
  assert refused == f"Command ('sh', '-c', 'exit 3', 'git', 'init', '--quiet', '{dir}/out/stats') returned non-zero exit status 3."
}

test public_only_checkout_still_verifies_every_public_revision { |ctx|
  let dir = test.temp_dir(ctx)?
  let git = fake_git(dir, workflow.load_contract(fixture()?)?, false)?
  fp"{dir}/forbid".write("discover")?
  let exported = workflow.checkout_siblings(fixture()?, f"{dir}/out", git, true)?
  let calls = fp"{dir}/calls".read_lines()?
  let checked = [checkout_name(call) for call in calls if call.ends_with(" rev-parse HEAD")]
  assert names(exported) == ["IAC_SIBLING_STATS", "IAC_SIBLING_STUFF", "IAC_SIBLING_USR"]
  assert checked == ["stats", "stuff", "usr"]
}

test append_env { |ctx|
  let dir = test.temp_dir(ctx)?
  workflow.append_env(f"{dir}/env", [{name: "A", value: "1"}, {name: "B", value: "two"}])?
  assert fp"{dir}/env".read_text()? == "A=1\nB=two\n"
  workflow.append_env(f"{dir}/env", [{name: "C", value: "3"}])?
  assert fp"{dir}/env".read_text()? == "A=1\nB=two\nC=3\n"
  workflow.append_path(f"{dir}/path", "/opt/bin")?
  assert fp"{dir}/path".read_text()? == "/opt/bin\n"
}

proc make_archive(dir: Path, version: Str) [fs, error] -> Result[Str] {
  let source = fp"{dir}/src"
  source.mkdir(parents: true)?
  fp"{source}/{STEM}".write(f"#!/bin/sh\nprintf 'jaq {version}\\n'\n")?
  let published = fp"{dir}/downloads"
  published.mkdir(parents: true)?
  archive.create(fp"{published}/{STEM}.tar.xz", source, [fp"{STEM}"], .Tar)?
  Ok(hash.sha256(fp"{published}/{STEM}.tar.xz")?.hex())
}

proc fake_fetch(dir: Path, flaky: Int) [fs, error] -> Result[workflow.Fetch] {
  fp"{dir}/fetch.sh".write(f"dir=$(dirname \"$0\")\nprintf '%s\\n' \"$3\" >> \"\$dir/fetched\"\nif [ \"$(wc -l < \"\$dir/fetched\")\" -le {flaky} ]; then\n  echo transient >&2\n  exit 7\nfi\ncp \"\$dir/downloads/{STEM}.tar.xz\" \"$2\"\n")?
  Ok({argv: ["sh", f"{dir}/fetch.sh"], delay_ms: 0})
}

pure jaq_environment(digest: Str) -> Map[Str] {
  {JAQ_VERSION: "3.2.0", JAQ_RELEASE: "release-test", JAQ_SHA256_X86_64: digest}
}

test install_verifies_digest_and_version { |ctx|
  let dir = test.temp_dir(ctx)?
  let digest = make_archive(dir, "3.2.0")?
  let fetch = fake_fetch(dir, 0)?
  let binary = workflow.install_jaq(jaq_environment(digest), f"{dir}/runner", "x86_64", "https://example.invalid/jaq", fetch)?
  assert binary == f"{dir}/runner/bin/jaq"
  assert fp"{binary}".executable()?
  assert fp"{dir}/fetched".read_text()? == f"https://example.invalid/jaq/release-test/{STEM}.tar.xz\n"
}

test install_retries_a_transient_download { |ctx|
  let dir = test.temp_dir(ctx)?
  let digest = make_archive(dir, "3.2.0")?
  let fetch = fake_fetch(dir, 1)?
  let binary = workflow.install_jaq(jaq_environment(digest), f"{dir}/runner", "x86_64", "https://example.invalid/jaq", fetch)?
  assert fp"{dir}/fetched".read_lines()?.len() == 2
  assert fp"{binary}".is_file()?
}

test install_gives_up_after_three_downloads { |ctx|
  let dir = test.temp_dir(ctx)?
  let digest = make_archive(dir, "3.2.0")?
  let fetch = fake_fetch(dir, 3)?
  let refused = install_message(workflow.install_jaq(jaq_environment(digest), f"{dir}/runner", "x86_64", "https://example.invalid/jaq", fetch))
  assert refused == "transient"
  assert fp"{dir}/fetched".read_lines()?.len() == 3
}

test install_rejects_a_wrong_digest { |ctx|
  let dir = test.temp_dir(ctx)?
  let _ = make_archive(dir, "3.2.0")?
  let fetch = fake_fetch(dir, 0)?
  let zeros = "0000000000000000000000000000000000000000000000000000000000000000"
  let refused = install_message(workflow.install_jaq(jaq_environment(zeros), f"{dir}/runner", "x86_64", "https://example.invalid/jaq", fetch))
  assert "expected" in refused
  assert refused.starts_with(f"{STEM}.tar.xz: ")
  assert refused.ends_with(f", expected {zeros}")
}

test install_rejects_a_different_version { |ctx|
  let dir = test.temp_dir(ctx)?
  let digest = make_archive(dir, "3.1.0")?
  let fetch = fake_fetch(dir, 0)?
  let refused = install_message(workflow.install_jaq(jaq_environment(digest), f"{dir}/runner", "x86_64", "https://example.invalid/jaq", fetch))
  assert "expected jaq 3.2.0" in refused
  assert refused == "jaq reported 'jaq 3.1.0', expected jaq 3.2.0"
}

test install_names_a_missing_setting { |ctx|
  let dir = test.temp_dir(ctx)?
  let fetch = fake_fetch(dir, 0)?
  let missing: Map[Str] = {JAQ_VERSION: "3.2.0", JAQ_RELEASE: "release-test"}
  let refused = install_message(workflow.install_jaq(missing, f"{dir}/runner", "x86_64", "https://example.invalid/jaq", fetch))
  assert refused == "JAQ_SHA256_X86_64 is not set"
  assert !fp"{dir}/runner".exists()?
}

test the_gate_fetcher_reads_a_local_url { |ctx|
  let dir = test.temp_dir(ctx)?
  let digest = make_archive(dir, "3.2.0")?
  fp"{dir}/downloads/release-test".mkdir(parents: true)?
  fp"{dir}/downloads/{STEM}.tar.xz".rename(to: fp"{dir}/downloads/release-test/{STEM}.tar.xz")?
  let local: workflow.Fetch = {...workflow.curl(), delay_ms: 0}
  let binary = workflow.install_jaq(jaq_environment(digest), f"{dir}/runner", "amd64", f"file://{dir}/downloads", local)?
  assert fp"{binary}".executable()?
}
