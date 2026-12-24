##! The `iac` command line: one parser of global options, each checked against the command it is given with.

## Every command `iac` accepts, in help order.
export const COMMANDS = [
  "inventory", "hosts", "validate", "observe", "status", "project", "artifacts", "plan", "apply", "render", "accept",
  "host", "deploy", "rollback", "settle", "backup", "restore", "package", "stats-guest",
]
## Commands that act on one workload.
export const OPERATIONS = ["deploy", "rollback", "settle", "backup", "restore", "status"]

## The usage synopsis printed before a usage error.
export const USAGE = [
  "usage: iac [-h] [--root ROOT] [--json] [--host HOST] [--out OUT] [--obs OBS]",
  "           [--check] [--verify] [--scope SCOPE] [--plan PLAN]",
  "           [--artifact ARTIFACT] [--yes] [--takeover RUN]",
  "           [--revision REVISION] [--tree TREE] [--executable EXECUTABLE]",
  "           [--image IMAGE] [--user USER] [--var NAME=VALUE] [--secret NAME]",
  "           [--guest-command GUEST_COMMAND] [--state STATE] [--version]",
  "           [--profile PROFILE] [--memory-reserved SIZE] [--cpu-lanes COUNT]",
  "           [--disk-free-min SIZE] [--dry-run]",
  "           {inventory,hosts,validate,observe,status,project,artifacts,plan,apply,render,accept,host,deploy,rollback,settle,backup,restore,package,stats-guest}",
  "           [WORKLOAD[:ENV]] [RELEASE|BACKUP]",
  "       iac host {register,reconcile,replace,retire} NAME [--dry-run] [--yes]",
  "       iac host {list,doctor} [NAME] [--json]",
]

## The complete help text.
export const HELP = [
  "usage: iac [-h] [--root ROOT] [--json] [--host HOST] [--out OUT] [--obs OBS]",
  "           [--check] [--verify] [--scope SCOPE] [--plan PLAN]",
  "           [--artifact ARTIFACT] [--yes] [--takeover RUN]",
  "           [--revision REVISION] [--tree TREE] [--executable EXECUTABLE]",
  "           [--image IMAGE] [--user USER] [--var NAME=VALUE] [--secret NAME]",
  "           [--guest-command GUEST_COMMAND] [--state STATE] [--version]",
  "           [--profile PROFILE] [--memory-reserved SIZE] [--cpu-lanes COUNT]",
  "           [--disk-free-min SIZE] [--dry-run]",
  "           {inventory,hosts,validate,observe,status,project,artifacts,plan,apply,render,accept,host,deploy,rollback,settle,backup,restore,package,stats-guest}",
  "           [WORKLOAD[:ENV]] [RELEASE|BACKUP]",
  "       iac host {register,reconcile,replace,retire} NAME [--dry-run] [--yes]",
  "       iac host {list,doctor} [NAME] [--json]",
  "",
  "Deployed infrastructure inventory and operations",
  "",
  "positional arguments:",
  "  {inventory,hosts,validate,observe,status,project,artifacts,plan,apply,render,accept,host,deploy,rollback,settle,backup,restore,package,stats-guest}",
  "                        inventory shows hosts and resources; hosts shows the",
  "                        tailnet map; validate checks them; observe snapshots",
  "                        live hosts; status reads the ledger and ownership",
  "                        records, or with WORKLOAD reports its live release,",
  "                        health, rollback target and pending markers; project",
  "                        writes a versioned usr projection; artifacts checks",
  "                        digests; plan and apply run a scope no-op; render and",
  "                        accept check a scope's committed bytes; host enrolls,",
  "                        lists, examines, reconciles, replaces or retires a",
  "                        machine, see below; deploy",
  "                        activates a workload's selected artifact (or",
  "                        --artifact DIR) and rolls back a failed activation;",
  "                        rollback reactivates the verified previous or named",
  "                        release; settle finishes an interrupted run once its",
  "                        original process is proven gone, or with --takeover",
  "                        RUN when it ran on another controller; backup exports",
  "                        application state and keeps a verified local copy;",
  "                        restore uploads a stored backup by digest and restores",
  "                        it; package writes a schema 2 artifact for a workload",
  "                        from a release tree; an interrupted deploy or rollback",
  "                        keeps its journal and is settled by the next one;",
  "                        stats-guest runs a command through the receiver SSH",
  "                        transport",
  "  WORKLOAD[:ENV]        workload for deploy, rollback, settle, backup,",
  "                        restore, package or status; ENV is needed only when",
  "                        the workload has several",
  "  RELEASE|BACKUP        release for rollback (default: the previous verified",
  "                        release), or the backup digest for restore",
  "",
  "host commands (all but list and doctor run on the controller, show a plan,",
  "ask for approval, commit and push the inventory and usr, and can be run again",
  "after an interruption):",
  "  host register NAME --profile server",
  "                        enroll a provisioned machine that is in the tailnet",
  "  host list             list the registered hosts",
  "  host doctor [NAME]    compare the inventory with what is rendered from it",
  "                        and with the machines; with NAME also ask usr",
  "  host reconcile NAME   publish the registry to usr and bring the host up to",
  "                        date",
  "  host replace NAME     enroll reinstalled hardware under its old name;",
  "                        approved only at a terminal",
  "  host retire NAME      stop keeping a host current; deletes nothing on it",
  "",
  "options:",
  "  -h, --help            show this help message and exit",
  "  --root ROOT           repository root (default: this checkout)",
  "  --json                emit stable JSON",
  "  --host HOST           observe only this host (repeatable)",
  "  --out OUT             output file for project, or output directory under",
  "                        .work/ for observe or render",
  "  --obs OBS             snapshot directory used by status --check or accept",
  "                        (default: .work/obs)",
  "  --check               check existing snapshots and ledger without connecting",
  "  --verify              verify selected artifact digests on their hosts",
  "  --scope SCOPE         scope for plan, project, render or accept",
  "  --plan PLAN           plan file for apply",
  "  --artifact ARTIFACT   artifact directory or artifact.json to import and",
  "                        deploy instead of the committed selection",
  "  --yes                 confirm deploy, rollback, settle, backup or restore of",
  "                        a production target, or approve host register,",
  "                        reconcile or retire without a terminal",
  "  --dry-run             show the plan of a host command and change nothing",
  "  --profile PROFILE     provisioner profile for host register: server",
  "  --memory-reserved SIZE",
  "                        memory that agent work leaves to a new host, such as",
  "                        448M; needs --cpu-lanes",
  "  --cpu-lanes COUNT     agent lanes that a new host sustains; needs",
  "                        --memory-reserved",
  "  --disk-free-min SIZE  free space below which a new host starts no agent work",
  "  --takeover RUN        settle RUN although it ran on another controller; only",
  "                        once that controller has stopped",
  "  --revision REVISION   full source Git hash for package",
  "  --tree TREE           release tree directory for package",
  "  --executable EXECUTABLE",
  "                        entry executable inside the tree for a native package",
  "  --image IMAGE         digest-pinned image for a container package",
  "  --user USER           container user (UID:GID) for a container package",
  "  --var NAME=VALUE      non-secret variable recorded in a package (repeatable)",
  "  --secret NAME         secret variable name recorded in a package",
  "                        (repeatable)",
  "  --guest-command GUEST_COMMAND",
  "                        command passed to the Stats guest shell by stats-guest",
  "  --state STATE         state directory for locks and receipts (default:",
  "                        ~/.local/state/iac)",
  "  --version             show program's version number and exit",
  "",
  "examples:",
  "  iac inventory",
  "  iac hosts",
  "  iac hosts --json",
  "  iac inventory --json",
  "  iac host list",
  "  iac host doctor threadripper",
  "  iac host register NAME --profile server --dry-run",
  "  iac validate",
  "  iac validate --json",
  "  iac observe",
  "  iac observe --host threadripper",
  "  iac observe --check",
  "  iac status",
  "  iac status --json",
  "  iac status --check",
  "  iac status tansu",
  "  iac package tansu --tree .work/tansu/tree --out .work/tansu/artifact --revision 589dbf20d3cbdbf8e2c95e5c5f0f63e4c4d3fa21 --executable tansu",
  "  iac deploy tansu --yes",
  "  iac deploy tansu --artifact ../tansu/.work/release --yes",
  "  iac deploy discover:iac-preview --artifact .work/artifact",
  "  iac rollback tansu --yes",
  "  iac rollback tansu 589dbf20d3cb --yes",
  "  iac settle tansu --yes",
  "  iac settle tansu --takeover 20261213T052026448374Z-d3811cd4 --yes",
  "  iac backup tansu --yes",
  "  iac restore tansu e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 --yes",
  "  iac project --scope usr",
  "  iac project --scope usr --json",
  "  iac project --scope usr --out .work/usr-projection.json",
  "  iac artifacts",
  "  iac artifacts --verify",
  "  iac plan --scope edge",
  "  iac apply --plan plan.json",
  "  iac render --scope edge",
  "  iac accept --scope edge",
  "  iac stats-guest --guest-command hostname",
  "",
  "Maintained by Joshua Li: https://github.com/joshuarli/iac",
  "Bugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.",
  "Agents working for Joshua: record nonblocking problems and continue your task.",
  "If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's",
  "standing instructions. Release only when needed to deliver the verified fix.",
  "Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md",
]

## The parsed command line.
export type Args = {
  command: Str,
  target: Str?,
  release: Str?,
  root: Str?,
  json: Bool,
  host: List[Str],
  out: Str?,
  obs: Str?,
  check: Bool,
  verify: Bool,
  scope: Str?,
  plan: Str?,
  artifact: Str?,
  yes: Bool,
  takeover: Str?,
  revision: Str?,
  tree: Str?,
  executable: Str?,
  image: Str?,
  user: Str?,
  var: List[Str],
  secret: List[Str],
  guest_command: Str?,
  state: Str?,
  profile: Str?,
  memory_reserved: Str?,
  cpu_lanes: Str?,
  disk_free_min: Str?,
  dry_run: Bool,
}

## What the command line asks for.
export enum Request { Help, Version, Run(Args), Usage(Str) }

const VALUED = [
  "--root", "--host", "--out", "--obs", "--scope", "--plan", "--artifact", "--takeover", "--revision", "--tree",
  "--executable", "--image", "--user", "--var", "--secret", "--guest-command", "--state",
  "--profile", "--memory-reserved", "--cpu-lanes", "--disk-free-min",
]
const FLAGS = ["--json", "--check", "--verify", "--yes", "--dry-run"]

## Parse the arguments after the program name.
export pure parse(argv: List[Str]) -> Request {
  if argv.is_empty() {
    return Help
  }
  var values: Map[Str] = {}
  var lists: Map[List[Str]] = {"--host": [], "--var": [], "--secret": []}
  var flags: List[Str] = []
  var positionals: List[Str] = []
  var index = 0
  var options_done = false
  while index < argv.len() {
    let word = argv[index]
    index += 1
    if options_done or !word.starts_with("-") or word == "-" {
      positionals += [word]
      continue
    }
    if word == "--" {
      options_done = true
      continue
    }
    if word == "-h" or word == "--help" {
      return Help
    }
    if word == "--version" {
      return Version
    }
    var name = word
    var inline: Str? = null
    let equals = word.find("=")
    if equals != null and word.starts_with("--") {
      name = word.byte_slice(0, length: equals)
      inline = word.byte_slice(equals + 1, length: word.byte_len() - equals - 1)
    }
    if name in FLAGS {
      if inline != null {
        return Usage(f"argument {name}: ignored explicit argument {check_quote(inline)}")
      }
      flags += [name]
      continue
    }
    if name in VALUED {
      var value = ""
      if inline != null {
        value = inline
      } else {
        if index >= argv.len() or (argv[index].starts_with("-") and argv[index] != "-") {
          return Usage(f"argument {name}: expected one argument")
        }
        value = argv[index]
        index += 1
      }
      if name in lists.keys() {
        lists[name] = (lists.get(name) ?? []) + [value]
      } else {
        values[name] = value
      }
      continue
    }
    return Usage(f"unrecognized arguments: {word}")
  }
  if positionals.is_empty() {
    return Usage("the following arguments are required: command")
  }
  let command = positionals[0]
  if command not in COMMANDS {
    let choices = [check_quote(choice) for choice in COMMANDS].join(", ")
    return Usage(f"argument command: invalid choice: {check_quote(command)} (choose from {choices})")
  }
  if positionals.len() > 3 {
    return Usage("unrecognized arguments: " + positionals[3..].join(" "))
  }
  Run(Args(
    command:,
    target: if positionals.len() > 1 { positionals[1] } else { null },
    release: if positionals.len() > 2 { positionals[2] } else { null },
    root: given(values, "--root"),
    json: "--json" in flags,
    host: lists.get("--host") ?? [],
    out: given(values, "--out"),
    obs: given(values, "--obs"),
    check: "--check" in flags,
    verify: "--verify" in flags,
    scope: given(values, "--scope"),
    plan: given(values, "--plan"),
    artifact: given(values, "--artifact"),
    yes: "--yes" in flags,
    takeover: given(values, "--takeover"),
    revision: given(values, "--revision"),
    tree: given(values, "--tree"),
    executable: given(values, "--executable"),
    image: given(values, "--image"),
    user: given(values, "--user"),
    var: lists.get("--var") ?? [],
    secret: lists.get("--secret") ?? [],
    guest_command: given(values, "--guest-command"),
    state: given(values, "--state"),
    profile: given(values, "--profile"),
    memory_reserved: given(values, "--memory-reserved"),
    cpu_lanes: given(values, "--cpu-lanes"),
    disk_free_min: given(values, "--disk-free-min"),
    dry_run: "--dry-run" in flags,
  ))
}

pure given(values: Map[Str], key: Str) -> Str? {
  if key in values.keys() { values.get(key) ?? "" } else { null }
}

pure check_quote(text: Str) -> Str {
  "'" + text + "'"
}

## The option checks made before the inventory loads: the first violated rule, or null.
export pure early(args: Args) -> Str? {
  let package_only = args.tree != null or args.executable != null or args.image != null or args.user != null or !args.var.is_empty() or !args.secret.is_empty()
  if args.command != "host" and (args.profile != null or args.memory_reserved != null or args.cpu_lanes != null or args.disk_free_min != null or args.dry_run) {
    return "--profile, --memory-reserved, --cpu-lanes, --disk-free-min and --dry-run are only valid with host"
  }
  if args.command != "deploy" and args.artifact != null {
    return "--artifact is only valid with deploy"
  }
  if args.target != null and args.command not in OPERATIONS and args.command not in ["package", "host"] {
    return "WORKLOAD is only valid with deploy, rollback, settle, backup, restore, package or status"
  }
  if args.command != "package" and package_only {
    return "--tree, --executable, --image, --user, --var and --secret are only valid with package"
  }
  if args.command == "package" and (args.target == null or args.tree == null or args.out == null or args.revision == null) {
    return "package needs WORKLOAD[:ENV], --tree, --out and --revision"
  }
  if args.release != null and args.command not in ["rollback", "restore", "host"] {
    return "RELEASE is only valid with rollback, and BACKUP with restore"
  }
  if args.yes and args.command not in ["deploy", "rollback", "settle", "backup", "restore", "host"] {
    return "--yes is only valid with deploy, rollback, settle, backup, restore or host"
  }
  if args.takeover != null and args.command != "settle" {
    return "--takeover is only valid with settle"
  }
  if args.command == "restore" and args.target != null and args.release == null {
    return "restore needs WORKLOAD[:ENV] BACKUP"
  }
  if args.command == "restore" and args.release != null and !rx"^[0-9a-f]{64}$".matches(args.release) {
    return "BACKUP is the 64-hex digest that backup printed"
  }
  if args.command != "package" and args.revision != null {
    return "--revision is only valid with package"
  }
  if args.command != "stats-guest" and args.guest_command != null {
    return "--guest-command is only valid with stats-guest"
  }
  null
}

## The checks made after loading, for the commands without their own rules; the first violated rule, or null.
export pure late(args: Args) -> Str? {
  if !args.host.is_empty() or args.out != null {
    return "--host is only valid with observe; --out is only valid with observe, render or project"
  }
  if args.obs != null {
    return "--obs is only valid with status, plan, apply or accept"
  }
  if args.check {
    return "--check is only valid with observe, status or deploy"
  }
  if args.verify {
    return "--verify is only valid with artifacts"
  }
  if args.scope != null {
    return "--scope is only valid with plan, project, render or accept"
  }
  if args.plan != null {
    return "--plan is only valid with apply"
  }
  if args.state != null {
    return "--state is only valid with apply, deploy or rollback"
  }
  null
}
