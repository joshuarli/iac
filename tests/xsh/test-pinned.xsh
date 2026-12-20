# bootstrap/pinned with an empty runtime cache, as on a fresh CI runner. The verified bytes already
# cached are offered as the download, so nothing is fetched.

error PinnedError = Missing

const TARGETS: Map[Str] = {
  "Darwin arm64": "aarch64-apple-darwin", "Linux x86_64": "x86_64-unknown-linux-musl", "Linux aarch64": "aarch64-unknown-linux-musl", "Linux arm64": "aarch64-unknown-linux-musl",
}

type Ran = {ok: Bool, stdout: Str, stderr: Str}

proc cached(tool: Str) -> Result[Path, Error] {
  let host = system.uname()?
  let target = TARGETS.get(f"{host.sysname} {host.machine}") ?? ""
  let home_cache = env.get_or("XDG_CACHE_HOME", f"{env.get("HOME")?}/.cache")?
  let cache = Path(env.get_or("IAC_XSH_CACHE", f"{home_cache}/usr-xsh")?)
  for line in fp"bootstrap/{tool}.lock".read_text()?.lines() {
    let words = line.split(" ")
    if words.len() == 5 and words[0] == target { return Ok(cache / words[3]) }
  }
  Err(PinnedError.Missing(f"bootstrap/{tool}.lock pins nothing for {host.sysname} {host.machine}"))
}

proc launch(dir: Path, tool: Str, argv: List[Str]) -> Result[Ran, Error] {
  let cache = dir / "cache"
  let asset = cached(tool)?
  let out = run.capture --text IAC_XSH_CACHE=$cache IAC_XSH_ASSET=$asset sh bootstrap/pinned $tool @argv
  Ok(Ran(ok: out.status.ok, stdout: out.stdout, stderr: out.stderr))
}

test a_fresh_cache_publishes_and_starts_the_runtime { |ctx|
  let ran = launch(test.temp_dir(ctx)?, "xsh", ["--version"])?
  assert ran.ok, ran.stderr
  assert ran.stdout.starts_with("xsh "), ran.stdout
}

test a_fresh_cache_publishes_and_starts_the_tooling { |ctx|
  let ran = launch(test.temp_dir(ctx)?, "xsht", ["--help"])?
  assert ran.ok, ran.stderr
  assert ran.stdout.starts_with("xsht "), ran.stdout
}
