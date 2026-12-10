# Host & Runner Setup Guide

This guide covers everything required to set up, operate, and maintain the self-hosted macOS Intel (`x86_64`) builder and tap maintenance environment.

---

## 1. Build Host Environment

### System & Hardware Requirements
- **Operating System**: macOS 15 (Sequoia) running on native Intel hardware (`x86_64`) or Apple Silicon using Rosetta 2 (`arch -x86_64`).
- **Disk Space**: At least **20 GB of free disk space** — enforced at build time by the `MIN_FREE_DISK_GB=20` preflight in `scripts/build_bottle.sh` (wired up in `build.yml`) — for intermediate build objects when compiling large packages (e.g. LLVM, GCC, Node). **40–80+ GB is recommended** for heavy builds such as LLVM, GCC, Rust, and Qt. Note that GitHub Releases hard-limits individual assets at **2 GiB**; oversized bottles are rejected by the `MAX_BOTTLE_SIZE_BYTES` guard in `scripts/lib/bottle_helpers.sh`.
- **Homebrew Prefix**: Intel Homebrew must be installed under the standard `/usr/local` prefix. On Apple Silicon runners that also have `/opt/homebrew` (`arm64`), `scripts/restore_host_state.sh` automatically preserves and restores `/opt/homebrew` package state around every Intel formula build or Cask mirror job.
- **Required Host CLI Tools**: `jq`, `python3`, `git`, `curl`, and the GitHub CLI (`gh`, used by `scripts/try_mirror_formula_binary.sh` Fast-Path B and `build.yml` release checks/publishing). Because `scripts/build_bottle.sh` resets `PATH` to standard Intel system locations (`/usr/local/bin:...`), ensure Homebrew-installed `jq` and `gh` are available under `/usr/local/bin`. Note that GitHub Actions workflows pass `GITHUB_TOKEN`/`GH_TOKEN` automatically.

### Installing Intel Homebrew
If setting up on Apple Silicon or a fresh Intel machine:
```bash
arch -x86_64 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

Ensure `/usr/local/bin` precedes other paths in `PATH`:
```bash
echo 'eval "$(/usr/local/bin/brew shellenv)"' >> ~/.zprofile
eval "$(/usr/local/bin/brew shellenv)"
```

### Developer Tools Setup
1. **Command Line Tools (CLT)**:
   Sufficient for almost all CLI formulas and standard C/C++ builds:
   ```bash
   xcode-select --install
   ```

2. **Full Xcode (Xcode 16+)**:
   Required only for formulas building native macOS Cocoa GUI bundles (such as `pinentry-mac`) that require Interface Builder (`ibtool`):
   ```bash
   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
   sudo xcodebuild -license accept
   ```

---

## 2. GitHub Actions Permissions & Secrets

### Workflow Permissions
In your repository on GitHub:
1. Navigate to **Settings → Actions → General**.
2. Under **Workflow permissions**, select **Read and write permissions**.
3. Check **Allow GitHub Actions to approve pull request requests**.

### Personal Access Token (`SYNC_PAT`)
GitHub Actions blocks git pushes made by the default `GITHUB_TOKEN` from triggering downstream workflows (such as `build.yml`).
1. Generate a GitHub Personal Access Token (Fine-grained or Classic) with `repo` / `Contents: Read and write` scope.
2. In your repository, go to **Settings → Secrets and variables → Actions**.
3. Create a repository secret named `SYNC_PAT` and paste the token.

---

## 3. Self-Hosted Runner Administration

### Security & Account Isolation
- **Dedicated Standard User**: Run the GitHub Actions runner under a dedicated, non-administrator macOS user account (without passwordless `sudo` privileges) that owns `/usr/local`.
- **No Untrusted PR Triggers**: Never add `pull_request` or `pull_request_target` triggers to workflows targeting `self-hosted` runners (`build.yml`), as external pull requests would otherwise execute arbitrary code on the build host.

### Multi-macOS Intel Bottle Coverage
A single Intel runner can serve multiple macOS generations: building bottles on the **oldest target Intel macOS version** allows newer macOS versions to pour those bottles automatically (Homebrew accepts bottles built on older systems). If you instead build per-OS-version bottles, combine them into one bottle block with `brew bottle --merge --keep-old` rather than overwriting existing per-generation entries.

### Automated Runner Maintenance (`maintain-runner.yml`)
[`.github/workflows/maintain-runner.yml`](.github/workflows/maintain-runner.yml) keeps the Intel Homebrew installation healthy so builds do not drift against stale kegs:
- **Weekly schedule** (Sundays 03:00 UTC, gated to `refs/heads/main`): verifies Intel Homebrew resolves to prefix `/usr/local`, runs `brew update`, `brew upgrade --formula`, `brew autoremove`, and `brew cleanup --prune=all -s` (logging cache size before/after and still running cleanup even if update/upgrade fails), and always reports `df -h` on the Cellar volume, `brew --version`, and `brew outdated --verbose`. A single unbottled/pinned formula failing `brew upgrade` only emits a warning instead of aborting cleanup.
- **Serialized with builds**: the workflow shares the exact `bottle-build` concurrency group with `build.yml` (`cancel-in-progress: false`), so maintenance never races an active formula/cask build for `/usr/local/Homebrew` or formula kegs.
- **On-demand**: `workflow_dispatch` accepts `upgrade_kegs` and `cleanup` boolean toggles (both default `true`) to run just the update step or a subset of maintenance actions.

### Runner Service & Daemon Management
To keep the runner daemon running reliably as a launchd service:
```bash
# Locate and inspect the runner launchd label
SVC_LABEL=$(basename ~/Library/LaunchAgents/actions.runner.*.plist .plist)

# Start or restart the runner service
launchctl kickstart -kp "gui/$(id -u)/$SVC_LABEL"
```

### Prevent System Sleep
The build machine must remain awake across long-running compiler jobs and reboots:
```bash
# Disable system sleep
sudo pmset -a disablesleep 1

# Optional: verify power management settings
pmset -g
```
If the machine is physically secured and headless, you may optionally configure **Automatic Login** for the dedicated runner account in **System Settings → Users & Groups** so the user session and launchd agent initialize after system restarts.

---

## 4. Bot Committer & GPG Signing (Optional)

When the self-hosted runner pushes bottle blocks back to the repository, it uses an isolated committer identity. **Both custom bot naming and GPG signing are completely optional**:

- **Custom Bot Name & Email**:
  By default, commits use `NAL Bot <nal-git-system@jaewook.me>`. You can customize this by setting `BOT_NAME` and `BOT_EMAIL` in the runner's environment or repository variables:
  ```bash
  export BOT_NAME="My Tap Bot"
  export BOT_EMAIL="bot@example.com"
  ```
- **GPG Signing (Default Key with Explicit Opt-Out)**:
  Commits use `BOT_GPG_KEY` (defaulting to `024D4017DFF5360A`) when that secret key is present in the host's GPG keyring, applying `-c commit.gpgsign=true` ephemerally. Set `BOT_GPG_KEY=""` to explicitly disable GPG signing even when that key is present, or omit the key from the keyring to commit unsigned.

### Setting Up a Verified GPG Key (Optional)
If you wish to show the **Verified** badge on GitHub for bottle commits:
1. Generate a GPG key for your bot on the runner host (with a 1-year expiration for periodic rotation):
   ```bash
   gpg --batch --generate-key <<EOF
   Key-Type: EDDSA
   Key-Curve: ed25519
   Key-Usage: sign
   Name-Real: NAL Bot
   Name-Email: nal-git-system@jaewook.me
   Expire-Date: 1y
   %no-protection
   %commit
   EOF
   ```
2. Retrieve the Key ID:
   ```bash
   gpg --list-secret-keys --keyid-format=long nal-git-system@jaewook.me
   ```
3. Export the public key and add it to GitHub under **Settings → SSH and GPG keys**:
   ```bash
   gpg --armor --export nal-git-system@jaewook.me
   ```
4. Set the Key ID as `BOT_GPG_KEY` in your environment (or pass it in the workflow; use `BOT_GPG_KEY=""` to disable signing). The runner automatically applies `commit.gpgsign=true` ephemerally via `git -c` without altering local git configuration.

---

## 5. Local Maintenance Scripts

For local maintenance, testing, or manual upstream syncing, use the scripts in `scripts/`:

```bash
# Check all tracked/local formulas + casks without making changes (dry-run)
./scripts/sync_formulas.sh --dry-run

# Sync specific formula(s) to latest Intel-compatible upstream version
# (automatically falls back to latest Intel @<ver> if unversioned formula is :arm64-only)
./scripts/sync_formulas.sh node llvm gcc

# Sync specific versioned formula directly
./scripts/sync_formulas.sh node@22 llvm@18 openjdk@25

# Sync formula and automatically resolve missing runtime dependencies and Patches/
./scripts/sync_formulas.sh --with-deps node

# Sync specific Cask(s) from homebrew-cask
./scripts/sync_formulas.sh --casks ghostty

# Register specific formulas explicitly as dependencies
./scripts/sync_formulas.sh --as-dependency c-ares libuv

# Fetch missing runtime dependencies and referenced Patches/ for a formula
./scripts/sync_dependencies.sh node

# Re-qualify tap dependencies across all formulas (or specific target formulas)
./scripts/qualify_dependencies.sh
./scripts/qualify_dependencies.sh node uvwasi

# Check whether a formula qualifies for Fast-Path A/B binary mirroring (dry-run)
./scripts/try_mirror_formula_binary.sh jq --dry-run

# Build/mirror a bottle locally (auto-restores /opt/homebrew unless SKIP_HOST_RESTORE=true)
./scripts/build_bottle.sh xz
FORCE_SOURCE_BUILD=true ./scripts/build_bottle.sh xz

# Mirror and rewrite a Cask locally (auto-restores /opt/homebrew unless SKIP_HOST_RESTORE=true)
./scripts/mirror_cask.sh ghostty
SKIP_HOST_RESTORE=true ./scripts/mirror_cask.sh ghostty

# Force sync and commit changes locally
./scripts/sync_formulas.sh --force --commit

# Sync, commit, and push directly to main
./scripts/sync_formulas.sh --commit --push

# Run the repository test suite explicitly under macOS /bin/bash (Bash 3.2)
for t in tests/test_*.sh; do /bin/bash "$t"; done
```

For technical details on how these scripts resolve dependencies, select Intel-compatible fallbacks, perform binary fast-path mirroring, restore Apple Silicon host state, and deduplicate Homebrew locks, see [ARCHITECTURE.md](ARCHITECTURE.md).
