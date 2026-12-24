##! Templates: files that declare how to make an environment.

## A template that is missing or malformed.
export error TemplateError = Missing | Invalid

## How strongly an environment is separated from its host, weakest first.
export enum Isolation: Str { Native = "native", Container = "container", Vm = "vm" }

## The most memory, as in `4g`, and processors that everything in an environment may use together.
export type Budget = {memory: Str, cpus: Int}

## What a container is made from.
export type ContainerSource = {image: Str, budget: Budget}

## A template and the exact text it was read from. Only containers have a `container`.
export type Template = {name: Str, isolation: Isolation, container: ContainerSource?, body: Str}

const DIGEST = "@sha256:[0-9a-f]{64}$"
const MEMORY = "^[1-9][0-9]{0,6}[mg]$"
# Environments made before templates had a budget keep a copy without one.
const UNSTATED = Budget(memory: "4g", cpus: 4)

## Whether a name is safe as a directory entry and easy to type.
export pure valid_name(name: Str) -> Bool {
  regex.compile("^[a-z0-9][a-z0-9-]{0,39}$")?.matches(name)
}

## Read one template from a directory of them.
export proc load(directory: Path, name: Str) [fs, error] -> Result[Template, Error] {
  let source = directory / f"{name}.toml"
  if !valid_name(name) or !source.exists()? {
    return Err(TemplateError.Missing(f"there is no template {name} in {directory}"))
  }
  parse(name, source.read_text()?, null)
}

## Read a template from the copy that an environment keeps.
export pure parse_kept(name: Str, body: Str) -> Result[Template, Error] {
  parse(name, body, UNSTATED)
}

# `unstated` is the budget of a container whose template states neither memory nor cpus, or null to refuse it.
pure parse(name: Str, body: Str, unstated: Budget?) -> Result[Template, Error] {
  let settings = toml.decode(body)?.require(Map[Any])?
  for key in settings.keys() {
    if key not in ["isolation", "image", "memory", "cpus"] { return Err(TemplateError.Invalid(f"template {name}: unknown setting {key}")) }
  }
  let isolation = match (settings.get("isolation") ?? null).require(Isolation) {
    Ok(class) => class
    Err(failure) => { return Err(TemplateError.Invalid(f"template {name}: isolation: {failure.message}")) }
  }
  if isolation != Container {
    for key in ["image", "memory", "cpus"] {
      if key in settings.keys() { return Err(TemplateError.Invalid(f"template {name}: only a container can have {key}")) }
    }
    return Ok(Template(name:, isolation:, container: null, body:))
  }
  let image = match settings.get("image") ?? null {
    found is Str if regex.compile(DIGEST)?.matches(found) => found
    else => { return Err(TemplateError.Invalid(f"template {name}: a container needs an image that ends with its digest, as in alpine@sha256:...")) }
  }
  if unstated != null and "memory" not in settings.keys() and "cpus" not in settings.keys() {
    return Ok(Template(name:, isolation:, container: ContainerSource(image:, budget: unstated), body:))
  }
  let memory = match settings.get("memory") ?? null {
    found is Str if regex.compile(MEMORY)?.matches(found) => found
    else => { return Err(TemplateError.Invalid(f"template {name}: a container needs memory in megabytes or gigabytes, as in \"4g\"")) }
  }
  let cpus = match settings.get("cpus") ?? null {
    found is Int if found > 0 => found
    else => { return Err(TemplateError.Invalid(f"template {name}: a container needs a whole number of cpus, as in 4")) }
  }
  Ok(Template(name:, isolation:, container: ContainerSource(image:, budget: Budget(memory:, cpus:)), body:))
}
