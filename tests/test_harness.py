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
        (self.repo / "scripts").mkdir()
        shutil.copyfile(ROOT / "scripts/verify", self.repo / "scripts/verify")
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
            [sys.executable, "scripts/verify", *args], cwd=self.repo, text=True, capture_output=True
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
            [ROOT / "scripts/check-commit-message", "--range", "HEAD^..HEAD"],
            cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(ci.returncode, 0, ci.stderr)

    def test_pre_commit_hook_blocks_invalid_json(self):
        (self.repo / "scripts/verify").chmod(0o755)
        self.write("broken.json", '{"dup": 1, "dup": 2}')
        self.git("add", "broken.json")
        result = subprocess.run(
            [ROOT / ".githooks/pre-commit"], cwd=self.repo, text=True, capture_output=True
        )
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("duplicate key 'dup'", result.stderr)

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

    def test_gitleaks_check_scans_affected_files_and_skips_private_names(self):
        if not shutil.which("gitleaks"):
            self.skipTest("gitleaks not installed")
        # Construct a synthetic GitHub PAT-shaped string at runtime so this test file stays clean.
        fake_token = "ghp_" + ("A1b2C3d4E5f6G7h8I9j0" * 2)[:36]
        self.write("credentials.json", f'{{"token": "{fake_token}"}}\n')
        clean = self.verify("--check", "gitleaks")
        self.assertEqual(clean.returncode, 0, clean.stderr)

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
    def run_hook(self, script, payload):
        env = os.environ.copy()
        env.pop("NAL_AGENT_GUARD", None)
        result = subprocess.run(
            [ROOT / script], input=json.dumps(payload), text=True, capture_output=True, check=True, env=env
        )
        return json.loads(result.stdout) if result.stdout else {}

    def test_guard_allows_verification_and_gates_tap_commands(self):
        for command, expected in [
            ("scripts/verify --all", "allow"),
            ("bash scripts/build_bottle.sh node", "ask"),
            ('bash "scripts/restore_host_state.sh" restore formula node', "ask"),
            ("scripts/sync_formulas.sh --dry-run", "allow"),
            ("scripts/sync_formulas.sh --push node", "ask"),
        ]:
            with self.subTest(command=command):
                result = self.run_hook("scripts/agent-guard", {"tool": "command", "text": command})
                self.assertEqual(result["decision"], expected)

    def test_codex_denies_secret_file_patch(self):
        private_path = Path("fixtures") / "signing.key"
        result = self.run_hook("scripts/agent-hooks/codex-pretooluse", {
            "tool_name": "apply_patch",
            "tool_input": {"command": f"*** Update File: {private_path}\n@@\n"},
        })
        self.assertEqual(result["hookSpecificOutput"]["permissionDecision"], "deny")

    def test_guard_denies_bare_private_filename(self):
        result = self.run_hook("scripts/agent-guard", {"tool": "command", "text": "cat signing.key"})
        self.assertEqual(result["decision"], "deny")

    def test_antigravity_asks_before_runner_actions(self):
        result = self.run_hook("scripts/agent-hooks/antigravity-pretooluse", {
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
                    [ROOT / "scripts/check-commit-message"], input=subject, text=True, capture_output=True
                )
                self.assertEqual(result.returncode, expected, result.stderr)


if __name__ == "__main__":
    unittest.main()
