##! A Git checkout in which iac makes one commit: whether it is fit for that, how far an interrupted run got, and the commit and push.
##! There is no journal. What is left to do follows from the upstream branch, HEAD, the index and the files.

const NETWORK = 120s
const HOOKS = 900s

## A checkout on its default branch, level with its upstream or one commit ahead.
export type Repo = {root: Path, branch: Str, upstream: Str, head: Str}

## The complete content that a file of the checkout is to have, and what the upstream branch has.
export type Wanted = {path: Str, before: Str, content: Str}

## How far the wanted files got: pushed, committed but not pushed, or not committed.
export enum Progress { Published, Committed, Open }

pure safe(text: Str) -> Str {
  let lines = [tui.safe_single_line(line) for line in text.trim().lines()]
  (if lines.len() > 12 { lines[lines.len() - 12..] } else { lines }).join("\n  ")
}

proc git(root: Path, argv: List[Str], limit = NETWORK) [env, process, error] -> Result[Str, Error] {
  let command = ["git", "-C", root.display()] + argv
  let out = env ({GIT_TERMINAL_PROMPT: "0"}) { run.capture --text --timeout=limit @command }?
  if !out.status.ok {
    fail f"{root}: git {argv[0]} failed: {safe(if out.stderr.trim() == "" { out.stdout } else { out.stderr })}"
  }
  Ok(out.stdout)
}

## Fetch, and refuse a checkout that is not on its default branch, is behind its upstream or has more than one commit to push.
export proc inspect(root: Path) [env, fs, process, error] -> Result[Repo, Error] {
  let place = git(root, ["rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD"])?.lines()
  if Path(place[0]).resolve()? != root.resolve()? {
    fail f"{root}: not the top of a Git checkout"
  }
  let advertised = rx"(?m)^ref: refs/heads/([^ \t\n]+)\tHEAD$".captures(git(root, ["ls-remote", "--symref", "origin", "HEAD"])?)
  if advertised.is_empty() {
    fail f"{root}: origin does not name its default branch"
  }
  let branch = advertised[1]
  if place[1] != branch {
    fail f"{root}: on {place[1]}, not on its default branch {branch}"
  }
  let _ = git(root, ["fetch", "-q", "origin"])?
  let revisions = git(root, ["rev-parse", f"refs/remotes/origin/{branch}", "HEAD"])?.lines()
  let upstream = revisions[0]
  let head = revisions[1]
  let counts = git(root, ["rev-list", "--left-right", "--count", f"{upstream}...{head}"])?.trim().split("\t")
  let behind = counts[0]
  let ahead = counts[1]
  if behind != "0" {
    let repair = if ahead == "0" { "pull --ff-only" } else { "pull --rebase" }
    fail f"{root}: {behind} behind and {ahead} ahead of origin/{branch}; run git -C {root} {repair}, then this command again"
  }
  if ahead != "0" and ahead != "1" {
    fail f"{root}: {ahead} commits are not pushed to origin/{branch}"
  }
  Ok(Repo(root:, branch:, upstream:, head:))
}

## The text of a file on the upstream branch, as fetched.
export proc upstream_text(repo: Repo, path: Str) [env, process, error] -> Result[Str, Error] {
  git(repo.root, ["show", f"{repo.upstream}:{path}"])
}

## How far the wanted files got. Refuses any other local change: only what an interrupted run of the same change leaves is accepted.
export proc progress(repo: Repo, wanted: List[Wanted]) [env, fs, process, error] -> Result[Progress, Error] {
  let paths = [item.path for item in wanted]
  let local = git(repo.root, ["status", "--porcelain", "--untracked-files=all"])?.lines()
  let foreign = [line for line in local if line.byte_len() < 4 or line.byte_slice(3, length: line.byte_len() - 3) not in paths]
  if !foreign.is_empty() {
    fail f"{repo.root}: has local changes: {safe(foreign.join("\n"))}"
  }
  if repo.head != repo.upstream {
    let changed = git(repo.root, ["diff", "--name-only", repo.upstream, repo.head])?.lines()
    let differing = [item.path for item in wanted if git(repo.root, ["show", f"{repo.head}:{item.path}"])? != item.content]
    if !local.is_empty() or changed.is_empty() or !differing.is_empty() or ![path for path in changed if path not in paths].is_empty() {
      fail f"{repo.root}: the commit {repo.head.byte_slice(0, length: 12)} is not pushed, and it is not the one this command makes"
    }
    return Ok(Committed)
  }
  var published = true
  for item in wanted {
    if !local.is_empty() {
      let staged = git(repo.root, ["show", f":{item.path}"])?
      let disk = (repo.root / item.path).read_text()?
      if staged not in [item.before, item.content] or disk not in [item.before, item.content] {
        fail f"{repo.root}: {item.path} has changes that this command did not make"
      }
    }
    published = published and item.before == item.content
  }
  Ok(if published { Published } else { Open })
}

## Write the wanted files and commit them alone, and return the checkout with its new commit.
export proc commit(repo: Repo, wanted: List[Wanted], message: Str) [env, fs, process, error] -> Result[Repo, Error] {
  if git(repo.root, ["rev-parse", "--verify", "HEAD"])?.trim() != repo.head {
    fail f"{repo.root}: HEAD moved since the plan was made; run this command again"
  }
  let _ = progress(repo, wanted)?
  # Staged in the Git directory, a file that a killed run left behind never counts as a local change.
  let staged = Path(git(repo.root, ["rev-parse", "--absolute-git-dir"])?.trim()) / "iac-host.tmp"
  for item in wanted {
    let target = repo.root / item.path
    if target.read_text()? != item.content {
      staged.write(item.content, mode: 0o644)?
      fs.fsync(staged)?
      staged.rename(to: target, overwrite: true)?
    }
  }
  let paths = [item.path for item in wanted]
  let _ = git(repo.root, ["add", "--"] + paths)?
  let _ = git(repo.root, ["commit", "-q", "-m", message, "--"] + paths, limit: HOOKS)?
  let made = {...repo, head: git(repo.root, ["rev-parse", "--verify", "HEAD"])?.trim()}
  let _ = progress(made, wanted)?
  Ok(made)
}

## Push the commit to the default branch, never by force.
export proc push(repo: Repo) [env, process, error] -> Result[Unit, Error] {
  let _ = git(repo.root, ["push", "-q", "origin", f"{repo.head}:refs/heads/{repo.branch}"], limit: HOOKS)?
  Ok()
}

## Whether the upstream branch, as last fetched, has this content in a file; null when the checkout tracks none.
export proc pushed(root: Path, path: Str, content: Str) [env, process, error] -> Bool? {
  if git(root, ["rev-parse", "--verify", "-q", "@{upstream}"]) is Err(_) { return null }
  match git(root, ["show", "@{upstream}:" + path]) {
    Ok(found) => found == content
    Err(_) => false
  }
}
