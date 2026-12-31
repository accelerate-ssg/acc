#!/usr/bin/env bash
# Fetch the prebuilt QuickJS library of the quickjs package acc requires, so
# that a build links it instead of compiling the engine's C.
#
#   tools/fetch_quickjs.sh dev|release <directory>
#       Download the library for this platform and CPU into <directory>, check
#       it against tools/quickjs.sha256 and print its absolute path, as nim
#       reads it here, on standard output (nothing else goes there):
#         nim c -d:quickjsLib="$(tools/fetch_quickjs.sh release libs)" ...
#       `dev` is the variant for development builds and the tests, `release`
#       the one for -d:release and -d:danger. A library already in
#       <directory> that matches its sum is used as it is.
#
#   tools/fetch_quickjs.sh --refresh-sums
#       Rewrite tools/quickjs.sha256 from the release's
#       libquickjs-<version>-SHA256SUMS.txt. After changing the quickjs pin in
#       acc.nimble, run this and commit both files.
#
# The version is the one pinned in acc.nimble (quickjs.git#v<version>). The
# files come from
#   ${QUICKJS_RELEASE_URL:-https://github.com/accelerate-ssg/quickjs/releases/download}/v<version>/<file>
# so QUICKJS_RELEASE_URL can name a mirror, or file:///some/dir to test.
#
# Exit codes:
#   0  done
#   1  wrong usage, or something else that is not a download or a sum
#   2  could not download (network, HTTP error, no such asset): a build can
#      go on with the engine compiled in
#   3  the sum is wrong, or the asset has none in tools/quickjs.sha256: the
#      downloaded file is removed, and a build must not go on
#
# Runs under bash 3.2 (macOS) and Git Bash on Windows.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
sums_file="$here/quickjs.sha256"
base_url="${QUICKJS_RELEASE_URL:-https://github.com/accelerate-ssg/quickjs/releases/download}"
base_url="${base_url%/}"

say() { echo "fetch_quickjs: $*" >&2; }
fail() { local code="$1"; shift; say "$*"; exit "$code"; }

usage() {
  sed -n '2,/^# Runs under/p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 1
}

version="$(sed -n 's/^requires "[^"]*quickjs\.git#v\([0-9][0-9.]*\)".*/\1/p' "$root/acc.nimble" | head -n 1)"
[ -n "$version" ] || fail 1 "no quickjs.git#v<version> pin in $root/acc.nimble"

download() { # url output
  curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
    --connect-timeout 20 --output "$2" "$1"
}

sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum > /dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    fail 1 "neither sha256sum nor shasum is installed"
  fi
}

# The asset name, from the installed package when there is one, so the naming
# lives in one place; otherwise derived from uname the way it does.
asset_name() { # variant
  local nimble_dir="${NIMBLE_DIR:-$HOME/.nimble}" script="" pkg flag=""
  [ "$1" = release ] && flag="--release"
  for pkg in "$nimble_dir"/pkgs2/quickjs-"$version"-*/quickjspkg/build_library.nims; do
    [ -f "$pkg" ] && script="$pkg" && break
  done
  if [ -n "$script" ] && command -v nim > /dev/null 2>&1; then
    local name
    if name="$(nim e --hints:off "$script" $flag --name 2> /dev/null)" && [ -n "$name" ]; then
      echo "$name"
      return
    fi
    say "could not ask $script for the asset name; deriving it"
  fi
  local os cpu
  case "$(uname -s)" in
    Linux*) os=linux ;;
    Darwin*) os=macos ;;
    MINGW*|MSYS*|CYGWIN*) os=windows ;;
    *) fail 1 "unknown system $(uname -s): pass the library yourself" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) cpu=amd64 ;;
    arm64|aarch64) cpu=arm64 ;;
    *) fail 1 "unknown CPU $(uname -m): pass the library yourself" ;;
  esac
  echo "libquickjs-$version-$os-$cpu-$1.a"
}

if [ "$#" -eq 1 ] && [ "$1" = "--refresh-sums" ]; then
  sums_name="libquickjs-$version-SHA256SUMS.txt"
  tmp="$(mktemp "${TMPDIR:-/tmp}/quickjs-sums.XXXXXX")" || fail 1 "mktemp failed"
  trap 'rm -f "$tmp" "$tmp.new"' EXIT
  download "$base_url/v$version/$sums_name" "$tmp" ||
    fail 2 "could not download $base_url/v$version/$sums_name"
  {
    echo "# SHA-256 of the prebuilt libraries of quickjs $version, from"
    echo "# $sums_name of its release. Written by"
    echo "# tools/fetch_quickjs.sh --refresh-sums; checked by tools/fetch_quickjs.sh."
    grep -E "^[0-9a-f]{64}[ *]+libquickjs-$version-[a-z]+-[a-z0-9]+-(dev|release)\.a\$" "$tmp" |
      sed -E 's/^([0-9a-f]{64})[ *]+/\1  /' | sort -k 2
  } > "$tmp.new"
  count="$(grep -c '^[0-9a-f]' "$tmp.new")"
  [ "$count" -gt 0 ] || fail 3 "$sums_name lists no libraries of quickjs $version"
  [ "$count" -eq 8 ] || say "warning: $sums_name lists $count libraries, not 8"
  mv "$tmp.new" "$sums_file" || fail 1 "could not write $sums_file"
  say "wrote $count sums for quickjs $version to $sums_file"
  exit 0
fi

[ "$#" -eq 2 ] || usage
variant="$1"
dir="$2"
case "$variant" in dev|release) ;; *) usage ;; esac

asset="$(asset_name "$variant")" || exit $?
expected="$(awk -v a="$asset" '$1 !~ /^#/ && $2 == a {print $1}' "$sums_file" 2> /dev/null | head -n 1)"

mkdir -p "$dir" || fail 1 "could not make $dir"
dir="$(cd "$dir" && pwd)"
lib="$dir/$asset"

print_path() {
  if command -v cygpath > /dev/null 2>&1; then cygpath -m "$1"; else echo "$1"; fi
}

if [ -n "$expected" ] && [ -f "$lib" ] && [ "$(sha256_of "$lib")" = "$expected" ]; then
  say "$asset is already there"
  print_path "$lib"
  exit 0
fi

partial="$lib.part"
rm -f "$partial" "$lib"
say "downloading $base_url/v$version/$asset"
if ! download "$base_url/v$version/$asset" "$partial"; then
  rm -f "$partial"
  fail 2 "could not download $asset"
fi

if [ -z "$expected" ]; then
  rm -f "$partial"
  fail 3 "$asset has no sum in $sums_file"
fi
actual="$(sha256_of "$partial")"
if [ "$actual" != "$expected" ]; then
  rm -f "$partial"
  fail 3 "$asset has SHA-256 $actual, not $expected as $sums_file says"
fi
mv "$partial" "$lib" || fail 1 "could not move $asset into $dir"
say "$asset verified"
print_path "$lib"
