##! Decide whether removing a workspace could lose work.

# How many files a reason names.
const NAMED = 5
# How a shell reports a program that a signal 9 ended, which is also how the kernel ends one for want of memory.
const KILLED = 137

error CheckError = Killed | Failed

proc git_output(git: List[Str], argv: List[Str]) [process, env, error] -> Result[Str, Error] {
  # Git's untracked cache names the directory it was made in and warns in any other, such as a container's. Without the
  # optional locks, turning it off for this check does not also drop it from the index.
  let words = git + ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false"] + argv
  # A caller's own repository variables would make git answer about another checkout.
  let out = run.capture --text env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR -u GIT_NAMESPACE @words
  if out.status.exited() and out.status.exit_code()? == KILLED {
    return Err(CheckError.Killed("git was killed while it looked for unsaved work, probably because it needs more memory than this check has"))
  }
  if !out.status.ok { return Err(CheckError.Failed(f"git {argv[0]}: {out.stderr.trim()}")) }
  if out.stderr != "" { eprint out.stderr.trim() }
  Ok(out.stdout)
}

## Whether git is needed to tell if the workspace has unsaved work.
export proc needs_git(workspace: Path) [fs, error] -> Result[Bool, Error] {
  (workspace / ".git").exists()
}

## What unsaved returns for a workspace that does not need git.
export proc unsaved_files(workspace: Path) [fs, error] -> Result[Str?, Error] {
  if !workspace.exists()? or (fs.children(workspace)? |> count()) == 0 { return Ok(null) }
  Ok("it has files that are not in a Git checkout")
}

## Why removing the workspace could lose work, or null when every change is committed and pushed.
## `git` is the command that runs git in it. A file that Git ignores counts, but nothing in a directory that it ignores does,
## because those hold what can be made again. Anything that cannot be checked counts as unsaved.
export proc unsaved(git: List[Str], workspace: Path) [fs, process, env, error] -> Result[Str?, Error] {
  if !needs_git(workspace)? { return unsaved_files(workspace) }
  if git_output(git, ["status", "--porcelain", "--untracked-files=all"])? != "" {
    return Ok("it has uncommitted changes")
  }
  if git_output(git, ["stash", "list"])? != "" { return Ok("it has stashed changes") }
  let worktrees = git_output(git, ["worktree", "list", "--porcelain"])?.lines() |> where { .starts_with("worktree ") }
  if worktrees.len() > 1 {
    return Ok("it has linked worktrees, which are not checked")
  }
  if git_output(git, ["submodule", "status"])? != "" {
    return Ok("it has submodules, which are not checked")
  }
  let has_commit = git_output(git, ["rev-list", "--all", "--max-count=1"])? != ""
  if has_commit and git_output(git, ["log", "--format=%h", "--max-count=1", "HEAD", "--all", "--not", "--remotes"])? != "" {
    return Ok("it has commits that are not pushed")
  }
  # Last, so that this reason also means that everything else is saved. Git ends the name of a directory with a slash.
  let ignored = [
    line.byte_slice(3) for line in git_output(git, ["status", "--porcelain", "--ignored=matching", "--untracked-files=all"])?.lines()
    if line.starts_with("!! ") and !line.ends_with("/") and !line.ends_with("/\"")
  ]
  if !ignored.is_empty() {
    let others = if ignored.len() > NAMED { f" and {ignored.len() - NAMED} more" } else { "" }
    return Ok(f"everything else is pushed, but Git ignores these files in it: {ignored[..NAMED].join(", ")}{others}")
  }
  Ok(null)
}
