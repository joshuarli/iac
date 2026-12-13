##! The toolchain the gates need: the pinned XSH runtime and a jaq at or above its floor.

use check

## The oldest supported jaq, as version parts.
export const JAQ_MIN = [3, 0, 0]
## The jaq release the fleet pins.
export const JAQ_PIN = "3.2.0"

const VERSION = rx"^(\d+(?:\.\d+)*)"

## A toolchain requirement that is not met.
export error PrereqError = Failed(message: Str)

pure fail(message: Str) -> PrereqError {
  PrereqError.Failed(message:)
}

## Join version parts with dots.
export pure dotted(parts: List[Int]) -> Str {
  [f"{part}" for part in parts].join(".")
}

## Read the leading dotted number of a version text.
export pure parse_version(text: Str) -> Result[List[Int], PrereqError] {
  let found = VERSION.captures(text.trim())
  if found.len() == 0 {
    return Err(fail(f"cannot read a version from {check.quote(text)}"))
  }
  var parts: List[Int] = []
  for piece in found[found.len() - 1].split(".") {
    guard let number = piece.parse_int() else {
      return Err(fail(f"cannot read a version from {check.quote(text)}"))
    }
    parts = parts + [number]
  }
  Ok(parts)
}

## Whether a version meets a floor, treating missing parts as zero.
export pure at_least(have: List[Int], need: List[Int]) -> Bool {
  let width = if have.len() > need.len() { have.len() } else { need.len() }
  for index in range(width) {
    let left = if index < have.len() { have[index] } else { 0 }
    let right = if index < need.len() { need[index] } else { 0 }
    if left != right {
      return left > right
    }
  }
  true
}

## Fail unless the jaq version meets the floor.
export pure check_jaq(version: List[Int]) -> Result[Unit, PrereqError] {
  if !at_least(version, JAQ_MIN) {
    return Err(fail(f"jaq {dotted(version)} is not supported; jaq {dotted(JAQ_MIN)} or newer is required (pinned {JAQ_PIN})"))
  }
  Ok()
}

## Whether an executable resolves on PATH.
export proc on_path(name: Str) [process] -> Bool {
  match process.which(name) {
    Ok(_) => true
    Err(_) => false
  }
}

## The version text a jaq on PATH reports, without its name.
export proc jaq_version() [process, error] -> Result[Str, PrereqError] {
  if !on_path("jaq") {
    return Err(fail(f"jaq is not on PATH; jaq {dotted(JAQ_MIN)} or newer is required (pinned {JAQ_PIN})"))
  }
  let result = try run.capture --text jaq --version
  guard let seen = result else { |problem|
    return Err(fail(f"cannot run jaq --version: {problem.message}"))
  }
  if !seen.status.ok {
    let stderr = seen.stderr.trim()
    let stdout = seen.stdout.trim()
    let detail = if stderr != "" { stderr } else if stdout != "" { stdout } else { "jaq failed" }
    return Err(fail(f"cannot run jaq --version: {detail}"))
  }
  let text = seen.stdout.trim()
  if !text.starts_with("jaq ") {
    return Err(fail(f"cannot read a version from jaq output {check.quote(text)}"))
  }
  Ok(text.byte_slice(4, length: text.byte_len() - 4))
}

## The version line of the XSH runtime the checkout pins, as its --version prints it.
export proc runtime_version() [process, error] -> Result[Str, PrereqError] {
  let result = try run.capture --text sh bootstrap/pinned xsh --version
  guard let seen = result else { |problem|
    return Err(fail(f"cannot run xsh --version: {problem.message}"))
  }
  if !seen.status.ok {
    return Err(fail(f"cannot run xsh --version: {seen.stderr.trim()}"))
  }
  Ok(seen.stdout.trim())
}

## Check the jaq floor and return the line the gate prints: the XSH runtime and jaq versions.
export proc report() [process, error] -> Result[Str, PrereqError] {
  let runtime = runtime_version()?
  let installed = jaq_version()?
  check_jaq(parse_version(installed)?)?
  Ok(f"check-prereqs: {runtime}, jaq {installed}")
}
