#!/usr/bin/env bash
# Run every test of acc, one after another, and say which failed.
#   test/run_all.sh [nim options, such as -p: for the packages]
#   ACC=./acc test/run_all.sh ...    also builds test/smoke_site with that binary
#
# What runs is found, not listed: every test/*.nim, and every module under src
# with a `when isMainModule` suite, less the few in `excluded` below. Each is
# compiled without -d:release, as the tests ask, and run with the flags of
# CLAUDE.md and the options given here. Then test/imports.sh, with the same
# options, and test/smoke_site.sh when ACC names a binary.
#
# A failure does not stop the run: each file gets a line, a failed one its
# whole output, and the exit code is 1 if anything failed. Binaries, caches
# and the tests' own temporary files go to one temporary directory, which is
# also TMPDIR (TMP and TEMP on Windows) for the tests, so two runs on one
# machine do not share the folders some tests give fixed names.
set -uo pipefail

# A relative ACC is the caller's, not the repository's.
if [ -n "${ACC:-}" ] && [[ "$ACC" != /* && "$ACC" != [A-Za-z]:* ]]; then ACC="$PWD/$ACC"; fi
cd "$(dirname "$0")/.."

# Not tests, each with the reason.
excluded=(
  test/routing.nim          # helper: routes JSON for path_router_spec.nim
  test/content_fixture.nim  # helper: content the loader tests share
  src/acc.nim               # the program: its isMainModule block runs acc
)

windows=false
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) windows=true ;;
esac

# A path as a program that is not bash reads it: C:/... on Windows, or
# C:\... for what Windows itself reads, the temporary directory.
native() {
  if $windows; then cygpath "${2:--m}" "$1"; else printf '%s\n' "$1"; fi
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/cache" "$work/log" "$work/tmp"
tmp="$(native "$work/tmp" -w)"
export TMPDIR="$tmp" TMP="$tmp" TEMP="$tmp"
exe=""
if $windows; then exe=".exe"; fi

is_excluded() {
  local file
  for file in "${excluded[@]}"; do
    if [ "$file" = "$1" ]; then return 0; fi
  done
  return 1
}

files=()
for file in test/*.nim $(grep -rlE --include='*.nim' '^when isMainModule' src | sort); do
  if ! is_excluded "$file"; then files+=("$file"); fi
done

failed=()
ran=0
report() {  # name, status, log
  local name="$1" status="$2" log="$3" passed failures count=""
  ran=$((ran + 1))
  passed=$(grep -c '\[OK\]' "$log")
  failures=$(grep -c '\[FAILED\]' "$log")
  if [ "$((passed + failures))" -gt 0 ]; then
    count=" ($passed passed, $failures failed)"
  fi
  if [ "$status" -eq 0 ]; then
    printf 'passed  %s%s\n' "$name" "$count"
  else
    printf 'FAILED  %s%s, exit code %s\n' "$name" "$count" "$status"
    sed 's/^/    /' "$log"
    failed+=("$name")
  fi
}

start=$SECONDS
for file in "${files[@]}"; do
  name="${file%.nim}"
  name="${name//\//_}"
  log="$work/log/$name"
  # The working tree is left as it was: the binary and the C go to $work.
  nim c -r --hints:off -p:src --threads:on --mm:orc \
    --nimcache:"$(native "$work/cache/$name")" \
    -o:"$(native "$work/bin/$name$exe")" "$@" "$file" > "$log" 2>&1
  report "$file" $? "$log"
done

test/imports.sh "$@" > "$work/log/imports" 2>&1
report test/imports.sh $? "$work/log/imports"

if [ -n "${ACC:-}" ]; then
  test/smoke_site.sh "$ACC" > "$work/log/smoke_site" 2>&1
  report test/smoke_site.sh $? "$work/log/smoke_site"
else
  echo "skipped test/smoke_site.sh: ACC names no binary"
fi

echo
echo "$ran run, ${#failed[@]} failed, in $(( SECONDS - start )) s"
if [ "${#failed[@]}" -gt 0 ]; then
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
