#!/bin/sh
set -eu

target=${1:-}
case "$#:$target" in
  1:?*:?*) ;;
  *) echo 'usage: tools/deploy-units.sh WORKLOAD:ENVIRONMENT' >&2; exit 2 ;;
esac
workload=${target%%:*}
environment=${target#*:}

root=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
cd "$root"
status=$(git status --porcelain --untracked-files=no)
test -z "$status" || { echo 'Commit tracked changes before deploying units.' >&2; exit 1; }
revision=$(git rev-parse HEAD)

stage=
cleanup() { if [ -n "$stage" ]; then rm -rf "$stage"; fi; }
interrupt() {
  cleanup
  echo "deploy-units: interrupted by SIG$1; rerunning is safe, and the engine settles an unfinished run before the next one" >&2
  trap - "$1"
  kill -s "$1" "$$"
}
trap cleanup EXIT
trap 'interrupt HUP' HUP
trap 'interrupt INT' INT
trap 'interrupt TERM' TERM
mkdir -p "$root/.work/tmp"
stage=$(mktemp -d "$root/.work/tmp/units.XXXXXX")

tree=$stage/tree
payload=trees/$workload/$environment
if [ "$(git cat-file -t "$revision:$payload" 2>/dev/null || true)" = tree ]; then
  git archive --format=tar -o "$stage/payload.tar" "$revision" "$payload"
  tar -xf "$stage/payload.tar" -C "$stage"
  mv "$stage/$payload" "$tree"
else
  mkdir -p "$tree"
fi
printf '%s\n' "$revision" > "$tree/REVISION"
if [ -f "$tree/$environment" ] && [ -x "$tree/$environment" ]; then
  executable=$environment
else
  executable=marker
  printf '#!/bin/sh\nexit 0\n' > "$tree/marker"
  chmod 0755 "$tree/marker"
fi

"$root/bin/iac" package "$target" --tree "$tree" --out "$stage/artifact" --revision "$revision" --executable "$executable"
"$root/bin/iac" deploy "$target" --artifact "$stage/artifact" --yes
