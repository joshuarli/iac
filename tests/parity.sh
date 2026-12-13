#!/bin/sh
# Compare the XSH and Python implementations on the same command lines: stdout, stderr and exit status.
# Each line of tests/parity.txt is one argument list, split by the shell; output must match exactly.
set -eu
root=$(CDPATH='' cd -P -- "$(dirname -- "$0")/.." && pwd)
work=$root/.work/tmp/parity
rm -rf "$work"
mkdir -p "$work"
# A copy of the valid fixture checkout with snapshots that cover its ledger: under .work/obs as committed, and under .work/fresh dated now.
fixture=$work/fixture
mkdir -p "$fixture/.work/obs" "$fixture/.work/fresh"
cp -R "$root/tests/fixtures/valid/inventory" "$fixture/inventory"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for host in alpha beta; do
    cp "$root/tests/fixtures/obs/$host.json" "$fixture/.work/obs/$host.json"
    sed "s/2026-11-30T00:00:00Z/$now/" "$root/tests/fixtures/obs/$host.json" >"$fixture/.work/fresh/$host.json"
done
# Plan files that apply must refuse, each in its own way.
plans=$work/plans
mkdir -p "$plans"
printf '[]\n' >"$plans/array.json"
printf '{"schema": 1}\n' >"$plans/schema.json"
printf '{"schema": 2, "scope": 1, "revision": "x"}\n' >"$plans/scope.json"
printf '{"schema": 2, "scope": "core", "revision": "x", "resources": {}, "changes": []}\n' >"$plans/resources.json"
printf '{"schema": 2, "scope": "core", "revision": "x", "resources": [], "changes": []}\n' >"$plans/identity.json"
printf '{"schema": 2, "scope": "core", "revision": "x", "resources": [], "changes": [], "identity": {"schema": 2}}\n' >"$plans/identity-schema.json"
printf '{"schema": 2, "scope": "core", "revision": "x", "resources": [], "changes": [], "identity": {"schema": 1}}\n' >"$plans/identity-parts.json"
printf '{"schema": 2, "scope": "core", "revision": "x", "resources": [], "changes": [], "identity": {"schema": 1, "implementation": {}, "desired": {}, "freshness": {}}}\n' >"$plans/identity-missing.json"
failed=0
count=0
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    count=$((count + 1))
    eval "set -- $line"
    status=0
    (cd "$root" && PYTHONPATH=$root PYTHONDONTWRITEBYTECODE=1 python3 -m tools.iac "$@") </dev/null >"$work/py.out" 2>"$work/py.err" || status=$?
    printf '%s\n' "$status" >>"$work/py.out"
    status=0
    (cd "$root" && sh bootstrap/pinned xsh bin/iac.xsh -- "$@") </dev/null >"$work/xsh.out" 2>"$work/xsh.err" || status=$?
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
