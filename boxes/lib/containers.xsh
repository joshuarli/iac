##! The containers that environments run in, on this machine's ctrs engine.
##!
##! A container is disposable: its environment's files are directories of this machine, mounted into it. The first
##! command that needs one starts it, and removing it loses only what was written elsewhere, such as in /tmp.

use limits
use sessions
use templates

# Not DOCKER_HOST: an engine on another machine would mount that machine's directories.
const ENGINE = "unix:///run/ctrs/docker.sock"
const WORKSPACE = "/workspace"
# Where images made for root look for programs, such as /root/.cargo/bin. Nobody is root inside, so it is free.
const HOME = "/root"
const GIT = "/opt/boxes-git"
# The owner's name inside.
const ACCOUNT = "boxes"
# How long an unattended check may keep its container.
const CHECK_SECONDS = "600"
# What that container may use, unless its environment has less. On 2026-12-24 git needed 33 MB at most to compare 59,000
# files with their index and look for ignored ones, with every file read again.
const CHECK_MB = 256
const RECORD_LIMIT_MS = 5000
# Below the root of the host's cgroups, so apart from /ctrs, where the engine puts containers that name no parent and
# which a host may protect for its services. Only for a host without a budget that its experimental work shares.
const GROUP = "boxes"
# usr's agent-admit admits work to such a budget, in a group for each job below one of the classes of this tree. Its own
# variable names another tree.
const SHARED_BUDGET = "/sys/fs/cgroup/experimental"
const CLASS = "agent"
const NO_ROOM = 75
# The kernel counts a little memory against the job's group itself. Its limit must not be reached before the containers'
# own, because then everything in the environment would be killed.
const ALLOWANCE_MB = 32
const RELEASE_LIMIT_MS = 2000
const BUDGET_LIMIT_MS = 10000

# A process can ask for more privileges than it was given only through a set-user-ID program. Both are refused.
const CONFINED = ["--init", "--cap-drop", "ALL", "--security-opt", "no-new-privileges"]
# The client takes the first key of its detach sequence from the user, by default Ctrl-P.
const TERMINAL = ["--interactive", "--tty", "--detach-keys", "ctrl-@,ctrl-],ctrl-@", "--env", "TERM"]

# The kernel lets a group share its limits among groups below it only while no process is in it directly, so the first
# process of the budget's container moves into a group of its own.
# Writing 0 moves the writer, which can be a short-lived child of the shell.
const HOLD_BUDGET = r"""exec 2>&1; mkdir /sys/fs/cgroup/budget && echo "$$" >/sys/fs/cgroup/budget/cgroup.procs && echo ready && exec sleep infinity"""

# Starts a container below the job's group that agent-admit made, or in another one if it was told to admit nothing. This
# process makes room for the container by leaving the group for one of its own, and keeps the place until the container has it.
const ADMITTED = r"""leaf=$0 parent=$1 client=$2 engine=$3
shift 3
if [ -d "$leaf" ]; then
  mkdir "$leaf/start" && echo "$$" >"$leaf/start/cgroup.procs" || exit 125
  parent=${leaf#/sys/fs/cgroup}
fi
exec "$client" client --host "$engine" run --detach --name "${leaf##*/}" --cgroup-parent "$parent" "$@"
"""
# The process group of a job is the one that this shell leads.
const JOB_INSIDE = r"""echo $$ >"/tmp/.boxes-job-$0" && exec "$@"
"""
# Like Docker's client, ctrs exits 0 when a signal ends it, which must not look like success.
# A shell gives a command in the background no input, so that has to be kept aside.
const OUTSIDE = r"""exec 3<&0
hit=
ended() {
  hit=$1
  kill "$!" 2>/dev/null
}
trap 'ended 129' HUP
trap 'ended 130' INT
trap 'ended 143' TERM
"$@" <&3 3<&- &
wait "$!"
status=$?
[ -z "$hit" ] || { wait "$!"; status=$hit; }
exit "$status"
"""
# A command with limits leads a container of its own as the owner, under this shell, which runs as root with only the
# capabilities to become the owner and to end the owner's processes. The owner can therefore neither signal it nor reach its
# descriptors through /proc, and no process of the owner ever holds one of them, so the engine gets no more output than
# this lets through. A command can keep making processes, and a process outside can hold a pipe open, so the sweep and the
# rest of the output share a deadline. When this shell exits, the kernel ends everything else in the container. BusyBox's head
# reads ahead of what it copies, so tee counts the bytes instead. A process may be gone between listing /proc and reading its status, and a failed redirection would end
# this shell, so cat reads it.
const LIMITED = r"""seconds=$1 bytes=$2 uid=$3 gid=$4 account=$5 timed_out=$6 too_much=$7
shift 7
# A command running as root could signal this shell.
[ "$uid" -ne 0 ] || { echo "boxes: a limit needs a workspace that root does not own" >&2; exit 125; }
theirs=$PATH
PATH=/usr/sbin:/usr/bin:/sbin:/bin
for tool in cat head mkfifo mktemp rm sleep tee wc; do
  command -v "$tool" >/dev/null || { echo "boxes: a limit needs $tool in the image" >&2; exit 125; }
done
cat=$(command -v cat) head=$(command -v head) mkfifo=$(command -v mkfifo) mktemp=$(command -v mktemp)
rm=$(command -v rm) sleep=$(command -v sleep) tee=$(command -v tee) wc=$(command -v wc) setpriv=$(command -v setpriv) su=$(command -v su)
if [ -n "$setpriv" ] && "$setpriv" --reuid=0 --regid=0 --clear-groups "$cat" </dev/null 2>/dev/null; then
  as_owner() { exec "$setpriv" --reuid="$uid" --regid="$gid" --clear-groups -- "$@"; }
elif [ -n "$su" ]; then
  as_owner() { exec "$su" -m -s /bin/sh -c 'exec "$0" "$@"' -- "$account" "$@"; }
else
  echo "boxes: a limit needs setpriv or su in the image" >&2
  exit 125
fi
PATH=$theirs
place=$("$mktemp" -d /tmp/boxes.XXXXXX) || exit 125
"$mkfifo" "$place/in" "$place/out" "$place/errors" "$place/out.seen" "$place/errors.seen" || exit 125
pass() {
  [ "$bytes" -gt 0 ] || exec "$cat" <"$place/$1"
  "$wc" -c <"$place/$1.seen" | { read -r seen; case $seen in ''|*[!0-9]*) ;; *) [ "$seen" -le "$bytes" ] || kill -USR2 "$$" ;; esac; } &
  "$head" -c "$((bytes + 1))" <"$place/$1" | "$tee" "$place/$1.seen" | { "$head" -c "$bytes"; "$cat" >/dev/null; }
  wait
}
sweep() {
  swept=
  for entry in /proc/[0-9]*; do
    [ -z "$late" ] || break
    case $("$cat" "$entry/status" 2>/dev/null) in
      *Uid:[[:space:]]"$uid"[[:space:]]*) ! kill -KILL "${entry##*/}" 2>/dev/null || swept=1 ;;
    esac
  done
  [ -n "$swept" ]
}
ended=
trap 'ended=$timed_out' USR1
trap 'ended=$too_much' USR2
trap 'ended=129' HUP
trap 'ended=130' INT
trap 'ended=143' TERM
exec 3<&0
"$cat" <&3 >"$place/in" 3<&- &
pass out 3<&- &
out=$!
pass errors >&2 3<&- &
errors=$!
as_owner "$@" <"$place/in" >"$place/out" 2>"$place/errors" 3<&- &
command=$!
timer=
[ "$seconds" -eq 0 ] || { "$sleep" "$seconds"; kill -USR1 "$$"; } <&- 3<&- &
[ "$seconds" -eq 0 ] || timer=$!
status=
while [ -z "$status" ] && [ -z "$ended" ]; do
  wait "$command"
  code=$?
  [ -n "$ended" ] || status=$code
done
[ -z "$timer" ] || kill "$timer" 2>/dev/null
late=
trap 'late=1' ALRM
{ "$sleep" 10; kill -ALRM "$$"; } <&- 3<&- >/dev/null 2>&1 &
n=0
while [ -z "$late" ] && sweep && [ "$n" -lt 100 ]; do n=$((n + 1)); done
for job in "$out" "$errors"; do
  while [ -z "$late" ] && kill -0 "$job" 2>/dev/null; do wait "$job"; done
done
trap '' USR2
"$rm" -rf "$place"
case $ended in
  "$timed_out") echo "boxes: ended by --timeout $seconds" >&2 ;;
  "$too_much") echo "boxes: ended by --max-output $bytes" >&2 ;;
esac
exit "${ended:-$status}"
"""
# TERM, then KILL for what still runs after so many tenths of a second. A job may not have recorded its group yet.
const END_JOBS = r"""left=$1
shift
while :; do
  some=
  for job; do
    file=/tmp/.boxes-job-$job
    if [ -s "$file" ]; then
      mv "$file" "$file.asked"
      kill -TERM "-$(cat "$file.asked")" 2>/dev/null
    fi
    if [ ! -e "$file.asked" ] || kill -0 "-$(cat "$file.asked")" 2>/dev/null; then some=1; fi
  done
  [ -n "$some" ] && [ "$left" -gt 0 ] || break
  left=$((left - 1))
  sleep 0.1
done
for job; do
  [ ! -e "/tmp/.boxes-job-$job.asked" ] || kill -KILL "-$(cat "/tmp/.boxes-job-$job.asked")" 2>/dev/null
done
:"""

## An engine that is missing, or refused a request, or a host whose shared budget has no room for a container now.
export error ContainerError = Unavailable | Failed | NoRoom

proc answer(client: Path, words: List[Str]) -> Result[Str, Error] {
  let out = run.capture --text $client client --host $ENGINE @words
  if !out.status.ok { return Err(ContainerError.Failed(f"ctrs {words[0]}: {out.stderr.trim()}")) }
  Ok(out.stdout)
}

pure container(id: Str) -> Str {
  f"boxes-{id}"
}

# Not boxes-ID-..., which names the containers of commands with limits.
pure budget_container(id: Str) -> Str {
  f"boxes-budget-{id}"
}

pure capped(budget: templates.Budget) -> List[Str] {
  ["--memory", budget.memory, "--memory-swap", budget.memory, "--cpus", f"{budget.cpus}"]
}

pure megabytes(memory: Str) -> Result[Int, Error] {
  let count = memory[..-1].parse_int()?
  Ok(if memory.ends_with("g") { count * 1024 } else { count })
}

proc shared_budget() -> Result[Path, Error] {
  Ok(Path(env.get_or("USR_ADMISSION_TREE", SHARED_BUDGET)?))
}

# Start a container with the limits of an environment and return its ID. Where the host has a budget that all experimental
# work shares, the container starts only if that has room for it.
proc open_capped(client: Path, name: Str, made_from: templates.ContainerSource, words: List[Str]) -> Result[Str, Error] {
  let settings = capped(made_from.budget) + words
  let tree = shared_budget()?
  if !tree.exists()? { return Ok(answer(client, ["run", "--detach", "--name", name, "--cgroup-parent", GROUP] + settings)?.trim()) }
  if process.which("agent-admit") is Err(_) {
    return Err(ContainerError.Failed(f"{tree} limits the experimental work of this host, but usr's agent-admit, which admits work to it, is not on PATH"))
  }
  let size = f"{megabytes(made_from.budget.memory)? + ALLOWANCE_MB}M"
  let out = run.capture --text agent-admit --class $CLASS --name $name --memory-max $size -- /bin/sh -c $ADMITTED (tree / CLASS / name) $GROUP $client $ENGINE @settings
  if out.status.ok { return Ok(out.stdout.trim()) }
  let said = out.stderr.trim()
  if out.status.exit_code()? == NO_ROOM {
    return Err(ContainerError.NoRoom(f"this host has no room now for a container with {made_from.budget.memory} of memory, so nothing was started ({said}). Stop an environment you do not need, or try again later"))
  }
  Err(ContainerError.Failed(f"a container with {made_from.budget.memory} of memory could not be started: {said}"))
}

# Give back the room that a removed container had. The engine deletes a container's groups shortly after the container, and
# the kernel deletes no group in which something runs. What stays is given back by a later admission, once it is a minute old.
proc release(name: Str) -> Result[Unit, Error] {
  let leaf = shared_budget()? / CLASS / name
  let deadline = time.monotonic()? + RELEASE_LIMIT_MS * 1000000
  while leaf.exists()? {
    let _ = (leaf / "start").remove_dir()
    if leaf.remove_dir() is Ok(_) or time.monotonic()? > deadline { break }
    time.sleep(10ms)?
  }
  Ok()
}

# Start the container whose limits all others of an environment share, and return the group to start them in. Its
# writable cgroups reach only its own group and those below. It runs nothing of the environment's.
proc open_budget(client: Path, id: Str, made_from: templates.ContainerSource) -> Result[Str, Error] {
  let name = budget_container(id)
  let started = open_capped(client, name, made_from, [
    "--user", "0:0", "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--security-opt", "writable-cgroups=true", "--network", "none", "--read-only",
    "--entrypoint", "/bin/sh", made_from.image, "-c", HOLD_BUDGET,
  ])?
  if !regex.compile("^[0-9a-f]{64}$")?.matches(started) { return Err(ContainerError.Failed(f"ctrs reported an unexpected container {started}")) }
  let deadline = time.monotonic()? + BUDGET_LIMIT_MS * 1000000
  while true {
    let up = answer(client, ["ps", "--quiet", "--filter", f"name=^/{name}$"])?.trim() != ""
    let said = answer(client, ["logs", name])?.trim()
    if up and said == "ready" { break }
    if !up or time.monotonic()? > deadline { return Err(ContainerError.Failed(f"the environment's limits could not be set up: {said}")) }
    time.sleep(10ms)?
  }
  let parent = answer(client, ["container", "inspect", "--format", "{{.HostConfig.CgroupParent}}", name])?.trim()
  Ok(f"{parent}/{started}")
}

# The group that an environment's running container shares with those beside it.
proc shared_group(client: Path, id: Str) -> Result[Str, Error] {
  let found = answer(client, ["container", "inspect", "--format", "{{.HostConfig.CgroupParent}}", container(id)])?.trim()
  if !regex.compile(f"(^{GROUP}|/{CLASS}/{budget_container(id)})/[0-9a-f]{{64}}$")?.matches(found) {
    return Err(ContainerError.Failed("the environment's container was started without a memory limit; run boxes stop and boxes start first"))
  }
  Ok(found)
}

# Programs such as ssh refuse to run for a user without a name, and no image knows this one. Return the mounts that name it.
proc accounts(directory: Path, user: Str) -> Result[List[Str], Error] {
  (directory / "passwd").write(f"root:x:0:0:root:{HOME}:/bin/sh\n{ACCOUNT}:x:{user}::{HOME}:/bin/sh\nnobody:x:65534:65534:nobody:/:/sbin/nologin\n")?
  (directory / "group").write(f"root:x:0:\n{ACCOUNT}:x:{user.split(":")[1]}:\nnobody:x:65534:\n")?
  Ok(["--volume", f"{directory / "passwd"}:/etc/passwd:ro", "--volume", f"{directory / "group"}:/etc/group:ro"])
}

# Files made inside belong to whoever owns the directory outside.
proc owner(directory: Path) -> Result[Str, Error] {
  let found = fs.stat(directory)?
  Ok(f"{found.uid}:{found.gid}")
}

## Fail unless this machine can run containers.
export proc available(client: Path) -> Result[Unit, Error] {
  if !client.exists()? { return Err(ContainerError.Unavailable(f"there is no {client}, which needs Linux and make -C boxes setup")) }
  let _ = answer(client, ["version"])?
  Ok()
}

## Download an image unless the engine has it.
export proc fetch(client: Path, image: Str) -> Result[Unit, Error] {
  if answer(client, ["image", "inspect", image]) is Ok(_) { return Ok() }
  eprint f"boxes: downloading {image}"
  let _ = answer(client, ["pull", "--quiet", image])?
  Ok()
}

## Whether an environment's container runs. Starts nothing.
export proc running(client: Path, id: Str) -> Result[Bool, Error] {
  Ok(answer(client, ["ps", "--quiet", "--filter", f"name=^/{container(id)}$"])?.trim() != "")
}

proc start_within_budget(client: Path, id: Str, name: Str, made_from: templates.ContainerSource, directory: Path) -> Result[Unit, Error] {
  let workspace = directory / "workspace"
  let home = directory / "home"
  home.mkdir(parents: true)?
  let user = owner(workspace)?
  let group = open_budget(client, id, made_from)?
  # /tmp is a volume so that commands with limits, in containers of their own, share it.
  let _ = answer(client, ["run", "--detach"] + CONFINED + accounts(directory, user)? + [
    "--cgroup-parent", group, "--name", container(id), "--hostname", name, "--user", user, "--workdir", WORKSPACE, "--env", f"HOME={HOME}",
    "--volume", f"{workspace}:{WORKSPACE}", "--volume", f"{home}:{HOME}", "--volume", "/tmp", "--entrypoint", "sleep", made_from.image, "infinity",
  ])?
  Ok()
}

## Start an environment's container within its budget, unless it runs. `directory` holds the environment's files.
export proc start(client: Path, id: Str, name: Str, made_from: templates.ContainerSource, directory: Path) -> Result[Unit, Error] {
  if running(client, id)? { return Ok() }
  # One that ended, for example because the machine restarted, still has the name.
  remove(client, id)?
  let started = start_within_budget(client, id, name, made_from, directory)
  # What is left holds no work, and the next start or removal tries again to delete it.
  if started is Err(_) { let _ = remove(client, id) }
  started
}

# The containers in which commands with limits run beside an environment's.
proc beside(client: Path, id: Str, all: Bool) -> Result[List[Str], Error] {
  let words = ["ps", "--quiet", "--filter", f"name=^/{container(id)}-"]
  Ok(answer(client, words + (if all { ["--all"] } else { [] }))?.trim().lines())
}

## End everything in an environment's container, and in those of its commands with limits, and delete them. Succeeds if
## there are none.
export proc remove(client: Path, id: Str) -> Result[Unit, Error] {
  let limited = beside(client, id, true)?
  if !limited.is_empty() { let _ = answer(client, ["rm", "--force"] + limited)? }
  let _ = answer(client, ["rm", "--force", "--volumes", container(id)])?
  # A command with limits that was starting meanwhile could not join the container, but may still have been made.
  let late = beside(client, id, true)?
  if !late.is_empty() { let _ = answer(client, ["rm", "--force"] + late)? }
  # Last, because the kernel keeps the group of a container while there are others in it.
  let _ = answer(client, ["rm", "--force", budget_container(id)])?
  release(budget_container(id))
}

## Whether a command with limits runs, or anything runs in the container beyond the two processes that keep it open.
export proc busy(client: Path, id: Str) -> Result[Bool, Error] {
  if !beside(client, id, false)?.is_empty() { return Ok(true) }
  if !running(client, id)? { return Ok(false) }
  Ok(answer(client, ["top", container(id), "-eo", "pid"])?.trim().lines().len() > 3)
}

## The address of the container on this machine, or an empty text if it does not run.
export proc address(client: Path, id: Str) -> Result[Str, Error] {
  if !running(client, id)? { return Ok("") }
  let found = answer(client, ["container", "inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", container(id)])?.trim()
  if !regex.compile("^[0-9]+([.][0-9]+){3}$")?.matches(found) { return Err(ContainerError.Failed(f"ctrs reported an unexpected address {found}")) }
  Ok(found)
}

pure inside(client: Path, id: Str, name: Str, flags: List[Str], argv: List[Str]) -> List[Str] {
  [client.display(), "client", "--host", ENGINE, "exec"] + flags + ["--env", f"BOXES_ENVIRONMENT={name}", container(id)] + argv
}

pure reporting_signals(words: List[Str]) -> List[Str] {
  ["/bin/sh", "-c", OUTSIDE, "boxes"] + words
}

## The command that runs another one in a container. `terminal` gives it the caller's terminal.
export pure command(client: Path, id: Str, name: Str, terminal: Bool, argv: List[Str]) -> List[Str] {
  reporting_signals(inside(client, id, name, if terminal { TERMINAL } else { ["--interactive"] }, argv))
}

## The command that runs another one under limits, in a container of its own that shares the mounts, among them /tmp, and
## the network and the budget of the environment's container, which must run. The command ends with everything it started.
export proc limited(client: Path, id: Str, name: Str, image: Str, workspace: Path, bounds: limits.Limits, argv: List[Str]) -> Result[List[Str], Error] {
  let user = owner(workspace)?.split(":")
  let group = shared_group(client, id)?
  let suffix = hash.sha256(random.bytes(16)?).hex()[0..16]
  let words = [
    client.display(), "client", "--host", ENGINE, "run", "--rm", "--interactive", "--name", f"{container(id)}-{suffix}", "--cgroup-parent", group,
    "--network", f"container:{container(id)}", "--user", "0:0", "--cap-drop", "ALL", "--cap-add", "SETUID", "--cap-add", "SETGID", "--cap-add", "KILL",
    "--security-opt", "no-new-privileges", "--volumes-from", container(id), "--workdir", WORKSPACE, "--env", f"HOME={HOME}",
    "--env", f"BOXES_ENVIRONMENT={name}", "--entrypoint", "/bin/sh", image, "-c", LIMITED, "boxes", f"{bounds.seconds ?? 0}", f"{bounds.bytes ?? 0}", user[0], user[1], ACCOUNT,
    f"{limits.TIMED_OUT}", f"{limits.TOO_MUCH}",
  ]
  Ok(reporting_signals(words + argv))
}

## The command that opens the image's preferred shell in the caller's terminal. Not a login shell: Alpine's profile would
## replace the image's PATH, so that a program `exec` finds would be missing here.
export pure shell(client: Path, id: Str, name: Str) -> List[Str] {
  inside(client, id, name, TERMINAL, ["/bin/sh", "-c", r"""exec "${SHELL:-/bin/sh}" """])
}

## The command that runs a numbered job, so that `end_jobs` can find it.
export pure job(client: Path, id: Str, name: Str, number: Int, argv: List[Str]) -> List[Str] {
  reporting_signals(inside(client, id, name, [], ["/bin/sh", "-c", JOB_INSIDE, f"{number}"] + argv))
}

## End jobs and wait until their sessions have recorded how they ended.
export proc end_jobs(client: Path, id: Str, numbers: List[Int], sockets: List[Path], grace_ms: Int) -> Result[Unit, Error] {
  if numbers.is_empty() or !running(client, id)? { return Ok() }
  let _ = answer(client, ["exec", container(id), "/bin/sh", "-c", END_JOBS, "boxes", f"{grace_ms / 100}"] + [f"{number}" for number in numbers])?
  sessions.ended(sockets, RECORD_LIMIT_MS)
}

## Start a container that holds only a workspace, git and the image, and return its name. What runs in an environment can
## change its repository's configuration, which can name programs for git to run, so git must not run on this machine.
## It ends by itself if nobody discards it. Its limits are its own, and small, so that a host with little room can still remove.
export proc open_check(client: Path, made_from: templates.ContainerSource, workspace: Path, git: Path) -> Result[Str, Error] {
  let name = f"boxes-check-{hash.sha256(random.bytes(16)?).hex()[0..16]}"
  errdefer release(name)
  let memory = if megabytes(made_from.budget.memory)? > CHECK_MB { f"{CHECK_MB}m" } else { made_from.budget.memory }
  let small = {...made_from, budget: {...made_from.budget, memory}}
  let _ = open_capped(client, name, small, ["--rm", "--network", "none"] + CONFINED + [
    "--user", owner(workspace)?, "--volume", f"{workspace}:{WORKSPACE}", "--volume", f"{git.resolve()?.parent().parent()}:{GIT}:ro",
    "--entrypoint", "sleep", made_from.image, CHECK_SECONDS,
  ])?
  Ok(name)
}

## The command that runs git on the workspace in such a container.
export pure git_command(client: Path, check: Str) -> List[Str] {
  [client.display(), "client", "--host", ENGINE, "exec", check, f"{GIT}/bin/git", "-C", WORKSPACE]
}

## Delete such a container.
export proc discard(client: Path, check: Str) -> Result[Unit, Error] {
  let _ = answer(client, ["rm", "--force", check])?
  release(check)
}
