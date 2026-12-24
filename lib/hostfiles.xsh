##! Edits of inventory/hosts.toml and the tailnet policy as text, so that every byte outside the edited values stays as it was.

use check
use inventory
use pyjson
use tables

const STRING = "\\x22[^\\x22\\n]*\\x22"
const NEXT_TABLE = rx"(?m)^[ \t]*\[[^\[\]\x22=,\n]+\][ \t]*(#[^\n]*)?$"
const POLICY_HOSTS = rx"\x22hosts\x22\s*:\s*\{[^{}]*\}"
const POLICY_ENTRY = rx"(\x22[^\x22\n]*\x22[ \t]*:[ \t]*)(\x22[^\x22\n]*\x22)"

## What register writes for a new host. A null limit is left out of the record.
export type Entry = {
  name: Str, lifecycle: Str, reconcile: List[Str], user: Str, tailnet: Str, memory_reserved: Str?, cpu_lanes: Str?, disk_free_min: Str?,
  profile: Str, revision: Str,
}

type Span = {start: Int, end: Int}

pure cut(text: Str, start: Int, end: Int) -> Str {
  text.byte_slice(start, length: end - start)
}

pure splice(text: Str, start: Int, end: Int, with_text: Str) -> Str {
  cut(text, 0, start) + with_text + cut(text, end, text.byte_len())
}

# JSON strings of ASCII text are TOML basic strings too.
pure quoted(text: Str) -> Result[Str, Error] {
  pyjson.compact(text)
}

## The table of a new persistent host.
export pure block(entry: Entry) -> Result[Str, Error] {
  let duties = [quoted(item)? for item in entry.reconcile].join(", ")
  var lines = [
    f"[hosts.{entry.name}]",
    f"lifecycle = {quoted(entry.lifecycle)?}",
    f"reconcile = [{duties}]",
    "kind = \"host\"",
    "managed = false",
    "transport = \"ssh\"",
    f"ssh = {quoted(entry.user + "@" + entry.name)?}",
    "init = \"openrc\"",
    "elevate = \"doas\"",
    f"tailnet = {quoted(entry.tailnet)?}",
  ]
  if entry.memory_reserved != null {
    lines += [f"memory_reserved = {quoted(entry.memory_reserved)?}"]
  }
  if entry.cpu_lanes != null {
    lines += [f"cpu_lanes = {entry.cpu_lanes}"]
  }
  if entry.disk_free_min != null {
    lines += [f"disk_free_min = {quoted(entry.disk_free_min)?}"]
  }
  let provisioner = "{ profile = " + quoted(entry.profile)? + ", revision = " + quoted(entry.revision)? + " }"
  Ok((lines + [f"provisioner = {provisioner}", ""]).join("\n"))
}

## The document with a table added at its end.
export pure add(text: Str, table: Str) -> Str {
  text + (if text.ends_with("\n") { "\n" } else { "\n\n" }) + table
}

# Where the body of a host's table lies: after its header line, up to the next table.
pure body(text: Str, name: Str) -> Result[Span, Error] {
  let headers = regex.compile(f"(?m)^[ \\t]*\\[hosts\\.{name}\\][ \\t]*(#[^\\n]*)?$")?.find(text)
  if headers.len() != 1 {
    fail f"inventory/hosts.toml: cannot find the one table [hosts.{name}]; edit it by hand"
  }
  let start = headers[0].end
  let later = [found.start for found in NEXT_TABLE.find(text) if found.start > start]
  Ok(Span(start:, end: if later.is_empty() { text.byte_len() } else { later[0] }))
}

# The document with one value in a host's table replaced. The two patterns match what stands before the value on its line, and the value.
pure swap(text: Str, name: Str, before: Str, value: Str, next: Str) -> Result[Str, Error] {
  let span = body(text, name)?
  let pattern = regex.compile(f"(?m)^({before})({value})")?
  let found = pattern.find(cut(text, span.start, span.end))
  if found.len() != 1 {
    fail f"inventory/hosts.toml: cannot tell which value of [hosts.{name}] to change; edit it by hand"
  }
  let lead = pattern.captures(found[0].text)[1].byte_len()
  Ok(splice(text, span.start + found[0].start + lead, span.start + found[0].end, next))
}

## The document with another tailnet address and provisioner revision for a host.
export pure readdress(text: Str, name: Str, address: Str, revision: Str) -> Result[Str, Error] {
  let moved = swap(text, name, "[ \\t]*tailnet[ \\t]*=[ \\t]*", STRING, quoted(address)?)?
  swap(moved, name, "[ \\t]*provisioner[ \\t]*=[ \\t]*\\{[^}\\n]*revision[ \\t]*=[ \\t]*", STRING, quoted(revision)?)
}

## The document with a host marked as retiring, which usr may then not keep current.
export pure retire(text: Str, host: inventory.Host) -> Result[Str, Error] {
  var out = text
  if !host.reconcile.is_empty() {
    out = swap(out, host.id, "[ \\t]*reconcile[ \\t]*=[ \\t]*", "\\[[^\\]]*\\]", "[]")?
  }
  let span = body(out, host.id)?
  let inside = cut(out, span.start, span.end)
  if !rx"(?m)^[ \t]*retiring[ \t]*=".find(inside).is_empty() {
    return swap(out, host.id, "[ \\t]*retiring[ \\t]*=[ \\t]*", "true|false", "true")
  }
  let line = rx"(?m)^[ \t]*lifecycle[ \t]*=[^\n]*$".find(inside)
  if line.len() != 1 {
    fail f"inventory/hosts.toml: cannot find the lifecycle of [hosts.{host.id}]; edit it by hand"
  }
  let at = span.start + line[0].end
  Ok(splice(out, at, at, "\nretiring = true"))
}

pure without_hosts(text: Str) -> Result[Str, Error] {
  var rest: Map[Any] = {}
  for {key, value} in tables.tabled(json.decode(text)?) {
    if key != "hosts" {
      rest[key] = value
    }
  }
  pyjson.compact(rest)
}

## The policy with exactly these addresses in its host map; an entry it lacks is added after the last one, aligned with it.
export pure policy(text: Str, file: Str, hosts: Map[Str]) -> Result[Str, Error] {
  let blocks = POLICY_HOSTS.find(text)
  if blocks.len() != 1 {
    fail f"{file}: cannot find its one host map; edit it by hand"
  }
  var inside = blocks[0].text
  for {key: name, value: address} in hosts {
    let entries = [found for found in POLICY_ENTRY.find(inside) if found.text.starts_with(f"\"{name}\"")]
    if entries.len() == 1 {
      let lead = POLICY_ENTRY.captures(entries[0].text)[1].byte_len()
      inside = splice(inside, entries[0].start + lead, entries[0].end, f"\"{address}\"")
      continue
    }
    let all = POLICY_ENTRY.find(inside)
    if all.is_empty() or entries.len() > 1 {
      fail f"{file}: cannot tell where {name} belongs in its host map; edit it by hand"
    }
    let last = all[all.len() - 1]
    let width = POLICY_ENTRY.captures(last.text)[1].count_chars()
    let before = cut(inside, 0, last.start).split("\n")
    let label = check.pad(f"\"{name}\": ", width)
    inside = splice(inside, last.end, last.end, f",\n{before[before.len() - 1]}{label}\"{address}\"")
  }
  let out = splice(text, blocks[0].start, blocks[0].end, inside)
  let written = check.optional(tables.tabled(json.decode(out)?), "hosts")
  if pyjson.compact(written)? != pyjson.compact(hosts)? {
    let extra = [name for name in tables.tabled(written).keys() if name not in hosts.keys()].join(", ")
    fail f"{file}: its host map names hosts that inventory/hosts.toml does not: {extra}"
  }
  if without_hosts(out)? != without_hosts(text)? {
    fail f"{file}: the edit would change more than its host map; edit it by hand"
  }
  Ok(out)
}

## The lines that differ between two versions of a file, from the first difference to the last.
export pure changes(before: Str, after: Str) -> List[Str] {
  var old = before.split("\n")
  var new = after.split("\n")
  while !old.is_empty() and !new.is_empty() and old[0] == new[0] {
    old = old[1..]
    new = new[1..]
  }
  while !old.is_empty() and !new.is_empty() and old[old.len() - 1] == new[new.len() - 1] {
    old = old[..old.len() - 1]
    new = new[..new.len() - 1]
  }
  [f"- {line}" for line in old] + [f"+ {line}" for line in new]
}
