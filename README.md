<p align="center">
  <img src=".github/assets/logo.svg" alt="homebrew-nal logo" width="96">
</p>

<h1 align="center">homebrew-nal</h1>

<p align="center">
  A custom <a href="https://brew.sh/">Homebrew</a> tap providing automated upstream syncing and prebuilt binary bottles for <strong>macOS Intel (<code>x86_64</code>)</strong>.
</p>

<p align="center">
  <a href="https://homebrew-nal.jaewook.dev"><strong>🌐 Package Registry</strong></a> ·
  <a href="https://github.com/Jaewoook/homebrew-nal/actions/workflows/build.yml"><strong>⚙️ Build Logs</strong></a> ·
  <a href="#security--trust-model"><strong>🔒 Security &amp; Trust</strong></a> ·
  <a href="ARCHITECTURE.md"><strong>📐 Architecture</strong></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/hero-banner-dark.png">
    <source media="(prefers-color-scheme: light)" srcset=".github/assets/hero-banner-light.png">
    <img src=".github/assets/hero-banner-dark.png" alt="homebrew-nal — Prebuilt Homebrew Bottles for macOS Intel (x86_64)" width="100%">
  </picture>
</p>

---

## Package Registry Web

Explore all available packages, inspect dependencies, and monitor live builder queues through the web registry:

👉 **[https://homebrew-nal.jaewook.dev](https://homebrew-nal.jaewook.dev)**

- 🔍 **Search & Browse**: Instant search across all bottled formulas and major versioned releases.
- 📋 **Package Details**: Inspect descriptions, licenses, runtime dependencies, bottle sizes, and copy one-click install commands.
- ⚡ **Live Build Queue**: Real-time status stream of active and historical bottle builds on the runner.
- 🚀 **On-Demand Dispatch**: Request and trigger automated synchronization and bottle builds directly from the web interface.

---

## Background & Motivation

According to the official [Homebrew Support Tiers](https://docs.brew.sh/Support-Tiers) documentation:
- **Tier 3 Classification**: macOS on Intel (`x86_64`) is classified as Tier 3 ("CI coverage is unavailable; bottles will rarely be built or published").
- **Discontinued Intel Bottles**: In alignment with Apple phasing out Intel hardware, Homebrew has stopped publishing new binary bottles for Intel Macs, forcing formulae to compile from source.

Without prebuilt bottles, running `brew install` for massive developer packages (LLVM, GCC, Node, Rust) compiles entirely from source. This process takes hours, consumes tens of gigabytes of disk space, and frequently fails due to missing build dependencies in Superenv.

<p align="center">
  <img src=".github/assets/comparison.jpg" alt="Homebrew on Intel Macs (x86_64): Without homebrew-nal vs With homebrew-nal" width="100%">
</p>

**`homebrew-nal`** solves this by maintaining a dedicated self-hosted macOS Intel builder that continuously mirrors upstream `homebrew-core`, packages prebuilt binary bottles, and pours them instantly on your Mac with **zero source compilation**.

### Typical Install Time Comparison (Intel Mac `x86_64`)

| Formula | `homebrew/core` (Source Build) | `jaewoook/nal` (Prebuilt Bottle Pour) | Disk Overhead Saved |
| :--- | :--- | :--- | :--- |
| **`llvm`** | ~2–4 hours | **~5–15 seconds** | ~20+ GB build artifacts |
| **`gcc`** | ~1.5–3 hours | **~5–15 seconds** | ~10+ GB build artifacts |
| **`rust`** | ~1–2 hours | **~5–10 seconds** | ~10+ GB build artifacts |
| **`node`** | ~30–60 minutes | **~2–5 seconds** | ~4+ GB build artifacts |
| **`ffmpeg`** | ~20–45 minutes (+ codec deps) | **~2–5 seconds** | ~3+ GB build artifacts |
| **`go`** | ~10–20 minutes | **~2–5 seconds** | ~2+ GB build artifacts |

> [!NOTE]
> Source compile times are typical estimates on 4–8 core Intel Macs (varies by CPU and thermal throttling). Bottle pour times reflect local extraction/linking after download; total wall-clock time depends on your network speed.

---

## Client Usage

### 1. Tap the Repository
```bash
brew tap jaewoook/nal
```

### 2. Install Packages
Install latest version:
```bash
brew install jaewoook/nal/<formula>
```
*Examples:*
```bash
brew install jaewoook/nal/node      # Installs latest Node
brew install jaewoook/nal/rust      # Installs latest Rust
brew install jaewoook/nal/llvm      # Installs latest LLVM
```

> [!TIP]
> Browse the full catalog of available packages and copy install commands directly on the [Package Registry Web](https://homebrew-nal.jaewook.dev).

### 3. Install Specific Versions
You can directly target major versioned releases:
```bash
brew install jaewoook/nal/<formula>@<version>
```
*Examples:*
```bash
brew install jaewoook/nal/node@22   # Installs Node 22 LTS
brew install jaewoook/nal/llvm@18   # Installs LLVM 18
brew install jaewoook/nal/python@3.14
```

> [!NOTE]
> **Major Version Auto-Preservation**:
> When an unversioned formula advances its major version upstream (e.g. Node 24 → 26), previous versions are automatically preserved as `<formula>@<prev_version>` (e.g. `node@24`), ensuring your existing workflows continue to install reliably.

> [!NOTE]
> **Intel (`x86_64`) Compatibility Policy**:
> When an upstream unversioned formula drops macOS Intel support (`depends_on arch: :arm64`, such as `openjdk` 27+), `homebrew-nal` automatically selects and maintains the latest upstream versioned release that still supports Intel `x86_64` (e.g. `openjdk@25`).

### 4. Install Mirrored Casks
For macOS Intel (`x86_64`) Casks mirrored in `Casks/`:
```bash
brew install --cask jaewoook/nal/<cask>
```
Each mirrored Cask is verified to contain `x86_64` binaries (or universal Mach-O slices) and serves assets directly from GitHub Releases.

---

## Switching from `homebrew/core`

If a package was previously installed from `homebrew/core`, Homebrew prevents installing the same formula name from another tap simultaneously. To switch to `homebrew-nal`'s prebuilt bottle:

```bash
# Directly switch to the tap's bottle:
brew reinstall jaewoook/nal/<formula>

# Or cleanly uninstall from core first:
brew uninstall <formula>
brew install jaewoook/nal/<formula>
```

---

## Client FAQ & Troubleshooting

<details>
<summary><b>Q: Does this replace or modify my Homebrew installation?</b></summary>

No. `homebrew-nal` is a standard Homebrew tap. It operates cleanly inside your existing Homebrew prefix (`/usr/local`) without requiring any system modifications or patched Homebrew binaries.
</details>

<details>
<summary><b>Q: Why does Homebrew display an Intel x86_64 deprecation warning during installation?</b></summary>

Recent upstream Homebrew releases display a notice warning that macOS Intel support is Tier 3 and bottles are no longer provided by Homebrew maintainers. This is an informational notice from Homebrew core. `homebrew-nal` exists specifically to provide the bottles and mirrored binaries that upstream discontinued.
</details>

<details>
<summary><b>Q: Why is a package only available as a versioned formula (e.g. <code>openjdk@25</code> instead of <code>openjdk</code>)?</b></summary>

When an upstream project drops macOS `x86_64` support in its latest major release (for example, `openjdk` 27+ requires `:arm64`), `homebrew-nal` automatically resolves and maintains the newest upstream versioned formula that still supports Intel Macs (`openjdk@25`).
</details>

<details>
<summary><b>Q: How do I verify a bottle was poured instead of compiling from source?</b></summary>

When installing, Homebrew prints:
```text
==> Pouring <formula>--<version>.sequoia.bottle.tar.gz
```
You can also run `brew info jaewoook/nal/<formula>` to see the installed bottle tag.
</details>

---

## How It Works

```mermaid
flowchart LR
    subgraph Upstream ["1. Upstream Mirroring"]
        direction TB
        A["Homebrew Core & Cask"] -->|"Sync updates & Patches/\nIntel x86_64 fallback"| B["Formula/*.rb & Casks/*.rb"]
        B -->|"Rewrite runtime deps\nto jaewoook/nal/*"| C["Commit & Push"]
    end

    subgraph Builder ["2. Automated Builder (macOS x86_64)"]
        direction TB
        C -->|"Topological build matrix"| D["Self-Hosted Runner"]
        D -->|"Fast-path binary mirror\nor source bottle build"| E["GitHub Releases"]
        D -->|"Commit bottle/cask URL\nRestore host state"| F["main branch"]
    end

    subgraph Client ["3. Intel Mac Client"]
        direction TB
        E & F -->|"brew install jaewoook/nal/<pkg>"| G["Instant Binary Pour\nZero Source Compilation"]
    end

    Upstream --> Builder --> Client
```

---

## Security & Trust Model

Installing prebuilt binaries from any third-party Homebrew tap requires informed trust. `homebrew-nal` is designed to keep every step transparent and auditable:

- **Public Build Logs**: Every bottle is built and published via [`.github/workflows/build.yml`](.github/workflows/build.yml). All workflow runs, build commands, and linkage checks are publicly inspectable in [GitHub Actions](https://github.com/Jaewoook/homebrew-nal/actions/workflows/build.yml).
- **Upstream Recipes & Auditable Patches**: Formulas are synced automatically from upstream `homebrew/homebrew-core` (and `homebrew/homebrew-cask`). Any Intel-specific build fixes are stored explicitly in [`Patches/`](Patches/) rather than applied silently.
- **Checksum & Linkage Verification**:
  - Every bottle block embeds a `sha256` digest verified by Homebrew prior to extraction.
  - Post-build CI verifies `brew linkage` and checks for `/opt/homebrew` contamination so bottles strictly target Intel `/usr/local`.
- **Signed Bot Commits & Runner Isolation**: Automated bottle commits are pushed by `NAL Bot` with GPG signing, the build host restores clean package state between runs, and self-hosted runner workflows never execute on untrusted `pull_request` / `pull_request_target` triggers.
- **Trust Boundary & Self-Hosting**: Using this tap means trusting the maintainer's GitHub repository and self-hosted build host. If your environment prohibits third-party binaries, you can fork this repo and run your own private Intel bottle builder using **[HOST_SETUP.md](HOST_SETUP.md)**.

---

## Project Documentation

- **[ARCHITECTURE.md](ARCHITECTURE.md)**: Deep dive into the internal design, including dynamic diamond dependency deduplication (`NAL_TAP_DEDUP`), AST/block dependency qualification, Intel fallback selection, fast-path binary mirroring, Cask mirroring, host-state restoration, and topological sorting.
- **[HOST_SETUP.md](HOST_SETUP.md)**: Guide for setting up the self-hosted macOS Intel builder, configuring GitHub Actions secrets (`SYNC_PAT`), managing runner services, optional bot committer & GPG signing, and running local maintenance and test scripts.

---

## Development

Run `brew bundle` to install local verification tools from [Brewfile](Brewfile) (`actionlint`, `gitleaks`, `jq`, `shellcheck`, `zizmor`), and run `git config --local core.hooksPath .githooks` to enable the local Git hooks (`pre-commit` static/secret checks and `commit-msg` Conventional Commit validation). Run `scripts/verify --list` to see what your changes will check, `scripts/verify` to run those checks, or `scripts/verify --all` for the complete offline suite. See [AGENTS.md](AGENTS.md) for prerequisites and commit checks, and [agent boundaries](agent/boundaries.md) for optional agent hook setup.

---

## License

This project and its tap scripts are licensed under the [MIT License](LICENSE). Individual formulas and upstream packages retain their respective upstream licenses.
