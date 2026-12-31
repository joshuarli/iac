##! The commands of boxes that lease machines, with the real providers. Usage: boxes offers|acquire|hosts|..., as boxes -h shows.
##!
##! The libraries that it needs are not part of boxes, which can also be on a host without this repository.

use boxes.lib.options
use lib.aws
use lib.azure
use lib.cloud_backup
use lib.cloud_budget
use lib.compute
use lib.compute_command
use lib.compute_hosts
use lib.compute_life
use lib.google
use lib.tailnet_key

type Images = {images: Map[Str]}
type Configured = {providers: Map[Images]}

const LIMIT = 30s

proc now() [env, fs, time, error] -> Result[Int, Error] {
  Ok(time.now() / 1000)
}

proc pause(seconds: Int) [env, fs, time, error] {
  time.sleep(time.seconds(seconds))
}

proc nothing(step: Str) [env, fs, io, process, error] {
  let _ = step
}

proc ready() [env, fs, net, process, time, error] {
  let _ = tailnet_key.access()?
}

# Files that follow from the ledger, for usr and for ssh.
proc hosts() -> Result[Path, Error] {
  Ok(cloud_budget.place()?.parent().parent() / "compute")
}

proc identity() -> Result[Path, Error] {
  Ok(fp"{e"HOME"?}" / ".ssh/boxes")
}

proc greet(name: Str, address: Str) [env, fs, process, time, error] -> Result[Str, Error] {
  tailnet_key.host_key(name, address, compute_hosts.USER, identity()?)
}

# What a machine's own program answers; see boxes/image/worker.
proc told(name: Str, words: List[Str]) -> Result[Str, Error] {
  let settings = hosts()? / "ssh_config"
  let out = run.capture --text --timeout=LIMIT ssh -F $settings -o BatchMode=yes -o ConnectTimeout=10 $name @words
  if !out.status.ok { fail f"{name}: {out.stderr.trim()}" }
  Ok(out.stdout.trim())
}

proc idle(name: Str) [env, fs, process, time, error] -> Result[Int, Error] {
  told(name, ["worker", "idle"])?.parse_int()
}

proc extend(name: Str, ends: Int) [env, fs, process, time, error] {
  let _ = told(name, ["worker", "renew", f"{ends}"])?
}

pure providers() -> List[compute.Provider] {
  [aws.provider(), azure.provider(), google.provider()]
}

proc setup() -> Result[compute_command.Setup, Error] {
  let root = process.script_path()?.resolve()?.parent().parent()
  let schema = json.decode((root / "lib/cloud_compute.json").read_text()?)?.require(Map[Any])?
  let configured = toml.decode((root / "inventory/cloud/compute.toml").read_text()?)?.require(Configured)?
  var images = {
    [f"{provider} {arch}"]: image
    for {key: provider, value: own} in configured.providers
    for {key: arch, value: image} in own.images
  }
  let at = compute_life.Place(ledger: cloud_budget.place()?, hosts: hosts()?, rules: cloud_budget.rules_of(root, schema)?, identity: identity()?)
  let world = compute_life.World(now:, pause:, after: nothing, ready:, key: tailnet_key.key, nodes: tailnet_key.nodes, greet:, idle:, extend:)
  Ok(compute_command.Setup(at:, world:, providers: providers(), images:, ssh_keys: [(root / "boxes/image/boxes.pub").read_text()?.trim()]))
}

match options.parse_request(args) {
  options.Lease(called) => {
    match setup() {
      Ok(found) => {
        let request = compute_command.Called(called.name, called.operands, called.flags)
        if called.name not in ["acquire", "renew", "release", "gc", "credits record"] {
          exit compute_command.run_command(found, request)?
        }
        let before = cloud_backup.digest(found.at.ledger, ledger: true)?
        let result = compute_command.run_command(found, request)
        if let Err(failure) = result { eprint f"boxes: {failure.message}" }
        let lock = process.script_path()?.resolve()?.parent().parent() / "bootstrap/rage.lock"
        exit cloud_backup.finish_ledger(lock, found.at.ledger, before, result ?? 1)?
      }
      Err(failure) => {
        eprint f"boxes: {failure.message}"
        exit 1
      }
    }
  }
  options.CommandHelp(name) => print (options.command_help(name))
  options.Misuse(message) => {
    eprint f"boxes: {message}"
    exit 2
  }
  else => {
    eprint "boxes: this is not a command that leases machines; run boxes"
    exit 2
  }
}
