# Agent boundaries

`agent/guard` is the shared tool hook policy. It blocks paths that look like secret material, including private keys and credential files. Use committed fixtures and documented examples during development.

The policy asks for approval before runner-changing Homebrew operations, bottle and cask build and publishing scripts, upstream sync with the push option, GitHub release operations or workflow dispatch, and destructive shell or Git commands. For a live change, follow the rehearsed procedures in [rollouts.md](rollouts.md) and identify the runner, package or workflow, the checks that will confirm success, and the recovery steps before requesting approval.

The guard checks Codex Edit and Write destinations and inspects command text for tap operations. Sync requests using `-p`, `--push`, or `AUTO_PUSH=true` require approval. Simple read-only commands such as `git diff` and `cat` can inspect tap scripts. Compound shell commands are checked conservatively. The client's sandbox and normal permissions still apply.

## Client setup

- **Codex** loads [.codex/hooks.json](../.codex/hooks.json) in a trusted project. Review the hook in `/hooks` to enable it. At `PreToolUse`, an operation that requires approval is blocked for the agent. The user can perform an approved operation directly. [Codex hooks documentation](https://developers.openai.com/de-DE/docs/hooks)
- **Antigravity** loads [.agents/hooks.json](../.agents/hooks.json) as a workspace hook. It uses `force_ask` for operations requiring approval.
- **OpenCode V2** loads the [workspace plugin](../.opencode/plugins/homebrew-nal-guard.ts). The plugin escalates guarded operations at permission evaluation and checks secret paths before tool execution.

The adapters need Python 3 on the client's PATH. The Codex and Antigravity command configurations locate the guard from the repository root.

## Offline verification

```sh
tools/verify --list
tools/verify --all
```

The pre-commit hook runs static checks on an isolated copy of staged files and uses Gitleaks on the staged diff. The full verifier scans tracked regular files for leaks even when their names look private. Untracked private files and symlinks are excluded.

The Bash suites run with temporary fixtures and mocked Homebrew and GitHub commands. The Python suite also exercises the verifier, commit subjects, and subprocess hook payloads for Codex and Antigravity.
