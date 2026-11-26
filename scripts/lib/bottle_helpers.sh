#!/usr/bin/env bash
# ==============================================================================
# bottle_helpers.sh - Bottle filename normalization and metadata merging
# ==============================================================================

if [ "${_NAL_LIB_BOTTLE_LOADED:-0}" = "1" ]; then
  return 0
fi
_NAL_LIB_BOTTLE_LOADED=1

# Normalize Homebrew double-hyphen bottle filenames (<formula>--<ver> -> <formula>-<ver>)
# using Bash 3.2-safe prefix removal, and verify at least one archive exists.
# Usage: normalize_bottle_archives <formula_name>
normalize_bottle_archives() {
  local formula_name="$1"
  local bottle_prefix="${formula_name}--"
  local f target_name
  local had_nullglob=0

  shopt -q nullglob && had_nullglob=1
  shopt -s nullglob
  for f in "${formula_name}"--*.tar.gz; do
    [ -f "$f" ] || continue
    target_name="${formula_name}-${f#"$bottle_prefix"}"
    echo "Renaming bottle archive $f -> $target_name"
    mv -- "$f" "$target_name"
  done

  if ! compgen -G "${formula_name}-*.tar.gz" >/dev/null; then
    if [ "$had_nullglob" -eq 0 ]; then shopt -u nullglob; fi
    echo "::error::Normalized bottle archive ${formula_name}-*.tar.gz not found!" >&2
    return 1
  fi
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
