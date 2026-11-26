#!/usr/bin/env bash
# ==============================================================================
# common.sh - Shared validation, checksum, output, and atomic file helpers
# ==============================================================================

if [ "${_NAL_LIB_COMMON_LOADED:-0}" = "1" ]; then
  return 0
fi
_NAL_LIB_COMMON_LOADED=1

# Cross-platform SHA256 checksum (sha256sum / shasum / openssl)
calc_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    echo "Error: No sha256 utility (sha256sum, shasum, openssl) found!" >&2
    return 1
  fi
}

# Atomically move a temporary file into place with standard 0644 permissions
# Usage: atomic_write_file <tmp_file> <dest_file>
atomic_write_file() {
  local tmp_file="$1"
  local dest_file="$2"
  chmod 644 "$tmp_file"
  mv "$tmp_file" "$dest_file"
}

# Validate Homebrew formula name syntax (<name> or <name>@<version>)
is_valid_formula_name() {
  [[ "${1:-}" =~ ^[a-zA-Z0-9._+-]+(@[0-9.]+)?$ ]]
}

# Validate Homebrew cask/package identifier syntax
is_valid_cask_name() {
  [[ "${1:-}" =~ ^[a-zA-Z0-9._+-]+(@[a-zA-Z0-9._+-]+)?$ ]]
}

# Check whether a stored formula version string is valid and usable (not missing or corrupt)
is_valid_formula_version() {
  local ver="${1:-}"
  [[ -n "$ver" && "$ver" != "unknown" && "$ver" != *$'\n'* && "$ver" != *"/"* ]]
}

# Emit a key=value pair to GITHUB_OUTPUT if set, otherwise print to stdout
emit_github_output() {
  local key="$1"
  local value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  else
    printf '%s=%s\n' "$key" "$value"
  fi
}

# Snapshot /opt/homebrew host state when running locally outside GitHub Actions.
# Returns 0 if host restore should run on exit, 1 otherwise.
maybe_record_local_host_state() {
  local pkg_type="$1"
  local pkg_name="$2"
  local script_dir="$3"

  if [ -z "${GITHUB_ACTIONS:-}" ] && [ "${SKIP_HOST_RESTORE:-false}" != "true" ] && [ -f "${script_dir}/restore_host_state.sh" ]; then
    bash "${script_dir}/restore_host_state.sh" record-state "$pkg_type" "$pkg_name"
    return 0
  fi
  return 1
}
