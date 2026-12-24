##! Run the boxes command against a disposable data directory.

use engine

## How a command ended.
export type Outcome = {code: Int, stdout: Str, stderr: Str}

## An empty data directory, configured explicitly.
export proc data_directory(dir: Path) -> Result[Path, Error] {
  let data = dir / "data"
  data.mkdir()?
  (data / ".boxes-data").write("")?
  Ok(data)
}

## Run boxes and report how it ended.
export proc boxes(data: Path, argv: List[Str]) -> Result[Outcome, Error] {
  boxes_of(fs.cwd()?.parent(), data, argv)
}

## Run the boxes of another checkout and report how it ended.
export proc boxes_of(root: Path, data: Path, argv: List[Str]) -> Result[Outcome, Error] {
  let entry = root / "bin/boxes"
  # xsht gives its module path to the programs it starts, and that would hide that a checkout has none of its own.
  let out = env ({BOXES_DATA: data}) { run.capture --text env -u XSH_MODULE_PATH $entry @argv }?
  Ok(Outcome(code: out.status.exit_code()?, stdout: out.stdout, stderr: out.stderr))
}

## Run boxes, fail the test unless it succeeds, and return its output.
export proc succeed(data: Path, argv: List[Str]) -> Result[Str, Error] {
  let out = boxes(data, argv)?
  if out.code != 0 { test.fail(f"boxes {argv.join(" ")} exited {out.code}: {out.stderr}") }
  Ok(out.stdout)
}

# A copy of boxes with its own `boxes/.tools/bin`, in which a test can replace a program.
proc copy_of_boxes(dir: Path) -> Result[Path, Error] {
  let root = fs.cwd()?
  let copied = dir / "client"
  (copied / "bin").mkdir(parents: true)?
  (root.parent() / "bin/boxes").copy(to: copied / "bin/boxes")?
  for name in ["lib", "templates"] { let _ = fs.copy_tree(root / name, copied / "boxes" / name, parents: true)? }
  for name in ["boxes.xsh", "xsht-config.ini"] { (root / name).copy(to: copied / "boxes" / name)? }
  (copied / "boxes/.tools/bin").mkdir(parents: true)?
  for name in ["xsh", "git", "tmux"] { fs.symlink((root / ".tools/bin" / name).resolve()?, copied / "boxes/.tools/bin" / name)? }
  Ok(copied)
}

## A copy of boxes with a pretended container engine, which runs everything on this machine, in the directory that the
## container would mount. It keeps its records in `dir/engine`: `calls`, `image` once that was downloaded, and `up/NAME`
## for each container. While `down` exists it answers nothing. If `racing` exists, the next container removed has a command with
## limits start beside it, which records its process in `late`. A command with limits runs under the same shell as in a
## container, with the programs of `dir/engine/bin` first, and everything left in the container's process group ends with
## that shell. The host has a budget that its experimental work shares only once `tree/agent` exists there. Then a pretended
## agent-admit records what it was asked in `admissions`, and while `full` exists refuses more than the megabytes it names. While `starved` exists, git is killed in a container. Nothing here has process IDs of its own, so setpriv gives the command a process group of its own and lists
## it in the container's `proc` instead of /proc, and the shell ends that group rather than one process.
export proc with_engine(dir: Path) -> Result[Path, Error] {
  let copied = copy_of_boxes(dir)?
  (dir / "engine/up").mkdir(parents: true)?
  (dir / "engine/bin").mkdir(parents: true)?
  (dir / "engine/host").mkdir()?
  (copied / "bin/boxes").write(f"#!/bin/sh\nUSR_ADMISSION_TREE='{dir}/engine/tree' PATH='{dir}/engine/host':$PATH\nexport USR_ADMISSION_TREE PATH\nexec '{copied}/boxes/.tools/bin/xsh' '{copied}/boxes/boxes.xsh' -- \"$@\"\n")?
  let admit = dir / "engine/host/agent-admit"
  admit.write(f"#!/bin/sh\nstate='{dir}/engine'\n" + r"""echo "$*" >>"$state/admissions"
while [ "$1" != -- ]; do
  case $1 in --name) name=$2 ;; --memory-max) size=${2%M} ;; esac
  shift
done
shift
[ ! -e "$state/full" ] || [ "$size" -le "$(cat "$state/full")" ] || { echo "launcher: cannot admit" >&2; exit 75; }
[ -e "$state/off" ] || mkdir "$state/tree/agent/$name" || exit 2
exec "$@"
""")?
  admit.chmod(0o755)?
  let setpriv = dir / "engine/bin/setpriv"
  setpriv.write(r"""#!/bin/sh
while [ $# -gt 0 ]; do case $1 in --) shift; break ;; -*) shift ;; *) break ;; esac; done
# The kernel lists a process before it runs, so this one lists itself before it becomes the command.
set -- sh -c 'mkdir -p "$BOXES_FAKE_UP/proc/$$"
printf "Uid:\t%s\t%s\n" "$(id -u)" "$(id -u)" >"$BOXES_FAKE_UP/proc/$$/status"
echo $$ >>"$BOXES_FAKE_UP/pids"
exec "$@"' sh "$@"
if command -v setsid >/dev/null; then set -- setsid "$@"; else set -m; fi
exec 3<&0
"$@" <&3 3<&- &
wait $! 2>/dev/null
""")?
  setpriv.chmod(0o755)?
  let ctrs = copied / "boxes/.tools/bin/ctrs"
  ctrs.write(f"#!/bin/sh\nstate='{dir}/engine'\n" + r"""shift 3
echo "$*" >>"$state/calls"
[ ! -e "$state/down" ] || { echo "cannot connect" >&2; exit 1; }
for last; do :; done
verb=$1
shift
# Like the engine, but on this machine: the words that name places inside name places here instead.
inside() {
  for word; do
    shift
    case $word in
      /workspace) word=$PWD ;;
      /opt/boxes-git/bin/git) word=${0%/*}/git ;;
      *) word=$(printf '%s.' "$word" | sed -e "s|/tmp/.boxes-job-|$up/job-|g" -e "s|/tmp/boxes\.|$up/limit.|g" -e "s|PATH=/usr/sbin:|PATH=$state/bin:/usr/sbin:|g" -e "s|/proc/|$up/proc/|g" -e 's|"${entry##\*/}"|"-${entry##*/}"|g') word=${word%.} ;;
    esac
    set -- "$@" "$word"
  done
  BOXES_FAKE_UP=$up
  export BOXES_FAKE_UP
  exec "$@"
}
case $verb in
  version) ;;
  image) [ -e "$state/image" ] ;;
  pull) touch "$state/image" ;;
  ps)
    for word; do case $word in name=*) filter=${word#name=^/} ;; esac; done
    case $filter in
      *'$') [ ! -d "$state/up/${filter%$}" ] || echo running ;;
      *) for found in "$state/up/$filter"*; do [ ! -d "$found" ] || echo "${found##*/}"; done ;;
    esac ;;
  container)
    case $* in
      *CgroupParent*) cat "$state/up/$last/group" ;;
      *) echo 172.17.0.9 ;;
    esac ;;
  logs) if [ -e "$state/unready" ]; then echo "mkdir: denied"; else echo ready; fi ;;
  top) echo PID; echo 1; echo 2
    for pid in $(cat "$state/up/$1/pids" 2>/dev/null); do kill -0 "-$pid" 2>/dev/null && echo "$pid"; done; : ;;
  rm)
    for name; do
      case $name in --*) continue ;; esac
      for pid in $(cat "$state/up/$name/pids" 2>/dev/null); do kill -KILL "-$pid" 2>/dev/null; done
      rm -rf "$state/up/$name"
      if [ -e "$state/racing" ]; then
        rm "$state/racing"
        mkdir "$state/up/$name-late"
        if command -v setsid >/dev/null; then setsid sleep 300 </dev/null >/dev/null 2>&1 & else set -m; sleep 300 </dev/null >/dev/null 2>&1 & set +m; fi
        echo $! >"$state/up/$name-late/pids"
        echo $! >"$state/late"
      fi
    done ;;
  run)
    name=check-$$ workspace= detach= entry= group=
    while [ $# -gt 0 ]; do
      case $1 in
        --name) name=$2; shift ;;
        --cgroup-parent) group=$2; shift ;;
        --volume) case $2 in *:/workspace) workspace=${2%:/workspace} ;; esac; shift ;;
        --volumes-from) workspace=$(cat "$state/up/$2/workspace"); shift ;;
        --env) case $2 in *=*) export "$2" ;; esac; shift ;;
        --entrypoint) entry=$2; shift ;;
        --detach) detach=1 ;;
        --rm|--interactive|--init) ;;
        --*) shift ;;
        *) break ;;
      esac
      shift
    done
    mkdir "$state/up/$name" || { echo "Conflict" >&2; exit 125; }
    echo "$workspace" >"$state/up/$name/workspace"
    echo "$group" >"$state/up/$name/group"
    # The kernel deletes a group with its files.
    rm -f "$state/tree/agent/$name/start/cgroup.procs"
    case $name in
      boxes-budget-*)
        [ ! -e "$state/unready" ] || rm -rf "$state/up/$name"
        printf '%064d\n' "$$"
        exit 0 ;;
    esac
    if [ -n "$detach" ]; then echo "$name"; exit 0; fi
    up=$state/up/$name
    shift
    cd "$workspace" || exit 1
    exec 3<&0
    if command -v setsid >/dev/null; then set -- setsid "$entry" "$@"; else set -m; set -- "$entry" "$@"; fi
    (set +m; inside "$@") <&3 3<&- &
    leader=$!
    set +m
    echo "$leader" >>"$up/pids"
    trap 'kill -HUP "$leader"' HUP
    trap 'kill -INT "$leader"' INT
    trap 'kill -TERM "$leader"' TERM
    status=0
    while kill -0 "$leader" 2>/dev/null; do wait "$leader" 2>/dev/null; status=$?; done
    kill -KILL "-$leader" 2>/dev/null
    rm -rf "$up"
    exit "$status" ;;
  exec)
    terminal=
    while :; do
      case $1 in
        --tty) terminal=1; shift ;;
        --env) case $2 in *=*) export "$2" ;; esac; shift 2 ;;
        --detach-keys) shift 2 ;;
        --*) shift ;;
        *) break ;;
      esac
    done
    up=$state/up/$1
    shift
    [ -d "$up" ] || { echo "No such container" >&2; exit 1; }
    [ ! -e "$state/starved" ] || case $1 in */git) exit 137 ;; esac
    cd "$(cat "$up/workspace")" || exit 1
    [ -z "$terminal" ] || inside "$@"
    # Give it a process group of its own, as a container does. macOS has no setsid, and BusyBox's set -m needs a terminal.
    # Only that group: with job control on in the subshell, its own jobs race to change their groups and say so on stderr.
    if command -v setsid >/dev/null; then set -- setsid "$@"; else set -m; fi
    exec 3<&0
    (set +m; inside "$@") <&3 3<&- &
    set +m
    echo $! >>"$up/pids"
    wait $! ;;
  *) echo "unexpected: $verb" >&2; exit 1 ;;
esac
""")?
  ctrs.chmod(0o755)?
  Ok(copied)
}

## A copy of boxes whose ssh reaches a pretended host: this machine, with a home and data of its own below `dir`.
## Each line of `dir/plan` spoils one connection: `refuse` never connects, `lose` drops the answer once the
## command has ended, and `cut` drops the connection while the command goes on running. `hold` writes the process IDs of
## ssh and the command to `dir/ssh` and `dir/host`, so that a test can end the connection.
export proc client(dir: Path) -> Result[Path, Error] {
  let copied = copy_of_boxes(dir)?
  (dir / "home/.local/bin").mkdir(parents: true)?
  fs.symlink(fs.cwd()?.parent() / "bin/boxes", dir / "home/.local/bin/boxes")?
  let ssh = copied / "boxes/.tools/bin/ssh"
  ssh.write(f"#!/bin/sh\ndir='{dir}'\n" + r"""[ "$1" = -V ] && { echo OpenSSH_fake >&2; exit 0; }
echo call >>"$dir/calls"
for last; do case $last in -N) printf '%s\n' "$*"; exit 0 ;; esac; done
plan=$(head -n 1 "$dir/plan" 2>/dev/null)
if [ -n "$plan" ]; then tail -n +2 "$dir/plan" >"$dir/plan.next"; mv "$dir/plan.next" "$dir/plan"; fi
export HOME="$dir/home" BOXES_DATA="$dir/data" BOXES_HOST=loop
case $plan in
  refuse) echo "ssh: no route to host" >&2; exit 255 ;;
  lose) echo "boxes connected"; sh -c "$last" >/dev/null 2>&1; echo "ssh: connection reset" >&2; exit 255 ;;
  cut) echo "boxes connected"; sh -c "$last" >/dev/null 2>&1 & exit 255 ;;
  hold)
    rm -f "$dir/wire"; mkfifo "$dir/wire"
    sh -c "$last" <"$dir/wire" &
    echo $! >"$dir/host"; echo $$ >"$dir/ssh"
    exec cat >"$dir/wire" ;;
  *) exec sh -c "$last" ;;
esac
""")?
  ssh.chmod(0o755)?
  Ok(copied)
}

## Run one change of the environment `box` and kill it after a step.
export proc killed_after(action: Str, data: Path, step: Str) -> Result[Unit, Error] {
  signalled_after(action, data, step, "KILL", engine.new_id()?)
}

## Run one change of the environment `box` under an operation ID and send it a signal after a step.
export proc signalled_after(action: Str, data: Path, step: Str, signal: Str, operation: Str) -> Result[Unit, Error] {
  let root = fs.cwd()?
  let xsh = root / ".tools/bin/xsh"
  let out = env ({XSH_MODULE_PATH: root / "lib"}) { run.capture --text $xsh tools/crash_change.xsh -- $action $data box $step $signal $operation }?
  if out.status.ok { test.fail(f"{action} was not killed after {step}") }
  if out.stderr != "" { test.fail(f"{action} failed before {step}: {out.stderr}") }
  Ok()
}

## The flags a copy needs here: none where the filesystem can clone, as on APFS, and `--full-copy` elsewhere.
export proc copy_flags(dir: Path) -> Result[List[Str], Error] {
  (dir / "probe").write("x")?
  match fs.copy_file(dir / "probe", dir / "clone", reflink: "always") {
    Ok(_) => Ok([])
    Err(_) => Ok(["--full-copy"])
  }
}

## Wait for a file that another process writes.
export proc appears(target: Path) -> Result[Unit, Error] {
  for _i in range(200) {
    if target.exists()? { return Ok() }
    time.sleep(50ms)?
  }
  test.fail(f"{target} did not appear")
  Ok()
}

## Wait until the process whose ID a file holds is gone. One that has ended still answers until init collects it.
export proc disappears(pid_file: Path) -> Result[Unit, Error] {
  let pid = pid_file.read_text()?.trim().parse_int()?
  for _i in range(100) {
    if process.kill(pid, "0") is Err(_) { return Ok() }
    time.sleep(50ms)?
  }
  test.fail(f"process {pid} is still there")
  Ok()
}

## The names in a directory.
export proc names(directory: Path) -> Result[List[Str], Error] {
  Ok(fs.children(directory)? |> map .name |> sort())
}
