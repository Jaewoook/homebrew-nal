#!/usr/bin/env bash
# ==============================================================================
# sync_formulas.sh - Upstream Formula Sync Script for Homebrew Taps
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/git_helpers.sh
source "${SCRIPT_DIR}/lib/git_helpers.sh"
# shellcheck source=scripts/lib/upstream_helpers.sh
source "${SCRIPT_DIR}/lib/upstream_helpers.sh"

UPSTREAM_RAW_BASE=${UPSTREAM_RAW_BASE:-"https://raw.githubusercontent.com/Homebrew/homebrew-core/master"}
UPSTREAM_API_BASE=${UPSTREAM_API_BASE:-"https://formulae.brew.sh/api/formula"}
UPSTREAM_CASK_RAW_BASE=${UPSTREAM_CASK_RAW_BASE:-"https://raw.githubusercontent.com/Homebrew/homebrew-cask/HEAD"}
UPSTREAM_CASK_API_BASE=${UPSTREAM_CASK_API_BASE:-"https://formulae.brew.sh/api/cask"}
STATE_FILE=".formula-versions.json"
CASK_STATE_FILE=".cask-versions.json"
FORMULA_DIR="Formula"
CASK_DIR="Casks"

# ------------------------------------------------------------------------------
# Default Options & Environment Overrides
# ------------------------------------------------------------------------------
EXPLICIT_FORMULAS="false"
if [[ -n "${FORMULAS:-}" ]]; then
  EXPLICIT_FORMULAS="true"
fi
FORMULAS=${FORMULAS:-""}
CASKS=${CASKS:-""}
FORCE_SYNC=${FORCE_SYNC:-"false"}
DRY_RUN=${DRY_RUN:-"false"}
AUTO_COMMIT=${AUTO_COMMIT:-"false"}
AUTO_PUSH=${AUTO_PUSH:-"false"}
GIT_BRANCH=${GIT_BRANCH:-"main"}
IS_DEPENDENCY=${IS_DEPENDENCY:-"false"}
WITH_DEPS=${WITH_DEPS:-"false"}
AUTO_PRESERVE=${AUTO_PRESERVE:-"true"}
NO_GPG_SIGN=${NO_GPG_SIGN:-"false"}

CLI_FORMULAS=()
CLI_CASKS=()
PARSE_MODE="formulas"

# ------------------------------------------------------------------------------
# Parse CLI Arguments
# ------------------------------------------------------------------------------
usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [formula1 formula2 ...]

Options:
  -f, --formulas LIST   Space- or comma-separated list of formula names (e.g. "node node@22")
  --casks LIST          Space- or comma-separated list of cask names (e.g. "ghostty")
  --force               Force sync even if local and upstream versions match
  -d, --dry-run         Perform version check without saving or committing
  -c, --commit          Commit updated formula(s)/cask(s) to git
  --no-commit           Do not commit updated formula(s)/cask(s) to git
  -p, --push            Push commits to remote repository
  -b, --branch BRANCH   Target git branch (default: main)
  --no-gpg-sign         Disable GPG signing when committing to git
  --as-dependency       Tag formula as a dependency in state tracking
  --with-deps           Automatically resolve and register runtime dependencies
  --no-preserve         Do not auto-preserve previous major versions as <formula>@<version>
  -h, --help            Show this help message

Environment Variables:
  FORMULAS, CASKS, FORCE_SYNC, DRY_RUN, AUTO_COMMIT, AUTO_PUSH, GIT_BRANCH, NO_GPG_SIGN, AUTO_PRESERVE
EOF
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--formulas)
      EXPLICIT_FORMULAS="true"
      PARSE_MODE="formulas"
      if [[ $# -gt 1 && "$2" != -* ]]; then
        FORMULAS="$2"
        shift 2
      else
        shift
      fi
      ;;
    --casks)
      PARSE_MODE="casks"
      if [[ $# -gt 1 && "$2" != -* ]]; then
        CASKS="$2"
        shift 2
      else
        shift
      fi
      ;;
    --force)
      FORCE_SYNC="true"
      shift
      ;;
    -d|--dry-run)
      DRY_RUN="true"
      shift
      ;;
    -c|--commit)
      AUTO_COMMIT="true"
      shift
      ;;
    --no-commit)
      AUTO_COMMIT="false"
      shift
      ;;
    -p|--push)
      AUTO_PUSH="true"
      shift
      ;;
    -b|--branch)
      [ $# -ge 2 ] || { echo "Error: $1 requires a branch name" >&2; exit 1; }
      GIT_BRANCH="$2"
      shift 2
      ;;
    --no-gpg-sign)
      NO_GPG_SIGN="true"
      shift
      ;;
    --as-dependency)
      IS_DEPENDENCY="true"
      shift
      ;;
    --with-deps)
      WITH_DEPS="true"
      shift
      ;;
    --no-preserve)
      AUTO_PRESERVE="false"
      shift
      ;;
    -h|--help)
      usage 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage 1
      ;;
    *)
      if [[ "$PARSE_MODE" == "casks" ]]; then
        CLI_CASKS+=("$1")
      else
        EXPLICIT_FORMULAS="true"
        CLI_FORMULAS+=("$1")
      fi
      shift
      ;;
  esac
done

if [[ ${#CLI_FORMULAS[@]} -gt 0 ]]; then
  if [[ -n "$FORMULAS" ]]; then
    FORMULAS="${FORMULAS} ${CLI_FORMULAS[*]}"
  else
    FORMULAS="${CLI_FORMULAS[*]}"
  fi
fi

if [[ ${#CLI_CASKS[@]} -gt 0 ]]; then
  if [[ -n "$CASKS" ]]; then
    CASKS="${CASKS} ${CLI_CASKS[*]}"
  else
    CASKS="${CLI_CASKS[*]}"
  fi
fi

# Normalize lists (replace commas and whitespace separators with spaces)
FORMULAS=$(printf '%s' "$FORMULAS" | tr ',\r\n\t' '    ')
CASKS=$(printf '%s' "$CASKS" | tr ',\r\n\t' '    ')

# If neither formulas nor casks were explicitly provided, default formulas to all tracked
# keys in .formula-versions.json combined with existing Formula/*.rb (falling back to
# "llvm gcc" on an empty tap) and casks to .cask-versions.json combined with Casks/*.rb.
if [[ -z "${FORMULAS// /}" && -z "${CASKS// /}" ]]; then
  FORMULAS_SET=()
  if [[ -f "$STATE_FILE" ]] && command -v jq >/dev/null 2>&1; then
    while IFS= read -r k; do
      [ -n "$k" ] && FORMULAS_SET+=("$k")
    done < <(jq -r 'keys[]' "$STATE_FILE" 2>/dev/null || true)
  fi
  for f in "${FORMULA_DIR}"/*.rb; do
    [ -f "$f" ] || continue
    FORMULAS_SET+=("$(basename "$f" .rb)")
  done
  if [ ${#FORMULAS_SET[@]} -gt 0 ]; then
    FORMULAS=$(printf "%s\n" "${FORMULAS_SET[@]}" | sort -u | tr '\n' ' ')
  else
    FORMULAS="llvm gcc"
  fi

  CASKS_SET=()
  if [[ -f "$CASK_STATE_FILE" ]] && command -v jq >/dev/null 2>&1; then
    while IFS= read -r k; do
      [ -n "$k" ] && CASKS_SET+=("$k")
    done < <(jq -r 'keys[]' "$CASK_STATE_FILE" 2>/dev/null || true)
  fi
  for c in "${CASK_DIR}"/*.rb; do
    [ -f "$c" ] || continue
    CASKS_SET+=("$(basename "$c" .rb)")
  done
  if [ ${#CASKS_SET[@]} -gt 0 ]; then
    CASKS=$(printf "%s\n" "${CASKS_SET[@]}" | sort -u | tr '\n' ' ')
  fi
fi

# ------------------------------------------------------------------------------
# Helper Functions
# ------------------------------------------------------------------------------

# Version comparison using sort -V
# Returns 0 (true) if upstream is strictly newer than local, 1 (false) otherwise
is_upstream_newer() {
  local v_up="$1"
  local r_up="${2:-0}"
  local v_loc="$3"
  local r_loc="${4:-0}"

  # If no local version exists, upstream is definitely newer
  if [[ -z "$v_loc" ]]; then
    return 0
  fi

  # If version strings match, compare revisions numerically
  if [[ "$v_up" == "$v_loc" ]]; then
    if (( r_up > r_loc )); then
      return 0
    else
      return 1
    fi
  fi

  # Compare versions accurately (pre-release suffixes like -rc1sort before final 1.0.0)
  python3 - "$v_up" "$r_up" "$v_loc" "$r_loc" <<'PY'
import re, sys

v_up, r_up, v_loc, r_loc = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
PRE_RANK = {"dev": 0, "a": 1, "alpha": 1, "b": 2, "beta": 2, "pre": 3, "preview": 3, "rc": 4}
PRE_RE = re.compile(r'[-_.](dev|alpha|beta|preview|pre|rc|a|b)(?:[-_.]?(\d+))?$', re.IGNORECASE)

def ver_key(v):
    m = PRE_RE.search(v)
    if m:
        main = v[:m.start()]
        tag = PRE_RANK.get(m.group(1).lower(), 0)
        num = int(m.group(2)) if m.group(2) else 0
        pre = (0, tag, num)
    else:
        main = v
        pre = (1, 0, 0)
    tokens = []
    for tok in re.findall(r'\d+|[a-zA-Z]+', main):
        if tok.isdigit():
            tokens.append((1, int(tok), ""))
        else:
            tokens.append((0, 0, tok.lower()))
    return (tokens, pre)

sys.exit(0 if (ver_key(v_up), r_up) > (ver_key(v_loc), r_loc) else 1)
PY
}

# Centralized Git commit and push helpers
git_commit() {
  local commit_msg="$1"
  shift
  local files_to_stage=("$@")

  if [[ "$AUTO_COMMIT" != "true" ]]; then
    return 0
  fi

  if [[ ${#files_to_stage[@]} -gt 0 ]]; then
    git add -- "${files_to_stage[@]}"
  fi

  if git diff --staged --quiet; then
    echo "  [GIT] No staged changes found to commit."
    return 0
  fi

  echo "  [GIT] Committing: $commit_msg"
  local commit_cmd=(git commit)
  if [[ "$NO_GPG_SIGN" == "true" ]]; then
    commit_cmd+=(--no-gpg-sign)
  fi
  "${commit_cmd[@]}" -m "$commit_msg"
}

git_push_changes() {
  if [[ "$AUTO_PUSH" != "true" ]]; then
    return 0
  fi

  echo "  [GIT] Pulling latest changes and pushing to branch $GIT_BRANCH..."
  git_push_with_retry "$GIT_BRANCH" 3
  echo "  [GIT] Successfully pushed commits!"
}

# ------------------------------------------------------------------------------
# Dependency Verification
# ------------------------------------------------------------------------------
if ! command -v jq >/dev/null 2>&1; then
  echo "Error: 'jq' is required to parse Homebrew JSON metadata. Please install jq." >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "Error: 'curl' is required to fetch upstream formulas. Please install curl." >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# Main Sync Logic
# ------------------------------------------------------------------------------
if [[ "$DRY_RUN" != "true" ]]; then
  mkdir -p "$FORMULA_DIR" "$CASK_DIR"
  if [[ ! -f "$STATE_FILE" ]]; then
    echo "{}" > "$STATE_FILE"
  fi
  if [[ ! -f "$CASK_STATE_FILE" ]]; then
    echo "{}" > "$CASK_STATE_FILE"
  fi
fi

echo "=================================================="
echo "Homebrew Tap Upstream Sync (Shell)"
echo "Formulas to check: ${FORMULAS:-none}"
echo "Casks to check:    ${CASKS:-none}"
echo "Force sync:        $FORCE_SYNC"
echo "Dry run:           $DRY_RUN"
echo "Auto commit:       $AUTO_COMMIT"
echo "Auto push:         $AUTO_PUSH"
echo "Target branch:     $GIT_BRANCH"
echo "=================================================="

UPDATED_LIST=()
UPDATED_CASKS_LIST=()

# Resolve the newest Intel-compatible <formula>@<ver> sibling for an :arm64-only formula.
# Sets FALLBACK_FORMULA, FALLBACK_SOURCE_URL, PARSED_UPSTREAM_VER, PARSED_UPSTREAM_REV, and updates $tmp_rb.
resolve_arm64_fallback() {
  local base_formula="$1"
  local tmp_rb="$2"

  FALLBACK_FORMULA=""
  FALLBACK_SOURCE_URL=""

  echo "  [FALLBACK] Formula '$base_formula' requires :arm64 on macOS; searching for latest Intel-compatible version..."
  local meta_json candidates candidate candidate_meta candidate_arm64 tmp_fallback
  meta_json=$(curl -sSfL "${UPSTREAM_API_BASE}/${base_formula}.json" 2>/dev/null || true)
  candidates=$(list_versioned_candidates "$base_formula" "$UPSTREAM_RAW_BASE" "$meta_json")
  tmp_fallback=$(mktemp)

  for candidate in $candidates; do
    if ! FALLBACK_SOURCE_URL=$(fetch_upstream_formula "$candidate" "$UPSTREAM_RAW_BASE" "$tmp_fallback"); then
      continue
    fi
    candidate_meta=$(extract_formula_meta "$tmp_fallback")
    IFS='|' read -r PARSED_UPSTREAM_VER PARSED_UPSTREAM_REV candidate_arm64 <<< "$candidate_meta"
    if [[ "$candidate_arm64" != "true" ]]; then
      FALLBACK_FORMULA="$candidate"
      mv "$tmp_fallback" "$tmp_rb"
      return 0
    fi
  done
  rm -f "$tmp_fallback"
  return 1
}

# Auto-preserve previous major (or major.minor) version as <formula>@<prev_ver> on major bumps.
# Sets PRESERVED_CANDIDATE_PATH if a versioned sibling was preserved.
preserve_previous_major_version() {
  local formula="$1"
  local local_ver="$2"
  local upstream_ver="$3"
  local full_ver="$4"
  local local_path="$5"
  local tmp_rb="$6"

  PRESERVED_CANDIDATE_PATH=""
  [[ "$AUTO_PRESERVE" == "true" && -n "$local_ver" && "$formula" != *"@"* && -f "$local_path" ]] || return 0

  local local_major upstream_major local_minor upstream_minor local_mm upstream_mm
  local_major=$(echo "$local_ver" | cut -d. -f1)
  upstream_major=$(echo "$upstream_ver" | cut -d. -f1)
  local_minor=$(echo "$local_ver" | cut -s -d. -f2 || true)
  upstream_minor=$(echo "$upstream_ver" | cut -s -d. -f2 || true)
  local_mm="${local_major}.${local_minor}"
  upstream_mm="${upstream_major}.${upstream_minor}"

  local prev_candidates=()
  if [[ -n "$local_major" && -n "$upstream_major" && "$local_major" != "$upstream_major" ]]; then
    prev_candidates+=("${formula}@${local_major}")
  fi
  if [[ -n "$local_minor" && -n "$upstream_minor" && "$local_mm" != "$upstream_mm" ]]; then
    prev_candidates+=("${formula}@${local_mm}")
  fi

  local candidate candidate_path sanitized_candidate candidate_meta candidate_ver candidate_rev candidate_arm64 candidate_sha
  for candidate in ${prev_candidates[@]+"${prev_candidates[@]}"}; do
    if ! is_valid_formula_name "$candidate"; then
      continue
    fi
    candidate_path="$FORMULA_DIR/${candidate}.rb"
    if [[ -f "$candidate_path" ]]; then
      continue
    fi

    sanitized_candidate=$(mktemp)
    if fetch_upstream_formula "$candidate" "$UPSTREAM_RAW_BASE" "$sanitized_candidate" >/dev/null; then
      candidate_meta=$(extract_formula_meta "$sanitized_candidate")
      IFS='|' read -r candidate_ver candidate_rev candidate_arm64 <<< "$candidate_meta"
      if [[ "$candidate_arm64" == "true" ]]; then
        echo "  [AUTO-PRESERVE] Skipping $candidate: requires :arm64 architecture on macOS." >&2
        rm -f "$sanitized_candidate"
        continue
      fi

      echo "  [AUTO-PRESERVE] Major version bump detected (${local_ver} -> ${full_ver})."
      echo "                  Preserving previous version as: $candidate"

      if ! fetch_referenced_patches "$sanitized_candidate" "$UPSTREAM_RAW_BASE" "Patches" "true"; then
        rm -f "$sanitized_candidate" "$tmp_rb"
        exit 1
      fi

      atomic_write_file "$sanitized_candidate" "$candidate_path"

      candidate_sha=$(calc_sha256 "$candidate_path")
      candidate_ver=${candidate_ver:-$local_ver}
      candidate_rev=${candidate_rev:-0}
      update_formula_state "$STATE_FILE" "$candidate" "$candidate_ver" "$candidate_rev" "$candidate_sha" "is_versioned"

      UPDATED_LIST+=("$candidate")
      PRESERVED_CANDIDATE_PATH="$candidate_path"
      break
    else
      rm -f "$sanitized_candidate"
    fi
  done
}

sync_single_formula() {
  local formula="$1"
  PRESERVED_CANDIDATE_PATH=""
  echo ""
  if ! is_valid_formula_name "$formula"; then
    echo "  [ERROR] Invalid formula name '$formula', skipping!" >&2
    return 0
  fi
  echo "Checking formula: $formula"

  # 1. Fetch upstream formula file (.rb)
  local tmp_rb source_url=""
  tmp_rb=$(mktemp)
  if ! source_url=$(fetch_upstream_formula "$formula" "$UPSTREAM_RAW_BASE" "$tmp_rb"); then
    echo "  [ERROR] Could not download formula for '$formula' from upstream!"
    rm -f "$tmp_rb"
    return 0
  fi

  # 2. Fetch upstream metadata from Homebrew API & formula source
  local upstream_ver="" upstream_rev=0 upstream_meta upstream_arm64_only
  PARSED_UPSTREAM_VER=""
  PARSED_UPSTREAM_REV=0
  IFS='|' read -r upstream_ver upstream_rev <<< "$(resolve_upstream_api_version "$formula" "$UPSTREAM_API_BASE")"
  upstream_rev=${upstream_rev:-0}

  upstream_meta=$(extract_formula_meta "$tmp_rb")
  IFS='|' read -r PARSED_UPSTREAM_VER PARSED_UPSTREAM_REV upstream_arm64_only <<< "$upstream_meta"

  if [[ "$upstream_arm64_only" == "true" ]]; then
    if [[ "$formula" == *"@"* ]]; then
      echo "  [SKIP] Formula '$formula' requires :arm64 architecture on macOS and does not support x86_64." >&2
      rm -f "$tmp_rb"
      return 0
    fi
    if ! resolve_arm64_fallback "$formula" "$tmp_rb"; then
      echo "  [SKIP] Formula '$formula' and its versioned variants do not support x86_64 (:arm64 only)." >&2
      rm -f "$tmp_rb"
      return 0
    fi
    echo "  [FALLBACK] Selected latest Intel-compatible version: $FALLBACK_FORMULA"
    formula="$FALLBACK_FORMULA"
    source_url="$FALLBACK_SOURCE_URL"
    IFS='|' read -r upstream_ver upstream_rev <<< "$(resolve_upstream_api_version "$formula" "$UPSTREAM_API_BASE")"
    upstream_rev=${upstream_rev:-0}
  fi

  local local_path="$FORMULA_DIR/${formula}.rb"
  local upstream_sha
  upstream_sha=$(calc_sha256 "$tmp_rb")

  if [[ -z "$upstream_ver" ]]; then
    upstream_ver="${PARSED_UPSTREAM_VER}"
    upstream_rev="${PARSED_UPSTREAM_REV:-0}"
  fi
  if [[ -z "$upstream_ver" ]]; then
    echo "  [ERROR] Could not resolve upstream version for '$formula', skipping!" >&2
    rm -f "$tmp_rb"
    return 0
  fi

  # 3. Retrieve local version & revision
  local local_ver="" local_rev=0 local_sha="" local_meta
  if [[ -f "$local_path" ]]; then
    local_sha=$(calc_sha256 "$local_path")
    local_ver=$(jq -r --arg n "$formula" '.[$n].version // empty' "$STATE_FILE" 2>/dev/null || true)
    local_rev=$(jq -r --arg n "$formula" '.[$n].revision // 0' "$STATE_FILE" 2>/dev/null || echo "0")
    local_rev=${local_rev:-0}

    if ! is_valid_formula_version "$local_ver"; then
      local_meta=$(extract_formula_meta "$local_path")
      IFS='|' read -r local_ver local_rev _ <<< "$local_meta"
      local_rev=${local_rev:-0}
    fi
  fi

  echo "  Upstream: version=${upstream_ver:-unknown}, revision=${upstream_rev} (from $source_url)"
  echo "  Local:    version=${local_ver:-none}, revision=${local_rev}"

  # 4. Compare: Check if update is required
  if [[ -n "$local_sha" && "$local_sha" == "$upstream_sha" && "$FORCE_SYNC" != "true" ]]; then
    echo "  [SKIP] Formula file is byte-for-byte identical to upstream."
    rm -f "$tmp_rb"
    return 0
  fi

  local needs_update=false
  if [[ "$FORCE_SYNC" == "true" ]]; then
    needs_update=true
  elif is_upstream_newer "$upstream_ver" "$upstream_rev" "$local_ver" "$local_rev"; then
    needs_update=true
  fi

  if [[ "$needs_update" != "true" ]]; then
    echo "  [SKIP] Local formula is already at latest version (${local_ver}_${local_rev})."
    rm -f "$tmp_rb"
    return 0
  fi

  local full_ver="$upstream_ver"
  if (( upstream_rev > 0 )); then
    full_ver="${upstream_ver}_${upstream_rev}"
  fi
  echo "  [UPDATE] Upstream has newer version: ${full_ver} (local: ${local_ver:-none})"

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [DRY RUN] Would write $local_path and commit."
    UPDATED_LIST+=("$formula")
    rm -f "$tmp_rb"
    return 0
  fi

  if ! fetch_referenced_patches "$tmp_rb" "$UPSTREAM_RAW_BASE" "Patches" "true"; then
    rm -f "$tmp_rb"
    exit 1
  fi

  preserve_previous_major_version "$formula" "$local_ver" "$upstream_ver" "$full_ver" "$local_path" "$tmp_rb"

  # Apply update
  atomic_write_file "$tmp_rb" "$local_path"

  if [[ -f "$SCRIPT_DIR/qualify_dependencies.sh" ]]; then
    local qualify_args=(--formula-dir "$FORMULA_DIR" "$formula")
    if [[ -n "$PRESERVED_CANDIDATE_PATH" && -f "$PRESERVED_CANDIDATE_PATH" ]]; then
      qualify_args+=("$(basename "$PRESERVED_CANDIDATE_PATH" .rb)")
    fi
    bash "$SCRIPT_DIR/qualify_dependencies.sh" "${qualify_args[@]}" >/dev/null
  fi

  local state_flag=""
  if [[ "$IS_DEPENDENCY" == "true" ]]; then
    state_flag="is_dependency"
  fi
  update_formula_state "$STATE_FILE" "$formula" "$upstream_ver" "$upstream_rev" "$upstream_sha" "$state_flag"
  UPDATED_LIST+=("$formula")

  # 5. Git Commit per formula
  if [[ "$AUTO_COMMIT" == "true" ]]; then
    local files_to_stage=("$local_path" "$STATE_FILE")
    if [[ -n "$PRESERVED_CANDIDATE_PATH" && -f "$PRESERVED_CANDIDATE_PATH" ]]; then
      files_to_stage+=("$PRESERVED_CANDIDATE_PATH")
    fi
    if [[ -d "Patches" ]]; then
      files_to_stage+=("Patches")
    fi
    git_commit "Update $formula formula to $full_ver" "${files_to_stage[@]}"
  fi
}

sync_single_cask() {
  local cask="$1"
  echo ""
  if ! is_valid_cask_name "$cask"; then
    echo "  [ERROR] Invalid cask name '$cask', skipping!" >&2
    return 0
  fi
  echo "Checking cask: $cask"
  local local_cask_path="$CASK_DIR/${cask}.rb"

  # 1. Fetch upstream cask metadata from Homebrew Cask API
  local cask_meta_json upstream_cask_ver="" ruby_source_path=""
  cask_meta_json=$(curl -sSfL "${UPSTREAM_CASK_API_BASE}/${cask}.json" 2>/dev/null || true)
  if [[ -n "$cask_meta_json" ]]; then
    upstream_cask_ver=$(echo "$cask_meta_json" | jq -r '.version // empty' 2>/dev/null || true)
    ruby_source_path=$(echo "$cask_meta_json" | jq -r '.ruby_source_path // empty' 2>/dev/null || true)
  fi

  local first_char
  first_char=$(printf "%s" "${cask:0:1}" | tr '[:upper:]' '[:lower:]')
  if [[ -z "$ruby_source_path" ]]; then
    ruby_source_path="Casks/${first_char}/${cask}.rb"
  fi

  local tmp_cask_rb cask_source_url cask_fallback_url cask_root_url
  tmp_cask_rb=$(mktemp)
  cask_source_url="${UPSTREAM_CASK_RAW_BASE}/${ruby_source_path}"
  cask_fallback_url="${UPSTREAM_CASK_RAW_BASE}/Casks/${first_char}/${cask}.rb"
  cask_root_url="${UPSTREAM_CASK_RAW_BASE}/Casks/${cask}.rb"

  if curl -sSfL -o "$tmp_cask_rb" "$cask_source_url" 2>/dev/null; then
    :
  elif curl -sSfL -o "$tmp_cask_rb" "$cask_fallback_url" 2>/dev/null; then
    cask_source_url="$cask_fallback_url"
  elif curl -sSfL -o "$tmp_cask_rb" "$cask_root_url" 2>/dev/null; then
    cask_source_url="$cask_root_url"
  else
    echo "  [ERROR] Could not download cask for '$cask' from upstream!" >&2
    rm -f "$tmp_cask_rb"
    return 0
  fi

  local sanitized_cask_tmp grep_rc=0
  sanitized_cask_tmp=$(mktemp)
  grep -v -E '^[[:space:]]*no_autobump!' "$tmp_cask_rb" > "$sanitized_cask_tmp" || grep_rc=$?
  if [ "$grep_rc" -gt 1 ]; then
    rm -f "$sanitized_cask_tmp" "$tmp_cask_rb"
    return "$grep_rc"
  fi
  mv "$sanitized_cask_tmp" "$tmp_cask_rb"

  if [[ -z "$upstream_cask_ver" ]]; then
    upstream_cask_ver=$(grep -E '^[[:space:]]*version[[:space:]]+' "$tmp_cask_rb" | head -n 1 | awk '{print $2}' | tr -d '"'\''' || true)
  fi
  if [[ -z "$upstream_cask_ver" ]]; then
    echo "  [ERROR] Could not resolve upstream version for cask '$cask', skipping!" >&2
    rm -f "$tmp_cask_rb"
    return 0
  fi

  local upstream_cask_sha local_cask_ver=""
  upstream_cask_sha=$(calc_sha256 "$tmp_cask_rb")
  if [[ -f "$local_cask_path" ]]; then
    local_cask_ver=$(jq -r --arg n "$cask" '.[$n].version // .[$n] // empty' "$CASK_STATE_FILE" 2>/dev/null || true)
    if [[ -z "$local_cask_ver" ]]; then
      local_cask_ver=$(grep -E '^[[:space:]]*version[[:space:]]+' "$local_cask_path" | head -n 1 | awk '{print $2}' | tr -d '"'\''' || true)
    fi
  fi

  echo "  Upstream Cask: version=${upstream_cask_ver:-unknown} (from $cask_source_url)"
  echo "  Local Cask:    version=${local_cask_ver:-none}"

  local cask_needs_update=false
  if [[ "$FORCE_SYNC" == "true" ]]; then
    cask_needs_update=true
  elif [[ ! -f "$local_cask_path" ]]; then
    cask_needs_update=true
  elif is_upstream_newer "$upstream_cask_ver" 0 "$local_cask_ver" 0; then
    cask_needs_update=true
  fi

  if [[ "$cask_needs_update" != "true" ]]; then
    echo "  [SKIP] Local cask is already at latest version (${local_cask_ver})."
    rm -f "$tmp_cask_rb"
    return 0
  fi

  echo "  [UPDATE] Syncing cask $cask version ${upstream_cask_ver} (local: ${local_cask_ver:-none})"

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [DRY RUN] Would write $local_cask_path and commit."
    UPDATED_CASKS_LIST+=("$cask")
    rm -f "$tmp_cask_rb"
    return 0
  fi

  atomic_write_file "$tmp_cask_rb" "$local_cask_path"

  local timestamp tmp_cask_state
  timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  tmp_cask_state=$(mktemp)
  if jq --arg n "$cask" \
     --arg v "$upstream_cask_ver" \
     --arg s "$upstream_cask_sha" \
     --arg t "$timestamp" \
     '.[$n] = ((if (.[$n] | type) == "object" then .[$n] else {} end) + {version: $v, sha256: $s, last_updated: $t})' \
     "$CASK_STATE_FILE" > "$tmp_cask_state"; then
    atomic_write_file "$tmp_cask_state" "$CASK_STATE_FILE"
  else
    rm -f "$tmp_cask_state"
    exit 1
  fi

  UPDATED_CASKS_LIST+=("$cask")

  if [[ "$AUTO_COMMIT" == "true" ]]; then
    git_commit "Update $cask cask to $upstream_cask_ver" "$local_cask_path" "$CASK_STATE_FILE"
  fi
}

for FORMULA in $FORMULAS; do
  sync_single_formula "$FORMULA"
done

if [[ "$WITH_DEPS" == "true" && ${#UPDATED_LIST[@]} -gt 0 && "$DRY_RUN" != "true" ]]; then
  echo ""
  echo "Syncing runtime dependencies for updated formulas: ${UPDATED_LIST[*]}"
  if [[ -f "$SCRIPT_DIR/sync_dependencies.sh" ]]; then
    bash "$SCRIPT_DIR/sync_dependencies.sh" \
      --formula-dir "$FORMULA_DIR" \
      --state-file "$STATE_FILE" \
      --upstream-base "$UPSTREAM_RAW_BASE" \
      --upstream-api-base "$UPSTREAM_API_BASE" \
      "${UPDATED_LIST[@]}"
  fi
  if [[ "$AUTO_COMMIT" == "true" ]]; then
    DEP_FILES_TO_STAGE=("$FORMULA_DIR" "$STATE_FILE")
    if [[ -d "Patches" ]]; then
      DEP_FILES_TO_STAGE+=("Patches")
    fi
    git_commit "Register runtime dependencies for ${UPDATED_LIST[*]}" "${DEP_FILES_TO_STAGE[@]}"
  fi
fi

for CASK in $CASKS; do
  sync_single_cask "$CASK"
done

TOTAL_UPDATED_COUNT=$(( ${#UPDATED_LIST[@]} + ${#UPDATED_CASKS_LIST[@]} ))

# Push all accumulated commits once at the end (skipped in dry-run)
if [[ "$DRY_RUN" != "true" && "$AUTO_PUSH" == "true" && $TOTAL_UPDATED_COUNT -gt 0 ]]; then
  git_push_changes
fi

# Set GitHub Actions output if running in CI
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  if [[ $TOTAL_UPDATED_COUNT -gt 0 ]]; then
    echo "has_updates=true" >> "$GITHUB_OUTPUT"
    echo "updated=true" >> "$GITHUB_OUTPUT"
  else
    echo "has_updates=false" >> "$GITHUB_OUTPUT"
    echo "updated=false" >> "$GITHUB_OUTPUT"
  fi
  echo "updated_formulas=${UPDATED_LIST[*]:-}" >> "$GITHUB_OUTPUT"
  echo "formulas=${UPDATED_LIST[*]:-}" >> "$GITHUB_OUTPUT"
  echo "updated_casks=${UPDATED_CASKS_LIST[*]:-}" >> "$GITHUB_OUTPUT"
  echo "casks=${UPDATED_CASKS_LIST[*]:-}" >> "$GITHUB_OUTPUT"
  echo "cask_count=${#UPDATED_CASKS_LIST[@]}" >> "$GITHUB_OUTPUT"
  echo "count=${TOTAL_UPDATED_COUNT}" >> "$GITHUB_OUTPUT"
fi

echo ""
echo "=================================================="
if [[ $TOTAL_UPDATED_COUNT -eq 0 ]]; then
  echo "Sync complete: All formulas and casks are already up-to-date."
else
  echo "Sync complete: Updated ${#UPDATED_LIST[@]} formula(s) (${UPDATED_LIST[*]:-none}) and ${#UPDATED_CASKS_LIST[@]} cask(s) (${UPDATED_CASKS_LIST[*]:-none})"
fi
echo "=================================================="
