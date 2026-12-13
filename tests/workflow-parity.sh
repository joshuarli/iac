#!/bin/sh
# Compare the XSH and Python workflow and prereqs steps: stdout, stderr, exit status and the files they write.
# git is a stand-in on PATH and nothing is downloaded: only the paths that do not fetch a release are compared.
set -eu
root=$(CDPATH='' cd -P -- "$(dirname -- "$0")/.." && pwd)
work=$root/.work/tmp/workflow-parity
rm -rf "$work"
mkdir -p "$work/bin" "$work/heads" "$work/jaq-old" "$work/jaq-bad"
awk -F'"' -v dir="$work/heads" '
    /^repository =/ { n = split($2, part, "/"); name = part[n] }
    /^revision =/ { print $2 > (dir "/" name) }
' "$root/tests/fixtures/delegation/integration.toml"
cat >"$work/bin/git" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_GIT_CALLS"
[ "$#" -ge 4 ] && [ "$3" = rev-parse ] && cat "$FAKE_GIT_HEADS/$(basename "$2")"
exit "${FAKE_GIT_STATUS:-0}"
EOF
chmod 755 "$work/bin/git"
printf '#!/bin/sh\necho "jaq 2.1.0"\n' >"$work/jaq-old/jaq"
printf '#!/bin/sh\necho "boom" >&2\nexit 1\n' >"$work/jaq-bad/jaq"
chmod 755 "$work/jaq-old/jaq" "$work/jaq-bad/jaq"
# pair LABEL SUBCOMMAND: run both implementations under the caller's environment and compare.
pair() {
    label=$1
    sub=$2
    printf '%s\n' "$label" >>"$work/cases"
    for impl in py xsh; do
        run=$work/run
        rm -rf "$run"
        mkdir -p "$run"
        status=0
        case "$impl:$sub" in
            py:prereqs) (cd "$root" && PYTHONPATH=$root PYTHONDONTWRITEBYTECODE=1 python3 -m tools.iac.prereqs) >"$work/$impl.out" 2>"$work/$impl.err" || status=$? ;;
            xsh:prereqs) (cd "$root" && sh bootstrap/pinned xsh tools/prereqs.xsh --) >"$work/$impl.out" 2>"$work/$impl.err" || status=$? ;;
            py:*) (cd "$root" && PYTHONPATH=$root PYTHONDONTWRITEBYTECODE=1 python3 -m tools.iac.workflow $sub) >"$work/$impl.out" 2>"$work/$impl.err" || status=$? ;;
            xsh:*) (cd "$root" && sh bootstrap/pinned xsh tools/workflow.xsh -- $sub) >"$work/$impl.out" 2>"$work/$impl.err" || status=$? ;;
        esac
        printf '%s\n' "$status" >>"$work/$impl.out"
        for name in env path calls; do
            if [ -f "$run/$name" ]; then
                printf -- '--- %s\n' "$name" >>"$work/$impl.out"
                cat "$run/$name" >>"$work/$impl.out"
            fi
        done
    done
    if ! cmp -s "$work/py.out" "$work/xsh.out" || ! cmp -s "$work/py.err" "$work/xsh.err"; then
        printf 'workflow-parity: differs: %s\n' "$label" >&2
        diff "$work/py.out" "$work/xsh.out" >&2 || :
        diff "$work/py.err" "$work/xsh.err" >&2 || :
        printf '%s\n' "$label" >>"$work/failures"
    fi
}
fake_git() {
    PATH=$work/bin:$PATH
    FAKE_GIT_CALLS=$work/run/calls
    FAKE_GIT_HEADS=$work/heads
    RUNNER_TEMP=$work/run/rt
    GITHUB_ENV=$work/run/env
    export PATH FAKE_GIT_CALLS FAKE_GIT_HEADS RUNNER_TEMP GITHUB_ENV
}
pair usage-none ''
pair usage-unknown bogus
pair usage-extra 'jaq siblings'
pair versions versions
(pair jaq-no-runner-temp jaq)
(RUNNER_TEMP=$work/run/rt; export RUNNER_TEMP; pair jaq-no-version jaq)
(RUNNER_TEMP=$work/run/rt JAQ_VERSION=3.2.0 JAQ_RELEASE=r; export RUNNER_TEMP JAQ_VERSION JAQ_RELEASE; pair jaq-no-digest jaq)
(pair siblings-no-runner-temp siblings)
(fake_git; pair siblings-ok siblings)
(fake_git; RUNNER_TEMP=$work/run//rt/./x/; export RUNNER_TEMP; pair siblings-odd-path siblings)
(fake_git; IAC_HOSTED_PUBLIC_ONLY=1; export IAC_HOSTED_PUBLIC_ONLY; pair siblings-public-only siblings)
(fake_git; FAKE_GIT_STATUS=3; export FAKE_GIT_STATUS; pair siblings-git-fails siblings)
(fake_git; FAKE_GIT_HEADS=$work/none; export FAKE_GIT_HEADS; mkdir -p "$work/none"; pair siblings-git-silent siblings)
(fake_git; unset GITHUB_ENV; pair siblings-no-github-env siblings)
(fake_git; GITHUB_ENV=$work/run/absent/env; export GITHUB_ENV; pair siblings-env-unwritable siblings)
(fake_git; GITHUB_ENV=$work/run; export GITHUB_ENV; pair siblings-env-directory siblings)
pair prereqs prereqs
(PATH=$work/jaq-old:$PATH; export PATH; pair prereqs-old-jaq prereqs)
(PATH=$work/jaq-bad:$PATH; export PATH; pair prereqs-failing-jaq prereqs)
: >>"$work/failures"
count=$(wc -l <"$work/cases")
failed=$(wc -l <"$work/failures")
printf 'workflow-parity: %s cases, %s differ\n' "$((count + 0))" "$((failed + 0))"
[ "$((failed + 0))" -eq 0 ]
