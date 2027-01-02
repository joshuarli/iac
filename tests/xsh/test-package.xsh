use package
use records

const REVISION = "0123456789abcccccccccccccccccccccccccccc"
const IMAGE = "debian@sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
const WHEN = "2026-12-13T00:00:00Z"

pure probe() -> records.Probe {
  records.Probe(command: "true", expect: "ok", timeout: 5, release_field: null)
}

pure native() -> records.Workload {
  records.Native(records.Desired(
    target: records.Target(workload: "tansu", environment: "production", host: "lisa", disposable: false),
    root: "/opt/tansu", services: ["tansu"], config: [], probe: probe(), retain: 3, selected: null, marker_service: null,
    backup: null, restart: null, restart_on_release: true, account: null, secrets: [],
  ))
}

pure container() -> records.Workload {
  records.Container(records.ContainerDesired(
    target: records.Target(workload: "nanoshop", environment: "production", host: "lisa", disposable: false),
    mode: "production", container: "nanoshop-native", port: 18464, health_host: "shop.17166969.xyz",
    install_root: "/var/lib/iac/nanoshop-native", staging_root: "/home/josh/.cache/nanoshop-native",
    activator: ["sh", "{stage}/activate_linux.sh"], mounts: ["/state"], probe: probe(), selected: null, marker_service: null, backup: null,
  ))
}

proc tree(dir: Path) [fs, error] -> Result[Path] {
  let root = fp"{dir}/tree"
  fp"{root}/bin".mkdir(parents: true)?
  fp"{root}/bin/tansu".write("\u{7f}ELF binary")?
  fp"{root}/bin/tansu".chmod(0o755)?
  fp"{root}/README".write("hello\n")?
  fp"{root}/README".chmod(0o644)?
  fp"{root}/tansu".symlink(to: p"bin/tansu")?
  Ok(root)
}

pure request(workload: records.Workload, source: Path, out: Path) -> package.Request {
  package.Request(
    workload:, tree: source, out:, revision: REVISION, executable: "bin/tansu", image: null, user: null,
    variables: [], secrets: [], built_at: WHEN,
  )
}

pure refusal(result: Result[records.Descriptor, package.PackageError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => error.message
  }
}

test native_package_round_trips { |ctx|
  let dir = test.temp_dir(ctx)?
  let source = tree(dir)?
  let out = fp"{dir}/out"
  let made = package.package({...request(native(), source, out), variables: ["PORT=3001"], secrets: ["TANSU_TOKEN"]})?
  let loaded = records.load_descriptor(fp"{out}/artifact.json")?
  assert loaded == made
  assert loaded.release == "0123456789ab" and loaded.executable == "bin/tansu" and loaded.built_at == WHEN
  assert [item.path for item in loaded.files] == ["README", "bin/tansu", "tansu"]
  assert [item.link ?? "" for item in loaded.files] == ["", "", "bin/tansu"]
  assert loaded.files[1].mode == "0755" and loaded.files[0].mode == "0644"
  let expected: Map[Str] = {PORT: "3001"}
  assert loaded.variables == expected and loaded.secrets == ["TANSU_TOKEN"]
  let data = fp"{out}/{loaded.archive_path}".read_bytes()?
  assert hash.sha256(data).hex() == loaded.archive_sha256 and data.len() == loaded.archive_bytes
  let unpacked = fp"{dir}/unpacked"
  unpacked.mkdir()?
  let tarball = fp"{out}/{loaded.archive_path}"
  run tar -xzf $tarball -C $unpacked
  assert fp"{unpacked}/bin/tansu".read_text()? == "\u{7f}ELF binary"
  assert fp"{unpacked}/tansu".readlink()? == p"bin/tansu"
}

test refused_package_keeps_previous_artifact { |ctx|
  let dir = test.temp_dir(ctx)?
  let source = tree(dir)?
  let out = fp"{dir}/out"
  let first = package.package(request(native(), source, out))?
  let before = fp"{out}/artifact.json".read_text()?
  fp"{source}/README".write("changed\n")?
  assert "values.vars.lower: expected an upper-case variable name" in refusal(package.package({...request(native(), source, out), variables: ["lower=1"]}))
  assert fp"{out}/artifact.json".read_text()? == before
  assert ([entry.name for entry in fs.children(out)?] |> sort()) == ["artifact.json", f"tansu-production-{first.release}.tar.gz"]
}

test archive_is_reproducible { |ctx|
  let dir = test.temp_dir(ctx)?
  let source = tree(dir)?
  let first = package.package(request(native(), source, fp"{dir}/a"))?
  fp"{source}/README".touch()?
  let second = package.package(request(native(), source, fp"{dir}/b"))?
  assert first.archive_sha256 == second.archive_sha256
}

test container_package_records_image_and_user { |ctx|
  let dir = test.temp_dir(ctx)?
  let made = package.package({...request(container(), tree(dir)?, fp"{dir}/out"), executable: null, image: IMAGE, user: "65532:65532"})?
  assert made.kind == "container" and made.image == IMAGE and made.user == "65532:65532"
}

test refusals { |ctx|
  let dir = test.temp_dir(ctx)?
  let source = tree(dir)?
  let out = fp"{dir}/out"
  let base = request(native(), source, out)
  let boxed = request(container(), source, out)
  assert refusal(package.package({...base, executable: null, image: IMAGE, user: "0:0"})) == "tansu:production@lisa is native: pass --executable and no --image or --user"
  assert refusal(package.package({...base, executable: null})) == "tansu:production@lisa is native: pass --executable and no --image or --user"
  assert refusal(package.package(boxed)) == "nanoshop:production@lisa is a container: pass --image and --user and no --executable"
  assert refusal(package.package({...boxed, executable: null, image: IMAGE})) == "nanoshop:production@lisa is a container: pass --image and --user and no --executable"
  assert refusal(package.package({...base, revision: "abc"})) == "--revision must be the full 40-hex source revision"
  assert refusal(package.package({...base, variables: ["PORT"]})) == "--var 'PORT': expected NAME=VALUE"
  assert refusal(package.package({...base, variables: ["PORT=1", "PORT=2"]})) == "--var PORT: given twice"
  assert "values.vars.API_TOKEN: must not carry a secret value" in refusal(package.package({...base, variables: ["API_TOKEN=x"]}))
  assert "entry.executable: 'missing' is not in files" in refusal(package.package({...base, executable: "missing"}))
  fp"{source}/escape".symlink(to: p"../../outside")?
  assert "files: link 'escape' points outside the listed tree" in refusal(package.package(base))
  fp"{source}/escape".remove()?
  fs.mkfifo(fp"{source}/pipe", mode: 0o644)?
  assert refusal(package.package(base)) == f"{source}/pipe: only regular files and links can be packaged"
  fp"{source}/pipe".remove()?
  fp"{source}/README".chmod(0o4755)?
  assert refusal(package.package(base)) == f"{source}/README: setuid, setgid and sticky bits cannot be packaged"
  let empty = fp"{dir}/empty"
  empty.mkdir()?
  assert refusal(package.package({...base, tree: empty})) == f"{empty}: the release tree is empty"
  assert refusal(package.package({...base, tree: fp"{dir}/nothing"})) == f"{dir}/nothing: the release tree must be a directory"
}

test an_unstamped_package_records_the_current_time { |ctx|
  let dir = test.temp_dir(ctx)?
  let before = run.capture --text date -u +%Y-%m-%dT%H:%M:%SZ
  let made = package.package({...request(native(), tree(dir)?, fp"{dir}/out"), built_at: null})?
  let after = run.capture --text date -u +%Y-%m-%dT%H:%M:%SZ
  assert before.stdout.trim() <= made.built_at and made.built_at <= after.stdout.trim(), made.built_at
}
