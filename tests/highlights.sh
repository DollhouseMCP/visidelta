#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d /tmp/visidelta-highlights.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT
OUT_DIR="$TMP_DIR/out"
git init -q -b main "$TMP_DIR/site"
cd "$TMP_DIR/site"
git config user.name visidelta-ci
git config user.email visidelta-ci@example.com

# HTML-only homepage replacement. Like website#47, the generated p001
# source diffs exist but are empty.
mkdir -p public/about _includes
echo '<!doctype html><img src="/old/logo.svg"><button>No</button><a href="https://example.org/old/">External</a>' > public/about/index.html
cat > public/index.html <<'HTML'
<!doctype html>
<meta http-equiv="Content-Security-Policy" content="default-src 'self'; style-src 'self'">
<link rel="stylesheet" href="/old/site.css">
<header>Gone</header>
<p>We now offer ten seats in the basic plan.</p>
<div>Moved</div><div>Same</div><div>Same</div>
<img src="/old/logo.svg" alt="Logo">
<a href="/old/help/">Help</a>
<div hidden>Ignore this</div>
HTML
echo 'header, h1 { position: relative; z-index: 2147483647; background: black; color: white; } footer { margin-top: 150vh }' > public/site.css
echo '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24"></svg>' > public/logo.svg
git add .
git commit -qm base

cat > public/index.html <<'HTML'
<!doctype html>
<meta http-equiv="Content-Security-Policy" content="default-src 'self'">
<link rel="stylesheet" href="/new/site.css">
<main><h1>New</h1>
<p>We now offer six seats in the basic plan.</p>
<div>Same</div><div>Same</div><div>Moved</div>
<img src="/new/logo.svg" alt="Logo">
<a href="/new/help/">Help</a>
<footer>More</footer></main>
HTML
echo '<!doctype html><img src="/new/logo.svg"><button>Yes</button><a href="https://example.org/old/">External</a>' > public/info.html
echo 'New' > _includes/title.md
git add .
git commit -qm redesign

# shellcheck disable=SC2016
BUILD_OLD_CMD='cp -R public/. "$DEST_DIR"' \
  "$ROOT_DIR/scripts/visidelta.sh" HEAD~1 "$OUT_DIR" build .
test ! -s "$OUT_DIR/diffs/p001.add.txt"
test ! -s "$OUT_DIR/diffs/p001.del.txt"
grep -q '"file":"index.md"' "$OUT_DIR/routes.json"
grep -Fq 'src="../logo.svg"' "$OUT_DIR/old/about/index.html"
grep -Fq 'src="./logo.svg"' "$OUT_DIR/new/info.html"
grep -Fq 'href="https://example.org/old/"' "$OUT_DIR/old/about/index.html"

# Add a route as downstream preview workflows do, with different permalinks
# on each side and no matching diff files.
node "$ROOT_DIR/tests/highlights.cjs" "$OUT_DIR"

