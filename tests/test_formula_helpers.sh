#!/usr/bin/env bash
# ==============================================================================
# test_formula_helpers.sh - Unit tests for shared helpers in formula_helpers.sh
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/formula_helpers.sh
source "${SCRIPT_DIR}/scripts/formula_helpers.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== Test 1: Validation predicates and emit_github_output ==="
if ! is_valid_formula_name "openjdk@25" || ! is_valid_formula_name "gtk+3" || is_valid_formula_name "../bad" || is_valid_formula_name "app@beta"; then
  echo "Assertion failed: is_valid_formula_name behavior mismatch" >&2
  exit 1
fi
if ! is_valid_cask_name "ghostty@nightly" || is_valid_cask_name "bad/cask"; then
  echo "Assertion failed: is_valid_cask_name behavior mismatch" >&2
  exit 1
fi
if ! is_valid_formula_version "1.2.3" || is_valid_formula_version "unknown" || is_valid_formula_version "" || is_valid_formula_version "bad/ver"; then
  echo "Assertion failed: is_valid_formula_version behavior mismatch" >&2
  exit 1
fi

STDOUT_VAL=$(GITHUB_OUTPUT="" emit_github_output "test_key" "hello world")
if [ "$STDOUT_VAL" != "test_key=hello world" ]; then
  echo "Assertion failed: emit_github_output stdout mismatch: $STDOUT_VAL" >&2
  exit 1
fi
OUT_FILE="${TMP_DIR}/gh_out.txt"
GITHUB_OUTPUT="$OUT_FILE" emit_github_output "commit_sha" "abc123"
if [ "$(cat "$OUT_FILE")" != "commit_sha=abc123" ]; then
  echo "Assertion failed: emit_github_output file append mismatch" >&2
  exit 1
fi
echo "Test 1 passed!"

echo "=== Test 2: resolve_upstream_api_version & update_formula_state ==="
MOCK_BIN="${TMP_DIR}/bin"
mkdir -p "$MOCK_BIN"
cat <<'EOF' > "${MOCK_BIN}/curl"
#!/usr/bin/env bash
url="${!#}"
if [[ "$url" == *"/demo.json" ]]; then
  echo '{"versions":{"stable":"3.4.5"},"revision":2}'
  exit 0
fi
exit 1
EOF
chmod +x "${MOCK_BIN}/curl"

API_RES=$(PATH="${MOCK_BIN}:$PATH" resolve_upstream_api_version "demo" "https://api.example.test")
if [ "$API_RES" != "3.4.5|2" ]; then
  echo "Assertion failed: expected 3.4.5|2, got $API_RES" >&2
  exit 1
fi
MISS_RES=$(PATH="${MOCK_BIN}:$PATH" resolve_upstream_api_version "missing" "https://api.example.test")
if [ "$MISS_RES" != "|0" ]; then
  echo "Assertion failed: expected |0 fallback, got $MISS_RES" >&2
  exit 1
fi

STATE_FILE="${TMP_DIR}/state.json"
echo '{"demo":{"custom_note":"keep"}}' > "$STATE_FILE"
update_formula_state "$STATE_FILE" "demo" "3.4.5" 2 "deadbeef" "is_dependency"
if [ "$(jq -r '.demo.version' "$STATE_FILE")" != "3.4.5" ] || [ "$(jq -r '.demo.revision' "$STATE_FILE")" != "2" ] || [ "$(jq -r '.demo.is_dependency' "$STATE_FILE")" != "true" ] || [ "$(jq -r '.demo.custom_note' "$STATE_FILE")" != "keep" ]; then
  echo "Assertion failed: update_formula_state corrupted fields" >&2
  cat "$STATE_FILE" >&2
  exit 1
fi
echo "Test 2 passed!"

echo "=== Test 3: extract_formula_deps handles runtime vs --include-build, on_linux/on_arm, and taps ==="
cat <<'EOF' > "${TMP_DIR}/sample.rb"
class Sample < Formula
  depends_on "jaewoook/nal/libpng"
  depends_on "cmake" => :build
  depends_on "pytest" => :test
  depends_on "go" => [:build, :test]
  depends_on "gcc" if DevelopmentTools.clang_build_version <= 1500 # legacy
  depends_on :xcode # ignored symbol

  # depends_on "commented_out"
  on_linux do
    depends_on "alsa-lib"
  end
  on_arm do
    depends_on "arm_dep"
  end
  head do
    depends_on "head_only_dep"
  end
end
EOF

RUNTIME_DEPS=$(extract_formula_deps "${TMP_DIR}/sample.rb" --tap "jaewoook/nal")
if [ "$RUNTIME_DEPS" != "libpng" ]; then
  echo "Assertion failed: expected only 'libpng' runtime dep, got: [$RUNTIME_DEPS]" >&2
  exit 1
fi

BUILD_AND_RUNTIME=$(extract_formula_deps "${TMP_DIR}/sample.rb" --include-build --strip-any-tap)
EXPECTED_BUILD_DEPS=$(printf "cmake\ngo\nlibpng")
if [ "$BUILD_AND_RUNTIME" != "$EXPECTED_BUILD_DEPS" ]; then
  echo "Assertion failed: expected cmake/go/libpng with --include-build, got: [$BUILD_AND_RUNTIME]" >&2
  exit 1
fi
echo "Test 3 passed!"

echo "=== Test 4: merge_and_normalize_bottle handles missing JSON and successful merge/rename ==="
BOTTLE_WORK="${TMP_DIR}/bottle_work"
mkdir -p "$BOTTLE_WORK"
export MOCK_BREW_LOG="${TMP_DIR}/mock_brew.log"
cat <<'EOF' > "${MOCK_BIN}/mock_brew"
#!/usr/bin/env bash
echo "$@" >> "$MOCK_BREW_LOG"
exit 0
EOF
chmod +x "${MOCK_BIN}/mock_brew"

(
  cd "$BOTTLE_WORK"
  rc=0
  merge_and_normalize_bottle "${MOCK_BIN}/mock_brew" "demo" || rc=$?
  if [ "$rc" -ne 2 ]; then
    echo "Assertion failed: expected rc=2 when bottle JSON missing, got $rc" >&2
    exit 1
  fi

  touch "demo--1.0.0.sequoia.bottle.json" "demo--1.0.0.sequoia.bottle.tar.gz"
  merge_and_normalize_bottle "${MOCK_BIN}/mock_brew" "demo"
  if [ ! -f "demo-1.0.0.sequoia.bottle.tar.gz" ]; then
    echo "Assertion failed: merged bottle tarball was not normalized" >&2
    exit 1
  fi
)
if ! grep -q "bottle --merge --write --no-commit demo--1.0.0.sequoia.bottle.json" "$MOCK_BREW_LOG"; then
  echo "Assertion failed: brew bottle --merge was not invoked" >&2
  exit 1
fi
echo "Test 4 passed!"

echo "=== Test 5: commit_bottle.sh handles no-changes cleanly and preserves local git config ==="
BARE_REPO="${TMP_DIR}/remote.git"
WORK_REPO="${TMP_DIR}/work_repo"
git init --bare -q "$BARE_REPO"
git clone -q "$BARE_REPO" "$WORK_REPO"
(
  cd "$WORK_REPO"
  git checkout -b main -q
  mkdir -p Formula
  echo "class Demo < Formula; end" > Formula/demo.rb
  git add Formula/demo.rb
  git -c user.name="Seed" -c user.email="seed@example.com" commit -m "Seed" --no-gpg-sign -q
  git push -u origin main -q

  git config --local user.name "Original Name"
  git config --local user.email "orig@example.com"
  NOOP_OUT="${TMP_DIR}/noop_out.txt"
  BOT_GPG_KEY="" GITHUB_OUTPUT="$NOOP_OUT" bash "${SCRIPT_DIR}/scripts/commit_bottle.sh" demo > "${TMP_DIR}/noop.log"
  if ! grep -q "No changes to commit for demo." "${TMP_DIR}/noop.log"; then
    echo "Assertion failed: expected no-changes message" >&2
    exit 1
  fi
  if [ "$(git config --local user.name)" != "Original Name" ] || [ "$(git config --local user.email)" != "orig@example.com" ]; then
    echo "Assertion failed: local git config not preserved after no-op commit" >&2
    exit 1
  fi
)
echo "Test 5 passed!"

echo "=== Test 6: extract_formula_meta handles multi-line git url with tag: and update_formula_state normalizes non-numeric rev ==="
cat <<'EOF' > "${TMP_DIR}/multiline_git.rb"
class MultilineGit < Formula
  desc "Multi-line git URL formula"
  url "https://github.com/example/multiline_git.git",
      tag:      "v3.14.1",
      revision: "0123456789abcdef0123456789abcdef01234567"
end
EOF
ML_META=$(extract_formula_meta "${TMP_DIR}/multiline_git.rb")
if [ "$ML_META" != "3.14.1|0|false" ]; then
  echo "Assertion failed: expected 3.14.1|0|false for multi-line git url, got: [$ML_META]" >&2
  exit 1
fi

update_formula_state "$STATE_FILE" "nonnum" "1.0.0" "not_a_number" "abcd"
if [ "$(jq -r '.nonnum.revision' "$STATE_FILE")" != "0" ]; then
  echo "Assertion failed: non-numeric revision should normalize to 0" >&2
  exit 1
fi
echo "Test 6 passed!"

echo "=== Test 7: fetch_upstream_formula strips no_autobump! and upstream bottle do blocks ==="
MOCK_UPSTREAM="${TMP_DIR}/upstream"
mkdir -p "${MOCK_UPSTREAM}/Formula/c"
cat <<'EOF' > "${MOCK_UPSTREAM}/Formula/c/caddy_demo.rb"
class CaddyDemo < Formula
  desc "Demo with manifest_sha256 bottle block"
  homepage "https://example.com"
  url "https://example.com/caddy_demo-2.11.9.tar.gz"
  sha256 "fefbe1f72b7a7e244f348c20eba377bb1e6964f51594229d2f38c49eaa2aa9a4"
  license "Apache-2.0"

  no_autobump! because: :requires_manual_review
  no_autobump!(because: :version_conflicts_with_system)

  bottle do
    manifest_sha256 "a7ec9926ac9cb9ef7cc44c1241b05723b3111b67d0ccb2ac404048dca1afa7dc"
    sha256 cellar: :any_skip_relocation, arm64_golden_gate: "9522302c4179ab5aa1cb2246dc8cb0a3d4668188de10bfaddd282ef82dda67fd"
    sha256 cellar: :any_skip_relocation, arm64_sequoia:     "9522302c4179ab5aa1cb2246dc8cb0a3d4668188de10bfaddd282ef82dda67fd"
  end

  depends_on "go" => :build

  # bottle do
  #   manifest_sha256 "keep comment"
  # end

  test do
    (testpath/"fixture.rb").write <<~RUBY
      bottle do
        manifest_sha256 "keep test fixture"
      end
    RUBY
  end
end
EOF

FETCHED_RB="${TMP_DIR}/caddy_demo_fetched.rb"
fetch_upstream_formula "caddy_demo" "file://${MOCK_UPSTREAM}" "$FETCHED_RB" >/dev/null
if grep -q 'no_autobump!' "$FETCHED_RB"; then
  echo "Assertion failed: no_autobump! was not stripped by fetch_upstream_formula" >&2
  exit 1
fi
if grep -q 'arm64_golden_gate' "$FETCHED_RB" || grep -q 'a7ec9926ac9cb9ef7cc44c1241b05723b3111b67d0ccb2ac404048dca1afa7dc' "$FETCHED_RB"; then
  echo "Assertion failed: upstream bottle do block was not stripped by fetch_upstream_formula" >&2
  cat "$FETCHED_RB" >&2
  exit 1
fi
if ! grep -q 'manifest_sha256 "keep test fixture"' "$FETCHED_RB" || ! grep -q '#   manifest_sha256 "keep comment"' "$FETCHED_RB"; then
  echo "Assertion failed: fetch_upstream_formula unexpectedly stripped bottle block inside test/comment" >&2
  cat "$FETCHED_RB" >&2
  exit 1
fi
if ! grep -q 'depends_on "go" => :build' "$FETCHED_RB" || ! grep -q 'test do' "$FETCHED_RB"; then
  echo "Assertion failed: fetch_upstream_formula unexpectedly dropped depends_on or test do block" >&2
  cat "$FETCHED_RB" >&2
  exit 1
fi
if ! command -v ruby >/dev/null 2>&1; then
  echo "Note: ruby not installed; skipping Ruby syntax check in Test 7" >&2
elif ! ruby -c "$FETCHED_RB" >/dev/null; then
  echo "Assertion failed: sanitized formula has invalid Ruby syntax" >&2
  cat "$FETCHED_RB" >&2
  exit 1
fi
if ! python3 - "$FETCHED_RB" <<'PY'
import sys
txt = open(sys.argv[1], encoding="utf-8").read()
sys.exit(0 if "\n\n\n" not in txt else 1)
PY
then
  echo "Assertion failed: stripping upstream bottle block left consecutive blank lines" >&2
  cat "$FETCHED_RB" >&2
  exit 1
fi
MISSING_RB="${TMP_DIR}/missing_fetched.rb"
if fetch_upstream_formula "does_not_exist" "file://${MOCK_UPSTREAM}" "$MISSING_RB" >/dev/null 2>&1; then
  echo "Assertion failed: fetch_upstream_formula should fail for missing upstream formula" >&2
  exit 1
fi
if [ -e "$MISSING_RB" ]; then
  echo "Assertion failed: failed fetch_upstream_formula must not leave destination file behind" >&2
  exit 1
fi
# Upstream sync must preserve Intel fixes without duplicating them on re-fetch.
for name in python@3.15 simdutf rust; do
  src="$MOCK_UPSTREAM/Formula/$name.rb"
  case "$name" in
    python@3.15) echo '  depends_on "mpdecimal"' > "$src" ;;
    rust) echo '    ENV["LIBGIT2_NO_VENDOR"] = "1"' > "$src" ;;
    simdutf) echo '      -DSIMDUTF_BENCHMARKS=ON' > "$src" ;;
  esac
  fetch_upstream_formula "$name" "file://$MOCK_UPSTREAM" "$FETCHED_RB" >/dev/null
  case "$name" in
    python@3.15) grep -q '^  depends_on "gettext"$' "$FETCHED_RB" ;;
    rust) grep -Fq 'ENV["PKG_CONFIG"] = dep("pkgconf").opt_bin/"pkg-config"' "$FETCHED_RB" ;;
    simdutf) grep -Fq 'ICU_UC_LIBRARY_RELEASE=#{dep("icu4c").opt_lib}/libicuuc.dylib' "$FETCHED_RB" ;;
  esac
  cp "$FETCHED_RB" "$src"
  fetch_upstream_formula "$name" "file://$MOCK_UPSTREAM" "$FETCHED_RB" >/dev/null
  cmp "$src" "$FETCHED_RB"
done
echo "Test 7 passed!"

echo "=== Test 8: strip_non_tap_bottle_block strips upstream bottle blocks and preserves homebrew-nal bottles ==="
UPSTREAM_BOTTLE_RB="${TMP_DIR}/upstream_bottle.rb"
cat <<'EOF' > "$UPSTREAM_BOTTLE_RB"
unless Dependency.singleton_class.const_defined?(:NAL_TAP_DEDUP)
  Dependency.singleton_class.prepend(Module.new do
    const_set(:NAL_TAP_DEDUP, true)
  end)
end

class LlvmDemo < Formula
  desc "LLVM demo"
  url "https://example.com/llvm-23.1.6.tar.xz"

  bottle do
    manifest_sha256 "047ad0827dfae7478a4df5ae7dbf0cfa83fabbcff489fb0aedf2b88d545fbc0c"
    sha256 arm64_sequoia: "8a7215262526c9d76c252136eeb4b972ffd93fa6aa1820a5cd16d21cf1362ad8"
  end

  keg_only :provided_by_macos
end
EOF

strip_non_tap_bottle_block "$UPSTREAM_BOTTLE_RB"
if grep -q 'manifest_sha256' "$UPSTREAM_BOTTLE_RB" || grep -q 'arm64_sequoia' "$UPSTREAM_BOTTLE_RB"; then
  echo "Assertion failed: strip_non_tap_bottle_block did not strip upstream bottle block" >&2
  cat "$UPSTREAM_BOTTLE_RB" >&2
  exit 1
fi
if ! grep -q 'NAL_TAP_DEDUP' "$UPSTREAM_BOTTLE_RB" || ! grep -q 'keg_only :provided_by_macos' "$UPSTREAM_BOTTLE_RB"; then
  echo "Assertion failed: strip_non_tap_bottle_block corrupted surrounding formula content" >&2
  cat "$UPSTREAM_BOTTLE_RB" >&2
  exit 1
fi

TAP_BOTTLE_RB="${TMP_DIR}/tap_bottle.rb"
cat <<'EOF' > "$TAP_BOTTLE_RB"
class JqDemo < Formula
  desc "JQ demo"
  url "https://example.com/jq-1.8.2.tar.gz"

  bottle do
    root_url "https://github.com/Jaewoook/homebrew-nal/releases/download/jq.1.8.2"
    rebuild 1
    sha256 cellar: :any, sequoia: "2f5928622552ede81e4c938b92eab018591fcb4bf5853716003d3b367c52c315"
  end
end
EOF
BEFORE_TAP_SHA=$(calc_sha256 "$TAP_BOTTLE_RB")
strip_non_tap_bottle_block "$TAP_BOTTLE_RB"
AFTER_TAP_SHA=$(calc_sha256 "$TAP_BOTTLE_RB")
if [ "$BEFORE_TAP_SHA" != "$AFTER_TAP_SHA" ]; then
  echo "Assertion failed: strip_non_tap_bottle_block modified existing homebrew-nal bottle block" >&2
  cat "$TAP_BOTTLE_RB" >&2
  exit 1
fi
if ! grep -q 'root_url "https://github.com/Jaewoook/homebrew-nal/releases/download/jq.1.8.2"' "$TAP_BOTTLE_RB"; then
  echo "Assertion failed: tap-owned bottle block content was unexpectedly missing" >&2
  exit 1
fi

FOREIGN_TAP_RB="${TMP_DIR}/foreign_tap_bottle.rb"
cat <<'EOF' > "$FOREIGN_TAP_RB"
class ForeignDemo < Formula
  desc "Foreign tap bottle"
  url "https://example.com/foreign-1.0.0.tar.gz"

  bottle do
    root_url "https://github.com/otheruser/homebrew-other/releases/download/foreign.1.0.0"
    sha256 cellar: :any, sequoia: "2f5928622552ede81e4c938b92eab018591fcb4bf5853716003d3b367c52c315"
  end
end
EOF
# Preserved when custom tap_root_url_prefix matches
strip_non_tap_bottle_block "$FOREIGN_TAP_RB" "https://github.com/otheruser/homebrew-other/releases/download/"
if ! grep -q 'otheruser/homebrew-other' "$FOREIGN_TAP_RB"; then
  echo "Assertion failed: strip_non_tap_bottle_block should preserve bottle matching custom tap_root_url_prefix" >&2
  exit 1
fi
# Stripped under default homebrew-nal prefix
strip_non_tap_bottle_block "$FOREIGN_TAP_RB"
if grep -q 'otheruser/homebrew-other' "$FOREIGN_TAP_RB" || grep -q 'bottle do' "$FOREIGN_TAP_RB"; then
  echo "Assertion failed: strip_non_tap_bottle_block should strip bottle block with foreign root_url" >&2
  cat "$FOREIGN_TAP_RB" >&2
  exit 1
fi

# Failing RUBY_SYNTAX_CHECK_BIN must return non-zero and leave formula file untouched
BAD_SYNTAX_RB="${TMP_DIR}/bad_syntax_check.rb"
cat <<'EOF' > "$BAD_SYNTAX_RB"
class SyntaxGuardDemo < Formula
  desc "Syntax guard test"
  url "https://example.com/sg-1.0.0.tar.gz"

  bottle do
    manifest_sha256 "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  end
end
EOF
FAIL_RUBY_STUB="${TMP_DIR}/fail_ruby_stub.sh"
cat <<'EOF' > "$FAIL_RUBY_STUB"
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$FAIL_RUBY_STUB"
BEFORE_SG_SHA=$(calc_sha256 "$BAD_SYNTAX_RB")
if RUBY_SYNTAX_CHECK_BIN="$FAIL_RUBY_STUB" strip_non_tap_bottle_block "$BAD_SYNTAX_RB" 2>/dev/null; then
  echo "Assertion failed: strip_non_tap_bottle_block should fail when RUBY_SYNTAX_CHECK_BIN rejects output" >&2
  exit 1
fi
AFTER_SG_SHA=$(calc_sha256 "$BAD_SYNTAX_RB")
if [ "$BEFORE_SG_SHA" != "$AFTER_SG_SHA" ]; then
  echo "Assertion failed: failed Ruby syntax check must leave original formula untouched" >&2
  exit 1
fi
echo "Test 8 passed!"

echo "=== Test 8b: resolve_arm64_fallback_formula selects newest Intel-compatible sibling ==="
FB_UP="${TMP_DIR}/fb_upstream"
mkdir -p "$FB_UP/Formula/n" "$FB_UP/api"
cat <<'EOF' > "$FB_UP/Formula/n/newest.rb"
class Newest < Formula
  url "https://example.com/newest-3.0.0.tar.gz"
  depends_on arch: :arm64
end
EOF
cat <<'EOF' > "$FB_UP/Formula/n/newest@2.rb"
class NewestAT2 < Formula
  url "https://example.com/newest-2.0.0.tar.gz"
  depends_on arch: :arm64
end
EOF
cat <<'EOF' > "$FB_UP/Formula/n/newest@1.rb"
class NewestAT1 < Formula
  url "https://example.com/newest-1.0.0.tar.gz"
end
EOF
cat <<'EOF' > "$FB_UP/api/newest.json"
{"name":"newest","versioned_formulae":["newest@2","newest@1"]}
EOF
FB_DEST="${TMP_DIR}/newest_selected.rb"
FB_CACHE="${TMP_DIR}/fb_cache"
mkdir -p "$FB_CACHE"
FB_RES=$(UPSTREAM_API_CACHE_DIR="$FB_CACHE" resolve_arm64_fallback_formula "newest" "file://${FB_UP}" "file://${FB_UP}/api" "$FB_DEST")
case "$FB_RES" in
  newest@1\|*\|1.0.0\|0) ;;
  *)
    echo "Assertion failed: expected newest@1|...|1.0.0|0, got: [$FB_RES]" >&2
    exit 1
    ;;
esac
if [ ! -f "$FB_DEST" ] || ! grep -q 'newest-1.0.0.tar.gz' "$FB_DEST"; then
  echo "Assertion failed: fallback formula body was not written to destination" >&2
  exit 1
fi
if [ ! -s "$FB_CACHE/newest.json" ]; then
  echo "Assertion failed: API JSON was not cached under UPSTREAM_API_CACHE_DIR" >&2
  exit 1
fi
echo "Test 8b passed!"

echo "=== Test 9: normalize_bottle_archives enforces MAX_BOTTLE_SIZE_BYTES, multi-asset check, and nullglob restoration ==="
SIZE_WORK="${TMP_DIR}/size_work"
mkdir -p "$SIZE_WORK/c1" "$SIZE_WORK/c2" "$SIZE_WORK/c3" "$SIZE_WORK/c4" "$SIZE_WORK/c5"
(
  cd "$SIZE_WORK/c1"
  printf '0123456789' > "bigpkg--1.0.0.sequoia.bottle.tar.gz"
  if MAX_BOTTLE_SIZE_BYTES=5 normalize_bottle_archives "bigpkg" 2>/dev/null; then
    echo "Assertion failed: expected normalize_bottle_archives to reject archive over MAX_BOTTLE_SIZE_BYTES" >&2
    exit 1
  fi
  if [ ! -f "bigpkg-1.0.0.sequoia.bottle.tar.gz" ] || [ -f "bigpkg--1.0.0.sequoia.bottle.tar.gz" ]; then
    echo "Assertion failed: expected double-hyphen bottle filename to be normalized" >&2
    exit 1
  fi
)
(
  cd "$SIZE_WORK/c2"
  printf '0123456789' > "bigpkg--1.0.0.sequoia.bottle.tar.gz"
  if ! MAX_BOTTLE_SIZE_BYTES=10 normalize_bottle_archives "bigpkg" >/dev/null; then
    echo "Assertion failed: archive at exact MAX_BOTTLE_SIZE_BYTES should pass" >&2
    exit 1
  fi
  if [ ! -f "bigpkg-1.0.0.sequoia.bottle.tar.gz" ]; then
    echo "Assertion failed: normalized bottle archive missing after passing size guard" >&2
    exit 1
  fi
)
(
  cd "$SIZE_WORK/c3"
  printf '0123456789' > "bigpkg--1.0.0.sequoia.bottle.tar.gz"
  if ! MAX_BOTTLE_SIZE_BYTES=0 normalize_bottle_archives "bigpkg" >/dev/null; then
    echo "Assertion failed: MAX_BOTTLE_SIZE_BYTES=0 should disable size guard" >&2
    exit 1
  fi
  if ! MAX_BOTTLE_SIZE_BYTES=not_a_number normalize_bottle_archives "bigpkg" >/dev/null; then
    echo "Assertion failed: non-numeric MAX_BOTTLE_SIZE_BYTES should fall back to default 2 GiB limit" >&2
    exit 1
  fi
)
(
  # Multi-asset including rebuild suffix (.bottle.2.tar.gz): one small + one oversized must fail
  cd "$SIZE_WORK/c4"
  printf '12' > "bigpkg--1.0.0.sonoma.bottle.tar.gz"
  printf '0123456789' > "bigpkg--1.0.0.sequoia.bottle.2.tar.gz"
  if MAX_BOTTLE_SIZE_BYTES=5 normalize_bottle_archives "bigpkg" 2>/dev/null; then
    echo "Assertion failed: oversized rebuild archive among multiple bottles must reject" >&2
    exit 1
  fi
)
(
  # nullglob restoration when caller already enabled nullglob (had_nullglob=1), on both success and failure returns
  cd "$SIZE_WORK/c5"
  printf '12' > "bigpkg--1.0.0.sequoia.bottle.tar.gz"
  shopt -s nullglob
  MAX_BOTTLE_SIZE_BYTES=10 normalize_bottle_archives "bigpkg" >/dev/null
  if ! shopt -q nullglob; then
    echo "Assertion failed: normalize_bottle_archives must preserve caller's nullglob=on state" >&2
    exit 1
  fi
  printf '0123456789' > "bigpkg--1.0.0.sonoma.bottle.tar.gz"
  if MAX_BOTTLE_SIZE_BYTES=5 normalize_bottle_archives "bigpkg" >/dev/null 2>&1; then
    echo "Assertion failed: oversized archive must be rejected with nullglob on" >&2
    exit 1
  fi
  if ! shopt -q nullglob; then
    echo "Assertion failed: nullglob=on must survive size-guard early return" >&2
    exit 1
  fi
)
echo "Test 9 passed!"

echo "=== Test 10: strip_bottle_blocks handles endless def, heredoc, column-0 if/end, << append, and outside-class no-op ==="
ENDLESS_RB="${TMP_DIR}/endless.rb"
cat <<'EOF' > "$ENDLESS_RB"
class EndlessDemo < Formula
  desc "Endless def, string <<EOF literal, and heredoc edge case"
  url "https://example.com/endless-1.0.0.tar.gz"

  def helper_val = "ok"

  def multiline_endless =
    "still endless"

if OS.mac?
  depends_on "foo"
end

  bottle do
    manifest_sha256 "a7ec9926ac9cb9ef7cc44c1241b05723b3111b67d0ccb2ac404048dca1afa7dc"
    sha256 arm64_sequoia: "9522302c4179ab5aa1cb2246dc8cb0a3d4668188de10bfaddd282ef82dda67fd"
  end

  def install
    arr = []
    arr<<"item"
    (buildpath/"script.rb").write <<~'RUBY'
      class Inner
  end
      bottle do
        manifest_sha256 "keep heredoc inside def"
      end
    RUBY
  end
end
EOF

strip_non_tap_bottle_block "$ENDLESS_RB"
if grep -q 'a7ec9926ac9cb9ef7cc44c1241b05723b3111b67d0ccb2ac404048dca1afa7dc' "$ENDLESS_RB"; then
  echo "Assertion failed: bottle block after Ruby 3 endless def / column-0 if/end was not stripped" >&2
  cat "$ENDLESS_RB" >&2
  exit 1
fi
if ! grep -q 'manifest_sha256 "keep heredoc inside def"' "$ENDLESS_RB"; then
  echo "Assertion failed: heredoc bottle block inside def install was wrongly stripped" >&2
  cat "$ENDLESS_RB" >&2
  exit 1
fi

OUTSIDE_CLASS_RB="${TMP_DIR}/outside_class.rb"
cat <<'EOF' > "$OUTSIDE_CLASS_RB"
# Non-Formula helper file: bottle block outside class < Formula must remain untouched
bottle do
  manifest_sha256 "outside_class_keep"
end
EOF
BEFORE_OUT_SHA=$(calc_sha256 "$OUTSIDE_CLASS_RB")
strip_non_tap_bottle_block "$OUTSIDE_CLASS_RB"
AFTER_OUT_SHA=$(calc_sha256 "$OUTSIDE_CLASS_RB")
if [ "$BEFORE_OUT_SHA" != "$AFTER_OUT_SHA" ]; then
  echo "Assertion failed: bottle block outside class < Formula should remain untouched" >&2
  exit 1
fi
echo "Test 10 passed!"

echo "All formula_helpers tests passed!"
