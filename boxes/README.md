# boxes

Personal remote development environments: one small always-on control host, reached over SSH and Tailscale, with larger builds sent to machines that can do them.

Today `boxes` makes, uses and removes environments on the machine you are using, runs jobs in them that outlive your terminal, and copies them. With `--host` it does the same on another machine over SSH. The control host runs it from its own image.

## Set up

Run these commands from the root of the repository. You need macOS on Apple silicon or Linux, with `sh`, `make`, `curl` and `sha256sum`.

```sh
make -C boxes setup
bin/boxes doctor
```

`make -C boxes setup` downloads every other tool through [Buildlib](https://github.com/laputa-systems/buildlib), checks each against the committed locks, caches it by digest and links it into `boxes/.tools/bin`. It installs nothing system-wide and a repeat run uses no network.

## Use

```sh
bin/boxes new demo --template native
bin/boxes exec demo -- git clone https://github.com/joshuarli/iac .
bin/boxes ls
bin/boxes rm demo
```

An environment is a named workspace. The `native` template separates nothing: commands run as you, directly on your machine. `rm` refuses when it finds work that is not committed and pushed, or cannot tell, unless you pass `--discard`. A file that Git ignores, such as `.env`, counts as such work too, but nothing in an ignored directory does, such as `target/`. An interrupted command needs no repair: Ctrl-C undoes a half-made environment or copy, and repeating an interrupted `rm` finishes it.

On a Linux machine that runs [ctrs](https://github.com/joshuarli/ctrs), such as Threadripper, the `container` template keeps commands away from your files:

```sh
bin/boxes new demo --template container
bin/boxes exec demo -- git clone https://github.com/joshuarli/ctrs .
```

Commands run as you, see the workspace at `/workspace`, have a home directory of their own, and get none of your environment variables. Only those two directories last: `stop` removes the container, and the next command after `start` makes a new one. The [template](templates/container.toml) names the image, which has Git, Clang, Make, CMake, curl and Python, and is a 660 MB download the first time. Nobody is root inside, so you cannot add Alpine packages, but you can install what goes into the home directory, such as Rust through rustup or the tools that a repository's `make setup` fetches. None of your credentials are inside, so clone a private repository from outside, into the directory that `inspect` shows. A container can use the internet and reach other containers. It shares the host's kernel, so do not trust it with hostile code.

Everything that runs in one environment shares 4 GB of memory and 4 processors. When it needs more memory, the kernel kills a process in that environment, usually the largest, and the command that ran it fails, normally with status 137. If several commands need too much together, more than one can be killed. Nothing outside the environment is killed for it. For a larger job, add a template with a higher `memory` and `cpus`; both are required.

On Threadripper, that memory comes out of the [budget](https://github.com/joshuarli/usr/blob/main/docs/host-admission.md) that builds and agents share there. The environment reserves it from its first command until `stop` or `rm`, even while idle, so stop what you do not use. When there is no room, or the disk is below the host's floor for free space, the command that needs the container exits with 75, says why and starts nothing. `rm` briefly needs as much again to look for unsaved work; if it is refused, stop the environment first, wait, or pass `--discard`.

For work that should outlive your terminal, run a job or open a session:

```sh
bin/boxes exec --detach demo -- make test   # prints the job's number
bin/boxes jobs logs demo 1 -f               # ends when the job does
bin/boxes jobs wait demo 1                  # exits with the job's status
bin/boxes connect demo                      # a tmux session that survives a lost connection
bin/boxes stop demo                         # ends its jobs and its session, keeps its files
```

To try several approaches from one starting point, copy an environment or save it:

```sh
bin/boxes fork demo --count 3                     # demo-1, demo-2 and demo-3, or none
bin/boxes snapshot save demo --name before-rewrite
bin/boxes new again --snapshot before-rewrite     # works even after demo is removed
```

A copy shares unchanged data with its source, so it takes little space. That needs a filesystem that can clone files, such as APFS on a Mac. Elsewhere the command says so, and `--full-copy` copies every byte. Copying refuses while a job or the session runs, or if a file changes meanwhile.

To use environments on another machine, clone this repository to `~/repos/iac` there and run `make -C boxes setup` in it. Then name the machine before any command, or set `BOXES_HOST`:

```sh
bin/boxes --host threadripper doctor
bin/boxes --host threadripper new demo --template native
bin/boxes --host threadripper connect demo
bin/boxes --host threadripper forward demo 8080:3000   # its port 3000, at 127.0.0.1:8080 here
```

A command whose connection drops is sent again and never acts twice. If the connection stays down, boxes prints the command that fetches the result later. `exec`, `connect` and `jobs logs` are not sent again, so run long work with `exec --detach`.

Environments live in `~/.local/share/boxes` on the machine that runs them. Set `BOXES_DATA` to use another directory.

Boxes can report what it did to [Stats](https://github.com/joshuarli/stats): which kinds of changes and jobs ended, how and after how long, but never a name, a path, a command or output. It does so only if the data directory holds a `stats.json`. `bin/boxes receipts ls` counts what was reported, and `bin/boxes receipts send` sends what is left. The [design](../docs/boxes/rfc/BOX-5-lifecycle.md#receipts-for-stats) has the details.

On Threadripper, `boxes` also leases large machines from a cloud for some hours: `offers`, `acquire`, `hosts`, `renew`, `release`, `gc`, `costs`, `credits` and `providers`. They need a checkout of the whole repository; see [leasing machines](../docs/compute.md).

`bin/boxes -h` prints every command. Commands that report something take `--json`. Exit status is 0 on success, 1 on failure, 2 on a usage error, 75 when the host has no room for a container now, or no budget or provider has room for a machine, and 130 after Ctrl-C. `exec` returns the command's own status, or 125 if boxes failed first, 126 if the command could not be run and 127 if it was not found.

## Read more

- [Charter](../docs/boxes/charter.md): what boxes owns and refuses
- [Architecture](../docs/boxes/architecture.md): parts, owners and budgets
- [Roadmap](../docs/roadmap.md#boxes): lanes and milestones
- [Runbook](runbook/README.md): signing in, changing resources, reaching the VM, costs and recovery
- [Development](../docs/boxes/development.md): checks and commands for changing boxes
