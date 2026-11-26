#!/usr/bin/env bash
# ==============================================================================
# formula_helpers.sh - Backwards-compatible facade for scripts/lib/*.sh modules
# ==============================================================================

_NAL_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=scripts/lib/common.sh
source "${_NAL_HELPERS_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/git_helpers.sh
source "${_NAL_HELPERS_DIR}/lib/git_helpers.sh"
# shellcheck source=scripts/lib/bottle_helpers.sh
source "${_NAL_HELPERS_DIR}/lib/bottle_helpers.sh"
# shellcheck source=scripts/lib/upstream_helpers.sh
source "${_NAL_HELPERS_DIR}/lib/upstream_helpers.sh"
