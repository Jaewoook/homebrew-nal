#!/usr/bin/env bash
# ==============================================================================
# sync_dependencies.sh - Resolve and register upstream runtime dependencies
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/upstream_helpers.sh
source "${SCRIPT_DIR}/lib/upstream_helpers.sh"

FORMULA_DIR="Formula"
PATCHES_DIR=""
STATE_FILE=".formula-versions.json"
UPSTREAM_BASE="${UPSTREAM_BASE:-https://raw.githubusercontent.com/Homebrew/homebrew-core/master}"
UPSTREAM_API_BASE="${UPSTREAM_API_BASE:-https://formulae.brew.sh/api/formula}"
TAP_NAME="jaewoook/nal"
MAX_DEPTH=0  # 0 = unlimited transitive depth (cycle detection via VISITED_FILE)
MAX_VISITS="${MAX_VISITS:-500}"  # 0 = unlimited visit count; safety ceiling for deep graphs

TARGETS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --formula-dir)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      FORMULA_DIR="$2"
      shift 2
      ;;
    --patches-dir)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      PATCHES_DIR="$2"
      shift 2
      ;;
    --state-file)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      STATE_FILE="$2"
      shift 2
      ;;
    --upstream-base)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      UPSTREAM_BASE="$2"
      shift 2
      ;;
    --upstream-api-base)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      UPSTREAM_API_BASE="$2"
      shift 2
      ;;
    --tap)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      TAP_NAME="$2"
      shift 2
      ;;
    --max-depth)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        echo "Error: --max-depth must be a non-negative integer (got '$2')" >&2
        exit 1
      fi
      MAX_DEPTH="$2"
      shift 2
      ;;
    --max-visits)
      [ $# -ge 2 ] || { echo "Error: $1 requires a value" >&2; exit 1; }
      if [[ ! "$2" =~ ^[0-9]+$ ]]; then
        echo "Error: --max-visits must be a non-negative integer (got '$2')" >&2
        exit 1
      fi
      MAX_VISITS="$2"
      shift 2
      ;;
    -h|--help)
      cat <<EOF
Usage: $(basename "$0") [options] formula1 [formula2 ...]

Options:
  --formula-dir DIR       Formula directory (default: Formula)
  --patches-dir DIR       Patches directory (default: <parent of Formula dir>/Patches)
  --state-file FILE       Formula versions state file (default: .formula-versions.json)
  --upstream-base URL     Base URL for upstream formulas
  --upstream-api-base URL Base URL for upstream formula JSON API
  --tap TAP_NAME          Tap name (default: jaewoook/nal)
  --max-depth N           Maximum transitive dependency depth (default: 0 = unlimited)
  --max-visits N          Maximum dependency nodes visited (default: 500; 0 = unlimited)
  -h, --help              Show this help message
EOF
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
    *)
      TARGETS+=("$1")
      shift
      ;;
  esac
done

if [ -z "$PATCHES_DIR" ]; then
  FORMULA_PARENT=$(dirname "$FORMULA_DIR")
  if [ "$FORMULA_PARENT" = "." ]; then
    PATCHES_DIR="Patches"
  else
    PATCHES_DIR="${FORMULA_PARENT}/Patches"
  fi
fi

if [ ${#TARGETS[@]} -eq 0 ]; then
  echo "No target formulas specified for dependency sync."
  exit 0
fi

mkdir -p "$FORMULA_DIR"
if [ ! -f "$STATE_FILE" ]; then
  echo "{}" > "$STATE_FILE"
fi

extract_runtime_deps() {
  resolve_runtime_deps "$1" "$2" "$UPSTREAM_API_BASE" "$TAP_NAME"
}

VISITED_FILE=$(mktemp)
FALLBACK_MAP_FILE=$(mktemp)
API_CACHE_DIR=$(mktemp -d)
export UPSTREAM_API_CACHE_DIR="$API_CACHE_DIR"
VISIT_COUNT=0
VISITS_TRUNCATED=0
trap 'rm -rf "$VISITED_FILE" "$FALLBACK_MAP_FILE" "$API_CACHE_DIR"' EXIT

register_dependency() {
  local dep="$1"
  local current_depth="$2"

  if [ "$VISITS_TRUNCATED" -eq 1 ]; then
    return 0
  fi

  if [ "$MAX_DEPTH" -gt 0 ] && [ "$current_depth" -gt "$MAX_DEPTH" ]; then
    return 0
  fi

  if ! is_valid_formula_name "$dep"; then
    echo "  [WARN] Invalid dependency name '$dep', skipping!" >&2
    return 0
  fi

  local prev_depth
  prev_depth=$(awk -v d="$dep" '$1 == d { print $2; exit }' "$VISITED_FILE" 2>/dev/null || true)
  if [ -n "$prev_depth" ] && [ "$prev_depth" -le "$current_depth" ]; then
    return 0
  fi

  case "$MAX_VISITS" in
    ''|*[!0-9]*) MAX_VISITS=500 ;;
  esac
  if [ "$MAX_VISITS" -gt 0 ] && [ "$VISIT_COUNT" -ge "$MAX_VISITS" ]; then
    echo "  [WARN] Reached MAX_VISITS ($MAX_VISITS); stopping further dependency expansion at '$dep'." >&2
    VISITS_TRUNCATED=1
    return 0
  fi
  VISIT_COUNT=$((VISIT_COUNT + 1))
  if [ -n "$prev_depth" ]; then
    local tmp_vis
    tmp_vis=$(mktemp)
    if awk -v d="$dep" '$1 != d { print }' "$VISITED_FILE" > "$tmp_vis"; then
      mv "$tmp_vis" "$VISITED_FILE"
    else
      rm -f "$tmp_vis"
      return 1
    fi
  fi
  echo "$dep $current_depth" >> "$VISITED_FILE"

  local target_path="${FORMULA_DIR}/${dep}.rb"
  local is_new=0

  if [ ! -f "$target_path" ]; then
    echo "  [DEP] Fetching missing dependency formula: $dep"
    local orig_dep="$dep"
    local tmp_dep dep_meta dep_arm64 fallback_result fb_name
    tmp_dep=$(mktemp)
    if fetch_upstream_formula "$dep" "$UPSTREAM_BASE" "$tmp_dep" >/dev/null; then
      is_new=1
    else
      echo "  [WARN] Could not fetch formula for dependency '$dep' from upstream!" >&2
      rm -f "$tmp_dep"
      return 0
    fi

    # Inspect the downloaded formula BEFORE writing it into the tap: never commit
    # an unbuildable :arm64-only formula, fall back to Intel-compatible @<ver> siblings.
    dep_meta=$(extract_formula_meta "$tmp_dep")
    IFS='|' read -r _ _ dep_arm64 <<< "$dep_meta"
    if [ "$dep_arm64" = "true" ]; then
      if [[ "$dep" == *"@"* ]]; then
        echo "  [SKIP] Dependency '$dep' requires :arm64 architecture on macOS and does not support x86_64." >&2
        rm -f "$tmp_dep"
        return 0
      fi
      echo "  [FALLBACK] Dependency '$dep' requires :arm64 on macOS; searching for latest Intel-compatible version..."
      if fallback_result=$(resolve_arm64_fallback_formula "$dep" "$UPSTREAM_BASE" "$UPSTREAM_API_BASE" "$tmp_dep"); then
        IFS='|' read -r fb_name _ <<< "$fallback_result"
        echo "  [FALLBACK] Selected latest Intel-compatible version: $fb_name"
        local existing_fb
        existing_fb=$(awk -v o="$orig_dep" '$1 == o { print $2; exit }' "$FALLBACK_MAP_FILE" 2>/dev/null || true)
        if [ -z "$existing_fb" ]; then
          printf '%s %s\n' "$orig_dep" "$fb_name" >> "$FALLBACK_MAP_FILE"
        elif [ "$existing_fb" != "$fb_name" ]; then
          echo "  [WARN] Conflicting fallback mapping for '$orig_dep': keeping '$existing_fb' (ignoring '$fb_name')." >&2
          fb_name="$existing_fb"
        fi
        dep="$fb_name"
        target_path="${FORMULA_DIR}/${dep}.rb"
        local fb_prev_depth
        fb_prev_depth=$(awk -v d="$dep" '$1 == d { print $2; exit }' "$VISITED_FILE" 2>/dev/null || true)
        if [ -n "$fb_prev_depth" ] && [ "$fb_prev_depth" -le "$current_depth" ]; then
          rm -f "$tmp_dep"
          return 0
        fi
        if [ -f "$target_path" ]; then
          rm -f "$tmp_dep"
          is_new=0
        fi
        if [ -n "$fb_prev_depth" ]; then
          local fb_tmp_vis
          fb_tmp_vis=$(mktemp)
          if awk -v d="$dep" '$1 != d { print }' "$VISITED_FILE" > "$fb_tmp_vis"; then
            mv "$fb_tmp_vis" "$VISITED_FILE"
          else
            rm -f "$fb_tmp_vis" "$tmp_dep"
            return 1
          fi
        fi
        echo "$dep $current_depth" >> "$VISITED_FILE"
      else
        echo "  [SKIP] Dependency '$dep' and its versioned variants do not support x86_64 (:arm64 only)." >&2
        rm -f "$tmp_dep"
        return 0
      fi
    fi

    if [ "$is_new" -eq 1 ]; then
      atomic_write_file "$tmp_dep" "$target_path"
    else
      rm -f "$tmp_dep"
    fi
  fi

  # Download any Patches/ files referenced by this dependency formula
  local overwrite_patches="false"
  if [ "$is_new" -eq 1 ]; then
    overwrite_patches="true"
  fi
  if ! fetch_referenced_patches "$target_path" "$UPSTREAM_BASE" "$PATCHES_DIR" "$overwrite_patches"; then
    if [ "$is_new" -eq 1 ]; then
      rm -f "$target_path"
    fi
    return 1
  fi

  # Update state JSON if new or if existing entry is missing/corrupt
  local existing_ver
  existing_ver=$(jq -r --arg n "$dep" '.[$n].version // empty' "$STATE_FILE" 2>/dev/null || true)
  local needs_state_update=0
  if [ "$is_new" -eq 1 ] || ! is_valid_formula_version "$existing_ver"; then
    needs_state_update=1
  fi

  if [ "$needs_state_update" -eq 1 ]; then
    local local_sha local_ver local_rev parsed_meta parsed_ver parsed_rev parsed_arm64
    local_sha=$(calc_sha256 "$target_path")
    local_ver=""
    local_rev=0

    if [ "$is_new" -eq 1 ] && [ -n "$UPSTREAM_API_BASE" ]; then
      IFS='|' read -r local_ver local_rev <<< "$(resolve_upstream_api_version "$dep" "$UPSTREAM_API_BASE")"
      local_rev=${local_rev:-0}
    fi

    if [ -z "$local_ver" ]; then
      parsed_meta=$(extract_formula_meta "$target_path")
      IFS='|' read -r parsed_ver parsed_rev parsed_arm64 <<< "$parsed_meta"
      local_ver="${parsed_ver:-unknown}"
      local_rev="${parsed_rev:-0}"
    fi

    local state_flag=""
    if [ "$is_new" -eq 1 ] || ! jq -e --arg n "$dep" 'has($n)' "$STATE_FILE" >/dev/null 2>&1; then
      state_flag="is_dependency"
    fi
    update_formula_state "$STATE_FILE" "$dep" "$local_ver" "$local_rev" "$local_sha" "$state_flag"
  fi

  # Recursively process runtime dependencies of this dependency
  local subdeps
  subdeps=$(extract_runtime_deps "$dep" "$target_path")
  for subdep in $subdeps; do
    [ -n "$subdep" ] || continue
    [ "$subdep" != "$dep" ] || continue
    register_dependency "$subdep" $((current_depth + 1))
  done
}

echo "Resolving dependencies for: ${TARGETS[*]}"

for target in "${TARGETS[@]}"; do
  if ! is_valid_formula_name "$target"; then
    echo "Invalid formula name '$target'. Skipping dependency resolution." >&2
    continue
  fi
  target_rb="${FORMULA_DIR}/${target}.rb"
  if [ ! -f "$target_rb" ]; then
    echo "Formula $target_rb not found locally. Skipping dependency resolution for $target."
    continue
  fi

  echo "Checking dependencies of $target..."
  VISIT_COUNT=0
  VISITS_TRUNCATED=0
  direct_deps=$(extract_runtime_deps "$target" "$target_rb")
  for dep in $direct_deps; do
    [ -n "$dep" ] || continue
    [ "$dep" != "$target" ] || continue
    register_dependency "$dep" 1
  done
done

# Remap runtime depends_on references for any :arm64-only dependency that fell back
# to an Intel-compatible @<ver> sibling so dependents resolve to the tap fallback.
if [ -s "$FALLBACK_MAP_FILE" ]; then
  PYTHONPATH="${SCRIPT_DIR}/lib${PYTHONPATH:+:${PYTHONPATH}}" python3 -B - "$FORMULA_DIR" "$TAP_NAME" "$FALLBACK_MAP_FILE" <<'PY'
import os, re, sys
from ruby_dsl import find_heredoc_delimiter, strip_quotes_and_comments

formula_dir, tap_name, map_file = sys.argv[1:4]
mapping = {}
with open(map_file, "r", encoding="utf-8") as f:
    for line in f:
        parts = line.strip().split()
        if len(parts) == 2:
            mapping[parts[0]] = parts[1]

if not mapping:
    sys.exit(0)

skip_block_start_re = re.compile(r'^(\s*)(?:on_(?:linux|arm)|head|test)\s+do\b')
build_or_test_re = re.compile(r'=>.*:(build|test)\b')
dep_re = re.compile(r'^(\s*depends_on\s+")(?:' + re.escape(tap_name) + r'/)?([^"/]+)(".*)$')

for fname in sorted(os.listdir(formula_dir)):
    if not fname.endswith(".rb"):
        continue
    filepath = os.path.join(formula_dir, fname)
    with open(filepath, "r", encoding="utf-8") as f:
        lines = f.readlines()
    out_lines = []
    skip_indent = None
    heredoc_end = None
    changed = False
    for line in lines:
        stripped = line.strip()
        if heredoc_end is not None:
            if stripped == heredoc_end:
                heredoc_end = None
            out_lines.append(line)
            continue
        if stripped and not stripped.startswith("#"):
            hd = find_heredoc_delimiter(line)
            if hd is not None:
                heredoc_end = hd
        if skip_indent is None:
            m_skip = skip_block_start_re.match(line)
            if m_skip and not re.search(r'\bend\s*$', stripped):
                skip_indent = m_skip.group(1)
        else:
            if re.match(r'^' + re.escape(skip_indent) + r'end\b', line):
                skip_indent = None
        code_only = strip_quotes_and_comments(line)
        if skip_indent is None and not build_or_test_re.search(code_only):
            m = dep_re.match(line)
            if m and m.group(2) in mapping:
                orig_name = m.group(2)
                fb_name = mapping[orig_name]
                line = m.group(1) + fb_name + m.group(3) + ('\n' if line.endswith('\n') else '')
                changed = True
                print(f"  [FALLBACK] Remapped runtime dependency '{orig_name}' -> '{fb_name}' in {fname}")
        out_lines.append(line)
    if changed:
        tmp_path = filepath + ".nal.tmp"
        with open(tmp_path, "w", encoding="utf-8") as f:
            f.writelines(out_lines)
        os.chmod(tmp_path, 0o644)
        os.replace(tmp_path, filepath)
PY
fi

# Run qualify_dependencies script to update depends_on references
QUALIFY_SCRIPT="${SCRIPT_DIR}/qualify_dependencies.sh"
if [ -f "$QUALIFY_SCRIPT" ]; then
  bash "$QUALIFY_SCRIPT" --formula-dir "$FORMULA_DIR" --tap "$TAP_NAME"
fi

echo "Dependency registration and qualification complete."
