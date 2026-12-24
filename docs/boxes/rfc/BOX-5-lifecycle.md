# BOX-5: Environment lifecycle

Status: accepted

## Summary

Boxes manages five kinds of thing: environments, templates, snapshots, jobs and operations. One program on the machine that holds the environments keeps them in one SQLite file. There is no daemon. Every command that changes something records an operation first, so an interrupted command is finished or undone by the next one.

## Motivation

The [charter](../charter.md#guarantees) promises that interrupted commands need no manual repair and that unsaved work is never discarded silently. Those promises have to shape the stored state from the first command, because they are hard to add later.

Two projects inform the requirements. Box2 shows what daily use needs: continuity, recovery and low latency. InstaBox shows good ergonomics: named machines, templates, detached jobs and cheap copies. Neither supplies code or decides how this works.

## The five entities

| Entity | Is | Lives until |
| --- | --- | --- |
| Environment | A named workspace, an isolation class and a backend | `boxes rm` |
| Template | A file in `templates/` that declares how to make an environment | It is deleted from Git |
| Snapshot | A named, read-only copy of one workspace | `boxes snapshot rm`, even if its environment is gone |
| Job | One detached command in one environment, with its log and exit status | Its environment is removed |
| Operation | One change, with an ID, its state and its recorded result | 30 days after it finishes |

An environment stores the full template it was made from. Editing a template affects only environments made later.

## Isolation

| Class | Separates | Use for |
| --- | --- | --- |
| `native` | Nothing. Commands run as you, on the host | Your own trusted work |
| `container` | Files and processes, sharing the host's kernel | Ordinary builds and dependencies |
| `vm` | The whole machine, with its own kernel | Untrusted code |

A template names the class it requires. If the host cannot provide that class, `boxes new` fails and says so. It never substitutes a weaker one. `ls` and `inspect` always show the class. A fork or a restored snapshot keeps the class of its source.

### Containers

Containers run on [ctrs](https://github.com/joshuarli/ctrs), the fleet's own engine. Threadripper already runs it as a service, so Boxes adds no daemon. Boxes uses ctrs's own client, pinned in `sources.lock.json`, and only the engine at `/run/ctrs/docker.sock` on the same machine, because the container mounts that machine's directories.

- **The container is disposable.** The record and the files are the environment, as everywhere else. The first command that needs a container starts it, under a lock that `stop` and `rm` also take. Those two remove it. A container lost to a reboot or a crash is simply made again, so it adds no state to recover.
- **It sees two directories of the host:** `workspace/`, at `/workspace`, and `home/`, at `/root`. That is the home directory that images are made for, so their search path already includes what rustup and similar installers put there. `home/` survives `stop` but is not copied by `fork` or `snapshot`.
- **Commands run as the owner, never as root.** They have no capabilities and cannot gain any. Otherwise files in the workspace could belong to root, and root in a container is too close to root on the host. Boxes mounts its own `/etc/passwd` and `/etc/group`, because no image knows the owner's ID and ssh refuses an ID without a name.
- **The image is named with its digest**, so the stored template always means the same image. The `container` template uses the image in which the fleet builds its own software. Boxes does not build one: Stuff already maintains that image for x86-64 and arm64. On both, Boxes' own setup and checks pass inside it. There is no template for the fleet's plain Alpine image: it has no Git, curl or Make, so not even a repository can be cloned in it, and nothing can be added without root.
- **An environment has one budget.** The template states `memory` and `cpus`, and all containers of the environment share them, with no swap. Boxes has no rights to limit a group of containers itself, so the engine does it: a small container, `boxes-budget-ID`, is started with the limits and moves its only process into a group below its own, and the others start in its group with `--cgroup-parent`. On a host without a shared budget, the groups are in `/sys/fs/cgroup/boxes`, apart from the engine's own `ctrs` group, which a host may protect for its services. Limiting each container instead would need Boxes to refuse commands that might not fit. A container cannot start in the group of the environment's own container, because the kernel allows no groups with limits below one that has processes. An environment made before templates had a budget gets 4 GB and 4 processors, once its container is next started. The container in which `rm` looks for unsaved work has limits of its own: as many processors, but only 256 MB, so that an environment can still be removed when the host has little room.
- **All environments share the host's budget.** Where `/sys/fs/cgroup/experimental` exists, each of these two kinds of container starts through usr's [`agent-admit`](https://github.com/joshuarli/usr/blob/main/docs/host-admission.md), as builds and agents do. Its launcher checks under one lock that the limits of all admitted work fit, and makes a group `agent/boxes-budget-ID` or `agent/boxes-check-ID`, in which the container then starts. Boxes keeps no count of its own. A refusal starts nothing and exits 75. The host's group may hold 32 MB more than the environment and at most 4,096 processes and threads. The 32 MB keep the environment's own limit the one that is reached: at the host's, the kernel would kill everything in the environment. `stop` and `rm` delete the group, which gives the memory back at once. If the containers end in another way, the launcher deletes the empty group at the next admission once it is a minute old, and a reboot deletes all groups. While its containers run, an environment keeps its reservation, even if the command that started them was killed. If `agent-admit` is missing on such a host, no container starts.
- **Git runs in a container too** when `rm` looks for unsaved work. Code in the environment can change the repository's configuration, and that can name programs for Git to run. A workspace without a Git checkout needs no container. If Git runs out of memory, nothing is removed.
- **Every tmux window opens inside.** tmux itself runs on the host, with the owner's configuration, so Boxes overrides the command that new windows run.
- **The network is not separated** beyond having its own address and ports. A container reaches the internet and other containers. Whether it also reaches the host's services or the tailnet depends on the host's firewall. On Threadripper it does not.

Two habits of Docker's client, which the ctrs client copies, shape this. It exits with 0 when a signal ends it, so a job that a shutdown interrupts would look successful; a small shell wrapper reports the signal instead. And a command goes on running when its client dies, so `jobs kill` signals the process group inside the container, and anything left over stops `rm` and copies until `stop`.

## Environment states

| State | Processes | Memory | Files |
| --- | --- | --- | --- |
| `running` | Kept | Kept | Kept |
| `suspended` | Kept, paused | Kept | Kept |
| `stopped` | Ended | Lost | Kept |

`stop` and `start` work on every backend. `suspend` exists only where the backend can really keep memory; elsewhere it fails and names `stop`. Nothing suspends or wakes an environment automatically until a backend makes that cheap and safe.

A state changes only when an operation finishes. An environment with an unfinished operation shows that operation beside its last state, so there are no separate "creating" or "stopping" states.

## Commands

```text
boxes new xsh --template alpine-dev
boxes ls | inspect ENV | usage [ENV]
boxes exec ENV -- COMMAND...
boxes exec --detach ENV -- COMMAND...
boxes exec --timeout SECONDS --max-output BYTES ENV -- COMMAND...
boxes jobs ls ENV | logs ENV JOB [-f] | wait ENV JOB | kill ENV JOB
boxes connect ENV
boxes stop ENV | start ENV | suspend ENV
boxes snapshot save ENV --name NAME | ls | rm NAME
boxes receipts ls | send
boxes new xsh-2 --snapshot NAME
boxes fork ENV --name NAME | --count 6
boxes forward ENV LOCAL_PORT:REMOTE_PORT
boxes rm ENV
```

- **Reading never starts anything.** `ls`, `inspect`, `usage`, `jobs ls` and `logs` do not start, wake or repair an environment.
- **`exec` streams and passes the command's exit status through.** Status 125 means that Boxes failed before the command started, 75 that the host had no room for its container, 126 that the command could not be run and 127 that it was not found.
- **`exec --timeout` and `--max-output` bound a command.** At the time limit, or once the command writes more than the byte limit to its output or to its errors, Boxes ends it and everything it started, says which limit ended it, and exits 124 or 123. At most the limit of each stream is passed on; the rest is read and discarded inside the environment, so no more reaches the engine or the caller. Either flag can be given alone, and neither applies to `--detach`.
  - In a container, the command runs in a container of its own beside the environment's, with the same workspace, home directory, `/tmp` and network but its own processes. Its first process runs as root with no rights but changing user and ending processes, and runs the command as you with no rights at all, so the command cannot stop, trace or read it. It ends what the command left within 10 seconds of the end, also a command that keeps making processes. Limits refuse a workspace that root owns, since a command running as root could stop the first process. When that first process exits, the kernel ends every process left in the container, including one that left its session and dropped its variables. The image needs `tee`, and `setpriv` from util-linux or BusyBox `su`. `stop` ends such a command, and `rm` and `fork` refuse while one runs.
  - In a native environment, the command gets a session of its own. At the end Boxes ends every process in that session or its process group, and every process descended from it that is still there. A process that starts a session of its own and whose parent has already exited is not found: without a container, nothing records it.
- **`exec` on a stopped environment fails** and names `boxes start`.
- **`stop`** ends jobs and the session. It ends commands that `exec` runs in the foreground only in a container: Boxes keeps no record of those.
- **`connect`** attaches to the environment's tmux session, with your own tmux configuration. Losing the connection leaves the session running.
- **`forward`** is an SSH tunnel in the foreground, bound to loopback. It leads to the container's address if there is one, so a server in a container must not listen on loopback only. It stores nothing. It needs `--host`, because a port on this machine needs no tunnel.
- **`rm` refuses** unless every change in the workspace is committed and pushed, or `--discard` is given. A file that Git ignores makes it refuse too, because the only copy of a key or a local database is often such a file. What lies in an ignored directory does not: build output is there, and refusing for it would teach people to always pass `--discard`. It also refuses while a job or the session runs. Snapshots survive it.

Over SSH, `exec`, `connect` and `jobs logs` use the connection directly and are not repeated when it drops. Their status 255 can mean a lost connection or a command that returned 255. Use a detached job when the result matters. From a terminal, Ctrl-C reaches the remote command. Without one, `exec` goes on running on the host after the client is gone. `jobs logs -f` and `jobs wait` end there: the client holds their input open, and they stop when it ends, because Tailscale's SSH server keeps a command's output open after the client is gone.

## Where state lives

Each machine that holds environments has one data directory:

```text
state.sqlite                  every record
state.sqlite-wal  -shm        write-ahead log and its index, present while a command runs
environments/ID/              workspace/, jobs/NUMBER/ with each job's log and status, and home/ for a container
snapshots/ID/
locks/  tmux/                 a lock per open operation, a socket per running job or session
```

The record and the files it describes are on the same disk, so they cannot be separated. A client holds no state: `boxes --host HOST` runs the same command on the host over SSH, with the host's own copy of boxes. With several hosts, each is the authority for its own environments, and every command names one.

Directories are named by ID. **The database row is what makes an environment exist**; a directory without a finished operation is leftover work to clean up.

If a data directory is configured explicitly, it must already exist and contain Boxes' marker file. Otherwise every command fails. That is how the control host detects that its data disk is not mounted, instead of creating workspaces on the boot disk.

SQLite comes from XSH's standard `sqlite` module, which the pinned runtime already includes.

**The record is in [write-ahead log mode](https://www.sqlite.org/wal.html).** A reader and the writer do not wait for each other, so a command that stalls in a commit, for example on a disk that stops for several seconds, does not make `ls` or `exec` fail with "database is locked", and a command that only reads cannot keep another from committing. Writers still take turns: a command that changes something waits up to 60 s for the earlier one. The first command that changes anything switches an older database, once, when no other command has it open. Commits stay durable: SQLite's default `synchronous` setting is `FULL`, which its [documentation](https://www.sqlite.org/pragma.html#pragma_synchronous) says "is atomic, consistent, isolated, and durable (ACID) in WAL mode", whereas `NORMAL` "might roll back following a power loss". Boxes keeps the default, and a test checks it. A power cut leaves a log that the next command to open the database replays.

Copying the data directory while commands run is unsafe. While any command runs, a committed change can be only in `state.sqlite-wal`, and SQLite warns "If a database file is separated from its WAL file, then transactions that were previously committed to the database might be lost, or the database file might become corrupted". When no command runs, the last one to close its connection has folded the log into `state.sqlite` and deleted `state.sqlite-wal` and `state.sqlite-shm`, so `state.sqlite` alone is complete. A command killed with SIGKILL or a power cut leaves them behind, and then all three files must be copied together. A snapshot of the whole disk is a safe copy, because it looks like a power cut. The `-shm` file is shared memory, so every command has to run on the same machine, as it does: `--host` runs the command there. Copying a workspace with `fork` or `snapshot` never touches these files. `ls` and `inspect` change no record and no file but `state.sqlite`: the two extra files exist only while the command runs, and the first command after a crash folds a leftover log into `state.sqlite`. No file lock of `locks/` is involved, because SQLite locks only `state.sqlite` and `state.sqlite-shm`.

## Operations

A command that changes something does this:

1. In one transaction, check the preconditions, insert an open operation and claim every name it makes or changes. A name can be claimed once. Two commands that race get one winner and one clear refusal.
2. Hold a file lock named after the operation. The kernel releases it if the process dies, so a dead owner is recognized without guessing from process IDs.
3. Do the work. Each step can be repeated safely.
4. In one transaction, change the environment and record the operation's result.

The next command that changes the same environment or snapshot first settles any open operation whose lock is free. A command that makes something first deletes every unfinished copy, whatever its name, because nobody may ask for that name again.

| Operation | Recovery | Why |
| --- | --- | --- |
| `new`, `fork`, `snapshot save` | Undo: delete the new directory | The source is untouched and nothing was visible yet |
| `rm`, `snapshot rm` | Finish | Deletion had begun, so the copy is incomplete |
| `stop` | Finish | Some jobs may already have ended. Ending the rest is what was asked |
| `start`, `suspend` | Ask the backend what is true and record it | The process may have died after the effect. The native `start` only changes the record, so it needs no recovery |

The client chooses the operation ID and sends it with the command as `--operation ID`. If the connection drops before the answer arrives, the client sends the same command again with the same ID, twice at most:

| The host finds | It |
| --- | --- |
| No such operation, or one that was undone | Carries the command out |
| An operation still running | Waits for it, then answers with its result |
| An operation that a dead process left | Finishes or undoes it, as above |
| A finished operation | Answers with the recorded result |

The answer is marked at its start and end, so a cut one is never taken for a whole one. If the connection stays down, the client prints the command that fetches the result later. If it never logged in to the host, it says so and does not try again, because nothing can have happened. The host records an operation under an ID made from the client's and the whole command, so an ID reused for another command by mistake never makes that command do nothing.

A detached job is recorded just before it starts. If the machine stops in between, repeating the command returns that job, which is then `lost`.

## Jobs

A job is a detached tmux session that runs a small POSIX `sh` wrapper. The wrapper sends output to the job's log, waits for the command, and writes its exit status by atomic rename. Boxes adds no supervisor. Each job has a tmux server of its own, so it gets the environment of the command that started it, and a server that fails takes one job with it. Jobs are numbered from 1 in each environment and read no input. The wrapper is `sh` because an idle XSH process uses about 16 MiB, which is too much per job on a 1 GiB host.

| State | Means |
| --- | --- |
| `running` | The tmux session exists and no status has been written |
| `exited` | A status was written |
| `killed` | `jobs kill`, `stop` or `rm --discard` ended it: `TERM`, then `KILL` after 10 seconds. It has no status if it could not record one |
| `lost` | The session is gone and no status was written, for example after a reboot |

A lost job is never restarted automatically, because Boxes cannot know whether repeating it is safe.

## Receipts for Stats

With a `stats.json` in its data directory, a machine reports each finished change and job to [Stats](https://github.com/joshuarli/stats) as one event. Without that file nothing is written or sent. Nothing about reporting changes the output or exit status of another command.

**What an event says.** Its kind, how it ended, when, after how long, the registered host ID from `stats.json` and the version of boxes. It never holds a name, a path, a command, output or a variable.

| Kind | Ends with |
| --- | --- |
| `boxes.env.create`, `.fork`, `.stop`, `.start`, `.remove`; `boxes.snapshot.save`, `.restore`, `.remove` | `ok`; `failed` with `undone`; `cancelled` with `interrupted` after Ctrl-C; `failed` with `interrupted` when a later command settled it for a dead process |
| `boxes.job.native`, `boxes.job.container` | `ok`; `failed` with `exit_nonzero`; `cancelled` with `killed`; `lost` |

A command that refuses, such as `new` with a name in use, has changed nothing and is not reported. Neither is `exec` without `--detach`. A job's own exit status of 124 or 123 is an ordinary failure, because jobs have no limits. A fork of several environments is one event, with their number in `copies`. The time that `new` takes to download an image comes before the change and is not counted.

**When a receipt is written.** In the transaction that makes the end visible, so there is never one without the other. A job ends without boxes, so its end is recorded later, together with its receipt: by `receipts send`, `jobs kill` and `stop`, and by `rm` before it deletes the job's files. Its duration still runs from its recorded start to the time of its status file. `jobs ls` and the other reads record nothing.

**What makes an event one event.** Its ID is a digest of the host ID and the ID of the record: the operation with its start, or the environment and the job's number. So repeating a command with its operation ID reports nothing new. An attempt that was undone and its repetition are two operations, even under one operation ID, and are reported as two. `start` has no operation; it is reported when it changes a stopped environment, which a repetition does not.

**Unknown durations** are sent as 0 with `duration_unknown` 1: a lost job, a killed one that recorded no status, a change settled for a dead process, and times that a clock set back has made impossible. Stats takes at most 24 hours, so a longer job is sent the same way, with the measured time in `elapsed_ms`.

**Sending** is `boxes receipts send`. A job's shell starts it when the job has ended and its status is recorded, in a session of its own, so `jobs wait`, `jobs kill` and `rm` never wait for it. Other changes start nothing: their receipts leave with the next job or the next such command, which the host's crond runs every hour from `/etc/periodic/hourly/boxes-receipts`. With nothing to send it does not contact Stats. It holds no transaction while it waits for Stats, stops after about 30 seconds, and only one runs at a time for a data directory. A later one that finds the first at work ends at once with status 0, and the first looks for new receipts after it has let go.

| Stats answers | The receipt |
| --- | --- |
| Stored now or before | `acknowledged` |
| This event is refused, or its ID has other content | `rejected`. A refusal that does not say which event it means is narrowed down by halving the batch, so the others still arrive |
| The event lies in the future | stays `pending` until the clocks agree |
| Too many requests, a wrong token, an error or nothing | stays `pending` |

A receipt that is older than 7 days, which Stats would refuse, becomes `expired`. There are at most 5,000 receipts of at most 1 KiB. When there are more, finished ones go first and then the oldest pending ones, which count as `expired` with `overflow`. `boxes receipts ls` counts every receipt there has been by state and reason, also those since deleted.

**Who can read the configuration.** `stats.json` holds the ingest token or names the file that does; both must be closed to other users. A container mounts only two directories below `environments`, so nothing in it can read them, and copies and snapshots take only a workspace. **A native environment separates nothing:** its commands run as you and can read the token, and send events in the name of this host.

## Agents

Agents have done real fleet tasks in environments of both kinds on Threadripper, as detached jobs that outlived the connection. There are two ways, and neither needs a new command:

| Environment | Where the agent runs | What it can reach |
| --- | --- | --- |
| Native | Inside, as a job: `boxes exec ENV --detach -- claude -p TASK` | Everything you can, including your credentials |
| Container | On the host, with every command sent through `boxes exec` | Its commands see only the container, and no credential enters it |

Running the agent itself in a container would need a model credential there. Until a proxy can hold that credential, Boxes does not offer it.

For the second way, the caller has to keep the host's own tools off the workspace. Code in the container can write there, so it can plant a Git hook, a Git setting that names a program, or a symbolic link that leads elsewhere on the host. Git therefore runs through `boxes exec`, and so must anything that reads or writes files for the agent.

A container has neither `usr` nor the engine's socket. Work on Boxes itself can run the offline checks there, but has to be tried against a real engine from the host. A private repository has to be cloned from the host before anything has run in the container, for the same reason that no credential is there.

## Snapshots and forks

A fork is an independent environment with a copy of another's files. Both commands make the same promise: **the copy shows the workspace at one moment.** Each backend must deliver that or refuse.

| Backend | How | Refuses when |
| --- | --- | --- |
| Native | Copy-on-write clone of every file, then compare the source with its listing from before the copy | A job or session is active, or a file changed during the copy. A command that `exec` runs in the foreground is noticed only if it changes a file meanwhile |
| Container | The same, on the container's workspace | The same, or any command runs in the container |
| VM | Disk overlay, taken while the guest is stopped or its filesystem is frozen | The guest cannot freeze its filesystem |

- **Copies are cheap or explicit.** If the filesystem cannot clone, the command fails and suggests `--full-copy`. XFS with reflink and APFS can clone. Threadripper's ext4 root cannot. On XFS, six clones of a 2 GB workspace took 13 s and 150 MB; six full copies took up to 4 minutes and 15 GB.
- **A VM fork is a QCOW2 overlay.** Six overlays over one 755 MB disk were made in under 0.3 s and held 20 MB after booting. Six copies took 21 to 28 s and 4.5 GB, then booted no faster and used as much memory. Overlays need no filesystem that can clone, but the disk below must never change or go while one exists. Each fork of a disk that has booted starts with the same machine ID and host keys, so giving it new ones is the VM backend's work.
- **`--count 6` is one operation.** All six appear, or none do. They are named after the source and numbered, skipping names in use.
- **The source stays usable.** A copy does not claim its source. Before recording the copies, it checks again that the source exists, is idle and has not changed. An interrupted copy therefore never blocks its source.
- **Not everything is copied.** A copy keeps permissions, modification times and symbolic links. It drops extended attributes and sockets, and turns hard links into separate files. Absolute paths, in files or links, still lead to the original workspace, except in a container, where the path is always `/workspace`.
- **A fork gets a new identity:** environment ID, session names and, for a VM, machine ID, SSH host keys and random seed.
- **A fork copies secrets** that are in the workspace. Templates and Boxes' own records never contain any.
- **Memory is not copied.** Copying a running machine, with its memory and processes, is a separate problem for the VM research lane.

## Delivery

1. **Native files, on this machine:** `new`, `ls`, `inspect`, `exec`, `rm`, operations and recovery. Done.
2. **Jobs:** `exec --detach`, `jobs`, `stop`, `start`, `connect`. Done.
3. **Copies:** `snapshot` and `fork`. Done.
4. **Remote:** the same commands over SSH, with client operation IDs, and `forward`. Done, and tried against Threadripper.
5. **Container backend.** Done, on Threadripper.
6. **VM backend.**

Steps 1 to 3 need no Google Cloud resource. Step 1 was accepted on these tests:

- killing the command after every step of `new` and `rm` leaves a state that the next command settles;
- two simultaneous `new` commands with one name produce one environment;
- `rm` refuses uncommitted, unpushed and stashed work;
- a template that requires `vm` fails on a host without that backend;
- `ls` and `inspect` leave the records and every file but `state.sqlite` unchanged.

## Alternatives considered

- **A daemon that owns state.** Simplifies locking, but costs idle memory and breaks the charter's refusal of network daemons.
- **Plain files instead of SQLite.** Rename makes one file atomic, not a change to several records.
- **A central database on the control host.** A worker's environments would become unusable whenever the control host is down, and the record could disagree with the files.
- **An environment state for every step.** Doubles the states and still needs an operation record to know how to recover.

- **A container that keeps its own files.** Packages installed inside would last, but copies would lose them silently, and a container that an engine restart ended would need recovery of its own.
- **A new container for every command.** Leaves nothing running, but a server in a job could not be reached from the session.
- **Running the host's Git with a safe configuration.** Git has too many settings that run programs, and new versions add more.

## Open questions

None block step 1. Two are settled by measurement in the compute research lane: which VM backend to use, and whether Threadripper gets an XFS volume.

## Decision

Accepted by the owner on 2026-12-19, including the recovery table, job wrapper, copy guarantee and data directory rule.
