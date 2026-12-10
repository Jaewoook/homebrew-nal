#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNC_DEPS_SCRIPT="${SCRIPT_DIR}/scripts/sync_dependencies.sh"
SYNC_FORMULAS_SCRIPT="${SCRIPT_DIR}/scripts/sync_formulas.sh"

if [ ! -f "$SYNC_DEPS_SCRIPT" ]; then
  echo "Error: $SYNC_DEPS_SCRIPT does not exist"
  exit 1
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$TMP_DIR/Formula"
echo "{}" > "$TMP_DIR/.formula-versions.json"

# Create a mock upstream directory with helper (Formula/h/) and libfoo (Formula/lib/)
MOCK_UPSTREAM="$TMP_DIR/upstream"
mkdir -p "$MOCK_UPSTREAM/api" "$MOCK_UPSTREAM/Formula/h" "$MOCK_UPSTREAM/Formula/lib" "$MOCK_UPSTREAM/Formula/c" "$MOCK_UPSTREAM/Formula/l" "$MOCK_UPSTREAM/Patches/helper"
cat <<'EOF' > "$MOCK_UPSTREAM/Patches/helper/fix-paths.diff"
--- a/foo
+++ b/foo
@@ -1 +1 @@
-old
+new
EOF

cat <<'EOF' > "$MOCK_UPSTREAM/Formula/h/helper.rb"
class Helper < Formula
  desc "Helper library"
  url "https://example.com/helper-1.2.3-sources.tgz"
  depends_on "cmake" => [:build, :test]

  resource "extra" do
    url "https://example.com/extra-0.9.0.tar.gz"
  end

  fails_with :gcc do
    version "11"
  end

  patch do
    file "Patches/helper/fix-paths.diff"
  end
end
EOF

cat <<'EOF' > "$MOCK_UPSTREAM/Formula/lib/libfoo.rb"
class Libfoo < Formula
  desc "Libfoo library sharded under Formula/lib"
  version "1.0.0"
  depends_on "helper"
end
EOF

cat <<'EOF' > "$MOCK_UPSTREAM/Formula/c/cmake.rb"
class Cmake < Formula
  desc "CMake build tool"
  version "4.0.0"
end
EOF

cat <<'EOF' > "$MOCK_UPSTREAM/Formula/l/linuxonly.rb"
class Linuxonly < Formula
  desc "Linux-only library"
  version "1.0.0"
end
EOF

# Create an app formula in local tap referencing helper, libfoo, cmake (build/test), and linuxonly (on_linux)
cat <<'EOF' > "$TMP_DIR/Formula/app.rb"
class App < Formula
  desc "Sample App"
  version "2.0.0"
  depends_on "cmake" => :build
  depends_on "cmake" => [:build, :test]
  depends_on "helper"
  depends_on "libfoo"

  on_linux do
    depends_on "linuxonly"
  end
end
EOF

# Run sync_dependencies offline against file:// mock upstream and API base
bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$TMP_DIR/Formula" \
  --state-file "$TMP_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  app

# Verify that Formula/helper.rb and Formula/libfoo.rb were fetched
if [ ! -f "$TMP_DIR/Formula/helper.rb" ]; then
  echo "Assertion failed: Formula/helper.rb was not created"
  exit 1
fi
if [ ! -f "$TMP_DIR/Formula/libfoo.rb" ]; then
  echo "Assertion failed: Formula/libfoo.rb (under Formula/lib/) was not created"
  exit 1
fi

# Verify that build/test (cmake) and on_linux (linuxonly) dependencies were NOT fetched
if [ -f "$TMP_DIR/Formula/cmake.rb" ]; then
  echo "Assertion failed: build/test dependency cmake.rb should NOT be fetched"
  exit 1
fi
if [ -f "$TMP_DIR/Formula/linuxonly.rb" ]; then
  echo "Assertion failed: on_linux dependency linuxonly.rb should NOT be fetched"
  exit 1
fi

# Verify that app.rb has qualified runtime dependencies: helper and libfoo
if ! grep -Fq 'depends_on "jaewoook/nal/helper"' "$TMP_DIR/Formula/app.rb"; then
  echo "Assertion failed: app.rb helper dependency was not qualified"
  exit 1
fi
if ! grep -Fq 'depends_on "jaewoook/nal/libfoo"' "$TMP_DIR/Formula/app.rb"; then
  echo "Assertion failed: app.rb libfoo dependency was not qualified"
  exit 1
fi

# Verify that .formula-versions.json contains helper and libfoo with is_dependency: true
IS_DEP=$(jq -r '.helper.is_dependency // false' "$TMP_DIR/.formula-versions.json")
if [ "$IS_DEP" != "true" ]; then
  echo "Assertion failed: helper was not marked with is_dependency: true in .formula-versions.json"
  exit 1
fi
IS_LIBFOO_DEP=$(jq -r '.libfoo.is_dependency // false' "$TMP_DIR/.formula-versions.json")
if [ "$IS_LIBFOO_DEP" != "true" ]; then
  echo "Assertion failed: libfoo was not marked with is_dependency: true in .formula-versions.json"
  exit 1
fi

# Verify that referenced patch for dependency formula was downloaded
if [ ! -f "$TMP_DIR/Patches/helper/fix-paths.diff" ]; then
  echo "Assertion failed: Patches/helper/fix-paths.diff was not downloaded"
  exit 1
fi

# Verify accurate version extraction (must not pick up fails_with "11" or resource "0.9.0" or "unknown")
HELPER_VER=$(jq -r '.helper.version // empty' "$TMP_DIR/.formula-versions.json")
if [ "$HELPER_VER" != "1.2.3" ]; then
  echo "Assertion failed: expected helper version '1.2.3', got '$HELPER_VER'"
  exit 1
fi

# Verify existing valid state entry is not clobbered on re-run when formula already exists
jq '.helper.last_updated = "2020-01-01T00:00:00Z"' "$TMP_DIR/.formula-versions.json" > "$TMP_DIR/.state.tmp" && mv "$TMP_DIR/.state.tmp" "$TMP_DIR/.formula-versions.json"
bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$TMP_DIR/Formula" \
  --state-file "$TMP_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  app
PRESERVED_TS=$(jq -r '.helper.last_updated // empty' "$TMP_DIR/.formula-versions.json")
if [ "$PRESERVED_TS" != "2020-01-01T00:00:00Z" ]; then
  echo "Assertion failed: existing valid state entry timestamp was overwritten (got '$PRESERVED_TS')"
  exit 1
fi

# Verify missing patch causes non-zero exit without creating formula/partial patch
mkdir -p "$MOCK_UPSTREAM/Formula/b"
cat <<'EOF' > "$MOCK_UPSTREAM/Formula/b/broken_dep.rb"
class BrokenDep < Formula
  desc "Missing patch dependency"
  url "https://example.com/broken-1.0.0.tar.gz"
  patch do
    file "Patches/broken_dep/missing.diff"
  end
end
EOF
cat <<'EOF' > "$TMP_DIR/Formula/app_broken.rb"
class AppBroken < Formula
  desc "Broken App"
  version "1.0.0"
  depends_on "broken_dep"
end
EOF
if bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$TMP_DIR/Formula" \
  --state-file "$TMP_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  app_broken 2>/dev/null; then
  echo "Assertion failed: sync_dependencies should fail when a referenced patch fails to download"
  exit 1
fi
if [ -f "$TMP_DIR/Formula/broken_dep.rb" ] || [ -f "$TMP_DIR/Patches/broken_dep/missing.diff" ]; then
  echo "Assertion failed: broken_dep.rb or partial patch was left behind after failed patch download"
  exit 1
fi

# --- Test: deep transitive chain, :arm64 fallback/skip, and API-backed dependency discovery ---
DEEP_DIR="$TMP_DIR/deep"
mkdir -p "$DEEP_DIR/Formula" "$MOCK_UPSTREAM/Formula/a" "$MOCK_UPSTREAM/Formula/d" "$MOCK_UPSTREAM/api"
echo "{}" > "$DEEP_DIR/.formula-versions.json"

UP_A="${MOCK_UPSTREAM}/Formula/a"
UP_D="${MOCK_UPSTREAM}/Formula/d"

# deep_app -> dep1 -> dep2 -> dep3 (depth 3)
cat <<'EOF' > "$DEEP_DIR/Formula/deep_app.rb"
class DeepApp < Formula
  desc "Deep dependency chain app"
  version "1.0.0"
  depends_on "dep1"
end
EOF
cat <<'EOF' > "$UP_D/dep1.rb"
class Dep1 < Formula
  desc "Dep level 1"
  version "1.0.0"
  depends_on "dep2"
end
EOF
cat <<'EOF' > "$UP_D/dep2.rb"
class Dep2 < Formula
  desc "Dep level 2"
  version "1.0.0"
  depends_on "dep3"
end
EOF
cat <<'EOF' > "$UP_D/dep3.rb"
class Dep3 < Formula
  desc "Dep level 3"
  version "1.0.0"
end
EOF

# armfallback: :arm64-only unversioned formula with an Intel-compatible @1 sibling
cat <<'EOF' > "$UP_A/armfallback.rb"
class Armfallback < Formula
  desc "ARM-only latest"
  url "https://example.com/armfallback-2.0.0.tar.gz"
  on_macos do
    depends_on arch: :arm64
  end
end
EOF
cat <<'EOF' > "$UP_A/armfallback@1.rb"
class ArmfallbackAT1 < Formula
  desc "Intel-compatible sibling"
  url "https://example.com/armfallback-1.0.0.tar.gz"
  depends_on "fbsubdep"
end
EOF
mkdir -p "$MOCK_UPSTREAM/Formula/f"
cat <<'EOF' > "$MOCK_UPSTREAM/Formula/f/fbsubdep.rb"
class Fbsubdep < Formula
  desc "Sub-dependency of fallback sibling"
  url "https://example.com/fbsubdep-1.0.0.tar.gz"
end
EOF

# armnolib: :arm64-only formula without any Intel-compatible sibling
cat <<'EOF' > "$UP_A/armnolib.rb"
class Armnolib < Formula
  desc "ARM-only with no Intel sibling"
  url "https://example.com/armnolib-3.0.0.tar.gz"
  on_macos do
    depends_on arch: :arm64
  end
end
EOF
cat <<'EOF' > "$UP_A/armnolib@2.rb"
class ArmnolibAT2 < Formula
  desc "ARM-only versioned sibling"
  url "https://example.com/armnolib-2.0.0.tar.gz"
  on_macos do
    depends_on arch: :arm64
  end
end
EOF

# armorphan: :arm64-only formula with NO @<ver> siblings at all (empty candidate list)
cat <<'EOF' > "$UP_A/armorphan.rb"
class Armorphan < Formula
  desc "ARM-only with no siblings"
  url "https://example.com/armorphan-1.0.0.tar.gz"
  depends_on arch: :arm64
end
EOF

# apidyn: dynamically generated runtime dep invisible to static DSL scanning
cat <<'EOF' > "$UP_A/apidyn.rb"
class Apidyn < Formula
  desc "Dynamic dependency formula"
  version "1.0.0"
  deps = MacOS.version >= :sonoma ? %w[dynlib] : %w[]
  deps.each { |d| depends_on d }
end
EOF
cat <<'EOF' > "$UP_D/dynlib.rb"
class Dynlib < Formula
  desc "Dynamically declared dependency"
  version "1.0.0"
end
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/dep1.json"
{"name":"dep1","versions":{"stable":"1.0.0"},"revision":0,"dependencies":[]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/dep2.json"
{"name":"dep2","versions":{"stable":"1.0.0"},"revision":0,"dependencies":[]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/dep3.json"
{"name":"dep3","versions":{"stable":"1.0.0"},"revision":0,"dependencies":[]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/armfallback.json"
{"name":"armfallback","versions":{"stable":"2.0.0"},"revision":0,"dependencies":[]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/armfallback@1.json"
{"name":"armfallback@1","versions":{"stable":"1.0.0"},"revision":0,"dependencies":["armfallback","fbsubdep"]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/fbsubdep.json"
{"name":"fbsubdep","versions":{"stable":"1.0.0"},"revision":0,"dependencies":[]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/armnolib.json"
{"name":"armnolib","versions":{"stable":"3.0.0"},"revision":0,"dependencies":[]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/apidyn.json"
{"name":"apidyn","versions":{"stable":"1.0.0"},"revision":0,"dependencies":["dynlib"]}
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/api/dynlib.json"
{"name":"dynlib","versions":{"stable":"1.0.0"},"revision":0,"dependencies":[]}
EOF

cat <<'EOF' > "$DEEP_DIR/Formula/mixapp.rb"
class Mixapp < Formula
  desc "App mixing arm64 fallback, skip, and dynamic deps"
  version "1.0.0"
  depends_on "armfallback"
  depends_on "armnolib"
  depends_on "armorphan"
  depends_on "apidyn"
  on_linux do
    depends_on "armfallback"
  end
end
EOF

# 1. Default (MAX_DEPTH=0) resolves the full transitive chain depth >= 3
bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$DEEP_DIR/Formula" \
  --state-file "$DEEP_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  deep_app

for deep_f in dep1 dep2 dep3; do
  if [ ! -f "$DEEP_DIR/Formula/${deep_f}.rb" ]; then
    echo "Assertion failed: deep transitive dependency ${deep_f}.rb (depth 3) was not fetched by default"
    exit 1
  fi
done

# 2. --max-depth 1 still caps depth cleanly (only direct deps fetched)
CAP_DIR="$TMP_DIR/cap"
mkdir -p "$CAP_DIR/Formula"
echo "{}" > "$CAP_DIR/.formula-versions.json"
cp "$DEEP_DIR/Formula/deep_app.rb" "$CAP_DIR/Formula/deep_app.rb"
bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$CAP_DIR/Formula" \
  --state-file "$CAP_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  --max-depth 1 \
  deep_app
if [ ! -f "$CAP_DIR/Formula/dep1.rb" ]; then
  echo "Assertion failed: --max-depth 1 should still fetch direct dependency dep1.rb"
  exit 1
fi
if [ -f "$CAP_DIR/Formula/dep2.rb" ] || [ -f "$CAP_DIR/Formula/dep3.rb" ]; then
  echo "Assertion failed: --max-depth 1 must not fetch transitive dependencies dep2.rb/dep3.rb"
  exit 1
fi

# 2b. --max-visits caps dependency node visits cleanly and rejects invalid non-numeric values
VIS_DIR="$TMP_DIR/visits"
mkdir -p "$VIS_DIR/Formula"
echo "{}" > "$VIS_DIR/.formula-versions.json"
cp "$DEEP_DIR/Formula/deep_app.rb" "$VIS_DIR/Formula/deep_app.rb"
VIS_OUT=$(bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$VIS_DIR/Formula" \
  --state-file "$VIS_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  --max-visits 2 \
  deep_app 2>&1)
if [ ! -f "$VIS_DIR/Formula/dep1.rb" ] || [ ! -f "$VIS_DIR/Formula/dep2.rb" ] || [ -f "$VIS_DIR/Formula/dep3.rb" ]; then
  echo "Assertion failed: --max-visits 2 should fetch dep1 and dep2 but stop before dep3"
  exit 1
fi
if ! printf '%s\n' "$VIS_OUT" | grep -q "Reached MAX_VISITS (2)"; then
  echo "Assertion failed: expected MAX_VISITS warning output, got: [$VIS_OUT]"
  exit 1
fi
if bash "$SYNC_DEPS_SCRIPT" --max-visits abc deep_app 2>/dev/null; then
  echo "Assertion failed: non-numeric --max-visits should fail"
  exit 1
fi

# 3. :arm64-only transitive dep falls back to Intel-compatible @<ver> sibling,
#    dep without Intel sibling is skipped, and API-declared dynamic dep is discovered
set +e
MIX_OUT=$(bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$DEEP_DIR/Formula" \
  --state-file "$DEEP_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  mixapp 2>&1)
mix_rc=$?
set -e
if [ "$mix_rc" -ne 0 ]; then
  echo "Assertion failed: sync_dependencies.sh exited $mix_rc for mixapp"
  printf '%s\n' "$MIX_OUT"
  exit 1
fi

if [ -f "$DEEP_DIR/Formula/armfallback.rb" ]; then
  echo "Assertion failed: :arm64-only armfallback.rb must not be written into the tap"
  exit 1
fi
if [ ! -f "$DEEP_DIR/Formula/armfallback@1.rb" ]; then
  echo "Assertion failed: Intel-compatible fallback armfallback@1.rb was not fetched"
  exit 1
fi
if ! echo "$MIX_OUT" | grep -q '\[FALLBACK\] Selected latest Intel-compatible version: armfallback@1'; then
  echo "Assertion failed: expected [FALLBACK] log message for armfallback dependency"
  exit 1
fi
if [ -f "$DEEP_DIR/Formula/armnolib.rb" ] || [ -f "$DEEP_DIR/Formula/armnolib@2.rb" ] || [ -f "$DEEP_DIR/Formula/armorphan.rb" ]; then
  echo "Assertion failed: :arm64-only armnolib/armorphan without Intel sibling must be skipped cleanly"
  exit 1
fi
if ! echo "$MIX_OUT" | grep -q "\[SKIP\] Dependency 'armnolib'" || ! echo "$MIX_OUT" | grep -q "\[SKIP\] Dependency 'armorphan'"; then
  echo "Assertion failed: expected [SKIP] log messages for armnolib and armorphan dependencies"
  exit 1
fi
if [ ! -f "$DEEP_DIR/Formula/dynlib.rb" ]; then
  echo "Assertion failed: API-discovered dynamic dependency dynlib.rb was not fetched"
  exit 1
fi
if [ "$(jq -r '.dynlib.is_dependency // false' "$DEEP_DIR/.formula-versions.json")" != "true" ]; then
  echo "Assertion failed: API-discovered dynamic dependency dynlib was not tracked in state JSON"
  exit 1
fi
if [ "$(jq -r '."armfallback@1".is_dependency // false' "$DEEP_DIR/.formula-versions.json")" != "true" ]; then
  echo "Assertion failed: fallback dependency armfallback@1 was not tracked in state JSON"
  exit 1
fi
if ! grep -Fq 'depends_on "jaewoook/nal/apidyn"' "$DEEP_DIR/Formula/mixapp.rb"; then
  echo "Assertion failed: mixapp.rb apidyn dependency was not qualified"
  exit 1
fi
if ! grep -Fq 'depends_on "jaewoook/nal/armfallback@1"' "$DEEP_DIR/Formula/mixapp.rb"; then
  echo "Assertion failed: mixapp.rb armfallback dependency was not remapped and qualified to jaewoook/nal/armfallback@1"
  cat "$DEEP_DIR/Formula/mixapp.rb"
  exit 1
fi
if [ ! -f "$DEEP_DIR/Formula/fbsubdep.rb" ] || ! grep -Fq 'depends_on "jaewoook/nal/fbsubdep"' "$DEEP_DIR/Formula/armfallback@1.rb"; then
  echo "Assertion failed: fallback sibling sub-dependency fbsubdep was not fetched and qualified"
  exit 1
fi
if ! grep -A2 'on_linux do' "$DEEP_DIR/Formula/mixapp.rb" | grep -Fq 'depends_on "armfallback"'; then
  echo "Assertion failed: on_linux depends_on \"armfallback\" should not be remapped"
  cat "$DEEP_DIR/Formula/mixapp.rb"
  exit 1
fi

# 3b. Dependency cycle (cyc_a -> cyc_b -> cyc_a) terminates via VISITED_FILE cycle guard (not MAX_VISITS)
mkdir -p "$MOCK_UPSTREAM/Formula/c"
cat <<'EOF' > "$MOCK_UPSTREAM/Formula/c/cyc_a.rb"
class CycA < Formula
  desc "Cycle A"
  version "1.0.0"
  depends_on "cyc_b"
end
EOF
cat <<'EOF' > "$MOCK_UPSTREAM/Formula/c/cyc_b.rb"
class CycB < Formula
  desc "Cycle B"
  version "1.0.0"
  depends_on "cyc_a"
end
EOF
CYC_DIR="$TMP_DIR/cycle"
mkdir -p "$CYC_DIR/Formula"
echo "{}" > "$CYC_DIR/.formula-versions.json"
cp "$MOCK_UPSTREAM/Formula/c/cyc_a.rb" "$CYC_DIR/Formula/cyc_a.rb"
set +e
CYC_OUT=$(perl -e 'alarm 120; exec @ARGV' bash "$SYNC_DEPS_SCRIPT" \
  --formula-dir "$CYC_DIR/Formula" \
  --state-file "$CYC_DIR/.formula-versions.json" \
  --upstream-base "file://${MOCK_UPSTREAM}" \
  --upstream-api-base "file://${MOCK_UPSTREAM}/api" \
  --tap "jaewoook/nal" \
  cyc_a 2>&1)
cyc_rc=$?
set -e
if [ "$cyc_rc" -ne 0 ]; then
  echo "Assertion failed: dependency cycle cyc_a -> cyc_b -> cyc_a did not terminate cleanly (rc=$cyc_rc)"
  printf '%s\n' "$CYC_OUT"
  exit 1
fi
if [ ! -f "$CYC_DIR/Formula/cyc_b.rb" ]; then
  echo "Assertion failed: cycle dependency cyc_b.rb was not fetched"
  exit 1
fi
if printf '%s\n' "$CYC_OUT" | grep -q "Reached MAX_VISITS"; then
  echo "Assertion failed: cycle should terminate via VISITED_FILE guard, not MAX_VISITS"
  exit 1
fi
if [ "$(jq -c 'keys | sort' "$CYC_DIR/.formula-versions.json")" != '["cyc_a","cyc_b"]' ]; then
  echo "Assertion failed: cycle should register exactly cyc_a and cyc_b in state JSON"
  jq . "$CYC_DIR/.formula-versions.json"
  exit 1
fi

# 4. Unit test: resolve_runtime_deps merges API .dependencies[] with DSL deps,
#    strips tap prefixes, excludes self/invalid names, and survives a 404 API base
source "${SCRIPT_DIR}/scripts/formula_helpers.sh"
RD_DIR="$TMP_DIR/resolve_deps"
mkdir -p "$RD_DIR"
cat <<'EOF' > "$RD_DIR/widget.rb"
class Widget < Formula
  depends_on "jaewoook/nal/dsldep"
  depends_on "cmake" => :build
  on_linux do
    depends_on "linuxonly"
  end
end
EOF
cat <<'EOF' > "$RD_DIR/widget.json"
{"name":"widget","dependencies":["apidep","jaewoook/nal/dsldep","widget","bad/../name"]}
EOF
RD_MOCK_BIN="$TMP_DIR/rd_mock_bin"
mkdir -p "$RD_MOCK_BIN"
cat > "$RD_MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
url="${@: -1}"
map_dir="${RD_CURL_MAP_DIR:-}"
if [ -n "$map_dir" ] && [ -f "$map_dir/$(basename "$url")" ]; then
  cat "$map_dir/$(basename "$url")"
  exit 0
fi
exit 22
EOF
chmod +x "$RD_MOCK_BIN/curl"

RD_RES=$(UPSTREAM_API_CACHE_DIR="" RD_CURL_MAP_DIR="$RD_DIR" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "widget" "$RD_DIR/widget.rb" "https://api.test.test/formula" "jaewoook/nal")
RD_EXPECTED=$(printf "apidep\ndsldep")
if [ "$RD_RES" != "$RD_EXPECTED" ]; then
  echo "Assertion failed: expected resolve_runtime_deps [apidep, dsldep], got: [$RD_RES]"
  exit 1
fi
mkdir -p "$TMP_DIR/empty_map"
RD_404=$(UPSTREAM_API_CACHE_DIR="" RD_CURL_MAP_DIR="$TMP_DIR/empty_map" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "widget" "$RD_DIR/widget.rb" "https://api.test.test/formula" "jaewoook/nal")
if [ "$RD_404" != "dsldep" ]; then
  echo "Assertion failed: resolve_runtime_deps should fall back to DSL deps on API 404, got: [$RD_404]"
  exit 1
fi

# 5. resolve_runtime_deps prefers Intel macOS .variations.<os>.dependencies (tahoe > sequoia > ARM64 .dependencies)
cat <<'EOF' > "$RD_DIR/varpkg.rb"
class Varpkg < Formula
  desc "Variation package"
  version "1.0.0"
end
EOF
cat <<'EOF' > "$RD_DIR/varpkg.json"
{
  "name": "varpkg",
  "dependencies": ["arm_only_dep"],
  "variations": {
    "sequoia": {
      "dependencies": ["intel_dep"]
    }
  }
}
EOF
RD_VAR=$(UPSTREAM_API_CACHE_DIR="" RD_CURL_MAP_DIR="$RD_DIR" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "varpkg" "$RD_DIR/varpkg.rb" "https://api.test.test/formula" "jaewoook/nal")
if [ "$RD_VAR" != "intel_dep" ]; then
  echo "Assertion failed: resolve_runtime_deps should prefer Intel .variations.sequoia.dependencies over ARM64 .dependencies, got: [$RD_VAR]"
  exit 1
fi

cat <<'EOF' > "$RD_DIR/tahoepkg.rb"
class Tahoepkg < Formula
  desc "Tahoe precedence package"
  version "1.0.0"
end
EOF
cat <<'EOF' > "$RD_DIR/tahoepkg.json"
{
  "name": "tahoepkg",
  "dependencies": ["arm_only_dep"],
  "variations": {
    "tahoe": {
      "dependencies": ["tahoe_dep"]
    },
    "sequoia": {
      "dependencies": ["sequoia_dep"]
    }
  }
}
EOF
RD_TAHOE=$(UPSTREAM_API_CACHE_DIR="" RD_CURL_MAP_DIR="$RD_DIR" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "tahoepkg" "$RD_DIR/tahoepkg.rb" "https://api.test.test/formula" "jaewoook/nal")
if [ "$RD_TAHOE" != "tahoe_dep" ]; then
  echo "Assertion failed: resolve_runtime_deps should prefer tahoe over sequoia variation, got: [$RD_TAHOE]"
  exit 1
fi

# Generic non-arm64/non-linux Intel variation fallback excludes arm64_* and *linux*
cat <<'EOF' > "$RD_DIR/genpkg.rb"
class Genpkg < Formula
  desc "Generic Intel variation package"
  version "1.0.0"
end
EOF
cat <<'EOF' > "$RD_DIR/genpkg.json"
{
  "name": "genpkg",
  "dependencies": ["arm_top_dep"],
  "variations": {
    "arm64_tahoe": { "dependencies": ["arm64_var_dep"] },
    "x86_64_linux": { "dependencies": ["linux_var_dep"] },
    "monterey": { "dependencies": ["generic_intel_dep"] }
  }
}
EOF
RD_GEN=$(UPSTREAM_API_CACHE_DIR="" RD_CURL_MAP_DIR="$RD_DIR" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "genpkg" "$RD_DIR/genpkg.rb" "https://api.test.test/formula" "jaewoook/nal")
if [ "$RD_GEN" != "generic_intel_dep" ]; then
  echo "Assertion failed: resolve_runtime_deps should select generic Intel variation excluding arm64_/linux, got: [$RD_GEN]"
  exit 1
fi

# Per-run API cache hit avoids re-fetching when UPSTREAM_API_CACHE_DIR is populated
RD_CACHE="$TMP_DIR/rd_cache"
mkdir -p "$RD_CACHE"
RD_FIRST=$(UPSTREAM_API_CACHE_DIR="$RD_CACHE" RD_CURL_MAP_DIR="$RD_DIR" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "genpkg" "$RD_DIR/genpkg.rb" "https://api.test.test/formula" "jaewoook/nal")
RD_CACHED=$(UPSTREAM_API_CACHE_DIR="$RD_CACHE" RD_CURL_MAP_DIR="$TMP_DIR/empty_map" PATH="$RD_MOCK_BIN:$PATH" resolve_runtime_deps "genpkg" "$RD_DIR/genpkg.rb" "https://api.test.test/formula" "jaewoook/nal")
if [ "$RD_FIRST" != "generic_intel_dep" ] || [ "$RD_CACHED" != "generic_intel_dep" ]; then
  echo "Assertion failed: UPSTREAM_API_CACHE_DIR did not serve cached API deps (first=[$RD_FIRST], cached=[$RD_CACHED])"
  exit 1
fi

echo "All sync_dependencies tests passed!"
