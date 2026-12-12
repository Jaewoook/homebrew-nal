#!/usr/bin/env bash
# ==============================================================================
# test_build_bottle.sh - Test suite for build_bottle.sh dependency linking & cleanup
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_SCRIPT="${SCRIPT_DIR}/scripts/build_bottle.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

WORK_DIR="${TMP_DIR}/work"
MOCK_BIN="${TMP_DIR}/bin"
mkdir -p "$WORK_DIR" "$MOCK_BIN"

BREW_LOG="${TMP_DIR}/brew.log"
ARM64_LOG="${TMP_DIR}/arm64.log"
UNLINKED_STATE_FILE="${TMP_DIR}/unlinked_deps.txt"
CONFLICT_STATE_FILE="${TMP_DIR}/conflicts.txt"
REQ_STATE_FILE="${TMP_DIR}/requirements.txt"

cat <<'EOF' > "${MOCK_BIN}/intel_brew"
#!/usr/bin/env bash
set -euo pipefail
echo "$@" >> "$BREW_LOG"
case "$1" in
  trust)
    exit 0
    ;;
  --cellar)
    echo "${MOCK_CELLAR_PATH:-$WORK_DIR}"
    exit 0
    ;;
  ruby)
    script="${2:-}"
    if [ "$script" = "-e" ]; then
      code="${3:-}"
    else
      code="$script"
    fi
    if [[ "$code" == *"Utils::Bottles.tag"* ]]; then
      echo "sequoia"
      exit 0
    fi
    if [[ "$code" == *"bottle_disabled?"* || "$code" == *"has unsatisfied requirements"* ]]; then
      if [ -f "$REQ_STATE_FILE" ] && grep -qE "^(bottle_disabled|unsatisfied_req)" "$REQ_STATE_FILE"; then
        exit 1
      fi
      exit 0
    fi
    if [[ "$code" == *"ArchRequirement"* ]]; then
      exit 0
    fi
    if [[ "$code" == *"pkg_version"* ]]; then
      if [ "${MOCK_REJECT_MANIFEST_SHA256:-0}" = "1" ] && [[ "$code" == *"puts Formula"* ]]; then
        fname="${@: -1}"
        if [ -f "Formula/${fname}.rb" ] && grep -q 'manifest_sha256' "Formula/${fname}.rb"; then
          echo "undefined method 'manifest_sha256' for an instance of BottleSpecification (TapFormulaUnreadableError)" >&2
          exit 1
        fi
      fi
      echo "1.0.0"
      exit 0
    fi
    if [[ "$code" == *"installed_kegs.find"* || "$code" == *"installed_kegs.any?"* ]]; then
      if [ "${MOCK_NEEDS_INSTALL:-1}" = "0" ]; then
        exit 0
      fi
      exit 1
    fi
    if [[ "$code" == *"fetch_packages_api"* ]]; then
      exit "${MOCK_CACHE_RC:-0}"
    fi
    if [[ "$code" == *"recursive_dependencies"* ]]; then
      if [[ "$code" == *"bottled?"* ]]; then
        if [ "${MOCK_ALL_DEPS_CRASH:-0}" = "1" ]; then
          echo "Error: mock ruby failure in all_dependencies_bottled" >&2
          exit 1
        fi
        if [ "${MOCK_ALL_DEPS_BOTTLED:-0}" = "1" ]; then
          exit 0
        fi
        exit 1
      fi
      if [ -f "$UNLINKED_STATE_FILE" ]; then
        cat "$UNLINKED_STATE_FILE"
      fi
      exit 0
    fi
    if [[ "$code" == *"CONFLICTING_FORMULAS"* ]]; then
      if [ "${MOCK_CONFLICT_DETECT_FAIL:-0}" = "1" ]; then
        echo "Error: mock conflict query failure" >&2
        exit 1
      fi
      if [ -f "$CONFLICT_STATE_FILE" ]; then
        cat "$CONFLICT_STATE_FILE"
      fi
      exit 0
    fi
    if [[ "$code" == *"built_as_bottle = true"* ]]; then
      exit 0
    fi
    exit 0
    ;;
  list)
    exit 1
    ;;
  install)
    if [[ " $* " == *" --build-from-source "* || " $* " == *" --build-bottle "* ]]; then
      if [ -n "${MOCK_BUILD_SLEEP_SIGNAL_MARKER:-}" ]; then
        printf "%s\n" "$PPID" > "$MOCK_BUILD_SLEEP_SIGNAL_MARKER"
        sleep 1
      fi
      if [ "${MOCK_BUILD_FAIL:-0}" = "1" ]; then
        echo "Error: mock source build failure" >&2
        exit 1
      fi
    fi
    exit 0
    ;;
  link)
    dep="${@: -1}"
    if [ -n "${MOCK_LINK_FAIL_DEP:-}" ] && [ "$dep" = "$MOCK_LINK_FAIL_DEP" ]; then
      echo "Error: Could not symlink $dep due to mock conflict" >&2
      exit 1
    fi
    if [ -n "${MOCK_RELINK_FAIL_CONFLICT:-}" ] && [ "$dep" = "$MOCK_RELINK_FAIL_CONFLICT" ]; then
      echo "Error: Could not re-symlink $dep due to mock conflict" >&2
      exit 1
    fi
    if [ -f "$UNLINKED_STATE_FILE" ]; then
      tmp_state=$(mktemp)
      grep -vxF "$dep" "$UNLINKED_STATE_FILE" > "$tmp_state" || true
      mv "$tmp_state" "$UNLINKED_STATE_FILE"
    fi
    exit 0
    ;;
  unlink)
    dep="${@: -1}"
    if [ ! -f "$CONFLICT_STATE_FILE" ] || ! grep -qxF "$dep" "$CONFLICT_STATE_FILE"; then
      printf "%s\n" "$dep" >> "$UNLINKED_STATE_FILE"
    fi
    exit 0
    ;;
  bottle)
    if [[ " $* " == *" --merge "* ]]; then
      exit 0
    fi
    bf="${@: -1}"
    bf="${bf##*/}"
    touch "${bf}--1.0.0.sequoia.bottle.json"
    archive="${bf}--1.0.0.sequoia.bottle.tar.gz"
    case "${MOCK_BOTTLE_ERROR:-}" in
      gzip)
        if [ "$(grep -c '^bottle --root-url' "$BREW_LOG")" -eq 1 ]; then
          echo partial > "$archive"
          echo "buffer error" >&2
          echo "gzip.rb:48:in Zlib::GzipWriter#write" >&2
          exit 1
        fi
        test ! -f "$archive"
        ;;
      other) exit 7 ;;
      corrupt) echo invalid > "$archive"; exit 0 ;;
    esac
    printf '%s' "${MOCK_BOTTLE_PAYLOAD:-0123456789}" | gzip -c > "$archive"
    exit 0
    ;;
  linkage)
    if [[ " $* " == *" --test "* ]]; then
      if [[ " $* " == *" --strict "* ]] && [ "${MOCK_LINKAGE_STRICT_FAIL:-0}" = "1" ]; then
        echo "Error: Undeclared dependency linkage detected by mock linkage --test --strict" >&2
        exit 1
      fi
      if [ "${MOCK_LINKAGE_TEST_FAIL:-0}" = "1" ]; then
        echo "Error: Missing libraries detected by mock linkage --test" >&2
        exit 1
      fi
      exit 0
    fi
    if [ -n "${MOCK_LINKAGE_OUTPUT:-}" ]; then
      printf '%s\n' "$MOCK_LINKAGE_OUTPUT"
    fi
    exit 0
    ;;
  uninstall|autoremove)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "${MOCK_BIN}/intel_brew"

cat <<'EOF' > "${MOCK_BIN}/arm64_brew"
#!/usr/bin/env bash
echo "$@" >> "$ARM64_LOG"
exit 1
EOF
chmod +x "${MOCK_BIN}/arm64_brew"

export INTEL_BREW_BIN="${MOCK_BIN}/intel_brew"
export ARM64_BREW_BIN="${MOCK_BIN}/arm64_brew"
export HOST_STATE_DIR="${TMP_DIR}/host_state"
export WORK_DIR
export BREW_LOG
export ARM64_LOG
export UNLINKED_STATE_FILE
export CONFLICT_STATE_FILE
export REQ_STATE_FILE
export FORCE_SOURCE_BUILD=true

log_line() {
  local pattern="$1"
  grep -nE "$pattern" "$BREW_LOG" | head -n 1 | cut -d: -f1 || true
}

reset_case() {
  rm -rf "$WORK_DIR/Formula"
  rm -f "$BREW_LOG" "$ARM64_LOG" "$UNLINKED_STATE_FILE" "$CONFLICT_STATE_FILE" "$REQ_STATE_FILE" "$TMP_DIR/signal_ready"
  rm -f "$WORK_DIR"/*.tar.gz "$WORK_DIR"/*.json
  touch "$UNLINKED_STATE_FILE"
  export MOCK_LINK_FAIL_DEP=""
  export MOCK_RELINK_FAIL_CONFLICT=""
  export MOCK_BUILD_FAIL=0
  export MOCK_NEEDS_INSTALL=1
  export MOCK_BUILD_SLEEP_SIGNAL_MARKER=""
  export MOCK_REJECT_MANIFEST_SHA256=0
  export MOCK_ALL_DEPS_BOTTLED=0
  export MOCK_ALL_DEPS_CRASH=0
  export MOCK_CONFLICT_DETECT_FAIL=0
  unset MOCK_BOTTLE_ERROR MIN_FREE_DISK_GB HOMEBREW_CELLAR SKIP_LINKAGE_CHECK STRICT_LINKAGE MOCK_LINKAGE_TEST_FAIL MOCK_LINKAGE_STRICT_FAIL MOCK_LINKAGE_OUTPUT MAX_BOTTLE_SIZE_BYTES MOCK_BOTTLE_PAYLOAD MOCK_CELLAR_PATH
}

echo "=== Test 1: Links unlinked deps before --only-dependencies & build, unlinks after build before restore ==="
reset_case
printf "jpeg-turbo\nlittle-cms2\n" > "$UNLINKED_STATE_FILE"

(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=false bash "$BUILD_SCRIPT" demo
)

link_jpeg_line=$(log_line "^link --formula jpeg-turbo$")
link_lcms_line=$(log_line "^link --formula little-cms2$")
only_deps_line=$(log_line "^install --only-dependencies ")
build_line=$(log_line "^install --build-from-source ")
unlink_jpeg_line=$(log_line "^unlink --formula jpeg-turbo$")
unlink_lcms_line=$(log_line "^unlink --formula little-cms2$")
restore_uninstall_line=$(log_line "^uninstall --ignore-dependencies demo$")

if [ -z "$link_jpeg_line" ] || [ -z "$link_lcms_line" ] || [ -z "$only_deps_line" ] || [ -z "$build_line" ] || [ -z "$unlink_jpeg_line" ] || [ -z "$unlink_lcms_line" ] || [ -z "$restore_uninstall_line" ]; then
  echo "Assertion failed: missing expected brew step in Test 1" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$link_jpeg_line" -ge "$only_deps_line" ] || [ "$link_lcms_line" -ge "$only_deps_line" ] || [ "$only_deps_line" -ge "$build_line" ]; then
  echo "Assertion failed: deps must link before --only-dependencies and before --build-from-source" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$unlink_jpeg_line" -le "$build_line" ] || [ "$unlink_lcms_line" -le "$build_line" ]; then
  echo "Assertion failed: temp links must only unlink after --build-from-source" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$unlink_jpeg_line" -ge "$restore_uninstall_line" ] || [ "$unlink_lcms_line" -ge "$restore_uninstall_line" ]; then
  echo "Assertion failed: temp links must unlink before host state restoration" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$(grep -c "^link --formula " "$BREW_LOG")" -ne 2 ] || [ "$(grep -c "^unlink --formula " "$BREW_LOG")" -ne 2 ]; then
  echo "Assertion failed: expected exactly 2 link and 2 unlink calls" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ ! -f "$WORK_DIR/demo-1.0.0.sequoia.bottle.tar.gz" ]; then
  echo "Assertion failed: normalized bottle archive not found" >&2
  exit 1
fi
echo "Test 1 passed!"

echo "=== Test 2: No link/unlink calls when all dependencies are already linked ==="
reset_case

(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo
)

if grep -qE "^(link|unlink) " "$BREW_LOG"; then
  echo "Assertion failed: unexpected link/unlink call when no unlinked deps exist" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 2 passed!"

echo "=== Test 3: Aborts before --only-dependencies/--build-from-source and restores partial links + host state on link failure ==="
reset_case
printf "jpeg-turbo\nlittle-cms2\n" > "$UNLINKED_STATE_FILE"
export MOCK_LINK_FAIL_DEP="little-cms2"

if (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=false bash "$BUILD_SCRIPT" demo); then
  echo "Assertion failed: expected build_bottle.sh to fail when dep link fails" >&2
  exit 1
fi
if grep -qE "^install (--only-dependencies|--build-from-source)" "$BREW_LOG"; then
  echo "Assertion failed: install steps should not run after link failure" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
unlink_jpeg_line=$(log_line "^unlink --formula jpeg-turbo$")
restore_uninstall_line=$(log_line "^uninstall --ignore-dependencies demo$")
if [ -z "$unlink_jpeg_line" ] || [ -z "$restore_uninstall_line" ] || [ "$unlink_jpeg_line" -ge "$restore_uninstall_line" ]; then
  echo "Assertion failed: partial temp link must unlink before host state restoration on link error" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 3 passed!"

echo "=== Test 4: Error during --build-from-source unlinks all temp deps before restore_host_state runs ==="
reset_case
printf "jpeg-turbo\nlittle-cms2\n" > "$UNLINKED_STATE_FILE"
export MOCK_BUILD_FAIL=1

if (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=false bash "$BUILD_SCRIPT" demo); then
  echo "Assertion failed: expected build_bottle.sh to fail when --build-from-source fails" >&2
  exit 1
fi
unlink_jpeg_line=$(log_line "^unlink --formula jpeg-turbo$")
unlink_lcms_line=$(log_line "^unlink --formula little-cms2$")
restore_uninstall_line=$(log_line "^uninstall --ignore-dependencies demo$")
if [ -z "$unlink_jpeg_line" ] || [ -z "$unlink_lcms_line" ] || [ -z "$restore_uninstall_line" ] || [ "$unlink_lcms_line" -ge "$restore_uninstall_line" ]; then
  echo "Assertion failed: expected full unlink + host restore order on build failure" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 4 passed!"

echo "=== Test 5: NEEDS_INSTALL=0 skips --build-from-source and GITHUB_ACTIONS=true skips host restore while unlinking temp deps ==="
reset_case
printf "jpeg-turbo\n" > "$UNLINKED_STATE_FILE"
export MOCK_NEEDS_INSTALL=0

(
  cd "$WORK_DIR"
  GITHUB_ACTIONS=true SKIP_HOST_RESTORE=false bash "$BUILD_SCRIPT" demo
)

if grep -qE "^install --(build-from-source|build-bottle)" "$BREW_LOG"; then
  echo "Assertion failed: --build-from-source/--build-bottle should be skipped when NEEDS_INSTALL=0" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if grep -q "^uninstall --ignore-dependencies demo$" "$BREW_LOG"; then
  echo "Assertion failed: restore_host_state.sh should not run inside build_bottle.sh under GITHUB_ACTIONS=true" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! grep -q "^unlink --formula jpeg-turbo$" "$BREW_LOG"; then
  echo "Assertion failed: temporary links should still unlink under GITHUB_ACTIONS=true" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 5 passed!"

echo "=== Test 6: SIGTERM cancellation unlinks temp deps and restores host state cleanly ==="
reset_case
printf "jpeg-turbo\n" > "$UNLINKED_STATE_FILE"
MARKER="${TMP_DIR}/signal_ready"
export MOCK_BUILD_SLEEP_SIGNAL_MARKER="$MARKER"

(
  cd "$WORK_DIR"
  exec env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=false bash "$BUILD_SCRIPT" demo
) &
child_pid=$!

waited=0
while [ ! -s "$MARKER" ] && [ "$waited" -lt 50 ]; do
  sleep 0.1
  waited=$((waited + 1))
done
if [ ! -s "$MARKER" ]; then
  kill -KILL "$child_pid" 2>/dev/null || true
  echo "Assertion failed: build process did not reach build step in time" >&2
  exit 1
fi

target_pid=$(cat "$MARKER")
kill -TERM "$target_pid"
set +e
wait "$child_pid"
term_status=$?
set -e

if [ "$term_status" -eq 0 ]; then
  echo "Assertion failed: expected non-zero exit status on SIGTERM" >&2
  exit 1
fi
if grep -q "^bottle " "$BREW_LOG"; then
  echo "Assertion failed: script continued past SIGTERM to bottle step" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! grep -q "^unlink --formula jpeg-turbo$" "$BREW_LOG" || ! grep -q "^uninstall --ignore-dependencies demo$" "$BREW_LOG"; then
  echo "Assertion failed: SIGTERM must trigger temp unlink and host restore" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 6 passed!"

echo "=== Test 7: Ruby dependency filter evaluates correctly against Formula/Dependable semantics ==="
ruby_snippet=$(sed -n '/# BEGIN_UNLINKED_DEPS_RUBY/,/# END_UNLINKED_DEPS_RUBY/p' "$BUILD_SCRIPT")
if [ -z "$ruby_snippet" ]; then
  echo "Assertion failed: could not extract Ruby filter snippet from build_bottle.sh" >&2
  exit 1
fi

filter_out=$(ruby -e '
  module Dependable
    PRUNE = :prune
  end
  StubBuild = Struct.new(:unused)
  StubDep = Struct.new(:formula_obj, :test_flag, :build_flag, :macos_dep, :macos_ok, :opt_pruned) do
    def to_formula; formula_obj; end
    def test?; test_flag; end
    def build?; build_flag; end
    def uses_from_macos?; macos_dep; end
    def use_macos_install?; macos_ok; end
    def prune_from_option?(_b); opt_pruned; end
  end
  StubKegFormula = Struct.new(:name, :keg_only_val, :installed_val, :linked_val, :kegs_count) do
    def keg_only?; keg_only_val; end
    def any_version_installed?; installed_val; end
    def linked?; linked_val; end
    def installed_kegs; Array.new(kegs_count, :keg); end
  end
  f_jpeg = StubKegFormula.new("jpeg-turbo", false, true, false, 1)
  f_dup  = StubKegFormula.new("jpeg-turbo", false, true, false, 1)
  f_keg  = StubKegFormula.new("icu4c@79", true, true, false, 1)
  f_lnk  = StubKegFormula.new("libpng", false, true, true, 1)
  f_miss = StubKegFormula.new("harfbuzz", false, false, false, 0)
  f_test = StubKegFormula.new("pytest", false, true, false, 1)
  f_mac  = StubKegFormula.new("unzip", false, true, false, 1)
  f_opt  = StubKegFormula.new("optional-dep", false, true, false, 1)
  f_multi = StubKegFormula.new("brotli", false, true, false, 2)

  root = Object.new
  deps_list = [
    StubDep.new(f_jpeg, false, false, false, false, false),
    StubDep.new(f_dup,  false, false, false, false, false),
    StubDep.new(f_keg,  false, false, false, false, false),
    StubDep.new(f_lnk,  false, false, false, false, false),
    StubDep.new(f_miss, false, false, false, false, false),
    StubDep.new(f_test, true,  false, false, false, false),
    StubDep.new(f_mac,  false, true,  true,  true,  false),
    StubDep.new(f_opt,  false, false, false, false, true),
    StubDep.new(f_multi,false, true,  false, false, false),
  ]
  root.define_singleton_method(:build) { StubBuild.new }
  root.define_singleton_method(:recursive_dependencies) do |&blk|
    deps_list.reject { |d| blk && blk.call(root, d) == Dependable::PRUNE }
  end
  Formula = { "jaewoook/nal/demo" => root }
  ARGV.replace(["demo"])
'"$ruby_snippet" 2>"${TMP_DIR}/ruby_err.txt")

expected=$(printf "jpeg-turbo\nbrotli")
if [ "$filter_out" != "$expected" ]; then
  echo "Assertion failed: unexpected Ruby filter output: [$filter_out]" >&2
  exit 1
fi
if ! grep -q "Dependency brotli has multiple installed versions" "${TMP_DIR}/ruby_err.txt"; then
  echo "Assertion failed: expected warning for multi-version Cellar dep" >&2
  cat "${TMP_DIR}/ruby_err.txt" >&2
  exit 1
fi
echo "Test 7 passed!"

echo "=== Test 8: FORCE_SOURCE_BUILD=false delegates to fast-path binary mirroring before source build ==="
reset_case
mkdir -p "$TMP_DIR/fp_api/formula" "$TMP_DIR/fp_blobs" "$WORK_DIR/Formula"
echo "fast bottle" > "$TMP_DIR/fp_blobs/data.txt"
tar -czf "$TMP_DIR/fp_blobs/fast.tar.gz" -C "$TMP_DIR/fp_blobs" data.txt
FAST_SHA=$(shasum -a 256 "$TMP_DIR/fp_blobs/fast.tar.gz" | awk '{print $1}')

cat <<'EOF' > "$WORK_DIR/Formula/fastdemo.rb"
class Fastdemo < Formula
  desc "Fast demo"
  homepage "https://example.com"
  url "https://example.com/fastdemo-1.0.0.tar.gz"
  sha256 "1111111111111111111111111111111111111111111111111111111111111111"
end
EOF
cat <<JSON > "$TMP_DIR/fp_api/formula/fastdemo.json"
{
  "name": "fastdemo",
  "versions": { "stable": "1.0.0" },
  "revision": 0,
  "bottle": {
    "stable": {
      "rebuild": 0,
      "files": {
        "sequoia": {
          "url": "file://${TMP_DIR}/fp_blobs/fast.tar.gz",
          "sha256": "${FAST_SHA}"
        }
      }
    }
  }
}
JSON

(
  cd "$WORK_DIR"
  FORCE_SOURCE_BUILD=false UPSTREAM_API_BASE="file://${TMP_DIR}/fp_api" \
    env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" fastdemo
)
if ! grep -q 'bottle do' "$WORK_DIR/Formula/fastdemo.rb" || [ ! -f "$WORK_DIR/fastdemo-1.0.0.sequoia.bottle.tar.gz" ]; then
  echo "Assertion failed: FORCE_SOURCE_BUILD=false did not mirror fast-path bottle via build_bottle.sh" >&2
  exit 1
fi
if grep -q "^install " "$BREW_LOG"; then
  echo "Assertion failed: source build should not run when fast-path succeeds" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 8 passed!"

echo "=== Test 9: Strips upstream manifest_sha256 bottle block before brew ruby loads formula, preserves tap bottles ==="
reset_case
mkdir -p "$WORK_DIR/Formula"
cat <<'EOF' > "$WORK_DIR/Formula/caddy_test.rb"
class CaddyTest < Formula
  desc "Caddy test"
  url "https://example.com/caddy_test-1.0.0.tar.gz"

  bottle do
    manifest_sha256 "a7ec9926ac9cb9ef7cc44c1241b05723b3111b67d0ccb2ac404048dca1afa7dc"
    sha256 cellar: :any_skip_relocation, arm64_sequoia: "9522302c4179ab5aa1cb2246dc8cb0a3d4668188de10bfaddd282ef82dda67fd"
  end

  depends_on "go" => :build
end
EOF

cat <<'EOF' > "$WORK_DIR/Formula/tap_preserved.rb"
class TapPreserved < Formula
  desc "Tap bottled test"
  url "https://example.com/tap_preserved-1.0.0.tar.gz"

  bottle do
    root_url "https://github.com/Jaewoook/homebrew-nal/releases/download/tap_preserved.1.0.0"
    sha256 cellar: :any, sequoia: "2f5928622552ede81e4c938b92eab018591fcb4bf5853716003d3b367c52c315"
  end
end
EOF

export MOCK_REJECT_MANIFEST_SHA256=1
(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" caddy_test
)
if grep -q 'manifest_sha256' "$WORK_DIR/Formula/caddy_test.rb"; then
  echo "Assertion failed: upstream manifest_sha256 bottle block was not stripped before build" >&2
  cat "$WORK_DIR/Formula/caddy_test.rb" >&2
  exit 1
fi

export MOCK_REJECT_MANIFEST_SHA256=0
TAP_BEFORE_SHA=$(shasum -a 256 "$WORK_DIR/Formula/tap_preserved.rb" | awk '{print $1}')
(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" tap_preserved
)
TAP_AFTER_SHA=$(shasum -a 256 "$WORK_DIR/Formula/tap_preserved.rb" | awk '{print $1}')
if [ "$TAP_BEFORE_SHA" != "$TAP_AFTER_SHA" ]; then
  echo "Assertion failed: existing homebrew-nal bottle block must remain byte-identical" >&2
  cat "$WORK_DIR/Formula/tap_preserved.rb" >&2
  exit 1
fi
if ! grep -Fq 'root_url "https://github.com/Jaewoook/homebrew-nal/releases/download/tap_preserved.1.0.0"' "$WORK_DIR/Formula/tap_preserved.rb"; then
  echo "Assertion failed: existing homebrew-nal bottle block should be preserved before merge" >&2
  cat "$WORK_DIR/Formula/tap_preserved.rb" >&2
  exit 1
fi
echo "Test 9 passed!"

echo "=== Test 10: --build-bottle when all deps bottled; --build-from-source fallback when an unbottled dep exists ==="
reset_case
printf "jpeg-turbo\n" > "$UNLINKED_STATE_FILE"
export MOCK_ALL_DEPS_BOTTLED=1

(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo
)

build_bottle_line=$(log_line "^install --build-bottle --skip-post-install --skip-link jaewoook/nal/demo$")
if [ -z "$build_bottle_line" ]; then
  echo "Assertion failed: expected --build-bottle install when all dependencies are bottled" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if grep -q "^install --build-from-source" "$BREW_LOG"; then
  echo "Assertion failed: --build-from-source fallback must not run when all deps are bottled" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$(grep -c "^unlink --formula jpeg-turbo$" "$BREW_LOG")" -ne 1 ]; then
  echo "Assertion failed: expected exactly 1 unlink call for jpeg-turbo on cleanup" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ ! -f "$WORK_DIR/demo-1.0.0.sequoia.bottle.tar.gz" ]; then
  echo "Assertion failed: normalized bottle archive not found after --build-bottle path" >&2
  exit 1
fi

reset_case
printf "jpeg-turbo\n" > "$UNLINKED_STATE_FILE"
export MOCK_ALL_DEPS_BOTTLED=0

(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo
)

fallback_line=$(log_line "^install --build-from-source --skip-post-install --skip-link jaewoook/nal/demo$")
if [ -z "$fallback_line" ]; then
  echo "Assertion failed: expected --build-from-source fallback when an unbottled dependency exists" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if grep -q "^install --build-bottle" "$BREW_LOG"; then
  echo "Assertion failed: --build-bottle must not run when a dependency is unbottled (UnbottledError risk)" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 10 passed!"

echo "=== Test 11: MIN_FREE_DISK_GB enforces threshold, allows 0/non-numeric, and handles exact floored-GB boundary ==="
reset_case

disk_out=""
if disk_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true MIN_FREE_DISK_GB=999999999 bash "$BUILD_SCRIPT" demo 2>&1); then
  echo "Assertion failed: expected build to fail with impossible MIN_FREE_DISK_GB" >&2
  exit 1
fi
if grep -q "^install " "$BREW_LOG"; then
  echo "Assertion failed: no install step may run after disk-space preflight failure" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! printf '%s\n' "$disk_out" | grep -q "GB available"; then
  echo "Assertion failed: expected disk-space error message in output: [$disk_out]" >&2
  exit 1
fi

# MIN_FREE_DISK_GB=0 disables check
reset_case
(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true MIN_FREE_DISK_GB=0 bash "$BUILD_SCRIPT" demo >/dev/null
)
if ! grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: MIN_FREE_DISK_GB=0 should allow build to reach brew bottle" >&2
  exit 1
fi

# Non-numeric MIN_FREE_DISK_GB warns and continues
reset_case
nonnum_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true MIN_FREE_DISK_GB=abc bash "$BUILD_SCRIPT" demo 2>&1)
if ! printf '%s\n' "$nonnum_out" | grep -q "Ignoring non-numeric MIN_FREE_DISK_GB"; then
  echo "Assertion failed: non-numeric MIN_FREE_DISK_GB should emit warning: [$nonnum_out]" >&2
  exit 1
fi
if ! grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: non-numeric MIN_FREE_DISK_GB should not abort build" >&2
  exit 1
fi

# Exact floored-GB boundary check on $WORK_DIR volume
avail_kb_now=$(df -Pk "$WORK_DIR" | awk 'END {print $4}')
avail_gb_now=$((avail_kb_now / 1024 / 1024))
if [ "$avail_gb_now" -ge 1 ]; then
  reset_case
  (
    cd "$WORK_DIR"
    env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true HOMEBREW_CELLAR="$WORK_DIR" MIN_FREE_DISK_GB="$avail_gb_now" bash "$BUILD_SCRIPT" demo >/dev/null
  )
  if ! grep -q "^bottle --root-url" "$BREW_LOG"; then
    echo "Assertion failed: MIN_FREE_DISK_GB equal to available GB ($avail_gb_now) should pass" >&2
    exit 1
  fi
  reset_case
  if (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true HOMEBREW_CELLAR="$WORK_DIR" MIN_FREE_DISK_GB=$((avail_gb_now + 2)) bash "$BUILD_SCRIPT" demo >/dev/null 2>&1); then
    echo "Assertion failed: MIN_FREE_DISK_GB above available GB should fail" >&2
    exit 1
  fi
  # Also verify fallback to `$BREW_BIN --cellar` when HOMEBREW_CELLAR is unset
  reset_case
  if ! (cd "$WORK_DIR" && env -u GITHUB_ACTIONS -u HOMEBREW_CELLAR SKIP_HOST_RESTORE=true MOCK_CELLAR_PATH="$WORK_DIR" MIN_FREE_DISK_GB=1 bash "$BUILD_SCRIPT" demo >/dev/null 2>&1); then
    echo "Assertion failed: preflight_disk_space should resolve Cellar via brew --cellar when HOMEBREW_CELLAR is unset" >&2
    exit 1
  fi
fi
echo "Test 11 passed!"

echo "=== Test 12: Conflicting formulas unlinked before --only-dependencies and re-linked on exit ==="
reset_case
printf "gnu-conflict\n" > "$CONFLICT_STATE_FILE"

(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo
)

unlink_conflict_line=$(log_line "^unlink --formula gnu-conflict$")
only_deps_line=$(log_line "^install --only-dependencies ")
build_line=$(log_line "^install --build-from-source ")
relink_conflict_line=$(log_line "^link --formula gnu-conflict$")
if [ -z "$unlink_conflict_line" ] || [ -z "$only_deps_line" ] || [ -z "$build_line" ] || [ -z "$relink_conflict_line" ]; then
  echo "Assertion failed: missing conflict unlink or re-link step in Test 12" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$unlink_conflict_line" -ge "$only_deps_line" ] || [ "$only_deps_line" -ge "$build_line" ]; then
  echo "Assertion failed: conflict must be unlinked before --only-dependencies and build" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$relink_conflict_line" -le "$build_line" ]; then
  echo "Assertion failed: conflicting formula must only be re-linked after the build" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: build should complete successfully with temporary conflict unlink" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ "$(grep -c "^unlink --formula gnu-conflict$" "$BREW_LOG")" -ne 1 ] || [ "$(grep -c "^link --formula gnu-conflict$" "$BREW_LOG")" -ne 1 ]; then
  echo "Assertion failed: expected exactly one conflict unlink and one re-link" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
# Negative path: conflict-query failure warns and degrades gracefully without aborting the build
reset_case
export MOCK_CONFLICT_DETECT_FAIL=1
conflict_warn_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo 2>&1)
if ! printf '%s\n' "$conflict_warn_out" | grep -q "Could not query conflicting formulas for demo"; then
  echo "Assertion failed: expected warning when conflict query fails: [$conflict_warn_out]" >&2
  exit 1
fi
if ! grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: conflict query failure must not abort build" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 12 passed!"

echo "=== Test 13: Re-link failure of temporary conflict warns but does not abort cleanup/host restore ==="
reset_case
printf "gnu-conflict\n" > "$CONFLICT_STATE_FILE"
export MOCK_RELINK_FAIL_CONFLICT="gnu-conflict"

if ! (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=false bash "$BUILD_SCRIPT" demo); then
  echo "Assertion failed: re-link failure during cleanup must not abort the successful build" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
relink_fail_line=$(log_line "^link --formula gnu-conflict$")
restore_after_relink_line=$(log_line "^uninstall --ignore-dependencies demo$")
if [ -z "$relink_fail_line" ] || [ -z "$restore_after_relink_line" ] || [ "$relink_fail_line" -ge "$restore_after_relink_line" ]; then
  echo "Assertion failed: expected host restore to run after failed conflict re-link" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if [ ! -f "$WORK_DIR/demo-1.0.0.sequoia.bottle.tar.gz" ]; then
  echo "Assertion failed: bottle should still be produced when re-link fails during cleanup" >&2
  exit 1
fi
echo "Test 13 passed!"

echo "=== Test 14: Linkage verification failure and /opt/homebrew contamination abort before brew bottle ==="
reset_case
export MOCK_LINKAGE_TEST_FAIL=1

linkage_fail_out=""
if linkage_fail_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo 2>&1); then
  echo "Assertion failed: expected build to fail when brew linkage --test --strict fails" >&2
  exit 1
fi
if grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: brew bottle must not run after linkage verification failure" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! printf '%s\n' "$linkage_fail_out" | grep -q "Linkage verification failed for demo"; then
  echo "Assertion failed: expected linkage verification error message: [$linkage_fail_out]" >&2
  exit 1
fi

reset_case
export MOCK_LINKAGE_OUTPUT="openssl: /opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"

contam_out=""
if contam_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo 2>&1); then
  echo "Assertion failed: expected build to fail on /opt/homebrew linkage contamination" >&2
  exit 1
fi
if grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: brew bottle must not run after /opt/homebrew contamination detection" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! printf '%s\n' "$contam_out" | grep -q "Apple Silicon (/opt/homebrew) linkage contamination detected in demo"; then
  echo "Assertion failed: expected contamination error message: [$contam_out]" >&2
  exit 1
fi

reset_case
(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo >/dev/null
)
if ! grep -q "^linkage --test --strict jaewoook/nal/demo$" "$BREW_LOG"; then
  echo "Assertion failed: default STRICT_LINKAGE=true must invoke brew linkage --test --strict" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi

reset_case
export MOCK_LINKAGE_TEST_FAIL=1
export SKIP_LINKAGE_CHECK=true

(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo
)
if grep -q "^linkage " "$BREW_LOG"; then
  echo "Assertion failed: SKIP_LINKAGE_CHECK=true must skip all brew linkage invocations" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
if ! grep -q "^bottle --root-url" "$BREW_LOG"; then
  echo "Assertion failed: SKIP_LINKAGE_CHECK=true must let the build complete" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi

# STRICT_LINKAGE=false relaxes --strict while still running --test and /opt/homebrew contamination audit
reset_case
export MOCK_LINKAGE_STRICT_FAIL=1
export STRICT_LINKAGE=false
(
  cd "$WORK_DIR"
  env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo >/dev/null
)
if ! grep -q "^linkage --test jaewoook/nal/demo$" "$BREW_LOG" || grep -q "^linkage --test --strict " "$BREW_LOG"; then
  echo "Assertion failed: STRICT_LINKAGE=false should invoke brew linkage --test without --strict" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 14 passed!"

echo "=== Test 15: bottle_disabled? / unsatisfied fatal requirement preflight fails fast before install ==="
reset_case
printf "bottle_disabled\n" > "$REQ_STATE_FILE"

if (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo); then
  echo "Assertion failed: expected fail-fast when formula bottling is disabled" >&2
  exit 1
fi
if grep -q "^install " "$BREW_LOG" || grep -q "^bottle " "$BREW_LOG"; then
  echo "Assertion failed: no install/bottle steps may run when bottling is disabled" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi

reset_case
printf "unsatisfied_req\n" > "$REQ_STATE_FILE"

if (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo); then
  echo "Assertion failed: expected fail-fast on unsatisfied fatal requirements" >&2
  exit 1
fi
if grep -q "^install " "$BREW_LOG" || grep -q "^bottle " "$BREW_LOG"; then
  echo "Assertion failed: no install/bottle steps may run when fatal requirements are unsatisfied" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 15 passed!"

echo "=== Test 16: Conflict-detection Ruby snippet evaluates correctly against Homebrew Conflict semantics ==="
conflict_snippet=$(sed -n '/# BEGIN_CONFLICTING_FORMULAS_RUBY/,/# END_CONFLICTING_FORMULAS_RUBY/p' "$BUILD_SCRIPT")
if [ -z "$conflict_snippet" ]; then
  echo "Assertion failed: could not extract conflict-detection Ruby snippet from build_bottle.sh" >&2
  exit 1
fi

conflict_out=$(ruby -e '
  StubConflict = Struct.new(:name)
  StubFormula = Struct.new(:name, :keg_only_val, :installed_val, :linked_val, :conflicts_list) do
    def keg_only?; keg_only_val; end
    def any_version_installed?; installed_val; end
    def linked?; linked_val; end
    def conflicts; conflicts_list; end
  end
  f_self = StubFormula.new("demo", false, true, true, [])
  f_gnu  = StubFormula.new("gnu-conflict", false, true, true, [])
  f_keg  = StubFormula.new("keg-conflict", true, true, true, [])
  f_notl = StubFormula.new("notlinked-conflict", false, true, false, [])
  f_noin = StubFormula.new("notinstalled-conflict", false, false, true, [])
  f_selfref = f_self
  f_self.conflicts_list.replace([
    StubConflict.new("gnu-conflict"),
    StubConflict.new("gnu-conflict"),
    StubConflict.new("keg-conflict"),
    StubConflict.new("notlinked-conflict"),
    StubConflict.new("notinstalled-conflict"),
    StubConflict.new("demo"),
    StubConflict.new("nonexistent-conflict"),
  ])
  Formula = {
    "jaewoook/nal/demo" => f_self,
    "gnu-conflict" => f_gnu,
    "keg-conflict" => f_keg,
    "notlinked-conflict" => f_notl,
    "notinstalled-conflict" => f_noin,
    "demo" => f_selfref,
  }
  ARGV.replace(["demo"])
'"$conflict_snippet")

if [ "$conflict_out" != "gnu-conflict" ]; then
  echo "Assertion failed: unexpected conflict-detection output: [$conflict_out]" >&2
  exit 1
fi
echo "Test 16 passed!"

echo "=== Test 17: Requirement-preflight Ruby snippet evaluates bottle_disabled? and fatal requirement semantics ==="
req_snippet=$(sed -n '/# BEGIN_REQUIREMENT_PREFLIGHT_RUBY/,/# END_REQUIREMENT_PREFLIGHT_RUBY/p' "$BUILD_SCRIPT")
if [ -z "$req_snippet" ]; then
  echo "Assertion failed: could not extract requirement-preflight Ruby snippet from build_bottle.sh" >&2
  exit 1
fi

RUBY_STUBS='
  StubReq = Struct.new(:fatal_val, :pruned_val, :sat_val, :msg) do
    def fatal?; fatal_val; end
    def prune_from_option?(_b); pruned_val; end
    def satisfied?; sat_val; end
    def message; msg; end
  end
  StubBuild = Struct.new(:unused)
  StubFormula = Struct.new(:disabled_val, :reason, :ver, :reqs) do
    def bottle_disabled?; disabled_val; end
    def bottle_disable_reason; reason; end
    def pkg_version; ver; end
    def requirements; reqs; end
    def build; StubBuild.new; end
  end
  ARGV.replace(["demo"])
'

# Case A: bottling disabled -> fail with non-zero exit and bottling-disabled message
rc_a=0
out_a=$(ruby -e "$RUBY_STUBS"'
  Formula = { "jaewoook/nal/demo" => StubFormula.new(true, "won'"'"'t build on Intel", "1.0.0", []) }
'"$req_snippet" 2>&1) || rc_a=$?
if [ "$rc_a" -eq 0 ] || ! printf '%s\n' "$out_a" | grep -q "has bottling disabled: won't build on Intel"; then
  echo "Assertion failed: expected non-zero exit (rc=$rc_a) and bottling-disabled error, got: [$out_a]" >&2
  exit 1
fi

# Case B: unsatisfied fatal requirement -> fail with non-zero exit and requirements message
rc_b=0
out_b=$(ruby -e "$RUBY_STUBS"'
  Formula = { "jaewoook/nal/demo" => StubFormula.new(false, nil, "1.0.0", [
    StubReq.new(true, false, false, "Requires macOS"),
    StubReq.new(true, true,  false, "Pruned optional requirement"),
    StubReq.new(false, false, false, "Non-fatal requirement"),
    StubReq.new(true, false, true,  "Satisfied requirement"),
  ]) }
'"$req_snippet" 2>&1) || rc_b=$?
if [ "$rc_b" -eq 0 ] || ! printf '%s\n' "$out_b" | grep -q "has unsatisfied requirements on x86_64: Requires macOS"; then
  echo "Assertion failed: expected non-zero exit (rc=$rc_b) and unsatisfied-requirement error, got: [$out_b]" >&2
  exit 1
fi
if printf '%s\n' "$out_b" | grep -qE "Pruned optional|Non-fatal|Satisfied requirement"; then
  echo "Assertion failed: pruned/non-fatal/satisfied requirements must be excluded from error" >&2
  exit 1
fi

# Case C: all requirements satisfied -> success, no output, exit 0
out_c=$(ruby -e "$RUBY_STUBS"'
  Formula = { "jaewoook/nal/demo" => StubFormula.new(false, nil, "1.0.0", [
    StubReq.new(true, false, true, "Satisfied requirement"),
  ]) }
'"$req_snippet" 2>&1)
rc_c=0
ruby -e "$RUBY_STUBS"'
  Formula = { "jaewoook/nal/demo" => StubFormula.new(false, nil, "1.0.0", [
    StubReq.new(true, false, true, "Satisfied requirement"),
  ]) }
'"$req_snippet" >/dev/null 2>&1 || rc_c=$?
if [ "$rc_c" -ne 0 ] || [ -n "$out_c" ]; then
  echo "Assertion failed: satisfied requirement case must pass silently (rc=$rc_c, out=[$out_c])" >&2
  exit 1
fi

# Case D: modern Homebrew Formula object without bottle_disabled? method (Homebrew 7.x+) -> passes without NoMethodError
rc_d=0
out_d=$(ruby -e '
  StubBuild = Struct.new(:unused)
  StubReq = Struct.new(:fatal_val, :pruned_val, :sat_val, :message) do
    def fatal?; fatal_val; end
    def prune_from_option?(_b); pruned_val; end
    def satisfied?; sat_val; end
  end
  ModernFormula = Struct.new(:pkg_version, :requirements) do
    def build; StubBuild.new; end
  end
  ARGV.replace(["demo"])
  Formula = { "jaewoook/nal/demo" => ModernFormula.new("1.0.0", [StubReq.new(true, false, true, "OK")]) }
'"$req_snippet" 2>&1) || rc_d=$?
if [ "$rc_d" -ne 0 ] || [ -n "$out_d" ]; then
  echo "Assertion failed: Formula without bottle_disabled? must pass without NoMethodError (rc=$rc_d, out=[$out_d])" >&2
  exit 1
fi
echo "Test 17 passed!"

echo "=== Test 18: All-dependencies-bottled Ruby snippet requires pour_bottle? && bottled? and fails closed ==="
all_bottled_snippet=$(sed -n '/# BEGIN_ALL_DEPS_BOTTLED_RUBY/,/# END_ALL_DEPS_BOTTLED_RUBY/p' "$BUILD_SCRIPT")
if [ -z "$all_bottled_snippet" ]; then
  echo "Assertion failed: could not extract BEGIN_ALL_DEPS_BOTTLED_RUBY snippet" >&2
  exit 1
fi

ALL_BOTTLED_STUBS='
  module Dependable; PRUNE = :prune; end
  StubBuild = Struct.new(:unused)
  StubDepFormula = Struct.new(:bottled_val, :pour_val) do
    def bottled?; bottled_val; end
    def pour_bottle?; pour_val; end
  end
  StubDep = Struct.new(:formula_obj, :raises_err) do
    def to_formula
      raise "missing formula" if raises_err
      formula_obj
    end
    def prune_from_option?(_b); false; end
    def test?; false; end
    def build?; false; end
    def uses_from_macos?; false; end
    def use_macos_install?; false; end
  end
  ARGV.replace(["demo"])
'

run_all_bottled_case() {
  local deps_ruby="$1"
  local expected_rc="$2"
  local label="$3"
  local rc=0
  ruby -e "$ALL_BOTTLED_STUBS"'
    root = Object.new
    deps_list = '"$deps_ruby"'
    root.define_singleton_method(:build) { StubBuild.new }
    root.define_singleton_method(:recursive_dependencies) { |&blk| deps_list.reject { |d| blk && blk.call(root, d) == Dependable::PRUNE } }
    Formula = { "jaewoook/nal/demo" => root }
  '"$all_bottled_snippet" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne "$expected_rc" ]; then
    echo "Assertion failed: $label expected rc=$expected_rc, got rc=$rc" >&2
    exit 1
  fi
}

run_all_bottled_case '[StubDep.new(StubDepFormula.new(true, true), false)]' 0 "all deps bottled and pourable"
run_all_bottled_case '[StubDep.new(StubDepFormula.new(false, true), false)]' 1 "unbottled dep"
run_all_bottled_case '[StubDep.new(StubDepFormula.new(true, false), false)]' 1 "pour_bottle? false dep"
run_all_bottled_case '[StubDep.new(nil, true)]' 1 "to_formula failure fails closed"

# End-to-end: stderr from all_dependencies_bottled crash stays visible and falls back to --build-from-source
reset_case
export MOCK_ALL_DEPS_CRASH=1
crash_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo 2>&1)
if ! printf '%s\n' "$crash_out" | grep -q "mock ruby failure in all_dependencies_bottled"; then
  echo "Assertion failed: expected stderr from all_dependencies_bottled to remain visible: [$crash_out]" >&2
  exit 1
fi
if ! grep -q "^install --build-from-source " "$BREW_LOG"; then
  echo "Assertion failed: crash in all_dependencies_bottled must fail closed to --build-from-source" >&2
  cat "$BREW_LOG" >&2
  exit 1
fi
echo "Test 18 passed!"

echo "=== Test 19: End-to-end MAX_BOTTLE_SIZE_BYTES guard accepts within-limit and aborts oversized bottles ==="
reset_case
export MAX_BOTTLE_SIZE_BYTES=100
export MOCK_BOTTLE_PAYLOAD="0123456789"
if ! (cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo >/dev/null 2>&1); then
  echo "Assertion failed: build_bottle.sh should accept bottle within MAX_BOTTLE_SIZE_BYTES" >&2
  exit 1
fi
if [ ! -f "$WORK_DIR/demo-1.0.0.sequoia.bottle.tar.gz" ]; then
  echo "Assertion failed: accepted bottle archive missing in Test 19" >&2
  exit 1
fi
reset_case
export MAX_BOTTLE_SIZE_BYTES=5
export MOCK_BOTTLE_PAYLOAD="0123456789"
oversized_out=""
if oversized_out=$(cd "$WORK_DIR" && env -u GITHUB_ACTIONS SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo 2>&1); then
  echo "Assertion failed: build_bottle.sh should abort when bottle exceeds MAX_BOTTLE_SIZE_BYTES" >&2
  exit 1
fi
if ! printf '%s\n' "$oversized_out" | grep -q "exceeds the maximum supported GitHub Release asset limit"; then
  echo "Assertion failed: expected oversized bottle error message: [$oversized_out]" >&2
  exit 1
fi
echo "Test 19 passed!"

echo "=== Test 20: Retry only GzipWriter buffer errors and reject corrupt output ==="
reset_case
(cd "$WORK_DIR" && MOCK_BOTTLE_ERROR=gzip SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo)
test "$(grep -c '^bottle --root-url' "$BREW_LOG")" -eq 2
gzip -t "$WORK_DIR/demo-1.0.0.sequoia.bottle.tar.gz"
for failure in other corrupt; do
  reset_case
  if (cd "$WORK_DIR" && MOCK_BOTTLE_ERROR="$failure" SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo); then
    echo "Unexpected success for $failure" >&2
    exit 1
  fi
  test "$(grep -c '^bottle --root-url' "$BREW_LOG")" -eq 1
  ! grep -q '^bottle --merge' "$BREW_LOG" || exit 1
done

echo "=== Test 21: Cache errors stop the build before changing kegs ==="
reset_case
if (cd "$WORK_DIR" && MOCK_CACHE_RC=1 SKIP_HOST_RESTORE=true bash "$BUILD_SCRIPT" demo); then
  echo "Expected API cache preparation failure" >&2
  exit 1
fi
if grep -Eq '^(uninstall|install) ' "$BREW_LOG"; then
  echo "Unexpected keg changes after cache failure" >&2
  exit 1
fi

echo "All build_bottle tests passed!"
