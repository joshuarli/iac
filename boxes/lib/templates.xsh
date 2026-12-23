##! Templates: files that declare how to make an environment.

## A template that is missing or malformed.
export error TemplateError = Missing | Invalid

## How strongly an environment is separated from its host, weakest first.
export enum Isolation: Str { Native = "native", Container = "container", Vm = "vm" }

## A template and the exact text it was read from. Only containers have an image.
export type Template = {name: Str, isolation: Isolation, image: Str?, body: Str}

const DIGEST = "@sha256:[0-9a-f]{64}$"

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
  parse(name, source.read_text()?)
}

## Read a template from its text, such as the copy that an environment keeps.
export pure parse(name: Str, body: Str) -> Result[Template, Error] {
  let settings = toml.decode(body)?.require(Map[Any])?
  for key in settings.keys() {
    if key not in ["isolation", "image"] { return Err(TemplateError.Invalid(f"template {name}: unknown setting {key}")) }
  }
  let isolation = match (settings.get("isolation") ?? null).require(Isolation) {
    Ok(class) => class
    Err(failure) => { return Err(TemplateError.Invalid(f"template {name}: isolation: {failure.message}")) }
  }
  match settings.get("image") ?? null {
    image is Str if isolation == Container and regex.compile(DIGEST)?.matches(image) => Ok(Template(name:, isolation:, image:, body:))
    null if isolation != Container => Ok(Template(name:, isolation:, image: null, body:))
    else => Err(TemplateError.Invalid(f"template {name}: a container needs an image that ends with its digest, as in alpine@sha256:..., and nothing else can have one"))
  }
}
