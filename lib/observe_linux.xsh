##! The script `observe` runs on a host and the Python it pipes through to read file metadata.

## The shell script that prints one tagged record per line: system, services, files, secret files and containers.
export const SCRIPT = r"""


set -eu
[ "$(uname -s)" = Linux ] || { echo "iac observe supports Linux hosts only" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "iac observe needs python3 on the host" >&2; exit 1; }
printf 'S\thostname\t%s\n' "$(hostname)"
printf 'S\tkernel\t%s\n' "$(uname -r)"
os=$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release 2>/dev/null | head -n 1)
printf 'S\tos\t%s\n' "$os"
if command -v rc-status >/dev/null 2>&1; then init=openrc; elif [ -d /run/systemd/system ]; then init=systemd; else init=unknown; fi
printf 'S\tinit\t%s\n' "$init"
printf 'S\tboot_id\t%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)"
printf 'S\tuptime_seconds\t%s\n' "$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)"
printf 'S\tuid\t%s\n' "$(id -u)"
if command -v rc-status >/dev/null 2>&1; then
  rc-status -a 2>/dev/null | awk '
    /^Runlevel:/ { runlevel = $2; next }
    /^ [A-Za-z0-9]/ {
      name = $1
      line = $0
      sub(/^[^[]*\[/, "", line)
      sub(/\].*$/, "", line)
      gsub(/^[ \t]+|[ \t]+$/, "", line)
      split(line, parts, /[ \t]+/)
      state = parts[1]
      if (state != "") print "V\t" name "\t" runlevel "\t" state
    }'
fi
for root in /etc/init.d /etc/conf.d /etc/stuff-native /etc/stats /etc/stats-native /etc/stats-node-agent /etc/stats-observer /etc/discover-workerd /etc/tailscale /etc/unbound /etc/caddy /etc/cloudflare /etc/agentctl /etc/tansu /etc/nanoshop /etc/agent-mail-hub; do
  [ -e "$root" ] || continue
  find "$root" -type f 2>/dev/null
done | sort -u | python3 -c '
import grp, os, pwd, sys
for line in sys.stdin:
    path = line.rstrip("\n")
    try:
        info = os.stat(path)
    except OSError:
        continue
    try:
        owner = pwd.getpwuid(info.st_uid).pw_name
    except KeyError:
        owner = str(info.st_uid)
    try:
        group = grp.getgrgid(info.st_gid).gr_name
    except KeyError:
        group = str(info.st_gid)
    print(path, f"{info.st_mode & 0o7777:04o}", owner, group, info.st_size, sep="\t")
' | while IFS="$(printf '\t')" read -r file mode owner group size; do
  base=${file##*/}
  case "$base" in
    *.env)
      printf 'E\t%s\t%s\t%s\t%s\n' "$file" "$mode" "$owner" "$group"
      sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$file" 2>/dev/null | while IFS= read -r name; do
        printf 'e\t%s\t%s\n' "$file" "$name"
      done
      ;;
    *token*|*secret*|*password*|*credential*|*.key|*.pem|*.state)
      printf 'X\t%s\t%s\t%s\t%s\n' "$file" "$mode" "$owner" "$group"
      ;;
    *)
      hash=$(sha256sum "$file" 2>/dev/null | cut -d' ' -f1)
      [ -n "$hash" ] || continue
      printf 'F\t%s\t%s\t%s\t%s\t%s\t%s\n' "$file" "$mode" "$owner" "$group" "$size" "$hash"
      ;;
  esac
done
if command -v docker >/dev/null 2>&1; then
  ids=$(docker ps -q 2>/dev/null || true)
  for id in $ids; do
    docker inspect --format 'C|{{.Name}}|{{.Config.Image}}|{{.Image}}|{{.State.Status}}|{{.State.StartedAt}}|{{.Config.User}}' "$id" 2>/dev/null || true
    name=$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null || true)
    [ -n "$name" ] || continue
    docker inspect --format '{{range .Mounts}}M|{{$.Name}}|{{.Source}}|{{.Destination}}|{{.RW}}
{{end}}' "$id" 2>/dev/null | sed '/^$/d' || true
    docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$id" 2>/dev/null       | sed -n 's#^\([A-Za-z_][A-Za-z0-9_]*\)=.*#N|'"$name"'|\1#p' || true
  done
  docker ps --format 'P|{{.Names}}|{{.Ports}}' 2>/dev/null || true
fi

"""
