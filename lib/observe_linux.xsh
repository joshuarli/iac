##! The script `observe` runs on a host: POSIX sh with the host's stat, sha256sum and awk.

## The shell script that prints one tagged record per line: system, services, files, secret files and containers.
export const SCRIPT = r"""


set -eu
[ "$(uname -s)" = Linux ] || { echo "iac observe supports Linux hosts only" >&2; exit 1; }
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
classify() {
  case "${1##*/}" in
    *.env) kind=E ;;
    *token*|*secret*|*password*|*credential*|*.key|*.pem|*.state) kind=X ;;
    *) kind=F ;;
  esac
}
tab=$(printf '\t')
paths=$(for root in /etc/init.d /etc/conf.d /etc/stuff-native /etc/stats /etc/stats-native /etc/stats-node-agent /etc/stats-observer /etc/discover-workerd /etc/tailscale /etc/unbound /etc/caddy /etc/cloudflare /etc/agentctl /etc/tansu /etc/nanoshop /etc/agent-mail-hub; do
  [ -e "$root" ] || continue
  find "$root" -type f 2>/dev/null || true
done | sort -u)
hashable=$(printf '%s\n' "$paths" | while IFS= read -r file; do
  classify "$file"
  if [ "$kind" = F ]; then
    printf '%s\n' "$file"
  fi
done)
{
  if [ -n "$paths" ]; then
    printf '%s\n' "$paths" | tr '\n' '\000' | xargs -0 stat -c "M${tab}%n${tab}%a${tab}%U${tab}%G${tab}%s${tab}%u${tab}%g" 2>/dev/null || true
  fi
  if [ -n "$hashable" ]; then
    printf '%s\n' "$hashable" | tr '\n' '\000' | xargs -0 sha256sum 2>/dev/null || true
  fi
} | awk -F '\t' '
  $1 == "M" {
    n++
    path[n] = $2
    mode[n] = $3
    owner[n] = ($4 == "UNKNOWN") ? $7 : $4
    group[n] = ($5 == "UNKNOWN") ? $8 : $5
    size[n] = $6
    next
  }
  { digest[substr($0, 67)] = substr($0, 1, 64) }
  END {
    for (i = 1; i <= n; i++) {
      while (length(mode[i]) < 4) mode[i] = "0" mode[i]
      print path[i] "\t" mode[i] "\t" owner[i] "\t" group[i] "\t" size[i] "\t" digest[path[i]]
    }
  }' | while IFS="$tab" read -r file mode owner group size hash; do
  classify "$file"
  case "$kind" in
    E)
      printf 'E\t%s\t%s\t%s\t%s\n' "$file" "$mode" "$owner" "$group"
      sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$file" 2>/dev/null | while IFS= read -r name; do
        printf 'e\t%s\t%s\n' "$file" "$name"
      done
      ;;
    X)
      printf 'X\t%s\t%s\t%s\t%s\n' "$file" "$mode" "$owner" "$group"
      ;;
    *)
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
