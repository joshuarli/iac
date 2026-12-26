##! Install the pinned toolchain into .tools/bin, and on a Mac also that of its Linux guests into .tools/linux/bin, for the disks that are built there. Run with `sh bootstrap/buildlib-tasks tools/setup.xsh`.
##!
##! XSH comes from the locks that iac uses, other owned tools from tools.lock.json and upstream ones from
##! sources.lock.json. All are verified by Buildlib and cached by digest, so a repeat run needs no network.

use locks
use safe_extract
use targets
use tool_cache
use tool_install

error SetupError = Failed

const OWNED = ["git", "ssh"]
const RUNTIME = ["xsh", "xsht"]

# XSH #136 rejects the imported downloader when passed directly as a callback.
proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  tool_install.fetch_release(url, size, dest)
}

proc text_field(item: locks.Input, key: Str) -> Result[Str, Error] {
  match item.extra.get(key) ?? null {
    text is Str if text != "" => Ok(text)
    else => Err(SetupError.Failed(f"sources.lock.json: {item.name}: {key} must be a nonempty string"))
  }
}

# The pin of an XSH program in a lock of iac's bootstrap, whose rows are: target, URL, size, SHA-256 and revision.
proc runtime_input(lock: Path, program: Str, triple: Str) -> Result[locks.Input, Error] {
  for line in lock.read_text()?.lines() {
    let row = line.split(" ")
    if row.len() == 5 and row[0] == triple {
      let extra: Map[Any] = {program: program}
      return Ok(locks.Input(
        name: f"{program}-{triple}", version: row[4], sha256: row[3], urls: [row[1]], size: row[2].parse_int()?, role: null, target: triple,
        license: null, purpose: null, extra:,
      ))
    }
  }
  Err(SetupError.Failed(f"{lock} pins no {program} for {triple}"))
}

# Replace the link in one rename, so a concurrent launcher never finds it missing.
proc link(bin: Path, program: Str, target: Path) -> Result[Unit, Error] {
  if !target.exists()? {
    return Err(SetupError.Failed(f"{program}: {target} is missing; remove its cache entry and run setup again"))
  }
  let nonce = hash.sha256(random.bytes(32)?).hex()[0..16]
  let staged = fp"{bin}/.{program}.{nonce}"
  defer staged.remove(missing_ok: true)
  fs.symlink(target, staged)?
  staged.rename(to: bin / program, overwrite: true)?
  print f"{program} -> {target}"
  Ok()
}

proc install_source(item: locks.Input, cache: Path, bin: Path) -> Result[Unit, Error] {
  let program = text_field(item, "program")?
  let entry = cache / item.sha256
  if "member" not in item.extra {
    let file = locks.fetch_input(item, entry / program)?
    file.chmod(0o755)?
    return link(bin, program, file)
  }
  let member = text_field(item, "member")?
  let tree = entry / "tree"
  if !tree.exists()? {
    let archive_file = locks.fetch_input(item, entry / "archive.tar.gz")?
    let staged = fs.temp_sibling(tree)?
    defer staged.remove()
    safe_extract.extract(archive_file, staged)?
    staged.rename(to: tree)?
    archive_file.remove()?
  }
  link(bin, program, tree / member)
}

proc setup(root: Path) -> Result[Unit, Error] {
  let native = targets.native_target()?.triple
  install_all(root, native, root / ".tools/bin")?
  if native == "aarch64-apple-darwin" { install_all(root, "aarch64-unknown-linux-musl", root / ".tools/linux/bin")? }
  Ok()
}

proc install_all(root: Path, triple: Str, bin: Path) -> Result[Unit, Error] {
  let sources = locks.load_sources(root / "sources.lock.json")?
  let home = env.get_or("HOME", "")?
  let home_cache = env.get_or("XDG_CACHE_HOME", if home == "" { "" } else { f"{home}/.cache" })?
  if !home_cache.starts_with("/") {
    return Err(SetupError.Failed("set HOME or XDG_CACHE_HOME to an absolute path"))
  }
  let cache = fp"{home_cache}/boxes/tools"
  cache.mkdir(parents: true)?
  bin.mkdir(parents: true)?
  for program in RUNTIME { install_source(runtime_input(root.parent() / f"bootstrap/{program}.lock", program, triple)?, cache, bin)? }
  for item in sources.inputs {
    if item.target == triple {
      install_source(item, cache, bin)?
    }
  }
  for tool in OWNED {
    let directory = tool_install.install(root / "tools.lock.json", tool, tool_cache.default_cache_directory()?, triple, fetch_release)?
    for program in tool_cache.program_names(tool)? {
      link(bin, program, directory / program)?
    }
  }
  Ok()
}

if args != [] {
  eprint "usage: setup.xsh"
  exit 2
}
match setup(process.script_path()?.resolve()?.parent().parent()) {
  Ok(_) => {}
  Err(failure) => {
    eprint f"setup: {failure.message}"
    exit 1
  }
}
