#!/usr/bin/env bash
# Build test/smoke_site with the given acc binary and check what it wrote.
# The site is built from a copy whose path has a space and an å in it, and
# kept in git, so that after one content change and one deleted template a
# --using=git build can be checked for rendering only what they affect.
#   test/smoke_site.sh ./acc
set -euo pipefail

acc="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
site="$work/smoke sajt å"
public="$site/public"

cp -R "$(dirname "$0")/smoke_site" "$site"
rm -rf "$public" "$site/.acc"
git -C "$site" init -q
git -C "$site" add .
git -C "$site" -c user.email=smoke@example.com -c user.name=smoke commit -qm site

failed=0
expect() {
  local file="$public/$1" text="$2"
  if [ ! -f "$file" ]; then
    echo "missing: $1"
    failed=1
  elif ! grep -qF -- "$text" "$file"; then
    echo "$1 does not contain: $text"
    failed=1
  fi
}

"$acc" build "$site"

expect assets/css/main.css "margin: 0"
expect index.html "<title>Smoke</title>"
expect index.html "<p>Hej</p>"
expect index.html '<a href="/posts/second.html">Second post</a>'
expect posts/first.html "<h1>First post</h1>"
expect posts/first.html "<p>/posts/first</p>"
expect posts/second.html "<h1>Second post</h1>"
expect about.html "<title>SMOKE</title>"
expect about.html '<nav><a href="/posts/first.html">First post</a><a href="/posts/second.html">Second post</a></nav>'
expect about.html "<p>/about</p>"
expect about.html "<p>2 posts: First post, Second post</p>"
expect about.html '</title><meta name="description" content="First">'
expect hej.html "<p>Hej</p>"

# Pages are rendered for what they read, Liquid and Mustache alike, so
# about.html, which does not read the greeting, keeps the marker written
# over it, and index.html, which does, is rendered again. The posts template
# takes both its pages with it.
printf 'greeting: Hallå\n' > "$site/content/sv/general.yaml"
rm "$site/src/posts/{posts[slug]}.mustache"
printf 'not rendered again' > "$public/about.html"

"$acc" build --using=git "$site"

expect hej.html "<p>Hallå</p>"
expect index.html "<p>Hallå</p>"
expect about.html "not rendered again"
for page in posts/first.html posts/second.html; do
  if [ -e "$public/$page" ]; then
    echo "$page was not removed with its template"
    failed=1
  fi
done

# No template reads the tagline, only the script run over about.html. So
# that page alone is rendered again, and the script run over it once more.
git -C "$site" add -A
git -C "$site" -c user.email=smoke@example.com -c user.name=smoke commit -qm changed
printf 'tagline: Second\n' > "$site/content/brand.yaml"
printf 'not rendered again' > "$public/hej.html"

"$acc" build --using=git "$site"

expect about.html "<p>/about</p>"
expect about.html '</title><meta name="description" content="Second">'
expect hej.html "not rendered again"

# An output directory whose id is not the cache's holds some other build, so
# the same change renders everything.
printf 'not the id of the cache' > "$public.build-id"

"$acc" build --using=git "$site"

expect about.html "<p>/about</p>"
expect hej.html "<p>Hallå</p>"

# With the ids agreeing again the next build is selective, and public.build-id
# is an untracked file that does not count as a change.
printf 'not rendered again' > "$public/hej.html"

"$acc" build --using=git "$site"

expect hej.html "not rendered again"

# A build that does not save the cache leaves nothing to continue from.
"$acc" build --using=git --no-cache "$site"
"$acc" build --using=mtime "$site"

expect about.html "<p>/about</p>"
expect hej.html "<p>Hallå</p>"

# An output file that is also in a release is replaced, not written through.
ln "$public/hej.html" "$work/released.html"
chmod a-w "$work/released.html"
printf 'greeting: Hejsan\n' > "$site/content/sv/general.yaml"

"$acc" build "$site"

expect hej.html "<p>Hejsan</p>"
if ! grep -qF "<p>Hallå</p>" "$work/released.html"; then
  echo "the build changed a file hardlinked to its output"
  failed=1
fi
if [ -n "$(find "$public" -name '*.tmp')" ]; then
  echo "temporary files were left in the output"
  failed=1
fi

if "$acc" build --output sideways "$site" 2> "$work/error"; then
  echo "an unknown --output was accepted"
  failed=1
elif ! grep -q "expected rename or overwrite" "$work/error"; then
  echo "an unknown --output did not name the valid ones"
  failed=1
fi

if "$acc" build --log loud "$site" 2> "$work/error"; then
  echo "an unknown --log was accepted"
  failed=1
elif ! grep -q "Invalid --log loud: expected all, debug, info, warning, error, fatal or silent" "$work/error"; then
  echo "an unknown --log did not name the valid ones"
  failed=1
fi

if "$acc" run nosuch --log silent "$site" 2> "$work/error"; then
  echo "acc run accepted an unknown workflow"
  failed=1
elif ! grep -q "Workflow 'nosuch' not found in config" "$work/error"; then
  echo "acc run did not say that the workflow is unknown"
  failed=1
fi

if [ "$failed" -ne 0 ]; then
  exit 1
fi
echo "smoke site built as expected"
