#!/bin/sh
# Compare the XSH and Python implementations on the same command lines: stdout, stderr and exit status.
# Each line of tests/parity.txt is one argument list, split by the shell; output must match exactly.
set -eu
root=$(CDPATH='' cd -P -- "$(dirname -- "$0")/.." && pwd)
work=$root/.work/tmp/parity
rm -rf "$work"
mkdir -p "$work"
failed=0
count=0
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    count=$((count + 1))
    eval "set -- $line"
    status=0
    (cd "$root" && PYTHONPATH=$root PYTHONDONTWRITEBYTECODE=1 python3 -m tools.iac "$@") >"$work/py.out" 2>"$work/py.err" || status=$?
    printf '%s\n' "$status" >>"$work/py.out"
    status=0
    (cd "$root" && sh bootstrap/pinned xsh bin/iac.xsh -- "$@") >"$work/xsh.out" 2>"$work/xsh.err" || status=$?
    printf '%s\n' "$status" >>"$work/xsh.out"
    if ! cmp -s "$work/py.out" "$work/xsh.out" || ! cmp -s "$work/py.err" "$work/xsh.err"; then
        printf 'parity: differs: iac %s\n' "$line" >&2
        diff "$work/py.out" "$work/xsh.out" >&2 || :
        diff "$work/py.err" "$work/xsh.err" >&2 || :
        failed=$((failed + 1))
    fi
done <"$root/tests/parity.txt"
printf 'parity: %s command lines, %s differ\n' "$count" "$failed"
[ "$failed" -eq 0 ]
