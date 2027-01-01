#!/usr/bin/env bash
# `--log-format json` of the given acc binary: what stdout has for a build
# that works, one that fails, a silent one and one stopped by SIGTERM, and
# that the text format is still what test/json_log/text_output.txt says.
# Needs jq, and perl for the signal cases, which are skipped on Windows:
# there acc does not catch signals, so a stopped build writes no end.
#   test/json_log.sh ./acc
set -euo pipefail

acc="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
[ -z "${KEEP:-}" ] || echo "$work" >&2

failed=0
windows=false
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) windows=true ;;
esac
# jq for Windows may end its lines with CRLF, which $(...) keeps half of.
if $windows; then jq() { command jq "$@" | tr -d "\r"; }; fi
# The commands of the steps below. Windows starts a command without a shell.
if $windows; then
  printing="cmd /c echo printed by the step& exit /b 3"
  greeting="cmd /c echo env is %GREETING%"
else
  printing="echo printed by the step; exit 3"
  greeting="echo \"env is \$GREETING\""
fi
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

# A step that fails. What the command prints is a line of the log, in its
# step, and not on stderr.
dir="$(site failing "      - command: '$printing'")"
set +e; "$acc" build --log-format json "$dir" > "$work/failing.out" 2> "$work/failing.err"; code=$?; set -e
[ "$code" = 1 ] || problem "failing: exit code $code"
check_lines "$work/failing.out" failed 1 failing
balanced "$work/failing.out" failing
[ -n "$(jq -r 'select(.event == "end") | .error // empty' "$work/failing.out")" ] ||
  problem "failing: end has no error"
step="$(jq -r 'select(.event == "step_start" and .kind == "command") | .step' "$work/failing.out")"
[ "$(jq -r --arg s "$step" 'select(.line == "printed by the step" and .stream == "combined") | .step' \
    "$work/failing.out")" = "$step" ] || problem "failing: the step's output is not a line in its step"
if grep -qx "printed by the step" "$work/failing.err"; then
  problem "failing: the step's output is on stderr"
fi

# A workflow's env: reaches a command.
dir="$(site env "      - command: '$greeting'")"
awk '{ print } /^  - name: load$/ { print "    env:"; print "      - \"GREETING=hej\"" }' \
  "$dir/acc.yaml" > "$dir/acc.yaml.new"
mv "$dir/acc.yaml.new" "$dir/acc.yaml"
"$acc" build --log-format json "$dir" > "$work/env.out" 2> "$work/env.err" ||
  problem "env: the build failed"
[ "$(jq -r 'select(.line != null) | .line' "$work/env.out")" = "env is hej" ] ||
  problem "env: the command did not get GREETING"
grep -q "Build failed" "$work/failing.err" || problem "failing: no message on stderr"

# Silent: the two records and nothing else.
dir="$(site silent)"
"$acc" build --log-format json --log silent "$dir" > "$work/silent.out" 2> "$work/silent.err"
check_lines "$work/silent.out" ok 0 silent
[ "$(wc -l < "$work/silent.out" | tr -d ' ')" = 2 ] || problem "silent: not two lines"

stopped_during_sleep() {
  # Signal $1 while a command step sleeps: the build ends interrupted with
  # exit code $2. Started through perl, which sets SIGINT back to its
  # default: a background job of a shell that is not interactive has it
  # ignored, and acc would inherit that.
  local signal="$1" code="$2" name="stopped_$1"
  local dir out="$work/$name.out"
  dir="$(site "$name" "      - command: 'sleep 3'")"
  perl -e '$SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT"; exec @ARGV or die' \
    "$acc" build --log-format json "$dir" > "$out" 2> "$work/$name.err" &
  local pid=$!
  for _ in $(seq 100); do
    grep -q '"command":"sleep 3"' "$out" 2> /dev/null && break
    sleep 0.05
  done
  kill -"$signal" "$pid"
  local got
  set +e; wait "$pid"; got=$?; set -e
  [ "$got" = "$code" ] || problem "$name: exit code $got"
  check_lines "$out" interrupted "$code" "$name"
  [ "$(jq -r 'select(.event == "step_start") | .command // empty' "$out" | tail -1)" = "sleep 3" ] ||
    problem "$name: the last step_start is not the sleep"
}

if $windows; then
  echo "skipped SIGTERM and SIGINT: acc catches no signals on Windows"
else
  stopped_during_sleep TERM 143
  stopped_during_sleep INT 130
fi

# The text format is as it was. Timings differ from run to run, and so do
# line endings and colour codes by system.
plain() { tr -d "\r" | sed -E "s/$(printf "\033")\\[[0-9;]*m//g; s/[0-9]+ms/Nms/g"; }
dir="$(site text)"
"$acc" build "$dir" 2>&1 | plain > "$work/text.out"
plain < "$here/json_log/text_output.txt" > "$work/text.expected"
if ! diff -u "$work/text.expected" "$work/text.out"; then
  problem "text: the output changed"
fi

exit $failed
