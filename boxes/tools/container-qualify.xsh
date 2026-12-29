##! Qualify a locally loaded development image through Boxes' container implementation.

use containers
use limits
use templates

error QualificationError = Failed

proc checked(words: List[Str]) -> Result[Str, Error] {
  let out = run.capture --text @words
  if !out.status.ok { return Err(QualificationError.Failed(f"{words[0]} exited {out.status.exit_code()?}: {out.stderr}")) }
  Ok(out.stdout)
}

proc inside(client: Path, id: Str, argv: List[Str]) -> Result[Str, Error] {
  checked(containers.command(client, id, "qualification", false, argv))
}

proc qualify(image: Str) -> Result[Unit, Error] {
  if !regex.compile("^sha256:[0-9a-f]{64}$")?.matches(image) {
    return Err(QualificationError.Failed("give the SHA-256 image ID of an image already loaded in ctrs"))
  }
  let root = process.script_path()?.resolve()?.parent().parent()
  let client = root / ".tools/bin/ctrs"
  let git = root / ".tools/bin/git"
  let _ = checked([client.display(), "client", "--host", "unix:///run/ctrs/docker.sock", "image", "inspect", image])?
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  let work = fs.temp_sibling(scratch / "container-qualify")?
  work.mkdir()?
  let id = hash.sha256(random.bytes(16)?).hex()[0..16]
  var attempted = false
  errdefer {
    var safe = true
    if attempted {
      if let Err(failure) = containers.remove(client, id) {
        eprint f"container cleanup failed: {failure.message}; files are left in {work}"
        safe = false
      }
    }
    if safe {
      if let Err(failure) = work.remove() { eprint f"qualification files could not be removed from {work}: {failure.message}" }
    }
  }
  let workspace = work / "workspace"
  let source = workspace / "source"
  source.mkdir(parents: true)?
  (source / "CMakeLists.txt").write("cmake_minimum_required(VERSION 3.20)\nproject(boxes_qualification C)\nadd_executable(proof hello.c)\n")?
  (source / "hello.c").write("#include <stdio.h>\nint main(void) { puts(\"boxes development image\"); return 0; }\n")?
  let _ = checked([git.display(), "-c", "init.templateDir=/dev/null", "init", "--quiet", source.display()])?
  let _ = checked([git.display(), "-C", source.display(), "add", "CMakeLists.txt", "hello.c"])?
  let _ = checked([git.display(), "-C", source.display(), "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "-c", "user.name=Boxes", "-c", "user.email=boxes@example.invalid", "commit", "--quiet", "-m", "fixture"])?
  let template = templates.load(root / "templates", "container")?
  guard let original = template.container else { return Err(QualificationError.Failed("the container template has no budget")) }
  let made_from = templates.ContainerSource(image:, budget: original.budget)
  eprint f"qualification files: {work}"
  eprint f"qualification containers: boxes-{id}, boxes-budget-{id}"
  attempted = true
  containers.start(client, id, "qualification", made_from, work)?
  let owner = fs.stat(workspace)?.uid
  let actual = inside(client, id, ["id", "-u"])?
  if owner == 0 or actual.trim() != f"{owner}" { return Err(QualificationError.Failed("the container did not run as the non-root workspace owner")) }
  let _ = inside(client, id, ["git", "clone", "--quiet", "file:///workspace/source", "/workspace/checkout"])?
  let _ = inside(client, id, ["python3", "-c", "import ssl, sqlite3, ctypes"])?
  let _ = inside(client, id, ["cmake", "-S", "/workspace/checkout", "-B", "/workspace/build", "-G", "Unix Makefiles", "-DCMAKE_EXE_LINKER_FLAGS=-static"])?
  let _ = inside(client, id, ["cmake", "--build", "/workspace/build", "--parallel", "1"])?
  let output = inside(client, id, ["/workspace/build/proof"])?
  if output != "boxes development image\n" { return Err(QualificationError.Failed("the compiled program produced unexpected output")) }
  let control = inside(client, id, ["sh", "-c", "touch /workspace/control"])?
  if control != "" or !(workspace / "control").exists()? { return Err(QualificationError.Failed("the workspace is not writable by the container user")) }
  let timeout = limits.Limits(seconds: 1, bytes: null)
  let words = containers.limited(client, id, "qualification", image, workspace, timeout, ["sh", "-c", "touch /workspace/started; sleep 5; touch /workspace/late"])?
  let ended = run.capture --text @words
  time.sleep(5s)?
  if ended.status.exit_code()? != limits.TIMED_OUT or !(workspace / "started").exists()? or (workspace / "late").exists()? {
    return Err(QualificationError.Failed(f"timeout did not stop the command: status {ended.status.exit_code()?}; {ended.stderr}"))
  }
  let cap = limits.Limits(seconds: null, bytes: 2)
  let capped = containers.limited(client, id, "qualification", image, workspace, cap, ["sh", "-c", "printf 1234"])?
  let over = run.capture --text @capped
  if over.status.exit_code()? != limits.TOO_MUCH or over.stdout != "12" {
    return Err(QualificationError.Failed(f"output limit failed: status {over.status.exit_code()?}; {over.stderr}"))
  }
  containers.remove(client, id)?
  attempted = false
  work.remove()?
  print f"development image smoke passed: {image}"
  Ok()
}

if args.len() != 1 {
  eprint "usage: xsh tools/container-qualify.xsh -- sha256:IMAGE_ID"
  exit 2
}
match qualify(args[0]) {
  Ok(_) => {}
  Err(failure) => { eprint f"container-qualify: {failure.message}"; exit 1 }
}
