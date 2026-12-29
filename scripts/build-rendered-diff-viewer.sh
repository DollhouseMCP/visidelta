#!/usr/bin/env bash

set -euo pipefail

BASE_REF="${1:-origin/main}"
OUT_DIR="${2:-/tmp/visidelta}"
MODE="${3:-build}"
TARGET_REPO="${4:-.}"
PORT="${PORT:-4310}"

REPO_ROOT="$(git -C "$TARGET_REPO" rev-parse --show-toplevel)"
TMP_ROOT="$(mktemp -d /tmp/rsd.XXXXXX)"
MAIN_SRC="$TMP_ROOT/base-src"
OLD_DIR="$OUT_DIR/old"
NEW_DIR="$OUT_DIR/new"
ROUTES_FILE="$OUT_DIR/routes.json"
DIFF_DIR="$OUT_DIR/diffs"

cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$MAIN_SRC" "$OUT_DIR"
rm -rf "$OLD_DIR" "$NEW_DIR" "$DIFF_DIR"
mkdir -p "$OLD_DIR" "$NEW_DIR" "$DIFF_DIR"
# Docker images may run as a different UID than the host user.
# Keep output dirs writable for containerized static-site builds.
chmod -R a+rwx "$OLD_DIR" "$NEW_DIR"

echo "Exporting base ref '$BASE_REF' from $REPO_ROOT ..."
git -C "$REPO_ROOT" archive --format=tar "$BASE_REF" | tar -xf - -C "$MAIN_SRC"

build_with_default_jekyll() {
  local src_dir="$1"
  local dest_dir="$2"
  local label="$3"
  local baseurl="$4"
  local host_uid host_gid
  host_uid="$(id -u)"
  host_gid="$(id -g)"

  if [[ -f "$src_dir/Gemfile" ]]; then
    # A Gemfile means the site pins its own toolchain (github-pages gem,
    # plugins, ...). The jekyll/jekyll:pages image never runs bundle install,
    # so jekyll's plugin manager dies with Bundler::GemNotFound (issue #10).
    # Build with a plain ruby image + bundler instead, which honors any
    # Gemfile.lock. PAGES_REPO_NWO keeps jekyll-github-metadata working on
    # exported trees that have no .git directory.
    echo "Building $label site with ruby:3.1 + bundler (Gemfile detected) ..."
    # The source is mounted read-only and copied inside the container so
    # bundle install can never create or update a (root-owned) Gemfile.lock
    # in the caller's checkout.
    docker run --rm \
      -e HOST_UID="$host_uid" \
      -e HOST_GID="$host_gid" \
      -e BASEURL="$baseurl" \
      -e BUNDLE_PATH=/tmp/bundle \
      -e JEKYLL_ENV="${JEKYLL_ENV:-production}" \
      -e PAGES_REPO_NWO="${PAGES_REPO_NWO:-${GITHUB_REPOSITORY:-}}" \
      -v "$src_dir":/srv/jekyll:ro \
      -v "$dest_dir":/out \
      ruby:3.1 \
      bash -c 'set -euo pipefail
        # chown from an EXIT trap so a failed build cannot strand root-owned
        # partial output that breaks the next local run'"'"'s cleanup.
        trap "chown -R \"$HOST_UID:$HOST_GID\" /out || true" EXIT
        mkdir -p /tmp/src
        tar -C /srv/jekyll --exclude=.git --exclude=node_modules --exclude=./vendor/bundle -cf - . | tar -xf - -C /tmp/src
        cd /tmp/src
        bundle install --quiet
        bundle exec jekyll build --source /tmp/src --destination /out --baseurl "$BASEURL" >/dev/null'
  else
    echo "Building $label site with jekyll/jekyll:pages ..."
    docker run --rm \
      -e HOST_UID="$host_uid" \
      -e HOST_GID="$host_gid" \
      -v "$src_dir":/srv/jekyll \
      -v "$dest_dir":/out \
      jekyll/jekyll:pages \
      sh -lc "jekyll build --source /srv/jekyll --destination /out --baseurl '$baseurl' --verbose >/dev/null && chown -R \"\$HOST_UID:\$HOST_GID\" /out"
  fi
}

build_with_cmd() {
  local src_dir="$1"
  local dest_dir="$2"
  local label="$3"
  local baseurl="$4"
  local cmd="$5"

  echo "Building $label site with custom command ..."
  (
    cd "$src_dir"
    SRC_DIR="$src_dir" DEST_DIR="$dest_dir" BASEURL="$baseurl" sh -lc "$cmd"
  )
}

build_site() {
  local src_dir="$1"
  local dest_dir="$2"
  local label="$3"
  local baseurl="$4"
  local cmd_override="$5"

  if [[ -n "$cmd_override" ]]; then
    build_with_cmd "$src_dir" "$dest_dir" "$label" "$baseurl" "$cmd_override"
  else
    build_with_default_jekyll "$src_dir" "$dest_dir" "$label" "$baseurl"
  fi
}

# A build that produced no HTML is a failed build. Fail the run instead of
# publishing a hollow viewer whose every route 404s (issue #10) — a red check
# is honest; a green check with a dead preview is not. HTML detection is
# case-insensitive (*.htm, *.HTML, ...); a CUSTOM build command that emitted
# files but no *.htm* names (extensionless output, non-HTML site) gets a
# warning instead of a failure, since its output shape is user-owned.
assert_built() {
  local dest_dir="$1"
  local label="$2"
  local custom_cmd="$3"
  if [[ -n "$(find "$dest_dir" -type f -iname '*.htm*' -print -quit 2>/dev/null)" ]]; then
    return 0
  fi
  if [[ -n "$custom_cmd" && -n "$(find "$dest_dir" -type f -print -quit 2>/dev/null)" ]]; then
    echo "WARNING: $label site build (custom command) produced no *.htm* files; assuming extensionless or non-HTML output is intentional." >&2
    return 0
  fi
  echo "ERROR: $label site build produced no HTML in $dest_dir; refusing to publish an empty viewer." >&2
  exit 1
}

build_site "$MAIN_SRC" "$OLD_DIR" "base" "/old" "${BUILD_OLD_CMD:-}"
assert_built "$OLD_DIR" "base" "${BUILD_OLD_CMD:-}"
build_site "$REPO_ROOT" "$NEW_DIR" "current" "/new" "${BUILD_NEW_CMD:-${BUILD_OLD_CMD:-}}"
assert_built "$NEW_DIR" "current" "${BUILD_NEW_CMD:-${BUILD_OLD_CMD:-}}"

rewrite_prefixed_links_relative() {
  local site_dir="$1"
  local segment="$2"
  local needle="/${segment}/"

  # BSD grep's -Z does not terminate filenames with NUL. --null works on both.
  while IFS= read -r -d '' html_file; do
    local dir rel prefix count i
    dir="$(dirname "$html_file")"
    if [[ "$dir" == "$site_dir" ]]; then
      prefix="./"
    else
      rel="${dir#"$site_dir"/}"
      count="$(awk -F'/' '{print NF}' <<<"$rel")"
      prefix=""
      for ((i = 0; i < count; i += 1)); do
        prefix+="../"
      done
    fi
    NEEDLE="$needle" REPL="$prefix" perl -0pi -e 's{(?<![\w./-])\Q$ENV{NEEDLE}\E}{$ENV{REPL}}g;' "$html_file"
  done < <(grep -rIl --null -- "$needle" "$site_dir")
}

# Hosted previews often live under nested paths. Convert absolute /old/... and
# /new/... links to page-relative links so CSS and assets resolve correctly.
rewrite_prefixed_links_relative "$OLD_DIR" "old"
rewrite_prefixed_links_relative "$NEW_DIR" "new"

fm_permalink_in() {
  # Print the front-matter permalink of a file inside one source tree.
  # Quoted values take everything inside the quotes; unquoted values are
  # stripped of inline YAML comments (whitespace + #) and trailing space.
  local root="$1"
  local path="$2"
  [[ -f "$root/$path" ]] || return 0
  awk -v sq="'" '
    { sub(/\r$/, "") }  # CRLF files: Jekyll accepts ---\r delimiters; so must we
    NR==1 && $0!="---" { exit }
    NR>1 && $0=="---" { exit }
    index($0, "permalink:")==1 {
      sub("permalink:", "")
      gsub(/^[ \t]+/, "")
      q = substr($0, 1, 1)
      if (q == sq) {
        # Single-quoted YAML scalar: '' is an escaped quote.
        s = substr($0, 2); out = ""
        while (1) {
          i = index(s, sq)
          if (i == 0) { out = out s; break }
          if (substr(s, i + 1, 1) == sq) {
            out = out substr(s, 1, i - 1) sq
            s = substr(s, i + 2)
          } else {
            out = out substr(s, 1, i - 1)
            break
          }
        }
        print out
        exit
      }
      if (q == "\"") {
        # Double-quoted YAML scalar: backslash escapes; find the first
        # quote preceded by an even number of backslashes.
        s = substr($0, 2); out = ""
        while (1) {
          i = index(s, "\"")
          if (i == 0) { out = out s; break }
          j = i - 1; nb = 0
          while (j >= 1 && substr(s, j, 1) == "\\") { nb += 1; j -= 1 }
          if (nb % 2 == 1) {
            out = out substr(s, 1, i)
            s = substr(s, i + 1)
          } else {
            out = out substr(s, 1, i - 1)
            break
          }
        }
        gsub(/\\"/, "\"", out)
        gsub(/\\\\/, "\\", out)
        print out
        exit
      }
      sub(/[ \t]+#.*$/, "")
      gsub(/[ \t\r]+$/, "")
      print
      exit
    }
  ' "$root/$path"
}

route_for_markdown() {
  # Route for one SIDE of the comparison: the preferred tree's permalink
  # wins, so a permalink that changed between base and current maps each
  # frame to its own real route. Falls back to the other tree for files
  # that do not exist on this side, then to plain file-path mapping.
  local path="$1"
  local prefer_root="${2:-$REPO_ROOT}"
  local fallback_root="${3:-$MAIN_SRC}"

  # Only consult the other tree when the preferred file is ABSENT. A file
  # that exists with no permalink means "no permalink on this side" — e.g.
  # base about.md renders at /about/ while the branch adds permalink:
  # /company/; the old frame must keep /about/, not inherit /company/.
  local permalink=""
  if [[ -f "$prefer_root/$path" ]]; then
    permalink="$(fm_permalink_in "$prefer_root" "$path")"
  elif [[ -f "$fallback_root/$path" ]]; then
    permalink="$(fm_permalink_in "$fallback_root" "$path")"
  fi
  # Placeholder permalinks (/blog/:title/) can't be resolved without running
  # Jekyll's URL expansion; fall back to file-path mapping for those.
  if [[ -n "$permalink" && "$permalink" != *:* ]]; then
    printf "/%s" "${permalink#/}"
    return 0
  fi

  if [[ "$path" == "index.md" ]]; then
    printf "/"
  elif [[ "$path" == */index.md ]]; then
    local dir="${path%/index.md}"
    printf "/%s/" "$dir"
  else
    local no_ext="${path%.md}"
    printf "/%s/" "$no_ext"
  fi
}

EXCLUDE_GLOBS=(README.md LICENSE LICENSING.md 'docs/*' 'scripts/*' '.github/*' '_includes/*' '_layouts/*' '_data/*')
if [[ -n "${EXTRA_EXCLUDE_GLOBS:-}" ]]; then
  # shellcheck disable=SC2206
  EXCLUDE_GLOBS+=( ${EXTRA_EXCLUDE_GLOBS} )
fi

is_excluded() {
  local file="$1"
  for glob in "${EXCLUDE_GLOBS[@]}"; do
    # shellcheck disable=SC2053
    if [[ "$file" == $glob ]]; then
      return 0
    fi
  done
  return 1
}

CHANGED_MD=()
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  if is_excluded "$line"; then
    continue
  fi
  CHANGED_MD+=("$line")
done < <(git -C "$REPO_ROOT" diff --name-only "$BASE_REF"...HEAD -- "*.md" | sort -u)

if [[ "${#CHANGED_MD[@]}" -eq 0 ]]; then
  CHANGED_MD=("index.md")
fi

{
  printf "[\n"
  for i in "${!CHANGED_MD[@]}"; do
    file="${CHANGED_MD[$i]}"
    new_route="$(route_for_markdown "$file" "$REPO_ROOT" "$MAIN_SRC")"
    old_route="$(route_for_markdown "$file" "$MAIN_SRC" "$REPO_ROOT")"
    route="$new_route"
    id="$(printf "p%03d" $((i + 1)))"
    add_file="$DIFF_DIR/$id.add.txt"
    del_file="$DIFF_DIR/$id.del.txt"
    : >"$add_file"
    : >"$del_file"
    while IFS= read -r dline; do
      case "$dline" in
        "+++"*|"---"*|"@@"*)
          continue
          ;;
        "+"*)
          content="${dline#+}"
          [[ -n "${content// }" ]] && printf "%s\n" "$content" >>"$add_file"
          ;;
        "-"*)
          content="${dline#-}"
          [[ -n "${content// }" ]] && printf "%s\n" "$content" >>"$del_file"
          ;;
      esac
    done < <(git -C "$REPO_ROOT" diff --unified=0 "$BASE_REF"...HEAD -- "$file")
    awk '!seen[$0]++' "$add_file" >"$add_file.tmp" && mv "$add_file.tmp" "$add_file"
    awk '!seen[$0]++' "$del_file" >"$del_file.tmp" && mv "$del_file.tmp" "$del_file"
    comma=","
    if [[ "$i" -eq $(( ${#CHANGED_MD[@]} - 1 )) ]]; then
      comma=""
    fi
    printf "  {\"id\":\"%s\",\"file\":\"%s\",\"route\":\"%s\",\"old_route\":\"%s\",\"new_route\":\"%s\"}%s\n" "$id" "$file" "$route" "$old_route" "$new_route" "$comma"
  done
  printf "]\n"
} >"$ROUTES_FILE"

cat >"$OUT_DIR/index.html" <<'HTML'
<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>VisiDelta</title>
    <style>
      body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 1.25rem; color: #111827; }
      h1 { margin: 0 0 0.5rem; }
      p { margin: 0 0 1rem; color: #374151; }
      table { border-collapse: collapse; width: 100%; max-width: 70rem; }
      th, td { border-bottom: 1px solid #e5e7eb; padding: 0.55rem; text-align: left; font-size: 0.95rem; }
      th { font-size: 0.8rem; text-transform: uppercase; letter-spacing: 0.04em; color: #6b7280; }
      a { color: #1d4ed8; text-decoration: none; margin-right: 0.65rem; }
      a:hover { text-decoration: underline; }
      code { background: #f3f4f6; padding: 0.08rem 0.28rem; border-radius: 0.25rem; }
    </style>
  </head>
  <body>
    <h1>VisiDelta</h1>
    <p>Compare <code>old</code> (base) vs <code>new</code> (current branch) as rendered pages.</p>
    <table>
      <thead>
        <tr>
          <th>Source file</th>
          <th>Route</th>
          <th>Links</th>
        </tr>
      </thead>
      <tbody id="rows"></tbody>
    </table>
    <script>
      fetch("./routes.json")
        .then((r) => r.json())
        .then((items) => {
          const tbody = document.getElementById("rows");
          for (const item of items) {
            const tr = document.createElement("tr");
            tr.innerHTML = `
              <td><code>${item.file}</code></td>
              <td><code>${item.route}</code></td>
              <td>
                <a href="./viewer.html?path=${encodeURIComponent(item.route)}" target="_blank" rel="noopener">Compare</a>
                <a href="./old${item.old_route || item.route}" target="_blank" rel="noopener">Old</a>
                <a href="./new${item.new_route || item.route}" target="_blank" rel="noopener">New</a>
              </td>
            `;
            tbody.appendChild(tr);
          }
        });
    </script>
  </body>
</html>
HTML

cat >"$OUT_DIR/viewer.html" <<'HTML'
<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1" />
    <title>Rendered Page Compare</title>
    <style>
      :root { --line: #d1d5db; --bg: #f8fafc; --panel: #ffffff; --text: #111827; --muted: #4b5563; --accent: #1d4ed8; }
      * { box-sizing: border-box; }
      body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; color: var(--text); background: var(--bg); }
      .app { display: grid; grid-template-columns: 18rem minmax(0, 1fr); height: 100vh; }
      .sidebar { border-right: 1px solid var(--line); background: var(--panel); padding: 0.8rem 0.7rem; overflow: auto; }
      .sidebar h1 { margin: 0 0 0.35rem; font-size: 1.02rem; }
      .sidebar p { margin: 0 0 0.7rem; font-size: 0.85rem; color: var(--muted); }
      .route-list { display: grid; gap: 0.35rem; }
      .route-item { width: 100%; border: 1px solid var(--line); background: #fff; border-radius: 0.35rem; text-align: left; padding: 0.45rem 0.5rem; cursor: pointer; }
      .route-item strong { display: block; font-size: 0.82rem; color: var(--text); line-height: 1.25; }
      .route-item span { display: block; margin-top: 0.14rem; font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace; font-size: 0.76rem; color: var(--muted); }
      .route-item.active { border-color: var(--accent); box-shadow: inset 0 0 0 1px var(--accent); background: #eff6ff; }
      .sidebar-links { margin-top: 0.75rem; border-top: 1px solid var(--line); padding-top: 0.6rem; font-size: 0.83rem; }
      .sidebar-links a { color: var(--accent); text-decoration: none; }
      .sidebar-links a:hover { text-decoration: underline; }
      .compare { min-width: 0; min-height: 0; display: flex; flex-direction: column; }
      .bar { display: flex; flex-wrap: wrap; gap: 0.5rem; align-items: center; padding: 0.65rem 0.8rem; border-bottom: 1px solid var(--line); background: #fff; position: sticky; top: 0; z-index: 2; }
      .bar strong { margin-right: 0.4rem; }
      .bar code { background: #eef2ff; padding: 0.12rem 0.35rem; border-radius: 0.28rem; }
      .btn { border: 1px solid var(--line); border-radius: 0.35rem; background: #fff; color: var(--text); padding: 0.25rem 0.5rem; cursor: pointer; font-size: 0.9rem; text-decoration: none; }
      .btn[disabled] { opacity: 0.45; cursor: not-allowed; }
      .btn.active { background: #1d4ed8; color: #fff; border-color: #1d4ed8; }
      .btn.toggle-on { background: #1d4ed8; color: #fff; border-color: #1d4ed8; }
      .diff-meta { color: var(--muted); font-size: 0.84rem; white-space: nowrap; }
      .page-meta { color: var(--muted); font-size: 0.84rem; white-space: nowrap; }
      .hint { margin-left: auto; color: var(--muted); font-size: 0.86rem; }
      .stage { flex: 1 1 auto; display: grid; gap: 0; min-height: 0; grid-template-columns: minmax(0, 1fr); grid-template-rows: minmax(0, 1fr); }
      .stage.split { grid-template-columns: 1fr 1fr; }
      .stage, .pane { position: relative; }
      .pane { min-width: 0; min-height: 0; overflow: hidden; }
      iframe { display: block; width: 100%; height: 100%; min-height: 0; border: 0; background: #fff; }
      /* Keep both documents laid out at the same width for comparison. */
      .single-old .new-pane, .single-new .old-pane { position: absolute; inset: 0; visibility: hidden; }
      .highlights { position: absolute; inset: 0; overflow: hidden; pointer-events: none; }
      .highlights > div { position: absolute; box-shadow: inset 0 0 0 2px currentColor; }
      .rsd-add-hl { color: #059669; background: rgba(16, 185, 129, 0.2); }
      .rsd-del-hl { color: #dc2626; background: rgba(239, 68, 68, 0.2); }
      .rsd-move-hl { color: #d97706; background: rgba(245, 158, 11, 0.2); }
      .labels { display: grid; grid-template-columns: 1fr 1fr; border-bottom: 1px solid var(--line); background: #fff; font-size: 0.8rem; color: var(--muted); }
      .labels > div { padding: 0.35rem 0.55rem; border-right: 1px solid var(--line); }
      .labels > div:last-child { border-right: 0; }
      .labels.hidden { display: none; }
      @media (max-width: 72rem) {
        .app { grid-template-columns: 1fr; grid-template-rows: auto 1fr; }
        .sidebar { border-right: 0; border-bottom: 1px solid var(--line); max-height: 14rem; }
      }
    </style>
  </head>
  <body>
    <div class="app">
      <aside class="sidebar">
        <h1>Changed Pages</h1>
        <p>Click any page to view rendered old/new versions.</p>
        <nav id="routeList" class="route-list"></nav>
        <div class="sidebar-links">
          <a href="./index.html">Open Table View</a>
        </div>
      </aside>
      <section class="compare">
        <div class="bar">
          <strong>Route</strong> <code id="route"></code>
          <button class="btn" id="prevBtn" type="button" title="Previous page (Left Arrow)">Prev</button>
          <button class="btn" id="nextBtn" type="button" title="Next page (Right Arrow)">Next</button>
          <span class="page-meta" id="pageMeta">Page 0 of 0</span>
          <button class="btn active" id="splitBtn" type="button">Split</button>
          <button class="btn" id="oldBtn" type="button">Old only</button>
          <button class="btn" id="newBtn" type="button">New only</button>
          <button class="btn" id="highlightBtn" type="button">Highlight changes</button>
          <button class="btn toggle-on" id="addBtn" type="button">Additions</button>
          <button class="btn toggle-on" id="delBtn" type="button">Deletions</button>
          <button class="btn" id="moveBtn" type="button">Moved</button>
          <span class="diff-meta" id="diffMeta">+0 / -0 / ~0</span>
          <a class="btn" id="oldLink" target="_blank" rel="noopener">Open Old</a>
          <a class="btn" id="newLink" target="_blank" rel="noopener">Open New</a>
          <span class="hint">Tip: side-by-side first, then switch to single view.</span>
        </div>
        <div id="labels" class="labels">
          <div>Old (base)</div>
          <div>New (current branch)</div>
        </div>
        <div id="stage" class="stage split">
          <div class="pane old-pane">
            <iframe id="oldFrame" title="Old"></iframe>
            <div class="highlights" aria-hidden="true"></div>
          </div>
          <div class="pane new-pane">
            <iframe id="newFrame" title="New"></iframe>
            <div class="highlights" aria-hidden="true"></div>
          </div>
        </div>
      </section>
    </div>
    <script>
      const routeList = document.getElementById("routeList");
      const routeCode = document.getElementById("route");
      let oldFrame = document.getElementById("oldFrame");
      let newFrame = document.getElementById("newFrame");
      const oldLink = document.getElementById("oldLink");
      const newLink = document.getElementById("newLink");
      const prevBtn = document.getElementById("prevBtn");
      const nextBtn = document.getElementById("nextBtn");
      const pageMeta = document.getElementById("pageMeta");
      const stage = document.getElementById("stage");
      const labels = document.getElementById("labels");
      const splitBtn = document.getElementById("splitBtn");
      const oldBtn = document.getElementById("oldBtn");
      const newBtn = document.getElementById("newBtn");
      const highlightBtn = document.getElementById("highlightBtn");
      const addBtn = document.getElementById("addBtn");
      const delBtn = document.getElementById("delBtn");
      const moveBtn = document.getElementById("moveBtn");
      const diffMeta = document.getElementById("diffMeta");
      const allBtns = [splitBtn, oldBtn, newBtn];
      let pages = [];
      let currentRoute = "/";
      let highlightEnabled = false;
      let showAdds = true;
      let showDels = true;
      let showMoved = false;

      function currentIndex() {
        return pages.findIndex((p) => normalizeRoute(p.route) === currentRoute);
      }

      function refreshPageMeta() {
        if (!pages.length) {
          pageMeta.textContent = "Page 0 of 0";
          prevBtn.disabled = true;
          nextBtn.disabled = true;
          return;
        }
        const idx = currentIndex();
        const pageNum = idx >= 0 ? idx + 1 : 1;
        pageMeta.textContent = `Page ${pageNum} of ${pages.length}`;
        prevBtn.disabled = idx <= 0;
        nextBtn.disabled = idx < 0 || idx >= pages.length - 1;
      }

      function goRelative(delta) {
        const idx = currentIndex();
        if (idx < 0) return;
        const next = idx + delta;
        if (next < 0 || next >= pages.length) return;
        updateRoute(pages[next].route);
      }

      function normalizeRoute(path) {
        if (!path) return "/";
        const withLeading = path.startsWith("/") ? path : `/${path}`;
        if (withLeading.endsWith("/")) return withLeading;
        // File-style permalinks (/about.html) must NOT gain a trailing
        // slash — Jekyll emitted a file there, not a directory.
        const last = withLeading.split("/").pop();
        return last.includes(".") ? withLeading : `${withLeading}/`;
      }

      // Compare what the build actually rendered. Markdown diffs can be empty
      // for HTML, includes and data files, or differ from the displayed copy.
      function renderedBlocks(doc, side) {
        const root = new URL("./" + side + "/", location.href).href;
        function localPath(value) {
          if (!value || value.startsWith("#")) return value;
          try {
            const url = new URL(value, doc.baseURI).href;
            return url.startsWith(root) ? url.slice(root.length) : url;
          } catch {
            return value;
          }
        }

        const blocks = [];
        for (const el of [doc.body, ...doc.body.querySelectorAll("*")]) {
          if (el.matches("script, style, noscript, template, svg *")) continue;
          // Use direct text so a changed paragraph doesn't mark all its ancestors.
          const text = Array.from(el.childNodes)
            .filter(node => node.nodeType === Node.TEXT_NODE)
            .map(node => node.data).join(" ").replace(/\s+/g, " ").trim();
          const src = el.getAttribute("src");
          const href = el.getAttribute("href");
          const graphic = el.localName === "svg" ? el.innerHTML : null;
          if (!text && !src && !href && !graphic && !el.matches("input, button, video, canvas, hr")) continue;
          if (!el.getClientRects().length || doc.defaultView.getComputedStyle(el).visibility !== "visible") continue;
          const key = JSON.stringify([el.localName, text, localPath(src), localPath(href), graphic,
            el.getAttribute("alt"), el.getAttribute("value"), el.getAttribute("placeholder")]);
          blocks.push({ el, key });
        }
        return blocks;
      }

      function compareBlocks(oldBlocks, newBlocks) {
        const positions = new Map();
        const nextEqual = new Array(oldBlocks.length);
        for (let i = oldBlocks.length - 1; i >= 0; i--) {
          const key = oldBlocks[i].key;
          if (!positions.has(key)) positions.set(key, []);
          const indices = positions.get(key);
          nextEqual[i] = indices[indices.length - 1];
          indices.push(i);
          oldBlocks[i].kind = "del";
        }

        // Hunt–Szymanski LCS. Visit matches in descending order so one new
        // block cannot extend a subsequence that already includes it.
        const tails = [];
        let successors;
        for (let j = 0; j < newBlocks.length; j++) {
          const block = newBlocks[j];
          block.kind = "add";
          const matches = successors ?? positions.get(block.key) ?? [];
          successors = newBlocks[j + 1]?.key === block.key ? [] : null;
          let lastSlot = -1;
          for (const i of matches) {
            let lo = 0, hi = tails.length;
            while (lo < hi) {
              const mid = (lo + hi) >> 1;
              if (tails[mid].oldIndex < i) lo = mid + 1;
              else hi = mid;
            }
            if (tails[lo]?.oldIndex === i) continue;
            tails[lo] = { oldIndex: i, newIndex: j, previous: tails[lo - 1] };

            // For a repeated new key, only tails improved on this pass
            // can yield new improvements next time. Keep the first equal
            // old index after each such tail to avoid a quadratic run.
            if (successors && nextEqual[i] !== undefined) {
              if (lastSlot === lo) successors.pop();
              successors.push(nextEqual[i]);
              lastSlot = lo;
            }
          }
        }
        for (let pair = tails[tails.length - 1]; pair; pair = pair.previous) {
          oldBlocks[pair.oldIndex].kind = newBlocks[pair.newIndex].kind = "same";
        }

        // Pair only the remaining identical occurrences as moves.
        for (const block of newBlocks) {
          if (block.kind === "same") continue;
          const indices = positions.get(block.key);
          while (indices?.length) {
            const old = oldBlocks[indices.pop()];
            if (old.kind === "same") continue;
            old.kind = block.kind = "move";
            break;
          }
        }
        return {
          old: oldBlocks.filter(block => block.kind !== "same"),
          new: newBlocks.filter(block => block.kind !== "same")
        };
      }

      function establishesFixedContainingBlock(style) {
        return [style.transform, style.translate, style.rotate, style.scale, style.perspective,
          style.filter, style.backdropFilter].some(value => value && value !== "none") ||
          /layout|paint|strict|content/.test(style.contain) || style.contentVisibility === "auto" ||
          /transform|translate|rotate|scale|perspective|filter|contain/.test(style.willChange);
      }

      function clipBounds(el, viewport) {
        const bounds = { ...viewport };
        const doc = el.ownerDocument;
        const view = doc.defaultView;
        let position = view.getComputedStyle(el).position;
        for (let parent = el.parentElement; parent && parent !== doc.documentElement; parent = parent.parentElement) {
          const style = view.getComputedStyle(parent);
          if (style.display === "contents") continue;
          // Out-of-flow boxes escape clips between them and their containing
          // block. A fixed subtree can escape all the way to the viewport.
          if ((position === "fixed" || (position === "absolute" && style.position === "static")) &&
              !establishesFixedContainingBlock(style)) continue;
          position = style.position;
          if (style.display === "inline" || (style.overflowX === "visible" && style.overflowY === "visible")) continue;
          // With a visible root, body overflow applies to the viewport.
          if (parent === doc.body && view.getComputedStyle(doc.documentElement).overflow === "visible") continue;

          // The scrollport excludes borders and scrollbars. Convert its
          // client dimensions to viewport coordinates, including CSS scaling.
          const box = parent.getBoundingClientRect();
          if (style.overflowX !== "visible") {
            const scale = parent.offsetWidth ? box.width / parent.offsetWidth : 1;
            const left = box.left + parent.clientLeft * scale;
            bounds.left = Math.max(bounds.left, left);
            bounds.right = Math.min(bounds.right, left + parent.clientWidth * scale);
          }
          if (style.overflowY !== "visible") {
            const scale = parent.offsetHeight ? box.height / parent.offsetHeight : 1;
            const top = box.top + parent.clientTop * scale;
            bounds.top = Math.max(bounds.top, top);
            bounds.bottom = Math.min(bounds.bottom, top + parent.clientHeight * scale);
          }
        }
        return bounds;
      }

      // The borderless frame and its overlay share a viewport. Paint only
      // in the viewer, above the site's stacking contexts and outside its CSP.
      function paint(frame, blocks, kind, enabled) {
        const layer = frame.nextElementSibling;
        const { clientWidth, clientHeight } = frame;
        const viewport = { left: 0, top: 0, right: clientWidth, bottom: clientHeight };
        const markers = document.createDocumentFragment();
        for (const block of blocks) {
          if (block.kind === "move" ? !showMoved : !enabled) continue;
          let bounds;
          for (const rect of block.el.getClientRects()) {
            if (!rect.width || !rect.height || rect.bottom <= 0 || rect.right <= 0 ||
                rect.top >= clientHeight || rect.left >= clientWidth) continue;
            bounds ??= clipBounds(block.el, viewport);
            const left = Math.max(rect.left, bounds.left);
            const top = Math.max(rect.top, bounds.top);
            const width = Math.min(rect.right, bounds.right) - left;
            const height = Math.min(rect.bottom, bounds.bottom) - top;
            if (width <= 0 || height <= 0) continue;
            const marker = document.createElement("div");
            marker.className = "rsd-" + (block.kind || kind) + "-hl";
            marker.style.left = left + "px";
            marker.style.top = top + "px";
            marker.style.width = width + "px";
            marker.style.height = height + "px";
            markers.appendChild(marker);
          }
        }
        layer.replaceChildren(markers);
      }

      let changes = null;
      let pending = 0;
      let disconnect = () => {};

      function applyHighlights() {
        if (!highlightEnabled || !changes) {
          oldFrame.nextElementSibling.replaceChildren();
          newFrame.nextElementSibling.replaceChildren();
          return;
        }
        paint(oldFrame, changes.old, "del", showDels);
        paint(newFrame, changes.new, "add", showAdds);
      }

      function resetFrames() {
        disconnect();
        cancelAnimationFrame(pending);
        pending = 0;
        changes = null;
        applyHighlights();
        diffMeta.textContent = "Loading…";
      }

      // A fresh pair of frame elements identifies each sidebar navigation.
      // Redirects and links can change either document without changing src.
      function loadFrame(previous, src) {
        const frame = previous.cloneNode(false);
        frame.src = src;
        frame.addEventListener("load", connectFrames);
        previous.replaceWith(frame);
        return frame;
      }

      function connectFrames(event) {
        if (event.currentTarget !== oldFrame && event.currentTarget !== newFrame) return;
        resetFrames();
        const docs = [oldFrame.contentDocument, newFrame.contentDocument];
        if (docs.some(doc => !doc)) {
          diffMeta.textContent = "Highlights require same-origin pages";
          return;
        }
        if (docs.some(doc => !doc.body || doc.readyState !== "complete" || doc.URL === "about:blank")) return;

        function schedule() {
          if (pending) return;
          pending = requestAnimationFrame(() => {
            pending = 0;
            if (!changes) {
              changes = compareBlocks(renderedBlocks(docs[0], "old"), renderedBlocks(docs[1], "new"));
              const moved = changes.new.filter(block => block.kind === "move").length;
              diffMeta.textContent = "+" + (changes.new.length - moved) + " / -" +
                (changes.old.length - moved) + " / ~" + moved;
            }
            applyHighlights();
          });
        }

        function invalidate() {
          changes = null;
          schedule();
        }

        const mutations = new MutationObserver(invalidate);
        const sizes = new ResizeObserver(invalidate);
        for (const doc of docs) {
          mutations.observe(doc.body, { subtree: true, childList: true, characterData: true,
            attributes: true, attributeFilter: ["class", "style", "hidden", "src", "href", "alt", "value", "placeholder"] });
          sizes.observe(doc.body);
          doc.defaultView.addEventListener("resize", invalidate);
          doc.defaultView.addEventListener("scroll", schedule, true);
          doc.defaultView.addEventListener("pagehide", resetFrames);
          doc.addEventListener("load", invalidate, true);
        }
        disconnect = () => {
          mutations.disconnect();
          sizes.disconnect();
          for (const doc of docs) {
            doc.defaultView?.removeEventListener("resize", invalidate);
            doc.defaultView?.removeEventListener("scroll", schedule, true);
            doc.defaultView?.removeEventListener("pagehide", resetFrames);
            doc.removeEventListener("load", invalidate, true);
          }
          disconnect = () => {};
        };
        schedule();
      }

      function setToggle(btn, enabled) {
        btn.classList.toggle("toggle-on", enabled);
      }

      function updateRoute(route) {
        resetFrames();
        currentRoute = normalizeRoute(route);
        const currentPage = pages.find((p) => normalizeRoute(p.route) === currentRoute);
        // Each frame uses its own side's route so a permalink that changed
        // between base and current still renders on both sides.
        const oldRoute = normalizeRoute((currentPage && currentPage.old_route) || currentRoute);
        const newRoute = normalizeRoute((currentPage && currentPage.new_route) || currentRoute);
        const oldSrc = `./old${oldRoute}`;
        const newSrc = `./new${newRoute}`;
        routeCode.textContent = currentRoute;
        oldFrame = loadFrame(oldFrame, oldSrc);
        newFrame = loadFrame(newFrame, newSrc);
        oldLink.href = oldSrc;
        newLink.href = newSrc;

        const url = new URL(window.location.href);
        url.searchParams.set("path", currentRoute);
        history.replaceState({}, "", url.toString());
        renderRouteList();
        refreshPageMeta();
      }

      function renderRouteList() {
        routeList.innerHTML = "";
        pages.forEach((item) => {
          const btn = document.createElement("button");
          btn.type = "button";
          btn.className = `route-item${normalizeRoute(item.route) === currentRoute ? " active" : ""}`;
          btn.innerHTML = `<strong>${item.file}</strong><span>${item.route}</span>`;
          btn.addEventListener("click", () => updateRoute(item.route));
          routeList.appendChild(btn);
        });
      }

      function setMode(mode) {
        stage.className = "stage";
        labels.className = "labels";
        allBtns.forEach((b) => b.classList.remove("active"));
        if (mode === "split") {
          stage.classList.add("split");
          splitBtn.classList.add("active");
          return;
        }
        labels.classList.add("hidden");
        if (mode === "old") {
          stage.classList.add("single-old");
          oldBtn.classList.add("active");
          return;
        }
        stage.classList.add("single-new");
        newBtn.classList.add("active");
      }

      splitBtn.addEventListener("click", () => setMode("split"));
      oldBtn.addEventListener("click", () => setMode("old"));
      newBtn.addEventListener("click", () => setMode("new"));
      highlightBtn.addEventListener("click", () => {
        highlightEnabled = !highlightEnabled;
        setToggle(highlightBtn, highlightEnabled);
        applyHighlights();
      });
      addBtn.addEventListener("click", () => {
        showAdds = !showAdds;
        setToggle(addBtn, showAdds);
        applyHighlights();
      });
      delBtn.addEventListener("click", () => {
        showDels = !showDels;
        setToggle(delBtn, showDels);
        applyHighlights();
      });
      moveBtn.addEventListener("click", () => {
        showMoved = !showMoved;
        setToggle(moveBtn, showMoved);
        applyHighlights();
      });
      prevBtn.addEventListener("click", () => goRelative(-1));
      nextBtn.addEventListener("click", () => goRelative(1));
      window.addEventListener("keydown", (event) => {
        if (event.defaultPrevented) return;
        if (event.altKey || event.ctrlKey || event.metaKey) return;
        const targetTag = (event.target && event.target.tagName) ? event.target.tagName.toLowerCase() : "";
        if (targetTag === "input" || targetTag === "textarea" || targetTag === "select") return;
        if (event.key === "ArrowLeft") {
          goRelative(-1);
        } else if (event.key === "ArrowRight") {
          goRelative(1);
        }
      });

      fetch("./routes.json")
        .then((r) => r.json())
        .then((items) => {
          pages = items;
          const params = new URLSearchParams(window.location.search);
          const requested = normalizeRoute(params.get("path") || "/");
          const known = pages.some((p) => normalizeRoute(p.route) === requested);
          const fallback = pages.length ? normalizeRoute(pages[0].route) : "/";
          updateRoute(known ? requested : fallback);
        });
    </script>
  </body>
</html>
HTML

echo
echo "VisiDelta output generated at: $OUT_DIR"
echo "Base ref: $BASE_REF"
echo "Target repo: $REPO_ROOT"
echo "Changed markdown pages: ${#CHANGED_MD[@]}"
echo

if [[ "$MODE" == "serve" ]]; then
  echo "Starting viewer on http://127.0.0.1:$PORT ..."
  exec python3 -m http.server "$PORT" --directory "$OUT_DIR"
fi

echo "To serve manually:"
echo "  python3 -m http.server $PORT --directory $OUT_DIR"
