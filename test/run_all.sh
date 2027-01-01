#!/usr/bin/env bash
# Run every test of acc, several at a time, and say which failed.
#   test/run_all.sh [nim options, such as -p: for the packages]
#   JOBS=1 test/run_all.sh ...       one at a time (default: one per core)
#   ACC=./acc test/run_all.sh ...    also builds test/smoke_site with that binary
#
# What runs is found, not listed: every test/*.nim, and every module under src
# with a `when isMainModule` suite, less the few in `excluded` below. Each is
# compiled without -d:release, as the tests ask, and run with the flags of
# CLAUDE.md and the options given here. Then test/imports.sh, with the same
# options, and test/smoke_site.sh and test/json_log.sh when ACC names a binary.
#
# Up to JOBS files are compiled and run at once, each nim with one C compiler
# thread (--parallelBuild:1), since most of a compile is nim's own single
# thread. The lines still come in the order of the list, each as soon as its
# file and all before it are done.
#
# A failure does not stop the run: each file gets a line, a failed one its
# whole output, and the exit code is 1 if anything failed. Binaries, caches
# and logs go to one temporary directory. The C and objects go to a cache per
# slot, which every file that slot compiles uses in turn: the files generate
# nearly the same C, so nim recompiles only what differs, and the objects of
# the bundled QuickJS stay valid, as their compile command names the cache
# path. A slot starts a file only once its last has finished, so a cache is
# never used by two compiles at once, which would corrupt it. Each file still
# gets its own binary and log, and a directory of its own as TMPDIR (TMP and
# TEMP on Windows), so tests running at once, or two runs on one machine, do
# not share the folders some tests give fixed names.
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
mkdir -p "$work/bin" "$work/cache" "$work/log" "$work/status" "$work/tmp"
# On an interrupt, stop every process of the run: the jobs, their nim and
# the tests nim started. The jobs ignore SIGINT, as background commands of a
# script do, so they get SIGTERM, sent to the whole process group. This
# shell ignores it while doing so, and exits through the trap above.
interrupted() {
  trap '' INT TERM
  kill 0 2> /dev/null
  wait
  exit 130
}
trap interrupted INT TERM

# Points TMPDIR, TMP and TEMP at a directory of its own under $work/tmp.
use_tmp() {
  mkdir -p "$work/tmp/$1"
  local tmp
  tmp="$(native "$work/tmp/$1" -w)"
  export TMPDIR="$tmp" TMP="$tmp" TEMP="$tmp"
}
use_tmp shared

cores() {
  local n
  n="${NUMBER_OF_PROCESSORS:-}"
  if [ -z "$n" ]; then n="$(nproc 2> /dev/null)"; fi
  if [ -z "$n" ]; then n="$(getconf _NPROCESSORS_ONLN 2> /dev/null)"; fi
  if [ -z "$n" ]; then n="$(sysctl -n hw.ncpu 2> /dev/null)"; fi
  case "$n" in
    '' | *[!0-9]* | 0) echo 2 ;;
    *) echo "$n" ;;
  esac
}
jobs="${JOBS:-$(cores)}"
case "$jobs" in
  '' | *[!0-9]* | 0) echo "JOBS must be a number above 0, not '$jobs'" >&2; exit 2 ;;
esac
# Two C compiler threads per nim at four jobs were no faster than none: with
# several jobs the cores are taken already. One job keeps nim's own default.
parallel_build=()
if [ "$jobs" -gt 1 ]; then parallel_build=(--parallelBuild:1); fi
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

name_of() {
  local name="${1%.nim}"
  printf '%s\n' "${name//\//_}"
}

# Compiles and runs one file, then writes its exit code to $work/status.
# The status file appears whole, by a rename, so a poll never reads half.
run_one() {  # file, slot, nim options...
  local file="$1" slot="$2" name status
  shift 2
  name="$(name_of "$file")"
  use_tmp "$name"
  # The working tree is left as it was: the binary and the C go to $work.
  nim c -r --hints:off -p:src --threads:on --mm:orc \
    --nimcache:"$(native "$work/cache/slot_$slot")" \
    -o:"$(native "$work/bin/$name$exe")" \
    ${parallel_build[@]+"${parallel_build[@]}"} "$@" "$file" \
    > "$work/log/$name" 2>&1
  status=$?
  echo "$status" > "$work/status/$name.part"
  mv "$work/status/$name.part" "$work/status/$name"
}

# Runs the files in $jobs slots and reports them in list order as each is
# done. A slot takes its next file only once its last one has written its
# status, compile and run both over, so no two compiles share a cache.
# running[slot] is the index of the file in it, or -1. bash 3.2 has no
# `wait -n`, so this polls the status files.
start=$SECONDS
started=0
reported=0
total=${#files[@]}
running=()
slot=0
while [ "$slot" -lt "$jobs" ]; do running[slot]=-1; slot=$((slot + 1)); done
while [ "$reported" -lt "$total" ]; do
  # A file that is done frees its slot whether or not it is reported yet, so
  # a slow file early in the list does not hold up the rest.
  slot=0
  while [ "$slot" -lt "$jobs" ] && [ "$started" -lt "$total" ]; do
    index=${running[slot]}
    if [ "$index" -lt 0 ] || [ -f "$work/status/$(name_of "${files[index]}")" ]; then
      run_one "${files[started]}" "$slot" "$@" &
      running[slot]=$started
      started=$((started + 1))
    fi
    slot=$((slot + 1))
  done
  name="$(name_of "${files[reported]}")"
  if [ -f "$work/status/$name" ]; then
    report "${files[reported]}" "$(cat "$work/status/$name")" "$work/log/$name"
    reported=$((reported + 1))
  else
    sleep 0.2
  fi
done
wait

use_tmp imports
test/imports.sh "$@" > "$work/log/imports" 2>&1
report test/imports.sh $? "$work/log/imports"

if [ -n "${ACC:-}" ]; then
  use_tmp smoke_site
  test/smoke_site.sh "$ACC" > "$work/log/smoke_site" 2>&1
  report test/smoke_site.sh $? "$work/log/smoke_site"
  use_tmp json_log
  test/json_log.sh "$ACC" > "$work/log/json_log" 2>&1
  report test/json_log.sh $? "$work/log/json_log"
else
  echo "skipped test/smoke_site.sh and test/json_log.sh: ACC names no binary"
fi

echo
echo "$ran run, ${#failed[@]} failed, in $(( SECONDS - start )) s"
if [ "${#failed[@]}" -gt 0 ]; then
  printf '  %s\n' "${failed[@]}"
  exit 1
fi
