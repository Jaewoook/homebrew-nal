#!/usr/bin/env bash
# ==============================================================================
# bottle_helpers.sh - Bottle filename normalization and metadata merging
# ==============================================================================

if [ "${_NAL_LIB_BOTTLE_LOADED:-0}" = "1" ]; then
  return 0
fi
_NAL_LIB_BOTTLE_LOADED=1

_NAL_BOTTLE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${_NAL_BOTTLE_LIB_DIR}/common.sh"

# Strip any class-level `bottle do ... end` block that does not belong to this tap
# (e.g. upstream homebrew/core blocks using newer bottle DSL like `manifest_sha256`).
# Preserves existing homebrew-nal bottle blocks untouched.
# Usage: strip_non_tap_bottle_block <rb_file> [tap_root_url_prefix]
strip_non_tap_bottle_block() {
  local rb_file="$1"
  local tap_root_url_prefix="${2:-https://github.com/Jaewoook/homebrew-nal/releases/download/}"
  [ -f "$rb_file" ] || return 0

  local tmp
  tmp=$(mktemp)
  if PYTHONPATH="${_NAL_BOTTLE_LIB_DIR}${PYTHONPATH:+:${PYTHONPATH}}" python3 -B - "$rb_file" "$tmp" "$tap_root_url_prefix" <<'PY'
import sys
from ruby_dsl import strip_bottle_blocks

src_path, dst_path, prefix = sys.argv[1:4]
with open(src_path, "r", encoding="utf-8") as f:
    original = f.read()

sanitized = strip_bottle_blocks(original, preserve_root_url_prefix=prefix)
if sanitized == original:
    sys.exit(2)

with open(dst_path, "w", encoding="utf-8") as f:
    f.write(sanitized)
PY
  then
    local ruby_check_bin="${RUBY_SYNTAX_CHECK_BIN:-}"
    if [ -z "$ruby_check_bin" ]; then
      if [ -x "/usr/local/Homebrew/Library/Homebrew/vendor/portable-ruby/current/bin/ruby" ]; then
        ruby_check_bin="/usr/local/Homebrew/Library/Homebrew/vendor/portable-ruby/current/bin/ruby"
      elif command -v ruby >/dev/null 2>&1 && ruby -e 'exit(RUBY_VERSION.to_i >= 3 ? 0 : 1)' 2>/dev/null; then
        ruby_check_bin="ruby"
      fi
    fi
    if [ -n "$ruby_check_bin" ] && ! "$ruby_check_bin" -c "$tmp" >/dev/null 2>&1; then
      echo "::error::strip_non_tap_bottle_block: sanitized $rb_file failed Ruby syntax check; leaving file untouched." >&2
      rm -f "$tmp"
      return 1
    fi
    atomic_write_file "$tmp" "$rb_file"
    return 0
  else
    local rc=$?
    rm -f "$tmp"
    if [ "$rc" -eq 2 ]; then
      return 0
    fi
    echo "::warning::strip_non_tap_bottle_block: sanitizer failed (rc=$rc) for $rb_file; leaving file untouched." >&2
    return "$rc"
  fi
}

# Normalize Homebrew double-hyphen bottle filenames (<formula>--<ver> -> <formula>-<ver>)
# using Bash 3.2-safe prefix removal, verify at least one archive exists, and reject
# archives exceeding the GitHub Release asset size limit (MAX_BOTTLE_SIZE_BYTES,
# default 2147483648 = GitHub's 2 GiB hard limit; 0 disables the size guard).
# Usage: normalize_bottle_archives <formula_name>
normalize_bottle_archives() {
  local formula_name="$1"
  local bottle_prefix="${formula_name}--"
  local f target_name
  local had_nullglob=0

  shopt -q nullglob && had_nullglob=1
  shopt -s nullglob
  for f in "${formula_name}"--*.bottle*.tar.gz; do
    [ -f "$f" ] || continue
    target_name="${formula_name}-${f#"$bottle_prefix"}"
    echo "Renaming bottle archive $f -> $target_name"
    mv -- "$f" "$target_name"
  done

  local archives=("${formula_name}"-*.bottle*.tar.gz)
  if [ ${#archives[@]} -eq 0 ]; then
    if [ "$had_nullglob" -eq 0 ]; then shopt -u nullglob; fi
    echo "::error::Normalized bottle archive ${formula_name}-*.bottle*.tar.gz not found!" >&2
    return 1
  fi

  # GitHub Release asset size guard (portable size via `wc -c` on macOS/Linux)
  local max_size="${MAX_BOTTLE_SIZE_BYTES:-2147483648}"
  case "$max_size" in
    ''|*[!0-9]*) max_size=2147483648 ;;
  esac
  local nf size_bytes
  for nf in "${archives[@]}"; do
    [ -f "$nf" ] || continue
    size_bytes=$(wc -c < "$nf" | tr -d '[:space:]')
    case "$size_bytes" in
      ''|*[!0-9]*)
        if [ "$had_nullglob" -eq 0 ]; then shopt -u nullglob; fi
        echo "::error::Could not determine file size of bottle archive $nf!" >&2
        return 1
        ;;
    esac
    if [ "$max_size" -gt 0 ] && [ "$size_bytes" -gt "$max_size" ]; then
      if [ "$had_nullglob" -eq 0 ]; then shopt -u nullglob; fi
      echo "::error::Bottle archive $nf ($size_bytes bytes) exceeds the maximum supported GitHub Release asset limit ($max_size bytes)." >&2
      return 1
    fi
  done

  if [ "$had_nullglob" -eq 0 ]; then shopt -u nullglob; fi
}

# Locate <formula>--*.bottle.json, merge bottle metadata into formula, and normalize filenames.
# Returns: 0 on success, 2 if bottle JSON file is not found, 1 on merge/normalize error.
merge_and_normalize_bottle() {
  local brew_bin="$1"
  local formula_name="$2"
  local bottle_json_files bottle_json
  local had_nullglob=0

  shopt -q nullglob && had_nullglob=1
  shopt -s nullglob
  bottle_json_files=("${formula_name}"--*.bottle.json)
  if [ "$had_nullglob" -eq 0 ]; then shopt -u nullglob; fi
  bottle_json="${bottle_json_files[0]:-}"
  if [ -z "$bottle_json" ] || [ ! -f "$bottle_json" ]; then
    return 2
  fi

  echo "Merging bottle information from $bottle_json into Formula/${formula_name}.rb..."
  "$brew_bin" bottle --merge --write --no-commit "$bottle_json" || return 1
  normalize_bottle_archives "$formula_name"
}
