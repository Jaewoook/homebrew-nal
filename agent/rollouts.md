# Live tap operations runbooks

Rehearsed offline checks → dry-run → run → verify → rollback procedures for live tap operations. Obtain explicit user approval (identifying the target package or workflow, verification checks, and recovery steps) before running any live operation.

## Upstream formula and cask sync

**Owner**: [`scripts/sync_formulas.sh`](../scripts/sync_formulas.sh), [`.github/workflows/sync-upstream.yml`](../.github/workflows/sync-upstream.yml)

### Offline checks & dry-run

```sh
# 1. Verify automation and fixtures offline
tools/verify

# 2. Preview upstream version detection without modifying files or pushing
bash scripts/sync_formulas.sh --dry-run <formula>
bash scripts/sync_formulas.sh --dry-run --casks <cask>
```

### Run

```sh
# Option A: dispatch the GitHub Actions workflow (uses SYNC_PAT to trigger build.yml)
gh workflow run sync-upstream.yml -f formulas="<formula>" -f with_deps=true

# Option B: sync locally first, inspect the diff, then commit/push after approval
bash scripts/sync_formulas.sh --with-deps <formula>
```

### Verify

```sh
# Confirm workflow run status and any downstream bottle/cask build triggered on main
gh run list --workflow=sync-upstream.yml --limit 3
gh run list --workflow=build.yml --limit 3

# Confirm local tap files and version state pass offline checks
tools/verify
```

### Rollback

Revert the sync commit on `main` so `Formula/`, `Casks/`, `Patches/`, `.formula-versions.json`, and `.cask-versions.json` return to the last known good state:

```sh
git log --oneline -5 -- Formula/ Casks/ .formula-versions.json .cask-versions.json
git revert <bad-sync-sha>
```

## Bottle build and cask mirror publishing

**Owner**: [`.github/workflows/build.yml`](../.github/workflows/build.yml), [`scripts/build_bottle.sh`](../scripts/build_bottle.sh), [`scripts/mirror_cask.sh`](../scripts/mirror_cask.sh), [`scripts/release_lifecycle.sh`](../scripts/release_lifecycle.sh)

### Offline checks

```sh
# Verify Ruby syntax, workflows, and mocked build/mirror/release suites
tools/verify
```

### Run

```sh
# Build/mirror a formula bottle (add -f force_source_build=true to bypass fast-path mirroring)
gh workflow run build.yml -f formula="<formula>"

# Mirror a cask binary
gh workflow run build.yml -f casks="<cask>"
```

### Verify

```sh
# Confirm the workflow succeeded (including host-state restoration and linkage audit)
gh run list --workflow=build.yml --limit 3

# Confirm the GitHub Release is published (isDraft == false) with the expected archive
gh release view "<tag>" --json tagName,isDraft,assets

# Confirm the bottle/cask commit on main embeds the matching sha256
git log -n 2 --stat origin/main
```

### Rollback & release cleanup

- **Draft release after a failed run.** The publish step pushes the bot commit before publishing the draft. A failed step can leave a successful push. Inspect the run log and the `pushed` output, fetch the latest `origin/main`, and check the bot commit history and the package definition for the release tag, asset URL, and checksum.
  - If the commit reached `main` or a package references the draft, preserve the assets. Verify their checksums and finish publishing against the pushed commit, or revert the reference before considering cleanup.
  - Delete a draft only after confirming it belongs to the failed run, is still a draft, the associated commit was never pushed, and no package on `main` references it. If the push result or ownership is uncertain, preserve the draft and investigate.
- **Bad published bottle or cask commit**: revert the bot commit on `main`, delete or replace the affected release asset/tag, and re-dispatch `build.yml` (using `-f force_source_build=true` if a mirrored binary was broken).
- **Host state drift after an interrupted local build on the runner**:
  ```sh
  bash scripts/restore_host_state.sh restore formula <formula>
  # or for a cask:
  bash scripts/restore_host_state.sh restore cask <cask>
  ```

## Self-hosted runner maintenance

**Owner**: [`.github/workflows/maintain-runner.yml`](../.github/workflows/maintain-runner.yml), [`HOST_SETUP.md`](../HOST_SETUP.md)

`maintain-runner.yml` shares the `bottle-build` concurrency group (`cancel-in-progress: false`) with `build.yml`, so maintenance automatically serializes with active bottle/cask builds.

### Run

```sh
# Full maintenance (update Intel /usr/local Homebrew, upgrade kegs, autoremove, cleanup)
gh workflow run maintain-runner.yml -f upgrade_kegs=true -f cleanup=true

# Update Intel Homebrew, autoremove unused dependencies, and clean caches. Skip keg upgrades.
gh workflow run maintain-runner.yml -f upgrade_kegs=false -f cleanup=true
```

### Verify

- Check the `maintain-runner.yml` run logs (`gh run list --workflow=maintain-runner.yml --limit 3`) to confirm:
  - Intel Homebrew resolved to prefix `/usr/local`.
  - Free disk space in `df -h` meets or exceeds the `MIN_FREE_DISK_GB=20` build preflight (40–80+ GB recommended for heavy builds).
  - `brew outdated --verbose` shows no unexpected keg drift.

### Recovery

- If a single formula fails `brew upgrade`, cleanup and health reporting still run; inspect the warning in the workflow log before upgrading or pinning that keg on the host.
- If the runner launchd service stops responding on the build host, restart it following [`HOST_SETUP.md`](../HOST_SETUP.md).
