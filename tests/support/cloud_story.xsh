##! A fixed series of free changes. `tools/cloud_record.xsh` carries it out at Google and records every request and answer; the
##! tests carry it out against that recording, and against the pretended Google.

use cloud

## A request, and what Google answered.
export type Exchange = {method: Str, url: Str, body: Map[Any]?, status: Int, answer: Map[Any], at: Int}

# A value that differs each time or that is nobody's business, and what takes its place in a recording.
type Private = {pattern: Regex, stand_in: Str}

const REQUEST = rx"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|request-[0-9]+"
const PROJECT = "trial-project"

pure private() -> List[Private] {
  [
    Private(pattern: rx"operation-[0-9]{6,}-[0-9a-z-]+", stand_in: "operation-"),
    Private(pattern: rx"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", stand_in: "request-"),
    Private(pattern: rx"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+(Z|[-+][0-9]{2}:[0-9]{2})", stand_in: "time-"),
    Private(pattern: rx"[A-Za-z0-9._+-]+@[A-Za-z0-9-]+[.][A-Za-z0-9.-]+", stand_in: "person-"),
    Private(pattern: rx"[A-Za-z0-9+/_-]{11}=", stand_in: "fingerprint-"),
    Private(pattern: rx"[0-9]{10,}", stand_in: "900"),
    Private(pattern: rx"ya29[A-Za-z0-9._-]+", stand_in: "token-"),
  ]
}

## A recording without anything that tells whose it is. The same value gets the same stand-in everywhere.
export pure anonymous(text: Str, project: Str) -> Str {
  var out = text.replace(project, with: PROJECT)
  for part in private() {
    var known: List[Str] = []
    for found in part.pattern.find(out) {
      if found.text in known { continue }
      known += [found.text]
      out = out.replace(found.text, with: f"{part.stand_in}{known.len()}")
    }
  }
  out
}

## What a recording still tells.
export pure leaks(text: Str) -> List[Str] {
  let values = [found.text for part in private() for found in part.pattern.find(text)]
  let projects = [piece.split("/")[0] for piece in text.split("projects/")[1..] if piece.split("/")[0] != PROJECT]
  values + projects
}

## The story's declarations: something made, changed and deleted again.
export pure chapters(made: Str) -> List[Str] {
  [made, made.replace("REGIONAL", with: "GLOBAL").replace("\"22\"", with: "\"22\", \"2222\""), made.split("[[resources]]")[0] + "resources = []\n"]
}

## A declaration for a machine. `keeps` says that the machine must still be the one of the declaration before, and run.
export type Chapter = {body: Str, keeps: Bool}

## The declarations for a machine: it is made, held fast and let go, gets another boot disk, Secure Boot and a data disk and goes back, is replaced, and
## is deleted.
export pure machine_chapters(made: Str) -> List[Chapter] {
  let disk = [part for part in made.split("[[resources]]") if "kind = \"disk\"" in part][0]
  let more = [f"[[resources]]\n{disk.replace("iac-trial-disk", with: name).trim()}\n" for name in ["iac-trial-next", "iac-trial-data"]].join("\n")
  let both = f"{made.trim()}\n\n{more}"
  let held = made.replace("autoDelete = false", with: "autoDelete = true").replace("deletionProtection = false", with: "deletionProtection = true")
  let swapped = both.replace("@disk/iac-trial-disk", with: "@disk/iac-trial-next").replace("autoDelete = false}]", with: "autoDelete = false}, {source = \"@disk/iac-trial-data\"}]").replace("enableSecureBoot = false", with: "enableSecureBoot = true")
  let replaced = both.replace("e2-micro", with: "e2-small").replace("purpose = \"drill\"", with: "purpose = \"drilled\"")
  let nothing = made.split("[[resources]]")[0] + "resources = []\n"
  [
    Chapter(body: made, keeps: false), Chapter(body: held, keeps: true), Chapter(body: made, keeps: true), Chapter(body: both, keeps: true),
    Chapter(body: swapped, keeps: true), Chapter(body: both, keeps: true), Chapter(body: replaced, keeps: false), Chapter(body: nothing, keeps: false),
  ]
}

## Carry out the story. `cut` is the world in which every change is interrupted after it was sent. `refused` is a new request ID,
## for a change that Google accepts and then fails.
export proc tell(world: cloud.World, cut: cloud.World, schema: Map[Any], made: Str, directory: Path, refused: Str) -> Result[Unit, Error] {
  for index, body in chapters(made) {
    let wanted = cloud.declared(schema, body)?
    while true {
      let state = cloud.load(directory, wanted.project)?
      let plan = cloud.plan(schema, wanted, state, cloud.observe(world, wanted, state)?)?
      if plan.steps.is_empty() { break }
      if index == 1 { cloud.apply(world, schema, wanted, directory, plan)? } else {
        if cloud.apply(cut, schema, wanted, directory, plan) is Ok(_) { fail "nothing was interrupted" }
        if cloud.settle(world, schema, directory, wanted.project)? == null { fail "nothing was left to settle" }
      }
    }
    # Something that Google refuses: the firewall rule still uses the network.
    if index == 1 {
      let place = f"https://compute.googleapis.com/compute/v1/projects/{wanted.project}/global"
      var reply = world.call("DELETE", f"{place}/networks/iac-trial-net?requestId={refused}", null)?
      let name = reply.body.get("name")?.require(Str)?
      while reply.body.get("status") != Ok("DONE") {
        world.pause(1000)?
        reply = world.call("GET", f"{place}/operations/{name}", null)?
      }
      if "error" not in reply.body { fail "Google deleted a network that is in use" }
    }
  }
  Ok()
}

## A request as it is the same each time.
export pure steady(text: Str) -> Str {
  REQUEST.replace(text, with: "request")
}
