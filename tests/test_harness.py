"""Regression coverage for affected checks, commit subjects, and agent hooks."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


class VerifyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        (self.repo / "tools").mkdir()
        shutil.copyfile(ROOT / "tools/verify", self.repo / "tools/verify")
        self.git("init", "-q")
        self.write("tracked.json", "{}")
        self.write("deleted.json", "{}")
        self.git("add", ".")
        self.git("-c", "user.name=Verify Test", "-c", "user.email=verify@example.com",
                 "-c", "core.hooksPath=/dev/null", "commit", "--no-gpg-sign", "-qm", "Fixture")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True)

    def write(self, name, contents):
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents, encoding="utf-8")

    def verify(self, *args):
        return subprocess.run(
            [sys.executable, "tools/verify", *args], cwd=self.repo, text=True, capture_output=True
        )

    def test_affected_selection_skips_removed_and_linked_files(self):
        self.write("tracked.json", '{"staged": true}')
        self.git("add", "tracked.json")
        self.write("tracked.json", "{}")
        self.write("new.json", "{}")
        self.write("credentials.json", "private fixture")
        (self.repo / "deleted.json").unlink()
        (self.repo / "link.json").symlink_to("tracked.json")
        self.write("tests/test_fixture.sh", "exit 98\n")

        result = self.verify("--list")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("json 'tracked.json'", result.stdout)
        self.assertIn("json 'new.json'", result.stdout)
        self.assertIn("test 'tests/test_fixture.sh'", result.stdout)
        self.assertNotIn("deleted.json", result.stdout)
        self.assertNotIn("link.json", result.stdout)
        self.assertNotIn("credentials.json", result.stdout)

    def test_committed_change_is_selected_by_merge_base(self):
        self.write("tracked.json", '{"committed": true}')
        self.git("add", "tracked.json")
        self.git("-c", "user.name=Verify Test", "-c", "user.email=verify@example.com",
                 "-c", "core.hooksPath=/dev/null", "commit", "--no-gpg-sign", "-qm", "Change")
        result = self.verify("--list", "--check", "json")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("json 'tracked.json'", result.stdout)
        self.assertNotIn("deleted.json", result.stdout)

    def test_git_hook_and_ci_validate_the_same_subject(self):
        git_commit = [
            "git", "-c", "user.name=Verify Test", "-c", "user.email=verify@example.com",
            "-c", f"core.hooksPath={ROOT / '.githooks'}", "commit", "--no-gpg-sign", "--allow-empty", "-qm",
        ]
        rejected = subprocess.run(
            [*git_commit, "Update bottle"], cwd=self.repo, text=True, capture_output=True
        )
        self.assertNotEqual(rejected.returncode, 0)
        self.assertIn("expected type(scope): subject", rejected.stderr)
        accepted = subprocess.run(
            [*git_commit, "chore(bottle): update bottle"], cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        ci = subprocess.run(
            [ROOT / "tools/check-commit-message", "--range", "HEAD^..HEAD"],
            cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(ci.returncode, 0, ci.stderr)

    def test_pre_commit_checks_the_index_even_with_unstaged_edits(self):
        (self.repo / "tools/verify").chmod(0o755)
        self.write("broken.json", '{"dup": 1, "dup": 2}')
        self.git("add", "broken.json")
        self.write("broken.json", "{}")
        result = subprocess.run(
            [ROOT / ".githooks/pre-commit"], cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("duplicate key 'dup'", result.stderr)

        self.git("add", "broken.json")
        self.write("broken.json", "unfinished")
        self.write("unrelated.json", "unfinished")
        result = subprocess.run(
            [ROOT / ".githooks/pre-commit"], cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("json 'broken.json'", result.stdout)
        self.assertEqual((self.repo / "broken.json").read_text(), "unfinished")

    def test_staged_checks_use_index_file_types_and_paths(self):
        self.write("space in name.json", "invalid")
        self.git("add", "space in name.json")
        (self.repo / "space in name.json").unlink()
        (self.repo / "linked.json").symlink_to("tracked.json")
        self.git("add", "linked.json")
        self.git("rm", "-q", "deleted.json")
        result = self.verify("--staged", "--check", "json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAILED json 'space in name.json'", result.stderr)
        self.assertNotIn("linked.json", result.stdout)
        self.assertNotIn("deleted.json", result.stdout)

    def test_workflow_checks_plan_on_workflow_and_zizmor_config_changes(self):
        self.write(".github/workflows/ci.yml", "name: CI\non: push\njobs: {}\n")
        self.git("add", ".github/workflows/ci.yml")
        self.git("-c", "user.name=Verify Test", "-c", "user.email=verify@example.com",
                 "-c", "core.hooksPath=/dev/null", "commit", "--no-gpg-sign", "-qm", "Add workflow")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")

        self.write(".github/zizmor.yml", "rules: {}\n")
        result = self.verify("--list", "--check", "workflow")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("workflow '.github/workflows/ci.yml'", result.stdout)

    def test_gitleaks_includes_private_names_only_when_tracked(self):
        if not shutil.which("gitleaks"):
            self.skipTest("gitleaks not installed")
        # Construct a synthetic GitHub PAT-shaped string at runtime so this test file stays clean.
        fake_token = "ghp_" + ("A1b2C3d4E5f6G7h8I9j0" * 2)[:36]
        self.write("credentials.json", f'{{"token": "{fake_token}"}}\n')
        clean = self.verify("--check", "gitleaks")
        self.assertEqual(clean.returncode, 0, clean.stderr)

        self.git("add", "credentials.json")
        for mode in [[], ["--all"]]:
            result = self.verify(*mode, "--check", "gitleaks")
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertNotIn(fake_token, result.stdout + result.stderr)
        self.assertNotIn("credentials.json", self.verify("--list", "--check", "json").stdout)
        self.write("credentials.json", "{}")
        self.write("leaked.txt", f"token={fake_token}\n")
        leaked = self.verify("--check", "gitleaks")
        self.assertEqual(leaked.returncode, 1, leaked.stdout + leaked.stderr)

    def test_shell_shebang_detection_and_env_test_allowlist(self):
        self.write("scripts/posix.sh", "#!/bin/sh\necho ok\n")
        self.write("scripts/unsupported.sh", "#!/usr/bin/env fish\necho ok\n")
        self.write("fixtures/.env.test/sample.json", "{}\n")
        self.write("fixtures/.env/secret.json", "{}\n")

        listed = self.verify("--list")
        self.assertEqual(listed.returncode, 0, listed.stderr)
        self.assertIn("json 'fixtures/.env.test/sample.json'", listed.stdout)
        self.assertNotIn("fixtures/.env/secret.json", listed.stdout)

        blocked = self.verify("--check", "shell")
        self.assertEqual(blocked.returncode, 2, blocked.stdout + blocked.stderr)
        self.assertIn("Unsupported shell interpreter: 'fish'", blocked.stderr)
        (self.repo / "scripts/unsupported.sh").unlink()

        if shutil.which("zsh"):
            self.write("scripts/ok.zsh", "#!/usr/bin/env zsh\nprint -r -- ok\n")
        if shutil.which("shellcheck"):
            good = self.verify("--check", "shell")
            self.assertEqual(good.returncode, 0, good.stdout + good.stderr)

    def test_duplicate_keys_fail_and_workflow_keys_are_distinct(self):
        self.write("workflow.yml", "on: push\ntrue: enabled\n")
        self.write("invalid.json", '{"version": 1, "version": 2}')
        result = self.verify("--check", "yaml", "--check", "json")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("duplicate key 'version'", result.stderr)
        self.assertIn("1 passed, 1 failed, 0 blocked", result.stdout)
        self.write("workflow.yml", "on:\n  push: {}\n  push: {}\n")
        result = self.verify("--check", "yaml")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("duplicate key 'push'", result.stderr)


class PolicyTests(unittest.TestCase):
    def run_hook(self, script, payload, **overrides):
        env = os.environ.copy()
        env.pop("NAL_AGENT_GUARD", None)
        env.pop("AUTO_PUSH", None)
        env.update(overrides)
        result = subprocess.run(
            [ROOT / script], input=json.dumps(payload), text=True, capture_output=True, check=True, env=env
        )
        return json.loads(result.stdout) if result.stdout else {}

    def test_guard_allows_verification_and_gates_tap_commands(self):
        for command, expected in [
            ("tools/verify --all", "allow"),
            ("bash scripts/build_bottle.sh node", "ask"),
            ('bash "scripts/restore_host_state.sh" restore formula node', "ask"),
            ("scripts/sync_formulas.sh --dry-run", "allow"),
            ("scripts/sync_formulas.sh --push node", "ask"),
            ("bash scripts/sync_formulas.sh -c -p node", "ask"),
            ('env AUTO_PUSH="true" bash scripts/sync_formulas.sh --commit node', "ask"),
            ("export AUTO_PUSH=true && scripts/sync_formulas.sh node", "ask"),
            ("AUTO_PUSH=false scripts/sync_formulas.sh node", "allow"),
            ("cat scripts/build_bottle.sh", "allow"),
            ("git diff -- scripts/build_bottle.sh", "allow"),
            ('rg "release" scripts/release_lifecycle.sh', "allow"),
            ("bash -n scripts/mirror_cask.sh", "allow"),
            ("cat scripts/build_bottle.sh && bash scripts/build_bottle.sh node", "ask"),
            ("cat scripts/build_bottle.sh | bash", "ask"),
        ]:
            with self.subTest(command=command):
                result = self.run_hook("agent/guard", {"tool": "command", "text": command})
                self.assertEqual(result["decision"], expected)

    def test_sync_with_inherited_push_setting_requires_approval(self):
        payload = {"tool": "command", "text": "scripts/sync_formulas.sh --commit node"}
        result = self.run_hook("agent/guard", payload, AUTO_PUSH="true")
        self.assertEqual(result["decision"], "ask")

    def test_codex_denies_secret_file_patch(self):
        private_path = Path("fixtures") / "signing.key"
        result = self.run_hook("agent/hooks/codex-pretooluse", {
            "tool_name": "apply_patch",
            "tool_input": {"command": f"*** Update File: {private_path}\n@@\n"},
        })
        self.assertEqual(result["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_codex_checks_edit_and_write_destinations(self):
        for name in ("Edit", "Write"):
            for field in ("file_path", "filePath", "path"):
                with self.subTest(name=name, field=field):
                    event = {"tool_name": name, "tool_input": {field: "signing.key"}}
                    result = self.run_hook("agent/hooks/codex-pretooluse", event)
                    self.assertEqual(result["hookSpecificOutput"]["permissionDecision"], "deny")
            event = {"tool_name": name, "tool_input": {"file_path": "notes.md", "content": "signing.key"}}
            self.assertEqual(self.run_hook("agent/hooks/codex-pretooluse", event), {})

    def test_guard_denies_bare_private_filename(self):
        result = self.run_hook("agent/guard", {"tool": "command", "text": "cat signing.key"})
        self.assertEqual(result["decision"], "deny")

    def test_antigravity_asks_before_runner_actions(self):
        result = self.run_hook("agent/hooks/antigravity-pretooluse", {
            "toolCall": {
                "name": "run_command",
                "args": {"CommandLine": "bash scripts/build_bottle.sh node"},
            },
        })
        self.assertEqual(result["decision"], "force_ask")

    def test_commit_subjects(self):
        for subject, expected in [
            ("fix(formula/node): preserve Intel dependency", 0),
            ("feat(formula/python@3.15)!: change defaults", 0),
            ("sync: update tap", 1),
            ("fix(Formula): change defaults", 1),
            ("", 1),
        ]:
            with self.subTest(subject=subject):
                result = subprocess.run(
                    [ROOT / "tools/check-commit-message"], input=subject, text=True, capture_output=True
                )
                self.assertEqual(result.returncode, expected, result.stderr)


if __name__ == "__main__":
    unittest.main()
