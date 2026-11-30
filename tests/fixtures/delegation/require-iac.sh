iac_scope=${iac_scope:-}
iac_host=${iac_host:-}
[ -n "$iac_scope" ] || { printf 'iac: no scope selected\n' >&2; exit 1; }
if [ -n "${IAC_ROOT:-}" ]; then iac=$IAC_ROOT/bin/iac; else iac=$(command -v iac) || iac=; fi
[ -n "$iac" ] && [ -x "$iac" ] || { printf 'iac: set IAC_ROOT to a checkout with bin/iac, or put iac on PATH\n' >&2; exit 1; }
inventory=$("$iac" inventory --json) || { printf 'iac: cannot read the inventory\n' >&2; exit 1; }
printf '%s\n' "$inventory" | jaq -e '.schema == 1' >/dev/null || { printf 'iac: the inventory schema is not 1\n' >&2; exit 1; }
if [ -n "$iac_host" ]; then printf '%s\n' "$inventory" | jaq -e --arg scope "$iac_scope" --arg host "$iac_host" ".schema == 1 and any(.scopes[]; .id == \$scope and any(.hosts[]; . == \$host)) and any(.hosts[]; .id == \$host)" >/dev/null || { printf 'iac: the inventory does not describe host %s in scope %s\n' "$iac_host" "$iac_scope" >&2; exit 1; }; fi
if [ -z "$iac_host" ]; then printf '%s\n' "$inventory" | jaq -e --arg scope "$iac_scope" ".schema == 1 and any(.scopes[]; .id == \$scope)" >/dev/null || { printf 'iac: the inventory does not describe scope %s\n' "$iac_scope" >&2; exit 1; }; fi
