#!/usr/bin/env bash
# `--log-format json` of the given acc binary: what stdout has for a build
# that works, one that fails, a silent one and one stopped by SIGTERM, and
# that the text format is still what test/json_log/text_output.txt says.
# Needs jq.
#   test/json_log.sh ./acc
set -euo pipefail

acc="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
[ -z "${KEEP:-}" ] || echo "$work" >&2

failed=0
problem() { echo "$*"; failed=1; }

site() {
  # A copy of test/smoke_site, with the steps of $2 (YAML) added to `load`.
  local dir="$work/$1"
  cp -R "$here/smoke_site" "$dir"
  rm -rf "$dir/public" "$dir/.acc"
  if [ -n "${2:-}" ]; then
    awk -v steps="$2" '{ print } /^  - name: load$/ { getline; print; print steps }' \
      "$dir/acc.yaml" > "$dir/acc.yaml.new"
    mv "$dir/acc.yaml.new" "$dir/acc.yaml"
  fi
  echo "$dir"
}

check_lines() {
  # Every line of $1 parses, there is no escape code, `start` is first and
  # `end` last, with status $2 and exit code $3.
  local out="$1" status="$2" code="$3" name="$4"
  if ! jq -e . "$out" > /dev/null 2>&1; then
    problem "$name: a line is not JSON"
    return
  fi
  if [ "$(jq -c 'type' "$out" | sort -u)" != '"object"' ]; then
    problem "$name: a line is not one object"
  fi
  if LC_ALL=C grep -q "$(printf '\033')" "$out"; then
    problem "$name: an escape code on stdout"
  fi
  [ "$(head -1 "$out" | jq -r .event)" = start ] || problem "$name: start is not first"
  [ "$(tail -1 "$out" | jq -r .event)" = end ] || problem "$name: end is not last"
  [ "$(jq -r 'select(.event == "end") | .status' "$out")" = "$status" ] ||
    problem "$name: end's status is not $status"
  [ "$(jq -r 'select(.event == "end") | .exit_code' "$out")" = "$code" ] ||
    problem "$name: end's exit code is not $code"
  [ "$(jq -r 'select(.event == "end") | .event' "$out" | wc -l | tr -d ' ')" = 1 ] ||
    problem "$name: not exactly one end"
}

count() { jq -r --arg e "$2" 'select(.event == $e) | .event' "$1" | wc -l | tr -d ' '; }

balanced() {
  local out="$1" name="$2"
  for kind in build workflow step; do
    [ "$(count "$out" ${kind}_start)" = "$(count "$out" ${kind}_end)" ] ||
      problem "$name: ${kind}_start and ${kind}_end do not balance"
  done
}

# A build that works.
dir="$(site ok)"
set +e; "$acc" build --log-format json "$dir" > "$work/ok.out" 2> "$work/ok.err"; code=$?; set -e
[ "$code" = 0 ] || problem "ok: exit code $code"
check_lines "$work/ok.out" ok 0 ok
balanced "$work/ok.out" ok
[ "$(head -1 "$work/ok.out" | jq -r .command)" = build ] || problem "ok: start has no command"
[ "$(count "$work/ok.out" step_start)" -gt 0 ] || problem "ok: no step_start"

# `acc run` says which workflow.
set +e; "$acc" run load --log-format json "$dir" > "$work/run.out" 2> "$work/run.err"; code=$?; set -e
[ "$code" = 0 ] || problem "run: exit code $code"
check_lines "$work/run.out" ok 0 run
[ "$(head -1 "$work/run.out" | jq -r .run_workflow)" = load ] || problem "run: start has no run_workflow"

# A step that fails. What the command prints goes to stderr, not stdout.
dir="$(site failing "      - command: 'echo printed by the step; exit 3'")"
set +e; "$acc" build --log-format json "$dir" > "$work/failing.out" 2> "$work/failing.err"; code=$?; set -e
[ "$code" = 1 ] || problem "failing: exit code $code"
check_lines "$work/failing.out" failed 1 failing
balanced "$work/failing.out" failing
[ -n "$(jq -r 'select(.event == "end") | .error // empty' "$work/failing.out")" ] ||
  problem "failing: end has no error"
grep -q "printed by the step" "$work/failing.err" || problem "failing: the step's output is not on stderr"
grep -q "Build failed" "$work/failing.err" || problem "failing: no message on stderr"

# Silent: the two records and nothing else.
dir="$(site silent)"
"$acc" build --log-format json --log silent "$dir" > "$work/silent.out" 2> "$work/silent.err"
check_lines "$work/silent.out" ok 0 silent
[ "$(wc -l < "$work/silent.out" | tr -d ' ')" = 2 ] || problem "silent: not two lines"

# SIGTERM while a command step runs.
dir="$(site stopped "      - command: 'sleep 3'")"
"$acc" build --log-format json "$dir" > "$work/stopped.out" 2> "$work/stopped.err" &
pid=$!
for _ in $(seq 100); do
  grep -q '"command":"sleep 3"' "$work/stopped.out" 2> /dev/null && break
  sleep 0.05
done
kill -TERM "$pid"
set +e; wait "$pid"; code=$?; set -e
[ "$code" = 143 ] || problem "stopped: exit code $code"
check_lines "$work/stopped.out" interrupted 143 stopped
[ "$(jq -r 'select(.event == "step_start") | .command // empty' "$work/stopped.out" | tail -1)" = "sleep 3" ] ||
  problem "stopped: the last step_start is not the sleep"

# The text format is as it was. Timings differ from run to run.
dir="$(site text)"
"$acc" build "$dir" 2>&1 | sed -E 's/[0-9]+ms/Nms/g' > "$work/text.out"
if ! diff -u "$here/json_log/text_output.txt" "$work/text.out"; then
  problem "text: the output changed"
fi

exit $failed
