##! Build a schema-2 artifact, an archive and its descriptor, from a release tree.

use records

## A release tree or option the package command refuses.
export error PackageError = Refused(message: Str)

pure refused(message: Str) -> PackageError {
  PackageError.Refused(message:)
}

# One packaged entry: its path in the tree, the file on disk, and its kind and permission bits.
type Entry = {relative: Str, source: Path, kind: Str, permissions: Int}

pure octal(value: Int) -> Str {
  var digits = ""
  var rest = value
  for _ in range(4) {
    digits = f"{rest % 8}" + digits
    rest = rest / 8
  }
  digits
}

type Walked = {kind: Str, mode: Int, path: Path}

proc walk(tree: Path) [fs, error] -> Result[List[Walked]] {
  var found: List[Walked] = []
  for item in fs.walk(tree, gitignore: false, hidden: true)? {
    found += [Walked(kind: item.kind, mode: item.mode, path: item.path)]
  }
  Ok(found)
}

proc entries(tree: Path) [fs, error] -> Result[List[Entry], PackageError] {
  let kind = match fs.stat(tree) {
    Ok(found) => found.kind
    Err(_) => ""
  }
  if kind != "dir" {
    return Err(refused(f"{tree}: the release tree must be a directory"))
  }
  let base = if tree.display().starts_with("/") { tree } else { fp"{fs.cwd() ?? p"/"}/{tree}" }
  guard let walked = walk(base) else { |error|
    return Err(refused(f"{tree}: {error.message}"))
  }
  var found: List[Entry] = []
  for item in walked {
    if item.path == base or item.kind == "dir" {
      continue
    }
    if item.kind != "file" and item.kind != "symlink" {
      return Err(refused(f"{item.path}: only regular files and links can be packaged"))
    }
    let relative = item.path.relative_to(base).display()
    found += [Entry(relative:, source: item.path, kind: item.kind, permissions: item.mode % 4096)]
  }
  if found.is_empty() {
    return Err(refused(f"{tree}: the release tree is empty"))
  }
  Ok(found |> sort-by { |e| e.relative } |> collect())
}

proc described(found: List[Entry]) [fs, error] -> Result[List[records.DescriptorFile], PackageError] {
  var files: List[records.DescriptorFile] = []
  for item in found {
    if item.kind == "symlink" {
      guard let target = item.source.readlink() else { |error|
        return Err(refused(f"{item.source}: {error.message}"))
      }
      let encoded = bytes.from_text(target.display())
      files += [records.DescriptorFile(path: item.relative, mode: "0777", sha256: hash.sha256(encoded).hex(), bytes: encoded.len(), link: target.display())]
      continue
    }
    if item.permissions > 511 {
      return Err(refused(f"{item.source}: setuid, setgid and sticky bits cannot be packaged"))
    }
    guard let content = item.source.read_bytes() else { |error|
      return Err(refused(f"{item.source}: {error.message}"))
    }
    files += [records.DescriptorFile(path: item.relative, mode: octal(item.permissions), sha256: hash.sha256(content).hex(), bytes: content.len(), link: null)]
  }
  Ok(files)
}

pure values(pairs: List[Str], secrets: List[Str]) -> Result[Map[Any], PackageError] {
  var variables: Map[Any] = {}
  for pair in pairs {
    guard let at = pair.find("=") else {
      return Err(refused(f"--var {records_quote(pair)}: expected NAME=VALUE"))
    }
    let name = pair.byte_slice(0, length: at)
    if name in variables.keys() {
      return Err(refused(f"--var {name}: given twice"))
    }
    variables[name] = pair.byte_slice(at + 1, length: pair.byte_len() - at - 1)
  }
  Ok({vars: variables, secrets: secrets})
}

pure records_quote(text: Str) -> Str {
  if "'" in text and "\"" not in text {
    return "\"" + text + "\""
  }
  "'" + text.replace("\\", with: "\\\\").replace("'", with: "\\'") + "'"
}

## What one package run builds: the workload environment, tree, output directory and entry facts.
export type Request = {
  workload: records.Workload,
  tree: Path,
  out: Path,
  revision: Str,
  executable: Str?,
  image: Str?,
  user: Str?,
  variables: List[Str],
  secrets: List[Str],
  built_at: Str?,
}

## Write WORKLOAD-ENV-RELEASE.tar.gz and artifact.json into the output directory and return the verified descriptor.
export proc package(request: Request) [fs, time, error] -> Result[records.Descriptor, PackageError] {
  let target = records.workload_target(request.workload)
  let kind = records.workload_kind(request.workload)
  let label = records.label(target)
  if kind == records.NATIVE and (request.executable == null or request.image != null or request.user != null) {
    return Err(refused(f"{label} is native: pass --executable and no --image or --user"))
  }
  if kind == records.CONTAINER and (request.image == null or request.user == null or request.executable != null) {
    return Err(refused(f"{label} is a container: pass --image and --user and no --executable"))
  }
  if !rx"^[0-9a-f]{40}$".matches(request.revision) {
    return Err(refused("--revision must be the full 40-hex source revision"))
  }
  let found = entries(request.tree)?
  let files = described(found)?
  let release = request.revision.byte_slice(0, length: 12)
  let name = f"{target.workload}-{target.environment}-{release}.tar.gz"
  let built_at = match request.built_at {
    null => time.format(time.now() * 1000000, "%Y-%m-%dT%H:%M:%SZ", utc: true) ?? ""
    else => request.built_at ?? ""
  }
  guard let made = request.out.mkdir(parents: true) else { |error|
    return Err(refused(f"{request.out}: {error.message}"))
  }
  guard let scratch = fs.tempdir_in(request.out) else { |error|
    return Err(refused(f"{request.out}: {error.message}"))
  }
  defer { let _ = scratch.close() }
  guard let staging = scratch.host_path() else { |error|
    return Err(refused(error.message))
  }
  let staged = fp"{staging}/{name}"
  match archive.create(staged, request.tree, [Path(item.relative) for item in found], .Tar) {
    Ok(_) => {}
    Err(error) => {
      return Err(refused(f"{request.tree}: {error.message}"))
    }
  }
  guard let data = staged.read_bytes() else { |error|
    return Err(refused(error.message))
  }
  let digest = hash.sha256(data).hex()
  var listed: List[Map[Any]] = []
  for item in files {
    if item.link != null {
      listed += [{path: item.path, link: item.link}]
    } else {
      listed += [{path: item.path, mode: item.mode, sha256: item.sha256, bytes: item.bytes}]
    }
  }
  let entry: Map[Any] = if kind == records.NATIVE { {executable: request.executable} } else { {image: request.image, user: request.user} }
  let document: Map[Any] = {
    schema: records.SCHEMA,
    workload: target.workload,
    environment: target.environment,
    kind: kind,
    source_revision: request.revision,
    release: release,
    archive: {path: name, sha256: digest, bytes: data.len()},
    tree_sha256: records.tree_sha256(files),
    files: listed,
    entry: entry,
    values: values(request.variables, request.secrets)?,
    built_at: built_at,
  }
  guard let text = json.encode(document, pretty: true) else { |error|
    return Err(refused(error.message))
  }
  let staged_descriptor = fp"{staging}/artifact.json"
  guard let written = staged_descriptor.write_atomic(text + "\n") else { |error|
    return Err(refused(error.message))
  }
  match records.load_descriptor(staged_descriptor) {
    Ok(descriptor) => {
      match records.bind(descriptor, target) {
        Ok(_) => {}
        Err(error) => {
          return Err(refused(error.message))
        }
      }
      match records.verify_archive(descriptor, digest, data.len()) {
        Ok(_) => {}
        Err(error) => {
          return Err(refused(error.message))
        }
      }
    }
    Err(error) => {
      return Err(refused(error.message))
    }
  }
  let final_descriptor = fp"{request.out}/artifact.json"
  guard let moved = staged.rename(to: fp"{request.out}/{name}") else { |error|
    return Err(refused(error.message))
  }
  guard let published = staged_descriptor.rename(to: final_descriptor) else { |error|
    return Err(refused(error.message))
  }
  match records.load_descriptor(final_descriptor) {
    Ok(descriptor) => Ok(descriptor)
    Err(error) => Err(refused(error.message))
  }
}
