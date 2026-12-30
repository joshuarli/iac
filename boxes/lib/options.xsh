##! The boxes command line: one declaration of each command drives parsing, usage and help.

use limits

## An argument a command requires, by position.
export type Operand = {name: Str, help: Str}

## A flag a command accepts. `value` names its argument and is empty for a switch.
export type Flag = {name: Str, value: Str, required: Bool, help: Str}

## An environment variable a command reads.
export type Variable = {name: Str, help: Str}

## One command. `trailing` accepts another program's command line after `--`.
export type Subcommand = {name: Str, operands: List[Operand], trailing: Bool, summary: Str, flags: List[Flag], environment: List[Variable], example: Str}

## The arguments of `forward`.
export type ForwardOptions = {name: Str, local_port: Int, remote_port: Int}

## The arguments of `new`. Exactly one of `template` and `snapshot` is not empty.
export type NewOptions = {name: Str, template: Str, snapshot: Str, full_copy: Bool}

## The arguments of `fork`. `count` is 0 when `new_name` is given.
export type ForkOptions = {name: Str, new_name: Str, count: Int, full_copy: Bool}

## The arguments of `snapshot save`.
export type SaveOptions = {name: Str, snapshot: Str, full_copy: Bool}

## The arguments of `inspect`.
export type InspectOptions = {name: Str, json: Bool}

## The arguments of `exec`.
export type ExecOptions = {name: Str, argv: List[Str], bounds: limits.Limits}

## The arguments of `jobs wait` and `jobs kill`.
export type JobOptions = {name: Str, job: Int}

## The arguments of `jobs logs`.
export type LogsOptions = {name: Str, job: Int, follow: Bool}

## The arguments of `rm`.
export type RemoveOptions = {name: Str, discard: Bool}

## A command that leases machines, which tools/compute.xsh in the checkout carries out. A switch has an empty value.
export type LeaseOptions = {name: Str, operands: List[Str], flags: Map[Str]}

## What an invocation asks for.
export enum Request {
  Help, CommandHelp(Str), Version, Misuse(Str),
  New(NewOptions), List(Bool), Inspect(InspectOptions), Exec(ExecOptions), Detach(ExecOptions),
  JobsList(InspectOptions), JobsLogs(LogsOptions), JobsWait(JobOptions), JobsKill(JobOptions),
  Connect(Str), Stop(Str), Start(Str), Remove(RemoveOptions),
  Fork(ForkOptions), SnapshotSave(SaveOptions), SnapshotList(Bool), SnapshotRemove(Str), Doctor(Bool),
  Forward(ForwardOptions), ReceiptsList(Bool), ReceiptsSend, Lease(LeaseOptions),
}

## What a command line asks for, and where. An empty `host` is this machine. `operation` is empty unless given.
## `client` is the version of the boxes that sent the command from another machine, or empty.
export type Invocation = {host: Str, operation: Str, client: Str, words: List[Str], request: Request}

## How a command reaches another machine: it stays on this one, gets this terminal's input and output, can be
## repeated freely, or can be repeated only with the operation ID it was first sent with.
export enum Transport { Stays, Attached, Repeatable, Recorded }

# The options that go before a command, and what each one needs.
const GLOBAL: Map[Str] = {"--host": "HOST", "--operation": "ID", "--client": "VERSION"}

type Words = {operands: List[Str], flags: Map[Str], trailing: List[Str]}

const EXISTING = Operand(name: "NAME", help: "an environment that boxes ls lists")
const JOB = Operand(name: "JOB", help: "a job's number, from boxes jobs ls")
const FULL_COPY = Flag(name: "--full-copy", value: "", required: false, help: "copy the data of files that this filesystem cannot clone")
const TIMEOUT = Flag(name: "--timeout", value: "SECONDS", required: false, help: "end the command, and everything it started, after this many seconds, and exit 124")
const MAX_OUTPUT = Flag(name: "--max-output", value: "BYTES", required: false, help: "pass on at most this many bytes of its output and of its errors each, and end the command, and everything it started, once it writes more; exit 123")
const DATA = Variable(name: "BOXES_DATA", help: "data directory, which must already hold a .boxes-data file (default: ~/.local/share/boxes, made on first use)")

const LEASED = Operand(name: "HOST", help: "a leased machine that boxes hosts lists")
const PROVIDER = Flag(name: "--provider", value: "PROVIDER", required: false, help: "only this one, which boxes providers lists")
const JSON = Flag(name: "--json", value: "", required: false, help: "print JSON, with amounts in billionths of a dollar and times in seconds since 1970; docs/compute.md describes it")
const TTL = Flag(name: "--ttl", value: "TIME", required: true, help: "how long it is needed, such as 30m, 8h or 2d, and at most 7d; the provider ends it then, whatever else happens")
const MAX_COST = Flag(name: "--max-cost", value: "AMOUNT", required: true, help: "the most that all of it may cost, such as 5USD")
const ARCH = Flag(name: "--arch", value: "ARCH", required: true, help: "amd64 or arm64")
const CPUS = Flag(name: "--cpus", value: "N", required: true, help: "vCPUs: 32 is 32 or more, but fewer than 64, and 16-32 is anything between")
const RAM = Flag(name: "--ram", value: "SIZE", required: false, help: "at least this much memory, such as 64GiB")
const DISK = Flag(name: "--disk", value: "SIZE", required: false, help: "the size of its disk (default: 100GiB)")
const SPOT = Flag(name: "--spot", value: "", required: false, help: "a machine that the provider can take back at any time, for less money; one of this and --on-demand is needed, and neither ever becomes the other")
const ON_DEMAND = Flag(name: "--on-demand", value: "", required: false, help: "a machine that the provider does not take back")
const SHARED = Flag(name: "--shared", value: "", required: false, help: "also machines whose processors others use too")
const REGION = Flag(name: "--region", value: "REGION", required: false, help: "only there; several are separated by commas (default: the provider's regions that are used here)")
const MACHINE = Flag(name: "--machine", value: "TYPE", required: false, help: "only this type, such as c8a.8xlarge; several are separated by commas")
const IPV4 = Flag(name: "--ipv4", value: "REASON", required: false, help: "give it an IPv4 address of its own, which costs money; without one it reaches IPv4 through Threadripper")

## Every command, in help order.
export const COMMANDS: List[Subcommand] = [
  Subcommand(
    name: "new", operands: [Operand(name: "NAME", help: "1 to 40 lowercase letters, digits and hyphens, starting with a letter or digit")], trailing: false,
    summary: "Make an environment. Fails if this machine cannot provide the isolation its template requires.",
    flags: [
      Flag(name: "--template", value: "TEMPLATE", required: false, help: "a file in templates/, without .toml; native runs commands as you, with no isolation; container runs them as you in a container, which needs Linux and ctrs"),
      Flag(name: "--snapshot", value: "SNAPSHOT", required: false, help: "instead of a template, take files, template and isolation from a snapshot"),
      FULL_COPY,
    ],
    environment: [DATA],
    example: "boxes new xsh --template native",
  ),
  Subcommand(
    name: "ls", operands: [], trailing: false,
    summary: "List environments. Changes nothing.",
    flags: [Flag(name: "--json", value: "", required: false, help: "print one JSON object: {schema, environments: [the object inspect prints, without schema and address]}")],
    environment: [DATA],
    example: "boxes ls --json",
  ),
  Subcommand(
    name: "inspect", operands: [EXISTING], trailing: false,
    summary: "Show one environment. Changes nothing.",
    flags: [Flag(name: "--json", value: "", required: false, help: "print one JSON object: {schema, name, id, isolation, state, template, created, workspace, address, operation}; address is where the machine reaches the environment's ports, and empty while its container does not run")],
    environment: [DATA],
    example: "boxes inspect xsh --json",
  ),
  Subcommand(
    name: "exec", operands: [EXISTING], trailing: true,
    summary: "Run a command in an environment's workspace and exit with its status. 125 means boxes failed first; 126 and 127 mean the command could not be run or found. A container's command gets none of your environment variables except TERM, and goes on running if boxes is killed or interrupted without a terminal. With a limit, everything the command started ends when it does, and its output and errors do not reach a terminal directly. In a container it then runs in a container of its own, with the environment's files, /tmp and network but its own processes, and Ctrl-C ends it; the image needs tee, and setpriv from util-linux or su. In a native environment, a process that starts a session of its own and whose parent has already exited is not ended.",
    flags: [Flag(name: "--detach", value: "", required: false, help: "run it as a job that outlives this terminal, without input, and print the job's number"), TIMEOUT, MAX_OUTPUT],
    environment: [DATA],
    example: "boxes exec xsh -- git status",
  ),
  Subcommand(
    name: "jobs ls", operands: [EXISTING], trailing: false,
    summary: "List an environment's jobs. Changes nothing. A lost job ended without recording how, for example because the machine stopped. Boxes never restarts one.",
    flags: [Flag(name: "--json", value: "", required: false, help: "print one JSON object: {schema, jobs: [{job, state, status, command, started}]}; state is running, exited, killed or lost; status is null until known")],
    environment: [DATA],
    example: "boxes jobs ls xsh",
  ),
  Subcommand(
    name: "jobs logs", operands: [EXISTING, JOB], trailing: false,
    summary: "Print what a job has written, output and errors together. Changes nothing.",
    flags: [Flag(name: "-f", value: "", required: false, help: "keep printing until the job ends")],
    environment: [DATA],
    example: "boxes jobs logs xsh 1 -f",
  ),
  Subcommand(
    name: "jobs wait", operands: [EXISTING, JOB], trailing: false,
    summary: "Wait until a job ends and exit with its status. 125 means boxes failed or the job's status was lost.",
    flags: [],
    environment: [DATA],
    example: "boxes jobs wait xsh 1",
  ),
  Subcommand(
    name: "jobs kill", operands: [EXISTING, JOB], trailing: false,
    summary: "End a job: TERM to its process group, then KILL after 10 seconds.",
    flags: [],
    environment: [DATA],
    example: "boxes jobs kill xsh 1",
  ),
  Subcommand(
    name: "connect", operands: [EXISTING], trailing: false,
    summary: "Attach to an environment's tmux session, starting it if needed. It keeps running when you detach or lose the connection. Your own tmux configuration applies.",
    flags: [],
    environment: [DATA],
    example: "boxes connect xsh",
  ),
  Subcommand(
    name: "stop", operands: [EXISTING], trailing: false,
    summary: "End an environment's jobs and session and refuse new commands until boxes start. Keeps its files. Removes a container, with everything that runs in it and its files outside the workspace and home directory. In a native environment, commands run by exec without --detach are not ended.",
    flags: [],
    environment: [DATA],
    example: "boxes stop xsh",
  ),
  Subcommand(
    name: "start", operands: [EXISTING], trailing: false,
    summary: "Let a stopped environment run commands again. Restarts no job.",
    flags: [],
    environment: [DATA],
    example: "boxes start xsh",
  ),
  Subcommand(
    name: "rm", operands: [EXISTING], trailing: false,
    summary: "Remove an environment and its files. Refuses unless everything in it is committed and pushed, and if it has files that Git ignores, except those in an ignored directory. Refuses while a job or its session is running. In a native environment, commands run by exec without --detach are not noticed.",
    flags: [Flag(name: "--discard", value: "", required: false, help: "remove it even if that loses work, and end its jobs and session")],
    environment: [DATA],
    example: "boxes rm xsh",
  ),
  Subcommand(
    name: "fork", operands: [EXISTING], trailing: false,
    summary: "Copy an environment's workspace to new environments, all or none, and print their names. Secrets in it are copied too, and absolute paths in files and links still lead to the original. Refuses while a job or its session runs, or if a file changes during the copy.",
    flags: [
      Flag(name: "--name", value: "NEW_NAME", required: false, help: "make one copy with this name"),
      Flag(name: "--count", value: "N", required: false, help: "make N copies, named NAME-1, NAME-2 and so on, skipping names in use"),
      FULL_COPY,
    ],
    environment: [DATA],
    example: "boxes fork xsh --count 6",
  ),
  Subcommand(
    name: "snapshot save", operands: [EXISTING], trailing: false,
    summary: "Save a copy of an environment's files that stays when the environment is removed. Copies and refuses as fork does.",
    flags: [Flag(name: "--name", value: "SNAPSHOT", required: true, help: "the snapshot's name, which must be new"), FULL_COPY],
    environment: [DATA],
    example: "boxes snapshot save xsh --name before-rewrite",
  ),
  Subcommand(
    name: "snapshot ls", operands: [], trailing: false,
    summary: "List snapshots: name, source environment and time. Changes nothing.",
    flags: [Flag(name: "--json", value: "", required: false, help: "print one JSON object: {schema, snapshots: [{name, id, environment, isolation, template, created, operation}]}")],
    environment: [DATA],
    example: "boxes snapshot ls",
  ),
  Subcommand(
    name: "snapshot rm", operands: [Operand(name: "SNAPSHOT", help: "a snapshot that boxes snapshot ls lists")], trailing: false,
    summary: "Delete a snapshot, including work that exists nowhere else. Environments made from it are not affected.",
    flags: [],
    environment: [DATA],
    example: "boxes snapshot rm before-rewrite",
  ),
  Subcommand(
    name: "forward", operands: [EXISTING, Operand(name: "PORTS", help: "LOCAL_PORT:REMOTE_PORT")], trailing: false,
    summary: "Make a port of the machine that --host names reachable on this one, at 127.0.0.1 only, until interrupted. A native environment shares its host's ports. In a container, the server must listen on 0.0.0.0 rather than 127.0.0.1.",
    flags: [],
    environment: [],
    example: "boxes --host threadripper forward xsh 8080:3000",
  ),
  Subcommand(
    name: "providers", operands: [], trailing: false,
    summary: "Show who can lease machines to this one, and whether the budget allows any now. Asks no provider, and changes nothing.",
    flags: [JSON],
    environment: [],
    example: "boxes providers",
  ),
  Subcommand(
    name: "offers", operands: [], trailing: false,
    summary: "Show which machines would be tried for a wish, in what order, and why each other one is not. Changes nothing. A core is a physical one.",
    flags: [ARCH, CPUS, RAM, DISK, SPOT, ON_DEMAND, SHARED, PROVIDER, REGION, MACHINE, IPV4, TTL, MAX_COST, JSON],
    environment: [],
    example: "boxes offers --spot --arch amd64 --cpus 16-32 --ttl 4h --max-cost 5USD",
  ),
  Subcommand(
    name: "acquire", operands: [], trailing: false,
    summary: "Lease the best machine that is to be had, wait until it is in the tailnet, and print its name. Exits 75 if the budget has no room for it or no provider has one.",
    flags: [
      ARCH, CPUS, RAM, DISK, SPOT, ON_DEMAND, SHARED, PROVIDER, REGION, MACHINE, IPV4, TTL, MAX_COST,
      Flag(name: "--campaign", value: "NAME", required: true, help: "what it is for; boxes costs adds up what each campaign costs"),
      Flag(name: "--idle", value: "TIME", required: false, help: "end it once it has had no work for this long"),
      JSON,
    ],
    environment: [],
    example: "boxes acquire --spot --arch amd64 --cpus 16-32 --ttl 4h --max-cost 5USD --campaign manganese",
  ),
  Subcommand(
    name: "hosts", operands: [], trailing: false,
    summary: "List the leased machines, also those that are not ready yet or that end. Asks no provider, and changes nothing. boxes ls lists environments.",
    flags: [JSON],
    environment: [],
    example: "boxes hosts --json",
  ),
  Subcommand(
    name: "renew", operands: [LEASED], trailing: false,
    summary: "Give a leased machine more time, if the budget allows it. A machine from Google cannot get more. Repeat it after an interruption.",
    flags: [
      Flag(name: "--ttl", value: "TIME", required: true, help: "how long it is needed from now on, such as 4h, and at most 7d"),
      Flag(name: "--max-cost", value: "AMOUNT", required: false, help: "the most that all of it may cost since it was leased (default: what was said before)"),
    ],
    environment: [],
    example: "boxes renew w-7f3k2m --ttl 4h",
  ),
  Subcommand(
    name: "release", operands: [LEASED], trailing: false,
    summary: "End a leased machine, with everything on it, and wait until it is gone.",
    flags: [Flag(name: "--drain", value: "TIME", required: false, help: "give it no new work, and end it when it has none any more, but after this time at the latest")],
    environment: [],
    example: "boxes release w-7f3k2m",
  ),
  Subcommand(
    name: "gc", operands: [], trailing: false,
    summary: "Compare the leases with what the providers have, end what is over or belongs to nobody, and remove what is left of it. For cron: it can run at any time, also twice at once. Exits 1 if something has to be done again.",
    flags: [Flag(name: "--dry-run", value: "", required: false, help: "only print what it would do"), JSON],
    environment: [],
    example: "boxes gc --dry-run",
  ),
  Subcommand(
    name: "costs", operands: [], trailing: false,
    summary: "Show what a month costs so far, what it costs for an hour now, and what it will cost, for each machine and campaign, with the credit and how old each number is. Asks no provider, and changes nothing.",
    flags: [Flag(name: "--month", value: "MONTH", required: false, help: "such as 2026-12 (default: this one, in UTC)"), JSON],
    environment: [],
    example: "boxes costs",
  ),
  Subcommand(
    name: "credits record", operands: [], trailing: false,
    summary: "Write down credit that you have seen, for a provider that does not tell it. Where a provider tells it, only what it says counts on a free plan.",
    flags: [
      Flag(name: "--provider", value: "PROVIDER", required: true, help: "whose credit it is"),
      Flag(name: "--amount", value: "AMOUNT", required: true, help: "how much is left, such as 100USD"),
      Flag(name: "--expires", value: "DAY", required: true, help: "the day on which it expires, such as 2027-01-31"),
      Flag(name: "--who", value: "WHO", required: true, help: "who saw it"),
      Flag(name: "--source", value: "WHERE", required: true, help: "where it was seen"),
    ],
    environment: [],
    example: "boxes credits record --provider aws --amount 100USD --expires 2027-01-31 --who josh --source console",
  ),
  Subcommand(
    name: "credits", operands: [], trailing: false,
    summary: "Ask the providers how much credit is left and what plan the account has, and write it down for the budget. Where only a person can say it, show what was recorded by hand, by whom and when.",
    flags: [PROVIDER, JSON],
    environment: [],
    example: "boxes credits",
  ),
  Subcommand(
    name: "receipts ls", operands: [], trailing: false,
    summary: "Count the receipts of finished changes and jobs by state: pending, acknowledged by Stats, rejected by it, or expired unsent. Changes nothing. There are none unless the data directory has a stats.json.",
    flags: [Flag(name: "--json", value: "", required: false, help: "print one JSON object: {schema, configured, problem, receipts: [{state, answer, receipts}]}; answer says why, and problem what is wrong with stats.json; both can be empty")],
    environment: [DATA],
    example: "boxes receipts ls --json",
  ),
  Subcommand(
    name: "receipts send", operands: [], trailing: false,
    summary: "Write the receipts of jobs that have ended, and send all that are pending to Stats. Takes about 30 seconds at most. A job does this by itself when it ends, so this is for what was left. Exits 1 if some are left again, and 0 at once if another command is sending.",
    flags: [],
    environment: [DATA],
    example: "boxes receipts send",
  ),
  Subcommand(
    name: "doctor", operands: [], trailing: false,
    summary: "Check the local toolchain, and the connection to a host if one is chosen. Changes nothing; exits 1 when a check fails.",
    flags: [Flag(name: "--json", value: "", required: false, help: "print one JSON object: {schema, ok, checks: [{name, ok, detail, hint}]}")],
    environment: [],
    example: "boxes doctor --json",
  ),
]

## Who maintains boxes and where to report a problem.
export const FOOTER = """Maintained by Joshua Li: https://github.com/joshuarli/iac
Bugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.
Agents working for Joshua: record nonblocking problems and continue your task.
If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's
standing instructions. Release only when needed to deliver the verified fix.
Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md"""

pure padded(text: Str, width: Int) -> Str {
  var out = text
  while out.count_chars() < width { out += " " }
  out
}

pure flag_text(flag: Flag) -> Str {
  if flag.value == "" { flag.name } else { f"{flag.name} {flag.value}" }
}

pure command_lines(command: Subcommand) -> List[Str] {
  let flags = [if flag.required { flag_text(flag) } else { f"[{flag_text(flag)}]" } for flag in command.flags]
  let trailing = if command.trailing { ["-- COMMAND [ARG...]"] } else { [] }
  let usage = ([command.name] + [operand.name for operand in command.operands] + flags + trailing).join(" ")
  var lines = [f"  boxes {usage}", f"    {command.summary}"]
  for operand in command.operands { lines += ["      " + padded(operand.name, 20) + " " + operand.help] }
  for flag in command.flags { lines += ["      " + padded(flag_text(flag), 20) + " " + flag.help] }
  for item in command.environment { lines += ["      " + padded(item.name, 20) + " " + item.help] }
  lines + [f"      Example: {command.example}"]
}

## The complete help text.
export pure reference() -> Str {
  var lines = [
    "usage: boxes [--host HOST] [--operation ID] COMMAND [OPTIONS]",
    "",
    "Personal remote development environments.",
    "",
    "Options:",
    "  -h, --help     print this reference, or one command's help after its name",
    "  --version      print the version",
    "  --host HOST    use the environments on HOST, an ssh destination with boxes in ~/repos/iac",
    "                 (default: $BOXES_HOST, or this machine). Your ssh_config is not read.",
    "  --operation ID for a command that changes something: 16 hexadecimal digits that you choose. Repeating",
    "                 the same command with the same ID returns its first result instead of acting twice.",
    "  --client VERSION what --host sends: the command is refused unless this boxes has the same version",
    "",
    "Commands:",
  ]
  for command in COMMANDS { lines += command_lines(command) }
  lines += ["", "Exit status: 0 success, 1 failure, 2 usage error, 130 after Ctrl-C. exec returns the command's own status.",
    "75 means that this host's shared memory budget has no room for a container now, or that no machine can be leased now, and nothing was started.", "Ctrl-C undoes what new, fork and snapshot save were making. Repeat an interrupted rm, stop or snapshot rm to finish it.",
    "With --host, a command whose connection is lost is repeated safely, except exec, connect and jobs logs. Ctrl-C then ends only the waiting:",
    "the host may still finish. exec without a terminal goes on running there too. Status 255 can mean a lost connection,", "and 125 that the host has no boxes or another version.", "", FOOTER]
  lines.join("\n")
}

## Help for one declared command, or for every command in a group such as `jobs`.
export pure command_help(name: Str) -> Str {
  var lines = ["usage:"]
  for command in COMMANDS {
    if command.name == name or command.name.starts_with(f"{name} ") { lines += command_lines(command) }
  }
  lines += ["      " + padded("-h, --help", 20) + " print this help", "", "See 'boxes -h' for every command, and for --host and --operation, which go before the command."]
  lines.join("\n")
}

pure misuse(command: Subcommand, problem: Str) -> Request {
  Misuse(f"{command.name}: {problem}")
}

# Sort the words after a command name by its declaration, or say what is wrong with them.
pure sort_words(command: Subcommand, words: List[Str]) -> Result[Words, Str] {
  var operands: List[Str] = []
  var flags: Map[Str] = {}
  var ended = false
  var i = 0
  while i < words.len() {
    let word = words[i]
    i += 1
    if word == "--" and !ended {
      if command.trailing { break }
      ended = true
      continue
    }
    if ended or !word.starts_with("-") {
      if operands.len() == command.operands.len() { return Err(f"unexpected argument {word}") }
      operands += [word]
      continue
    }
    let name = word.split("=")[0]
    let declared = [flag for flag in command.flags if flag.name == name]
    if declared.is_empty() { return Err(f"unexpected argument {word}") }
    if name in flags { return Err(f"{name} is given twice") }
    if declared[0].value == "" {
      if name != word { return Err(f"{name} takes no value") }
      flags[name] = ""
    } else if name != word {
      flags[name] = word.byte_slice(name.byte_len() + 1)
    } else {
      if i == words.len() { return Err(f"{name} needs {declared[0].value}") }
      flags[name] = words[i]
      i += 1
    }
    if declared[0].value != "" and flags[name] == "" { return Err(f"{name} needs {declared[0].value}") }
  }
  if operands.len() < command.operands.len() { return Err(f"missing {command.operands[operands.len()].name}") }
  for flag in command.flags {
    if flag.required and flag.name not in flags { return Err(f"missing {flag_text(flag)}") }
  }
  let trailing = words[i..]
  if command.trailing and trailing.is_empty() { return Err("missing -- COMMAND") }
  Ok(Words(operands:, flags:, trailing:))
}

pure job_request(command: Subcommand, words: Words) -> Request {
  let name = words.operands[0]
  match words.operands[1].parse_int() {
    Ok(job) if job > 0 => match command.name {
      "jobs logs" => JobsLogs(LogsOptions(name:, job:, follow: "-f" in words.flags))
      "jobs wait" => JobsWait(JobOptions(name:, job:))
      "jobs kill" => JobsKill(JobOptions(name:, job:))
      else => misuse(command, "is declared but not implemented")
    }
    else => misuse(command, f"JOB must be a number, not {words.operands[1]}")
  }
}

pure new_request(command: Subcommand, words: Words) -> Request {
  let template = words.flags.get("--template") ?? ""
  let snapshot = words.flags.get("--snapshot") ?? ""
  let full_copy = "--full-copy" in words.flags
  if [value for value in [template, snapshot] if value != ""].len() != 1 { return misuse(command, "needs either --template TEMPLATE or --snapshot SNAPSHOT") }
  if full_copy and snapshot == "" { return misuse(command, "--full-copy needs --snapshot SNAPSHOT") }
  New(NewOptions(name: words.operands[0], template:, snapshot:, full_copy:))
}

pure fork_request(command: Subcommand, words: Words) -> Request {
  let new_name = words.flags.get("--name") ?? ""
  let counted = words.flags.get("--count") ?? ""
  if [value for value in [new_name, counted] if value != ""].len() != 1 { return misuse(command, "needs either --name NEW_NAME or --count N") }
  let full_copy = "--full-copy" in words.flags
  if counted == "" { return Fork(ForkOptions(name: words.operands[0], new_name:, count: 0, full_copy:)) }
  match counted.parse_int() {
    Ok(count) if count > 0 => Fork(ForkOptions(name: words.operands[0], new_name:, count:, full_copy:))
    else => misuse(command, f"--count must be a positive number, not {counted}")
  }
}

pure port(text: Str) -> Int? {
  match text.parse_int() {
    Ok(number) if number > 0 and number < 65536 => number
    else => null
  }
}

pure forward_request(command: Subcommand, words: Words) -> Request {
  let ports = [port(text) for text in words.operands[1].split(":")]
  if ports.len() == 2 {
    let local_port = ports[0]
    let remote_port = ports[1]
    if local_port != null and remote_port != null {
      return Forward(ForwardOptions(name: words.operands[0], local_port:, remote_port:))
    }
  }
  misuse(command, f"PORTS must be two port numbers such as 8080:3000, not {words.operands[1]}")
}

# A limit, or null when the flag is not given.
pure limit(words: Words, flag: Flag) -> Result[Int?, Str] {
  if flag.name not in words.flags { return Ok(null) }
  let given = words.flags[flag.name]
  match given.parse_int() {
    Ok(number) if number > 0 => Ok(number)
    else => Err(f"{flag.name} must be a positive number of {flag.value.lower()}, not {given}")
  }
}

pure exec_request(command: Subcommand, words: Words) -> Request {
  let seconds = match limit(words, TIMEOUT) {
    Ok(found) => found
    Err(problem) => { return misuse(command, problem) }
  }
  let bytes = match limit(words, MAX_OUTPUT) {
    Ok(found) => found
    Err(problem) => { return misuse(command, problem) }
  }
  let selected = ExecOptions(name: words.operands[0], argv: words.trailing, bounds: limits.Limits(seconds:, bytes:))
  if "--detach" not in words.flags { return Exec(selected) }
  if limits.any(selected.bounds) { return misuse(command, "--timeout and --max-output do not apply to --detach") }
  Detach(selected)
}

pure request(command: Subcommand, words: Words) -> Request {
  let json = "--json" in words.flags
  match command.name {
    "new" => new_request(command, words)
    "fork" => fork_request(command, words)
    "snapshot save" => SnapshotSave(SaveOptions(name: words.operands[0], snapshot: words.flags.get("--name") ?? "", full_copy: "--full-copy" in words.flags))
    "snapshot ls" => SnapshotList(json)
    "snapshot rm" => SnapshotRemove(words.operands[0])
    "ls" => List(json)
    "inspect" => Inspect(InspectOptions(name: words.operands[0], json:))
    "exec" => exec_request(command, words)
    "jobs ls" => JobsList(InspectOptions(name: words.operands[0], json:))
    "jobs logs" | "jobs wait" | "jobs kill" => job_request(command, words)
    "connect" => Connect(words.operands[0])
    "stop" => Stop(words.operands[0])
    "start" => Start(words.operands[0])
    "rm" => Remove(RemoveOptions(name: words.operands[0], discard: "--discard" in words.flags))
    "doctor" => Doctor(json)
    "forward" => forward_request(command, words)
    "receipts ls" => ReceiptsList(json)
    "receipts send" => ReceiptsSend
    "providers" | "offers" | "acquire" | "hosts" | "renew" | "release" | "gc" | "costs" | "credits record" | "credits" => Lease(LeaseOptions(command.name, words.operands, words.flags))
    else => misuse(command, "is declared but not implemented")
  }
}

## Interpret the arguments after the program name.
export pure parse_request(words: List[Str]) -> Request {
  if words.is_empty() or words in [["-h"], ["--help"]] { return Help }
  if words == ["--version"] { return Version }
  for command in COMMANDS {
    let spelled = command.name.split(" ")
    if words.len() < spelled.len() or words[..spelled.len()] != spelled { continue }
    let rest = words[spelled.len()..]
    for word in rest {
      if word == "--" { break }
      if word in ["-h", "--help"] { return CommandHelp(command.name) }
    }
    return match sort_words(command, rest) {
      Ok(sorted) => request(command, sorted)
      Err(problem) => misuse(command, problem)
    }
  }
  let group = [command.name for command in COMMANDS if command.name.starts_with(f"{words[0]} ")]
  if group.is_empty() { return Misuse(f"unknown command or option {words[0]}") }
  if words.len() > 1 and words[1] in ["-h", "--help"] { return CommandHelp(words[0]) }
  Misuse(f"{words[0]} must be one of: {group.join(", ")}")
}

## How a request reaches another machine.
export pure transport(request: Request) -> Transport {
  match request {
    Help | CommandHelp(_) | Version | Misuse(_) | Doctor(_) | Forward(_) => Stays
    Exec(_) | Connect(_) | JobsLogs(_) | Lease(_) => Attached
    List(_) | Inspect(_) | SnapshotList(_) | JobsList(_) | JobsWait(_) | JobsKill(_) | Start(_) | ReceiptsList(_) | ReceiptsSend => Repeatable
    New(_) | Fork(_) | SnapshotSave(_) | SnapshotRemove(_) | Remove(_) | Stop(_) | Detach(_) => Recorded
  }
}

pure only_explains(request: Request) -> Bool {
  match request {
    Help | CommandHelp(_) | Version | Misuse(_) => true
    else => false
  }
}

## Interpret a whole command line. `default_host` applies when it names none.
export pure parse_invocation(args: List[Str], default_host: Str) -> Invocation {
  var host = default_host
  var operation = ""
  var client = ""
  var i = 0
  var problem = ""
  while i < args.len() and problem == "" {
    let flag = args[i].split("=")[0]
    if flag not in GLOBAL { break }
    var value = ""
    if flag == args[i] {
      i += 1
      if i < args.len() { value = args[i] }
    } else {
      value = args[i].byte_slice(flag.byte_len() + 1)
    }
    i += 1
    if value == "" { problem = f"{flag} needs {GLOBAL[flag]}" }
    match flag {
      "--host" => { host = value }
      "--operation" => { operation = value }
      else => { client = value }
    }
  }
  let words = if i < args.len() { args[i..] } else { [] }
  var request = parse_request(words)
  if problem == "" and host.starts_with("-") { problem = "HOST must not start with a hyphen" }
  if problem == "" and operation != "" {
    if !regex.compile("^[0-9a-f]{16}$")?.matches(operation) {
      problem = "--operation needs 16 lowercase hexadecimal digits"
    } else if transport(request) != Recorded and !only_explains(request) {
      problem = "--operation applies only to a command that changes something"
    }
  }
  if problem == "" and request is Forward(_) and host == "" { problem = "forward needs --host HOST; on this machine, use the port directly" }
  if problem != "" { request = Misuse(problem) }
  Invocation(host:, operation:, client:, words:, request:)
}
