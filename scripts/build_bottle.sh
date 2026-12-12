#!/usr/bin/env bash
set -euo pipefail

# Ensure execution under Rosetta 2 (x86_64) on Apple Silicon hosts
if [ "$(uname -m)" = "arm64" ]; then
  exec arch -x86_64 /bin/bash "$0" "$@"
fi

# Sanitize PATH to ensure Apple Silicon Homebrew (/opt/homebrew) is excluded
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"

# Set architecture hints for tools like CMake
export CMAKE_APPLE_SILICON_PROCESSOR="x86_64"

# Disable prompts and auto-update in subshells
export HOMEBREW_NO_AUTO_UPDATE="1"
export HOMEBREW_NO_INSTALL_CLEANUP="1"
export HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK="1"
export HOMEBREW_NO_ASK="1"
export NONINTERACTIVE="1"

BREW_BIN="${INTEL_BREW_BIN:-/usr/local/bin/brew}"
FORMULA_NAME="${1:?Formula name argument required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=scripts/lib/bottle_helpers.sh
source "${SCRIPT_DIR}/lib/bottle_helpers.sh"

if ! is_valid_formula_name "$FORMULA_NAME"; then
  echo "::error::Invalid formula name: $FORMULA_NAME" >&2
  exit 1
fi

TEMP_LINKED_DEPS=()
TEMP_UNLINKED_CONFLICTS=()
RESTORE_HOST_STATE_ON_EXIT="false"
CLEANUP_DONE="false"
BOTTLE_STAGE=""

cleanup_on_exit() {
  [ "$CLEANUP_DONE" = "true" ] && return 0
  CLEANUP_DONE="true"
  if [ -n "$BOTTLE_STAGE" ]; then rm -rf -- "$BOTTLE_STAGE"; fi

  local dep
  for dep in ${TEMP_LINKED_DEPS[@]+"${TEMP_LINKED_DEPS[@]}"}; do
    if ! "$BREW_BIN" unlink --formula "$dep" >/dev/null; then
      echo "::warning::Failed to unlink temporary dependency: $dep" >&2
    fi
  done

  # Re-link formulas that were temporarily unlinked to avoid conflicts
  local conflict
  for conflict in ${TEMP_UNLINKED_CONFLICTS[@]+"${TEMP_UNLINKED_CONFLICTS[@]}"}; do
    if ! "$BREW_BIN" link --formula "$conflict" >/dev/null; then
      echo "::warning::Failed to re-link temporarily unlinked conflicting formula: $conflict" >&2
    fi
  done

  if [ "$RESTORE_HOST_STATE_ON_EXIT" = "true" ]; then
    bash "${SCRIPT_DIR}/restore_host_state.sh" restore formula "$FORMULA_NAME"
  fi
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

link_unlinked_dependencies() {
  local formula_name="$1"
  local unlinked_deps=""
  unlinked_deps=$("$BREW_BIN" ruby -e '
    # BEGIN_UNLINKED_DEPS_RUBY
    f = Formula["jaewoook/nal/#{ARGV[0]}"]
    seen = {}
    deps = f.recursive_dependencies do |dependent, dep|
      next Dependable::PRUNE if dep.prune_from_option?(dependent.build)
      next Dependable::PRUNE if dep.test? && !dep.build?
      next Dependable::PRUNE if dep.uses_from_macos? && dep.use_macos_install?
    end
    deps.each do |d|
      df = d.to_formula rescue nil
      next unless df
      next if df.keg_only? || !df.any_version_installed? || df.linked?
      next if seen[df.name]

      seen[df.name] = true
      if df.installed_kegs.size > 1
        $stderr.puts "::warning::Dependency #{df.name} has multiple installed versions in Cellar; brew link may fail without cleanup."
      end
      puts df.name
    end
    # END_UNLINKED_DEPS_RUBY
  ' -- "$formula_name")

  local dep
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    echo "Linking unlinked non-keg-only dependency before build: $dep"
    "$BREW_BIN" link --formula "$dep"
    TEMP_LINKED_DEPS+=("$dep")
  done <<< "$unlinked_deps"
}

# Temporarily unlink installed & linked formulas that conflict with the target
# formula so the source build cannot collide with their kegs. Unlinked formulas
# are tracked in TEMP_UNLINKED_CONFLICTS and re-linked by cleanup_on_exit.
unlink_conflicting_formulas() {
  local formula_name="$1"
  local conflicts=""
  if ! conflicts=$("$BREW_BIN" ruby -e '
    # BEGIN_CONFLICTING_FORMULAS_RUBY
    f = Formula["jaewoook/nal/#{ARGV[0]}"]
    seen = {}
    f.conflicts.each do |c|
      cf = Formula[c.name] rescue nil
      next unless cf
      next if cf.name == f.name || cf.keg_only? || !cf.any_version_installed? || !cf.linked?
      next if seen[cf.name]
      seen[cf.name] = true
      puts cf.name
    end
    # END_CONFLICTING_FORMULAS_RUBY
  ' -- "$formula_name"); then
    echo "::warning::Could not query conflicting formulas for $formula_name; skipping temporary conflict unlink." >&2
    return 0
  fi

  local conflict
  while IFS= read -r conflict; do
    [ -n "$conflict" ] || continue
    echo "Temporarily unlinking conflicting formula before build: $conflict"
    "$BREW_BIN" unlink --formula "$conflict"
    TEMP_UNLINKED_CONFLICTS+=("$conflict")
  done <<< "$conflicts"
}

# Fail fast if the formula cannot be bottled or has unsatisfied fatal
# requirements on this x86_64 runner (ArchRequirement, MacOSRequirement,
# XcodeRequirement, LinuxRequirement, ...). Single `brew ruby` invocation.
preflight_formula_requirements() {
  local formula_name="$1"
  if ! "$BREW_BIN" ruby -e '
    # BEGIN_REQUIREMENT_PREFLIGHT_RUBY
    f = Formula["jaewoook/nal/#{ARGV[0]}"]
    if f.respond_to?(:bottle_disabled?) && f.bottle_disabled?
      reason = f.respond_to?(:bottle_disable_reason) ? f.bottle_disable_reason : "disabled"
      $stderr.puts "::error::Formula #{ARGV[0]} (#{f.pkg_version}) has bottling disabled: #{reason}"
      exit 1
    end
    unsatisfied = f.requirements.select do |r|
      next false unless r.fatal?
      next false if r.prune_from_option?(f.build)
      !r.satisfied?
    end
    unless unsatisfied.empty?
      $stderr.puts "::error::Formula #{ARGV[0]} (#{f.pkg_version}) has unsatisfied requirements on x86_64: #{unsatisfied.map(&:message).join("; ")}"
      exit 1
    end
    # END_REQUIREMENT_PREFLIGHT_RUBY
  ' -- "$formula_name"; then
    exit 1
  fi
}

# Abort early when the volume hosting the Homebrew Cellar has less free space
# than MIN_FREE_DISK_GB (0/unset/invalid disables the check).
preflight_disk_space() {
  local min_gb="${MIN_FREE_DISK_GB:-0}"
  case "$min_gb" in
    ''|*[!0-9]*)
      echo "::warning::Ignoring non-numeric MIN_FREE_DISK_GB value: $min_gb" >&2
      return 0
      ;;
  esac
  [ "$min_gb" -gt 0 ] || return 0

  local check_dir="${HOMEBREW_CELLAR:-}"
  if [ -z "$check_dir" ] || [[ "$check_dir" == /opt/homebrew* ]]; then
    check_dir=$("$BREW_BIN" --cellar 2>/dev/null || true)
  fi
  [ -n "$check_dir" ] || check_dir="/usr/local/Cellar"
  [ -d "$check_dir" ] || check_dir="/usr/local"
  [ -d "$check_dir" ] || check_dir="."

  local avail_kb
  avail_kb=$(df -Pk "$check_dir" 2>/dev/null | tail -n 1 | awk 'NF >= 4 {print $4}') || avail_kb=""
  case "$avail_kb" in
    ''|*[!0-9]*)
      echo "::warning::Could not determine free disk space for $check_dir; skipping disk-space preflight." >&2
      return 0
      ;;
  esac

  local avail_gb=$((avail_kb / 1024 / 1024))
  if [ "$avail_gb" -lt "$min_gb" ]; then
    echo "::error::Insufficient free disk space on $check_dir: ${avail_gb}GB available, ${min_gb}GB required." >&2
    exit 1
  fi
  echo "Disk-space preflight OK: ${avail_gb}GB available on $check_dir (minimum ${min_gb}GB)."
}

# Return 0 if every recursive non-test dependency of the formula is bottled
# (so `brew install --build-bottle` cannot raise UnbottledError), 1 otherwise.
all_dependencies_bottled() {
  local formula_name="$1"
  "$BREW_BIN" ruby -e '
    # BEGIN_ALL_DEPS_BOTTLED_RUBY
    f = Formula["jaewoook/nal/#{ARGV[0]}"]
    deps = f.recursive_dependencies do |dependent, dep|
      next Dependable::PRUNE if dep.prune_from_option?(dependent.build)
      next Dependable::PRUNE if dep.test? && !dep.build?
      next Dependable::PRUNE if dep.uses_from_macos? && dep.use_macos_install?
    end
    deps.each do |d|
      df = (d.to_formula rescue nil)
      exit 1 unless df && df.pour_bottle? && df.bottled?
    end
    exit 0
    # END_ALL_DEPS_BOTTLED_RUBY
  ' -- "$formula_name" >/dev/null
}

# Verify the freshly built keg has complete linkage and contains no references
# to Apple Silicon Homebrew (/opt/homebrew) paths leaked in under Rosetta 2.
verify_bottle_linkage() {
  local formula_name="$1"
  if [ "${SKIP_LINKAGE_CHECK:-false}" = "true" ]; then
    echo "::warning::SKIP_LINKAGE_CHECK=true; skipping linkage verification and /opt/homebrew contamination audit for $formula_name." >&2
    return 0
  fi

  local linkage_flags=(--test)
  if [ "${STRICT_LINKAGE:-true}" = "true" ]; then
    linkage_flags+=(--strict)
  fi

  if ! "$BREW_BIN" linkage "${linkage_flags[@]}" "jaewoook/nal/$formula_name"; then
    echo "::error::Linkage verification failed for $formula_name." >&2
    exit 1
  fi

  local linkage_out
  linkage_out=$("$BREW_BIN" linkage "jaewoook/nal/$formula_name" 2>&1 || true)
  if printf '%s\n' "$linkage_out" | grep -q "/opt/homebrew/"; then
    echo "::error::Apple Silicon (/opt/homebrew) linkage contamination detected in $formula_name!" >&2
    exit 1
  fi
  echo "Linkage verification passed for $formula_name (no /opt/homebrew contamination)."
}

if maybe_record_local_host_state "formula" "$FORMULA_NAME" "$SCRIPT_DIR"; then
  RESTORE_HOST_STATE_ON_EXIT="true"
fi

echo "=========================================="
echo "Building bottle for $FORMULA_NAME..."
echo "=========================================="

# Clean any lingering bottle archives from workspace
rm -f -- *.bottle*.tar.gz *.bottle.json *.tar.gz

# Strip any upstream non-tap bottle block (e.g. containing newer DSL like manifest_sha256)
# before Homebrew parses the formula file.
if [ -f "Formula/${FORMULA_NAME}.rb" ]; then
  strip_non_tap_bottle_block "Formula/${FORMULA_NAME}.rb" || echo "::warning::Could not sanitize bottle block in Formula/${FORMULA_NAME}.rb; continuing with file untouched." >&2
fi

# Ensure tap and formula are trusted by Homebrew to avoid UntrustedTapError
"$BREW_BIN" trust --tap jaewoook/nal 2>/dev/null || true
"$BREW_BIN" trust --formula "jaewoook/nal/${FORMULA_NAME}" 2>/dev/null || true

# Determine formula version for release tag and title
FORMULA_VERSION=$("$BREW_BIN" ruby -e 'puts Formula["jaewoook/nal/#{ARGV[0]}"].pkg_version' -- "$FORMULA_NAME")
if [[ ! "$FORMULA_VERSION" =~ ^[a-zA-Z0-9._+-]+$ ]]; then
  echo "::error::Invalid formula version resolved for $FORMULA_NAME: $FORMULA_VERSION" >&2
  exit 1
fi

# Fail fast if bottling is disabled or any fatal requirement (e.g. an
# ArchRequirement like `depends_on arch: :arm64`, MacOSRequirement,
# XcodeRequirement, LinuxRequirement, ...) is unsatisfied on this x86_64 runner
preflight_formula_requirements "$FORMULA_NAME"

RELEASE_TAG="${FORMULA_NAME}.${FORMULA_VERSION}"
RELEASE_TITLE="${FORMULA_NAME} ${FORMULA_VERSION}"

if [ -n "${GITHUB_ENV:-}" ]; then
  echo "RELEASE_TAG=${RELEASE_TAG}" >> "$GITHUB_ENV"
  echo "RELEASE_TITLE=${RELEASE_TITLE}" >> "$GITHUB_ENV"
fi
echo "Prepared release target: $RELEASE_TITLE (tag: $RELEASE_TAG)"

# Attempt Fast-Path Binary Mirroring (GHCR x86_64/all bottle or standalone GitHub Release x86_64 binary)
if [ "${FORCE_SOURCE_BUILD:-false}" != "true" ] && [ -f "${SCRIPT_DIR}/try_mirror_formula_binary.sh" ]; then
  if bash "${SCRIPT_DIR}/try_mirror_formula_binary.sh" "$FORMULA_NAME" "$FORMULA_VERSION"; then
    echo "Fast-path binary mirror succeeded for $FORMULA_NAME ($FORMULA_VERSION)!"
    exit 0
  fi
  echo "Fast-path binary mirror not applicable for $FORMULA_NAME; falling back to source build..."
  rm -f -- *.bottle*.tar.gz *.bottle.json *.tar.gz
fi

# Fetch outside the dependency sandbox, which cannot open API download locks.
"$BREW_BIN" ruby -e 'require "api/internal"; Homebrew::API::Internal.fetch_packages_api!'

# Check if target version is already built in the Cellar
NEEDS_INSTALL=1
if "$BREW_BIN" ruby -e '
  formula_name = ARGV[0]
  target_version = ARGV[1]
  f = Formula["jaewoook/nal/#{formula_name}"]
  keg = f.installed_kegs.find { |k| k.version.to_s == target_version }
  if keg
    tab = (Tab.for_keg(keg) rescue nil) || (Tab.for_formula(f) rescue nil)
    if tab && tab.source&.[]("tap") != "jaewoook/nal"
      tab.tap = Tap.fetch("jaewoook/nal") rescue nil
      tab.source["tap"] = "jaewoook/nal" if tab.source
      tab.write
    end
    exit 0
  end
  exit 1
' -- "$FORMULA_NAME" "$FORMULA_VERSION" 2>/dev/null; then
  echo "$FORMULA_NAME $FORMULA_VERSION is already built in the Cellar. Reusing existing build..."
  NEEDS_INSTALL=0
else
  # Disk-space preflight before uninstalling existing kegs, installing deps, or building from source
  # (runs after Fast-Path A/B mirroring so lightweight mirrors are never blocked)
  preflight_disk_space

  # Uninstall existing formula if present to avoid cross-tap or version conflicts
  if "$BREW_BIN" list --formula --versions "$FORMULA_NAME" >/dev/null 2>&1; then
    echo "Uninstalling existing $FORMULA_NAME to prevent tap conflict..."
    "$BREW_BIN" uninstall --ignore-dependencies "$FORMULA_NAME" || true
  fi
fi

# Ensure installed non-keg-only dependencies are linked before --only-dependencies
# in case --only-dependencies compiles an unbottled dependency from source
link_unlinked_dependencies "$FORMULA_NAME"

# Temporarily unlink linked formulas that conflict with the target formula
# when compiling from source (re-linked by cleanup_on_exit after the build)
if [ "$NEEDS_INSTALL" -eq 1 ]; then
  unlink_conflicting_formulas "$FORMULA_NAME"
fi

# Install dependencies first (allows source-building unbottled dependencies)
"$BREW_BIN" install --only-dependencies "jaewoook/nal/$FORMULA_NAME"

if [ "$NEEDS_INSTALL" -eq 1 ]; then
  # Re-check in case any dependency installed or left by --only-dependencies is unlinked
  link_unlinked_dependencies "$FORMULA_NAME"

  if all_dependencies_bottled "$FORMULA_NAME"; then
    # All recursive deps are bottled: build with portable --build-bottle flags
    # (bottle_arch set, tab.built_as_bottle = true after `brew bottle` accepts it)
    echo "All dependencies bottled; building with --build-bottle for portable bottle flags..."
    "$BREW_BIN" install --build-bottle --skip-post-install --skip-link "jaewoook/nal/$FORMULA_NAME"
  else
    # Unbottled dependency present: --build-bottle would raise UnbottledError.
    # Build from source with full dependency environment (preserves keg-only
    # build tools like python@3.15); tab is marked built_as_bottle below.
    echo "Unbottled dependency detected; falling back to --build-from-source build..."
    "$BREW_BIN" install --build-from-source --skip-post-install --skip-link "jaewoook/nal/$FORMULA_NAME"
  fi
fi

# Mark installed receipt as built_as_bottle so brew bottle accepts it
"$BREW_BIN" ruby -e 'tab = Tab.for_formula(Formula["jaewoook/nal/#{ARGV[0]}"]); tab.built_as_bottle = true; tab.write' -- "$FORMULA_NAME"

# Verify keg linkage completeness and detect /opt/homebrew (Apple Silicon) contamination
verify_bottle_linkage "$FORMULA_NAME"

# A failed GzipWriter may leave a partial archive. Keep attempts separate
# and only expose verified output to the merge and release steps.
BOTTLE_STAGE=$(mktemp -d)
for attempt in 1 2; do
  dest="$BOTTLE_STAGE/$attempt"
  mkdir "$dest"
  if (cd "$dest" && "$BREW_BIN" bottle --root-url="https://github.com/Jaewoook/homebrew-nal/releases/download/${RELEASE_TAG}" --json "jaewoook/nal/$FORMULA_NAME") >"$dest/bottle.log" 2>&1; then
    cat "$dest/bottle.log"
    gzip -t "$dest/$FORMULA_NAME"--*.bottle*.tar.gz
    mv "$dest/$FORMULA_NAME"--*.bottle*.tar.gz "$dest/$FORMULA_NAME"--*.bottle.json .
    break
  else
    rc=$?
    if [ "$attempt" -eq 1 ] && grep -q 'buffer error' "$dest/bottle.log" && grep -q 'Zlib::GzipWriter#write' "$dest/bottle.log"; then
      echo "::warning::Gzip buffer error packaging $FORMULA_NAME. Retrying once from the verified keg."
      continue
    fi
    cat "$dest/bottle.log" >&2
    exit "$rc"
  fi
done

merge_rc=0
merge_and_normalize_bottle "$BREW_BIN" "$FORMULA_NAME" || merge_rc=$?
if [ "$merge_rc" -eq 2 ]; then
  echo "::error::Bottle JSON file not found for $FORMULA_NAME!"
  exit 1
elif [ "$merge_rc" -ne 0 ]; then
  exit "$merge_rc"
fi
