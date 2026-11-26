#!/usr/bin/env bash
# ==============================================================================
# release_lifecycle.sh - Two-phase GitHub Release check, publish, and cleanup
#
# Usage:
#   scripts/release_lifecycle.sh check <tag> <repo>
#   scripts/release_lifecycle.sh publish <tag> <repo> <created_draft>
#   scripts/release_lifecycle.sh cleanup-draft <tag> <repo> <created_draft> <publish_outcome> <publish_pushed>
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/git_helpers.sh
source "${SCRIPT_DIR}/lib/git_helpers.sh"

export PATH="${PATH}:/opt/homebrew/bin:/usr/local/bin"

ACTION="${1:-}"
shift || true

case "$ACTION" in
  check)
    RELEASE_TAG="${1:?Release tag required}"
    REPO="${2:?Repository required}"
    state=$(gh release view "$RELEASE_TAG" --repo "$REPO" --json isDraft -q 'if .isDraft then "draft" else "published" end' 2>/dev/null || echo "missing")
    if [ "$state" = "published" ]; then
      emit_github_output "draft" "false"
      emit_github_output "created_draft" "false"
    else
      emit_github_output "draft" "true"
      emit_github_output "created_draft" "true"
    fi
    ;;
  publish)
    RELEASE_TAG="${1:?Release tag required}"
    REPO="${2:?Repository required}"
    CREATED_DRAFT="${3:-false}"
    git_bot_push_main
    emit_github_output "pushed" "true"
    final_sha=$(git rev-parse HEAD)
    if [ "$CREATED_DRAFT" = "true" ]; then
      for attempt in 1 2 3; do
        if gh release edit "$RELEASE_TAG" --repo "$REPO" --draft=false --target "$final_sha"; then
          break
        fi
        if [ "$attempt" -eq 3 ]; then
          echo "::error::Failed to publish draft release $RELEASE_TAG after pushing commit $final_sha." >&2
          exit 1
        fi
        sleep 2
      done
    fi
    ;;
  cleanup-draft)
    RELEASE_TAG="${1:-}"
    REPO="${2:?Repository required}"
    CREATED_DRAFT="${3:-false}"
    PUBLISH_OUTCOME="${4:-}"
    PUBLISH_PUSHED="${5:-false}"
    if [ -n "$RELEASE_TAG" ] && [ "$CREATED_DRAFT" = "true" ] && [ "$PUBLISH_OUTCOME" != "success" ] && [ "$PUBLISH_PUSHED" != "true" ]; then
      is_draft=$(gh release view "$RELEASE_TAG" --repo "$REPO" --json isDraft -q '.isDraft' 2>/dev/null || echo "false")
      if [ "$is_draft" = "true" ]; then
        gh release delete "$RELEASE_TAG" --repo "$REPO" --yes 2>/dev/null || true
      fi
    fi
    ;;
  *)
    echo "Usage: $0 <check|publish|cleanup-draft> ..." >&2
    exit 1
    ;;
esac
