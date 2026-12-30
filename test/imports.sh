#!/usr/bin/env bash
# Check that the accelerate library pulls in nothing that belongs to the acc
# command: its arguments, the development server or the file watcher.
#   test/imports.sh [nim options, such as -p: for the packages]
set -euo pipefail

cd "$(dirname "$0")/.."
work="$(mktemp -d)"
# Written as C:/... on Windows, where the compiler is not an MSYS program.
if command -v cygpath > /dev/null; then work="$(cygpath -m "$work")"; fi
trap 'rm -rf "$work"' EXIT
mkdir "$work/cache"

# Every module a program consists of, by name and without the path to it. The
# compiler draws a graph of them, and complains when there is no Graphviz to
# make a picture of it, but the file is there.
modules() {
  echo "import $1" > "$work/host_of_$1.nim"
  nim genDepend --hints:off --warnings:off --threads:on --mm:orc -p:src \
    -d:"features.markdown.regex" --nimcache:"$work/cache" "${@:2}" \
    "$work/host_of_$1.nim" > "$work/log" 2>&1 || true
  # A program that does not compile has a graph as well, of a part of it.
  if [ ! -s "$work/host_of_$1.dot" ] || grep -q "Error:" "$work/log"; then
    cat "$work/log" >&2
    return 1
  fi
  # They are paths, written with \ on Windows.
  grep -oE '"[^"]+"' "$work/host_of_$1.dot" | tr -d '"' | tr '\\' / | sort -u
}

modules accelerate "$@" > "$work/accelerate"
modules acc "$@" > "$work/acc"

failed=0
for module in std/asynchttpserver std/asyncdispatch std/asyncnet ws docopt \
              acc/cli acc/dev_server acc/fswatch; do
  if grep -qE "(^|/)$module\$" "$work/accelerate"; then
    echo "accelerate imports $module"
    failed=1
  fi
  # Looked for where it has to be as well, so that a module that was renamed
  # does not pass for one that is gone.
  if ! grep -qE "(^|/)$module\$" "$work/acc"; then
    echo "acc does not import $module, so this check is out of date"
    failed=1
  fi
done
if grep -E '/src/acc(/|$)' "$work/accelerate"; then
  echo "accelerate imports these modules of the command"
  failed=1
fi

if [ "$failed" -ne 0 ]; then
  exit 1
fi
echo "accelerate imports nothing of the command"
