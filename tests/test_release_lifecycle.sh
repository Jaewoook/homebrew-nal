#!/usr/bin/env bash
# ==============================================================================
# test_release_lifecycle.sh - Unit tests for scripts/release_lifecycle.sh
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIFECYCLE_SCRIPT="${SCRIPT_DIR}/scripts/release_lifecycle.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

MOCK_BIN="${TMP_DIR}/bin"
mkdir -p "$MOCK_BIN"
GH_LOG="${TMP_DIR}/gh.log"

cat <<'EOF' > "${MOCK_BIN}/gh"
#!/usr/bin/env bash
echo "$@" >> "$GH_LOG"
case "${1:-} ${2:-}" in
  "release view")
    if [[ "$*" == *"--json isDraft"* ]]; then
      case "${MOCK_RELEASE_STATE:-missing}" in
        published)
          if [[ "$*" == *'.isDraft'* && "$*" != *'if .isDraft'* ]]; then
            echo "false"
          else
            echo "published"
          fi
          exit 0
          ;;
        draft)
          if [[ "$*" == *'.isDraft'* && "$*" != *'if .isDraft'* ]]; then
            echo "true"
          else
            echo "draft"
          fi
          exit 0
          ;;
        *)
          exit 1
          ;;
      esac
    fi
    ;;
  "release edit")
    if [ "${MOCK_EDIT_FAIL:-0}" = "1" ]; then
      exit 1
    fi
    exit 0
    ;;
  "release delete")
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "${MOCK_BIN}/gh"

echo "=== Test 1: check emits draft=true for missing/draft and draft=false for published ==="
OUT1="${TMP_DIR}/out1.txt"
GH_LOG="$GH_LOG" MOCK_RELEASE_STATE="missing" PATH="${MOCK_BIN}:$PATH" GITHUB_OUTPUT="$OUT1" \
  bash "$LIFECYCLE_SCRIPT" check "demo.1.0.0" "Jaewoook/homebrew-nal"
if ! grep -qx 'draft=true' "$OUT1" || ! grep -qx 'created_draft=true' "$OUT1"; then
  echo "Assertion failed: expected draft=true and created_draft=true for missing release" >&2
  cat "$OUT1" >&2
  exit 1
fi

OUT2="${TMP_DIR}/out2.txt"
GH_LOG="$GH_LOG" MOCK_RELEASE_STATE="published" PATH="${MOCK_BIN}:$PATH" GITHUB_OUTPUT="$OUT2" \
  bash "$LIFECYCLE_SCRIPT" check "demo.1.0.0" "Jaewoook/homebrew-nal"
if ! grep -qx 'draft=false' "$OUT2" || ! grep -qx 'created_draft=false' "$OUT2"; then
  echo "Assertion failed: expected draft=false and created_draft=false for published release" >&2
  cat "$OUT2" >&2
  exit 1
fi
echo "Test 1 passed!"

echo "=== Test 2: publish pushes commit, emits pushed=true, and publishes draft release ==="
BARE_REPO="${TMP_DIR}/remote.git"
WORK_REPO="${TMP_DIR}/work"
git init --bare -q "$BARE_REPO"
git clone -q "$BARE_REPO" "$WORK_REPO"
(
  cd "$WORK_REPO"
  git checkout -b main -q
  echo "v1" > file.txt
  git add file.txt
  git -c user.name="Test" -c user.email="test@example.com" commit -m "Seed" --no-gpg-sign -q
  git push -u origin main -q

  echo "v2" > file.txt
  git add file.txt
  git -c user.name="Test" -c user.email="test@example.com" commit -m "Bottle" --no-gpg-sign -q

  : > "$GH_LOG"
  OUT3="${TMP_DIR}/out3.txt"
  BOT_GPG_KEY="" GH_LOG="$GH_LOG" PATH="${MOCK_BIN}:$PATH" GITHUB_OUTPUT="$OUT3" \
    bash "$LIFECYCLE_SCRIPT" publish "demo.1.0.0" "Jaewoook/homebrew-nal" "true"

  if ! grep -qx 'pushed=true' "$OUT3"; then
    echo "Assertion failed: publish did not emit pushed=true" >&2
    exit 1
  fi
  FINAL_SHA=$(git rev-parse HEAD)
  if ! grep -q "release edit demo.1.0.0 --repo Jaewoook/homebrew-nal --draft=false --target ${FINAL_SHA}" "$GH_LOG"; then
    echo "Assertion failed: gh release edit was not invoked with pushed HEAD SHA" >&2
    cat "$GH_LOG" >&2
    exit 1
  fi
)
echo "Test 2 passed!"

echo "=== Test 3: cleanup-draft deletes unpushed draft on failure, but preserves draft if already pushed ==="
: > "$GH_LOG"
GH_LOG="$GH_LOG" MOCK_RELEASE_STATE="draft" PATH="${MOCK_BIN}:$PATH" \
  bash "$LIFECYCLE_SCRIPT" cleanup-draft "demo.1.0.0" "Jaewoook/homebrew-nal" "true" "failure" "false"
if ! grep -q "release delete demo.1.0.0" "$GH_LOG"; then
  echo "Assertion failed: cleanup-draft should delete unpushed draft on failure" >&2
  cat "$GH_LOG" >&2
  exit 1
fi

: > "$GH_LOG"
GH_LOG="$GH_LOG" MOCK_RELEASE_STATE="draft" PATH="${MOCK_BIN}:$PATH" \
  bash "$LIFECYCLE_SCRIPT" cleanup-draft "demo.1.0.0" "Jaewoook/homebrew-nal" "true" "failure" "true"
if grep -q "release delete" "$GH_LOG"; then
  echo "Assertion failed: cleanup-draft must NOT delete draft after main was already pushed" >&2
  cat "$GH_LOG" >&2
  exit 1
fi
echo "Test 3 passed!"

echo "All release_lifecycle tests passed!"
