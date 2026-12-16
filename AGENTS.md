# homebrew-nal agent instructions

## Task execution approval

Before modifying any files or running any commands, including read-only commands:

1. If requirements are ambiguous or have multiple interpretations, ask clarifying questions with clear options and resolve them with the user.
2. List the files you plan to create or modify, summarize the expected scope of changes, and describe the intended inspection, verification, and operational work.
3. Wait for the user's explicit approval of that scope before making any edits or executing commands.

Approval covers the agreed scope. If the work needs to expand, explain the change and obtain explicit approval before proceeding beyond that scope. Include any planned live sync, publishing, runner maintenance, and recovery actions in the scope you present for approval.

## Working in the tap

- Use a Git worktree for implementation.
- Read [ARCHITECTURE.md](ARCHITECTURE.md) for upstream sync, Intel dependency qualification, bottle and cask publishing, and host state restoration.
- Keep Intel macOS compatibility in scope when changing formulas, casks, or build scripts. Update the relevant version state and patch references when syncing a package.
- Use the existing temporary taps and mocked commands in `tests/` to verify automation changes offline.
- Read [agent/boundaries.md](agent/boundaries.md) before handling secret material, touching the live builder, pushing a sync, or publishing packages. Follow the dry-run → run → verify → rollback runbooks in [agent/rollouts.md](agent/rollouts.md), get explicit approval for live operations, and report the resulting workflow or release status.

## Verification

- Run `scripts/verify --list` to inspect the affected check plan, then run `scripts/verify`. It includes changes since the merge base with `origin/main` when present, plus staged, unstaged, and untracked changes.
- Run `scripts/verify --all` for the complete suite. Use `--base <ref>` to select another merge base, or repeat `--check` to limit checks to `shell`, `yaml`, `workflow`, `ruby`, `json`, `python`, `gitleaks`, or `test`.
- Verification needs Python 3, Git, Bash, ShellCheck, `actionlint`, `zizmor`, `gitleaks`, Ruby 3.1 or later, PyYAML, and the usual test utilities including jq, curl, shasum, zip, and unzip. On macOS, run `brew bundle` (using [Brewfile](Brewfile)) to install the local Homebrew tools, and put a recent Ruby on PATH before checking formulas. Exit status `1` means checks failed. Exit status `2` means a prerequisite or Git comparison blocked verification.

## Commit messages

Show the full proposed commit message and get approval before creating a commit. Use scoped Conventional Commits such as `fix(formula/node): preserve Intel dependency`. Mark breaking changes with `!` before the colon or a `BREAKING CHANGE` footer.

Use `git config --local core.hooksPath .githooks` to enable the local Git hooks (`.githooks/pre-commit` and `.githooks/commit-msg`) in a clone with no existing custom hook path. The PR workflow validates every PR commit and checks multi-commit PR titles for use as squash subjects.
