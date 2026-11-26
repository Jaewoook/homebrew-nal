#!/usr/bin/env bash
# ==============================================================================
# git_helpers.sh - Ephemeral bot git identity, signing, commit, and retry push
# ==============================================================================

if [ "${_NAL_LIB_GIT_LOADED:-0}" = "1" ]; then
  return 0
fi
_NAL_LIB_GIT_LOADED=1

_NAL_GIT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${_NAL_GIT_LIB_DIR}/common.sh"

# Pull with rebase and push to origin/<branch> with retry on concurrent push races.
# Usage: git_push_with_retry <branch> [max_attempts] [git_global_args...]
git_push_with_retry() {
  local branch="${1:-main}"
  local max_attempts="${2:-3}"
  shift 2 2>/dev/null || shift $#
  local attempt=1

  while [ "$attempt" -le "$max_attempts" ]; do
    if ! git "$@" pull --rebase origin "$branch"; then
      git rebase --abort 2>/dev/null || true
      echo "::error::git pull --rebase origin ${branch} failed due to conflict; aborted rebase." >&2
      return 1
    fi
    if git push origin "HEAD:${branch}"; then
      return 0
    fi
    if [ "$attempt" -lt "$max_attempts" ]; then
      echo "Warning: git push origin ${branch} failed (attempt ${attempt}/${max_attempts}); retrying after rebase..." >&2
    fi
    attempt=$((attempt + 1))
  done

  echo "::error::git push origin ${branch} failed after ${max_attempts} attempts." >&2
  return 1
}

_with_bot_git_env() {
  local fn_name="$1"
  shift

  local bot_name="${BOT_NAME:-NAL Bot}"
  local bot_email="${BOT_EMAIL:-nal-git-system@jaewook.me}"
  local bot_gpg_key="${BOT_GPG_KEY-024D4017DFF5360A}"

  (
    local orig_name orig_email orig_key orig_sign restore_done="false"
    orig_name=$(git config --local user.name 2>/dev/null || true)
    orig_email=$(git config --local user.email 2>/dev/null || true)
    orig_key=$(git config --local user.signingkey 2>/dev/null || true)
    orig_sign=$(git config --local commit.gpgsign 2>/dev/null || true)

    _restore_bot_git_config() {
      [ "$restore_done" = "true" ] && return 0
      restore_done="true"
      if [ -n "$orig_name" ]; then git config --local user.name "$orig_name"; else git config --local --unset user.name 2>/dev/null || true; fi
      if [ -n "$orig_email" ]; then git config --local user.email "$orig_email"; else git config --local --unset user.email 2>/dev/null || true; fi
      if [ -n "$orig_key" ]; then git config --local user.signingkey "$orig_key"; else git config --local --unset user.signingkey 2>/dev/null || true; fi
      if [ -n "$orig_sign" ]; then git config --local commit.gpgsign "$orig_sign"; else git config --local --unset commit.gpgsign 2>/dev/null || true; fi
    }
    trap _restore_bot_git_config EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    export GIT_AUTHOR_NAME="$bot_name"
    export GIT_AUTHOR_EMAIL="$bot_email"
    export GIT_COMMITTER_NAME="$bot_name"
    export GIT_COMMITTER_EMAIL="$bot_email"

    local git_sign_args=(
      -c user.name="$bot_name"
      -c user.email="$bot_email"
    )

    if [ -n "$bot_gpg_key" ] && gpg --list-secret-keys "$bot_gpg_key" >/dev/null 2>&1; then
      git_sign_args+=(
        -c user.signingkey="$bot_gpg_key"
        -c commit.gpgsign=true
      )
    else
      git_sign_args+=(
        -c commit.gpgsign=false
      )
    fi

    "$fn_name" "$@"
  )
}

_git_bot_commit_and_push_inner() {
  local file_path="$1"
  local no_changes_msg="$2"
  shift 2

  local msg_args=()
  local msg
  for msg in "$@"; do
    msg_args+=(-m "$msg")
  done

  git add -- "$file_path"
  if ! git diff --staged --quiet; then
    git "${git_sign_args[@]}" commit "${msg_args[@]}"
    emit_github_output "changed" "true"
    if [ "${BOT_NO_PUSH:-false}" != "true" ]; then
      git_push_with_retry main 3 "${git_sign_args[@]}"
    fi
  else
    echo "$no_changes_msg"
    emit_github_output "changed" "false"
  fi

  local commit_sha
  commit_sha=$(git rev-parse HEAD)
  emit_github_output "commit_sha" "$commit_sha"
}

git_bot_push_main() {
  _git_bot_push_main_inner() {
    git_push_with_retry main 3 "${git_sign_args[@]}"
    local commit_sha
    commit_sha=$(git rev-parse HEAD)
    emit_github_output "commit_sha" "$commit_sha"
  }
  _with_bot_git_env _git_bot_push_main_inner
}

# Stage, optionally GPG-sign/commit locally (unless BOT_NO_PUSH=true), and push
# with bot identity without altering caller traps or leaving local git config modified.
# Usage: git_bot_commit_and_push <file_path> <no_changes_msg> <commit_msg_1> [commit_msg_2 ...]
git_bot_commit_and_push() {
  _with_bot_git_env _git_bot_commit_and_push_inner "$@"
}
