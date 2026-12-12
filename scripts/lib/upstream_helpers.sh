#!/usr/bin/env bash
# ==============================================================================
# upstream_helpers.sh - Upstream formula fetching, metadata, patches, and deps
# ==============================================================================

if [ "${_NAL_LIB_UPSTREAM_LOADED:-0}" = "1" ]; then
  return 0
fi
_NAL_LIB_UPSTREAM_LOADED=1

_NAL_UPSTREAM_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${_NAL_UPSTREAM_LIB_DIR}/common.sh"

# Fetch and sanitize an upstream formula .rb file; prints resolved source URL.
# Usage: fetch_upstream_formula <name> <upstream_base> <dest>
fetch_upstream_formula() {
  local name="$1"
  local upstream_base="$2"
  local dest="$3"

  local first_char
  first_char=$(printf "%s" "${name:0:1}" | tr '[:upper:]' '[:lower:]')
  local lib_url="${upstream_base}/Formula/lib/${name}.rb"
  local sharded_url="${upstream_base}/Formula/${first_char}/${name}.rb"
  local root_url="${upstream_base}/Formula/${name}.rb"

  local tmp
  tmp=$(mktemp)
  local source_url=""
  if [[ "$name" == lib* ]] && curl -sSfL "$lib_url" -o "$tmp" 2>/dev/null; then
    source_url="$lib_url"
  elif curl -sSfL "$sharded_url" -o "$tmp" 2>/dev/null; then
    source_url="$sharded_url"
  elif curl -sSfL "$root_url" -o "$tmp" 2>/dev/null; then
    source_url="$root_url"
  else
    rm -f "$tmp"
    return 1
  fi

  if ! PYTHONPATH="${_NAL_UPSTREAM_LIB_DIR}${PYTHONPATH:+:${PYTHONPATH}}" python3 -B - "$tmp" "$dest" "$name" <<'PY'
import sys
from ruby_dsl import sanitize_upstream_formula

src_path, dst_path = sys.argv[1:3]
with open(src_path, "r", encoding="utf-8") as f:
    content = f.read()

sanitized = sanitize_upstream_formula(content, sys.argv[3])
with open(dst_path, "w", encoding="utf-8") as f:
    f.write(sanitized)
PY
  then
    rm -f "$tmp"
    return 1
  fi
  rm -f "$tmp"
  printf '%s\n' "$source_url"
  return 0
}

# List upstream versioned sibling formulas (<formula>@<ver>) sorted newest-first.
# Usage: list_versioned_candidates <formula> <upstream_raw_base> [meta_json]
list_versioned_candidates() {
  local formula="$1"
  local upstream_raw_base="$2"
  local meta_json="${3:-}"

  python3 - "$formula" "$upstream_raw_base" "$meta_json" <<'PY'
import json, os, re, sys, urllib.error, urllib.request

formula, raw_base, meta_raw = sys.argv[1:4]
pat = re.compile(r'^' + re.escape(formula) + r'@([0-9]+(?:\.[0-9]+)*)$')
candidates = set()

if meta_raw:
    try:
        data = json.loads(meta_raw)
        for item in data.get("versioned_formulae") or []:
            if pat.match(str(item)):
                candidates.add(str(item))
    except Exception:
        pass

if not candidates and raw_base.startswith("file://"):
    base_dir = raw_base[len("file://"):]
    first_char = formula[0].lower()
    search_dirs = [
        os.path.join(base_dir, "Formula", first_char),
        os.path.join(base_dir, "Formula"),
    ]
    if formula.startswith("lib"):
        search_dirs.insert(0, os.path.join(base_dir, "Formula", "lib"))
    for d in search_dirs:
        if os.path.isdir(d):
            for fname in os.listdir(d):
                if fname.endswith(".rb"):
                    stem = fname[:-3]
                    if pat.match(stem):
                        candidates.add(stem)

if not candidates:
    m_gh = re.match(r'^https://raw\.githubusercontent\.com/([^/]+/[^/]+)/([^/]+)$', raw_base.rstrip("/"))
    if m_gh:
        repo, ref = m_gh.group(1), m_gh.group(2)
        first_char = formula[0].lower()
        shards = ["lib", first_char] if formula.startswith("lib") else [first_char]
        headers = {"User-Agent": "homebrew-nal", "Accept": "application/vnd.github+json"}
        token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or os.environ.get("SYNC_PAT") or ""
        if token:
            headers["Authorization"] = f"Bearer {token}"
        for shard in shards:
            api_url = f"https://api.github.com/repos/{repo}/contents/Formula/{shard}?ref={ref}"
            try:
                req = urllib.request.Request(api_url, headers=headers)
                with urllib.request.urlopen(req, timeout=10) as resp:
                    entries = json.loads(resp.read().decode("utf-8"))
                if isinstance(entries, list):
                    for entry in entries:
                        fname = entry.get("name") or ""
                        if fname.endswith(".rb"):
                            stem = fname[:-3]
                            if pat.match(stem):
                                candidates.add(stem)
                if candidates:
                    break
            except urllib.error.HTTPError as e:
                if e.code != 404:
                    sys.stderr.write(f"Warning: GitHub API lookup failed ({e.code}) for {api_url}\n")
            except Exception as e:
                sys.stderr.write(f"Warning: GitHub API lookup error for {api_url}: {e}\n")

def ver_key(name):
    m = pat.match(name)
    if not m:
        return ()
    return tuple(int(p) for p in m.group(1).split("."))

for name in sorted(candidates, key=ver_key, reverse=True):
    print(name)
PY
}

# Extract formula metadata: prints "<version>|<revision>|<arm64_only>"
extract_formula_meta() {
  local rb_file="$1"
  python3 - "$rb_file" <<'PY'
import re, sys, urllib.parse

rb_path = sys.argv[1]
with open(rb_path, "r", encoding="utf-8") as f:
    lines = f.readlines()

ignore_indent = None
in_class = False
class_indent = None
version = ""
revision = 0
url = ""
url_tag = ""
in_url_stmt = False
requires_arm64 = False
has_on_intel = False

for raw_line in lines:
    stripped = raw_line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    indent_m = re.match(r'^([ \t]*)', raw_line)
    indent = indent_m.group(1) if indent_m else ""

    if not in_class:
        if re.match(r'^[ \t]*class\s+\S+\s*<\s*Formula\b', raw_line):
            in_class = True
            class_indent = indent
        continue

    if indent == class_indent and re.match(r'^[ \t]*end\b', raw_line):
        break

    if ignore_indent is not None:
        if indent == ignore_indent and re.match(r'^[ \t]*end\b', raw_line):
            ignore_indent = None
        continue

    if re.match(r'^[ \t]*def\s+', raw_line):
        if not re.search(r'\bend\s*$', stripped):
            ignore_indent = indent
        continue

    if re.match(r'^[ \t]*(?:head|bottle|livecheck|resource|fails_with|patch|test|on_linux|on_arm|caveats|service)\b.*\bdo(?:\s*\|[^|]*\|)?\s*(?:#.*)?$', raw_line):
        if not re.search(r'\bend\s*$', stripped):
            ignore_indent = indent
        continue

    if re.match(r'^[ \t]*on_intel\b', raw_line):
        has_on_intel = True

    if re.match(r'^[ \t]*depends_on\s+(?:arch:\s*:arm64|:arch\s*=>\s*:arm64)\b', raw_line):
        requires_arm64 = True

    m_ver = re.match(r'^[ \t]*version\s+["\']([^"\']+)["\']', raw_line)
    if m_ver and not version:
        version = m_ver.group(1)
        continue

    m_rev = re.match(r'^[ \t]*revision\s+(\d+)\b', raw_line)
    if m_rev and revision == 0:
        revision = int(m_rev.group(1))
        continue

    if in_url_stmt:
        if not url_tag:
            m_tag = re.search(r'\btag:\s*["\']([^"\']+)["\']', raw_line)
            if m_tag:
                url_tag = m_tag.group(1)
        code_part = re.sub(r'#.*$', '', raw_line).rstrip()
        if not code_part.endswith((",", "\\")):
            in_url_stmt = False
        continue

    m_url = re.match(r'^[ \t]*url\s+["\']([^"\']+)["\']', raw_line)
    if m_url and not url:
        url = m_url.group(1)
        m_tag = re.search(r'\btag:\s*["\']([^"\']+)["\']', raw_line)
        if m_tag:
            url_tag = m_tag.group(1)
        code_part = re.sub(r'#.*$', '', raw_line).rstrip()
        if code_part.endswith((",", "\\")):
            in_url_stmt = True
        continue

if not version and url:
    path = urllib.parse.urlparse(url).path
    basename = path.rstrip("/").split("/")[-1]
    stem = re.sub(r'(?:\.tar\.[a-z0-9]+|\.tgz|\.tbz2?|\.txz|\.zip|\.pem)$', '', basename, flags=re.IGNORECASE)
    stem = re.sub(r'[-.](?:src|sources|ga|release|orig)$', '', stem, flags=re.IGNORECASE)
    m = (
        re.search(r'(\d{4}-\d{2}-\d{2})$', stem)
        or re.search(r'(?:^|[-_])[vV]?(\d+(?:\.\d+)+(?:[-.]?(?:alpha|beta|rc|pre|post|p|pl|dev)\d*|[a-z])?)$', stem, re.IGNORECASE)
        or re.search(r'[a-zA-Z][vV]?(\d+(?:\.\d+)+[a-z]?)$', stem)
        or re.search(r'/v?(\d+(?:\.\d+)+(?:[-.]?(?:alpha|beta|rc|pre|post|p|pl|dev)\d*)?)(?:/|$)', path, re.IGNORECASE)
        or re.search(r'(?:^|[-_])[vV]?(\d+)$', stem)
    )
    if m:
        version = m.group(1)
    elif url_tag:
        m_t = re.search(r'[vV]?(\d+(?:\.\d+)+(?:[-.]?(?:alpha|beta|rc|pre|post|p|pl|dev)\d*)?)', url_tag, re.IGNORECASE)
        if m_t:
            version = m_t.group(1)

arm64_only = "true" if (requires_arm64 and not has_on_intel) else "false"
print(f"{version}|{revision}|{arm64_only}")
PY
}

# Resolve the newest Intel-compatible <formula>@<ver> sibling for an :arm64-only formula.
# Searches versioned candidates newest-first; on the first candidate that is not :arm64-only,
# moves the fetched temp file to <dest_rb> and prints "<candidate>|<source_url>|<ver>|<rev>".
# Usage: resolve_arm64_fallback_formula <base_formula> <upstream_raw_base> <upstream_api_base> <dest_rb>
resolve_arm64_fallback_formula() {
  local base_formula="$1"
  local upstream_raw_base="$2"
  local upstream_api_base="${3:-}"
  local dest_rb="$4"

  local meta_json="" candidates candidate candidate_meta candidate_arm64
  local candidate_ver candidate_rev tmp_fallback source_url

  if [ -n "$upstream_api_base" ]; then
    local cache_file=""
    if [ -n "${UPSTREAM_API_CACHE_DIR:-}" ] && [ -d "$UPSTREAM_API_CACHE_DIR" ]; then
      cache_file="${UPSTREAM_API_CACHE_DIR}/${base_formula}.json"
    fi
    if [ -n "$cache_file" ] && [ -f "$cache_file" ]; then
      meta_json=$(cat "$cache_file" 2>/dev/null || true)
    else
      meta_json=$(curl -sSfL --max-time 30 "${upstream_api_base}/${base_formula}.json" 2>/dev/null || true)
      if [ -n "$cache_file" ] && [ -n "$meta_json" ]; then
        printf '%s' "$meta_json" > "${cache_file}.tmp.$$" 2>/dev/null && mv -f "${cache_file}.tmp.$$" "$cache_file" 2>/dev/null || rm -f "${cache_file}.tmp.$$" 2>/dev/null || true
      fi
    fi
  fi
  candidates=$(list_versioned_candidates "$base_formula" "$upstream_raw_base" "$meta_json" || true)
  tmp_fallback=$(mktemp)

  for candidate in $candidates; do
    rm -f "$tmp_fallback"
    if ! source_url=$(fetch_upstream_formula "$candidate" "$upstream_raw_base" "$tmp_fallback"); then
      continue
    fi
    candidate_meta=$(extract_formula_meta "$tmp_fallback" || true)
    IFS='|' read -r candidate_ver candidate_rev candidate_arm64 <<< "$candidate_meta"
    if [[ "$candidate_arm64" == "false" ]]; then
      mv "$tmp_fallback" "$dest_rb"
      printf '%s|%s|%s|%s\n' "$candidate" "$source_url" "${candidate_ver:-}" "${candidate_rev:-0}"
      return 0
    fi
  done
  rm -f "$tmp_fallback"
  return 1
}

# Resolve macOS Intel runtime dependency names for a formula by combining:
#   1) DSL-extracted depends_on entries (extract_formula_deps, tap prefix stripped)
#   2) Upstream Homebrew API JSON .dependencies[] (catches dynamically generated/conditional
#      macOS runtime deps that static regex scanning can miss)
# Invalid names and the formula itself are excluded; output is sorted unique, one per line.
# Never fails when the API URL is unavailable/404 (falls back to DSL-extracted deps only).
# Usage: resolve_runtime_deps <formula_name> <rb_file> <upstream_api_base> [tap_name]
resolve_runtime_deps() {
  local formula_name="$1"
  local rb_file="$2"
  local upstream_api_base="${3:-}"
  local tap_name="${4:-}"

  local dsl_deps api_deps dep stripped
  if [ -n "$tap_name" ]; then
    dsl_deps=$(extract_formula_deps "$rb_file" --tap "$tap_name")
  else
    dsl_deps=$(extract_formula_deps "$rb_file")
  fi

  api_deps=""
  if [ -n "$upstream_api_base" ] && is_valid_formula_name "$formula_name"; then
    local api_json="" cache_file=""
    if [ -n "${UPSTREAM_API_CACHE_DIR:-}" ] && [ -d "$UPSTREAM_API_CACHE_DIR" ]; then
      cache_file="${UPSTREAM_API_CACHE_DIR}/${formula_name}.json"
    fi
    if [ -n "$cache_file" ] && [ -f "$cache_file" ]; then
      api_json=$(cat "$cache_file" 2>/dev/null || true)
    else
      api_json=$(curl -sSfL --max-time 30 "${upstream_api_base}/${formula_name}.json" 2>/dev/null || true)
      if [ -n "$cache_file" ] && [ -n "$api_json" ]; then
        printf '%s' "$api_json" > "${cache_file}.tmp.$$" 2>/dev/null && mv -f "${cache_file}.tmp.$$" "$cache_file" 2>/dev/null || rm -f "${cache_file}.tmp.$$" 2>/dev/null || true
      fi
    fi
    if [ -n "$api_json" ]; then
      # Homebrew generates top-level .dependencies on ARM64 macOS; prefer Intel
      # macOS variation lists when present so on_arm-only deps are excluded and
      # on_intel-only deps are included.
      api_deps=$(printf '%s' "$api_json" | jq -r '
        (
          .variations.tahoe.dependencies //
          .variations.sequoia.dependencies //
          .variations.sonoma.dependencies //
          .variations.ventura.dependencies //
          (
            .variations // {}
            | to_entries
            | map(select(
                (.key | startswith("arm64_") | not)
                and (.key | contains("linux") | not)
                and (.value.dependencies != null)
              ))
            | first
            | .value.dependencies
          ) //
          .dependencies
        )[]? // empty
      ' 2>/dev/null || true)
    fi
  fi

  {
    if [ -n "$dsl_deps" ]; then
      printf '%s\n' "$dsl_deps"
    fi
    if [ -n "$api_deps" ]; then
      printf '%s\n' "$api_deps"
    fi
  } | while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    stripped="$dep"
    if [ -n "$tap_name" ] && [ "${stripped#${tap_name}/}" != "$stripped" ]; then
      stripped="${stripped#${tap_name}/}"
    fi
    is_valid_formula_name "$stripped" || continue
    [ "$stripped" != "$formula_name" ] || continue
    printf '%s\n' "$stripped"
  done | sort -u
}

# Download any Patches/ files referenced outside on_linux/on_arm/head/test blocks and comments.
# Usage: fetch_referenced_patches <rb_file> <upstream_base> <patches_dir> [overwrite]
fetch_referenced_patches() {
  local rb_file="$1"
  local upstream_base="$2"
  local patches_dir="$3"
  local overwrite="${4:-true}"
  [ -f "$rb_file" ] || return 0

  local patch_files
  patch_files=$(PYTHONPATH="${_NAL_UPSTREAM_LIB_DIR}${PYTHONPATH:+:${PYTHONPATH}}" python3 -B - "$rb_file" <<'PY'
import re, sys
from ruby_dsl import iter_active_lines

with open(sys.argv[1], "r", encoding="utf-8") as f:
    lines = f.readlines()

found = set()
for line in iter_active_lines(lines):
    code = re.sub(r'\s+#.*$', '', line)
    for m in re.findall(r'Patches/[a-zA-Z0-9._+-]+(?:/[a-zA-Z0-9._+-]+)+', code):
        if ".." not in m.split("/"):
            found.add(m)

for item in sorted(found):
    print(item)
PY
)
  if [ -z "$patch_files" ]; then
    return 0
  fi

  mkdir -p "$patches_dir"
  local patch_rel
  for patch_rel in $patch_files; do
    local patch_sub="${patch_rel#Patches/}"
    local patch_dest="${patches_dir}/${patch_sub}"
    if ! python3 -c 'import os, sys; p = os.path.realpath(sys.argv[1]); b = os.path.realpath(sys.argv[2]); sys.exit(0 if p.startswith(b + os.sep) else 1)' "$patch_dest" "$patches_dir"; then
      echo "  [ERROR] Refusing suspicious patch path: $patch_rel" >&2
      return 1
    fi
    if [ "$overwrite" != "true" ] && [ -f "$patch_dest" ]; then
      continue
    fi
    local patch_url="${upstream_base}/${patch_rel}"
    echo "  [PATCH] Downloading referenced patch: $patch_rel"
    mkdir -p "$(dirname "$patch_dest")"
    local tmp_patch
    tmp_patch=$(mktemp)
    if curl -sSfL "$patch_url" -o "$tmp_patch"; then
      atomic_write_file "$tmp_patch" "$patch_dest"
      echo "  [PATCH] Saved $patch_dest"
    else
      rm -f "$tmp_patch"
      echo "  [ERROR] Failed to download patch from $patch_url" >&2
      return 1
    fi
  done
}

# Fetch stable version and revision from Homebrew API JSON; prints "<ver>|<rev>"
# Usage: resolve_upstream_api_version <formula_name> <api_base_url>
resolve_upstream_api_version() {
  local name="$1"
  local api_base="${2:-}"
  local ver=""
  local rev=0

  if [[ -n "$api_base" ]]; then
    local api_json
    api_json=$(curl -sSfL "${api_base}/${name}.json" 2>/dev/null || true)
    if [[ -n "$api_json" ]]; then
      ver=$(echo "$api_json" | jq -r '.versions.stable // empty' 2>/dev/null || true)
      rev=$(echo "$api_json" | jq -r '.revision // 0' 2>/dev/null || echo "0")
      rev=${rev:-0}
    fi
  fi

  printf '%s|%s\n' "$ver" "$rev"
}

# Atomically update an entry in .formula-versions.json
# Usage: update_formula_state <state_file> <name> <version> <revision> <sha256> [extra_flag_field]
update_formula_state() {
  local state_file="$1"
  local name="$2"
  local ver="$3"
  local rev="${4:-0}"
  local sha="$5"
  local extra_flag="${6:-}"
  local timestamp tmp_state

  if [[ ! "$rev" =~ ^[0-9]+$ ]]; then
    rev=0
  fi

  timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  tmp_state=$(mktemp)

  if jq --arg n "$name" \
     --arg v "$ver" \
     --argjson r "$rev" \
     --arg s "$sha" \
     --arg t "$timestamp" \
     --arg f "$extra_flag" \
     '.[$n] = ((.[$n] // {}) + {version: $v, revision: $r, sha256: $s, last_updated: $t} + (if $f != "" then {($f): true} else {} end))' \
     "$state_file" > "$tmp_state"; then
    atomic_write_file "$tmp_state" "$state_file"
  else
    rm -f "$tmp_state"
    return 1
  fi
}

# Extract macOS Intel formula dependency names outside on_linux/on_arm/head/test blocks and comments.
# Usage: extract_formula_deps <rb_file> [--include-build] [--tap TAP_NAME] [--strip-any-tap]
extract_formula_deps() {
  local rb_file="$1"
  shift
  local include_build="false"
  local tap_name=""
  local strip_any_tap="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --include-build)
        include_build="true"
        shift
        ;;
      --tap)
        [ $# -ge 2 ] || { echo "Error: --tap requires a value" >&2; return 1; }
        tap_name="$2"
        shift 2
        ;;
      --strip-any-tap)
        strip_any_tap="true"
        shift
        ;;
      *)
        shift
        ;;
    esac
  done

  [ -f "$rb_file" ] || return 0

  PYTHONPATH="${_NAL_UPSTREAM_LIB_DIR}${PYTHONPATH:+:${PYTHONPATH}}" python3 -B - "$rb_file" "$include_build" "$tap_name" "$strip_any_tap" <<'PY'
import re, sys
from ruby_dsl import iter_active_lines

rb_path, include_build_str, tap_name, strip_any_str = sys.argv[1:5]
include_build = include_build_str == "true"
strip_any = strip_any_str == "true"

with open(rb_path, "r", encoding="utf-8") as f:
    lines = f.readlines()

deps = set()
for line in iter_active_lines(lines):
    code_only = re.sub(r'#.*$', '', line)
    m_dep = re.match(r'^[ \t]*depends_on[ \t]+"([^"]+)"(.*)$', code_only)
    if not m_dep:
        continue
    dep_name, rest = m_dep.group(1), m_dep.group(2)

    if re.search(r'\bif\s+DevelopmentTools\.clang_build_version\s*<=\s*1500\b', code_only):
        continue

    if include_build:
        if re.search(r'=>.*:test\b', rest) and not re.search(r'=>.*:build\b', rest):
            continue
    else:
        if re.search(r'=>.*:(build|test)\b', rest):
            continue

    if strip_any and "/" in dep_name:
        dep_name = dep_name.split("/")[-1]
    elif tap_name and dep_name.startswith(tap_name + "/"):
        dep_name = dep_name[len(tap_name) + 1:]

    deps.add(dep_name)

for d in sorted(deps):
    print(d)
PY
}
