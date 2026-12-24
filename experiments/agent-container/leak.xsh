##! Whether a secret of the environment is in any file: vault NAME -- xsh leak.xsh -- NAME DIRECTORY...
##!
##! Prints the files that hold it, never the secret, and exits 1 if there are any.

let secret = bytes.from_text(env.get(args[0])?)
exit 2 if secret.len() < 8
var found = 0
for place in args[1..] {
  for entry in fs.walk(Path(place), gitignore: false, hidden: true)? {
    if entry.kind == "file" and entry.path.read_bytes()?.find(secret) != null {
      print f"{entry.path}"
      found += 1
    }
  }
}
exit 1 if found > 0
