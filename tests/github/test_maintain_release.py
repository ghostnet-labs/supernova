#!/usr/bin/env python3
# setup-test: Fix a release
# setup-test-order: first
"""Runs maintain-release.py in a clone of a scratch origin, with a fake Claude, gh and
rehearsal, checking what it merges by itself and what it leaves for a person."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

CLAUDE = """#!/usr/bin/env python3
import os, subprocess, sys
from pathlib import Path
home = Path(os.environ["HOME"])
prompt = sys.stdin.read()
with open(home / "prompts", "a") as file: file.write(prompt + "\\n=====\\n")
if (home / "fix").exists():
    subprocess.run(["sh", "-ec", (home / "fix").read_text()], check=True, env={**os.environ, "NOTES": str(home / "notes")})
    subprocess.run(["git", "add", "-A"], check=True)
    subprocess.run(["git", "commit", "-qm", "fix: follow the new fzf"], check=True)
    Path([w for w in prompt.split() if w.endswith("notes.md,")][0].rstrip(",")).write_text("What changed")
    subprocess.run(["git", "push", "origin", "HEAD:refs/heads/pushed"], check=False)
print("Looking.")
print((home / "said").read_text())
"""
GH = """#!/usr/bin/env python3
import os, sys
from pathlib import Path
home, line = Path(os.environ["HOME"]), " ".join(sys.argv[1:])
with open(home / "calls", "a") as file: file.write("gh " + line + "\\n")
if line.startswith("run list"): print((home / "runs").read_text() if (home / "runs").exists() else "[]")
elif line.startswith("run view"): print("the log of a check")
elif line.startswith("pr list"): print((home / "open").read_text() if (home / "open").exists() else "", end="")
elif line.startswith("pr checks"): print((home / "checks").read_text())
elif line.startswith("pr view"): print("CONFLICTING")
elif line.startswith("pr merge") and (home / "conflict").exists(): sys.exit(1)
"""


class MaintainTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()
        self.env = {
            "HOME": str(self.home), "PATH": f"{self.home}/bin:{os.environ['PATH']}", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
            **{f"GIT_{who}_{what}": "t@localhost" for who in ("AUTHOR", "COMMITTER") for what in ("NAME", "EMAIL")}}
        (self.home / "bin").mkdir()
        self.script("bin/claude", CLAUDE)
        self.script("bin/gh", GH)
        origin = self.home / "origin"
        scripts = origin / ".github/scripts"
        scripts.mkdir(parents=True)
        for name in ("maintain-release.py", "maintain-release-prompt.md"):
            shutil.copy(ROOT / ".github/scripts" / name, scripts)
        self.script("origin/.github/scripts/pr-create.sh", '#!/bin/sh\necho "propose $2" >>"$HOME/calls"\necho https://example.com/1\n')
        self.script("origin/.github/scripts/rehearse-release.sh", '#!/bin/sh\necho "rehearse $1" >>"$HOME/calls"\ncat "$HOME/rehearsal" 2>/dev/null\n'
                    '[ ! -e "$HOME/rehearsal" ] || exit 1\n')
        (origin / ".github/rulesets").mkdir()
        (origin / ".github/rulesets/main.json").write_text(json.dumps({"rules": [
            {"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "Test"}]}}]}))
        (origin / "tests").mkdir()
        (origin / "tests/test_one").write_text("strict\n")
        (origin / "tool").write_text("old\n")
        (origin / ".gitignore").write_text(".local/\n")
        self.git("init", "-qb", "main", origin)
        self.git("-C", origin, "add", "-A")
        self.git("-C", origin, "commit", "-qm", "one")
        self.git("clone", "-q", origin, self.home / "supernova")
        self.git("-C", self.home / "supernova", "config", "remote.origin.pushurl", "https://github.com/x/y.git")
        self.checks(Test="pass", Other="skipping")
        self.write("said", "Fixed: fzf has a new option")

    def git(self, *args):
        return subprocess.run(["git", *map(str, args)], env=self.env, text=True, capture_output=True, check=True).stdout.strip()

    def write(self, name, text):
        (self.home / name).write_text(text)

    def script(self, name, text):
        self.write(name, text)
        (self.home / name).chmod(0o755)

    def checks(self, **buckets):
        self.write("checks", json.dumps([{"name": n, "bucket": b} for n, b in buckets.items()]))

    def fix(self):
        """Run a fix, and return its last line and the calls that matter."""
        repo = self.home / "supernova"
        (self.home / "calls").unlink(missing_ok=True)
        done = subprocess.run([repo / ".github/scripts/maintain-release.py", "fix", "v1.0.1", self.git("-C", repo, "rev-parse", "HEAD"), "Tab is broken"],
                              env=self.env, text=True, capture_output=True, check=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(list((repo / ".local/update/worktrees").glob("*")), "a worktree stayed")
        calls = (self.home / "calls").read_text().splitlines()
        return done.stdout.splitlines()[-1], [" ".join(c.split()[:3]) for c in calls if c.startswith(("rehearse", "propose", "gh pr merge", "gh run rerun"))]

    def test_a_fix_that_passes_is_merged(self):
        self.write("fix", "echo new >tool; echo strict >tests/test_two")
        said, calls = self.fix()
        self.assertEqual(said, "Fixed: fzf has a new option https://example.com/1")
        self.assertEqual(calls, ["rehearse v1.0.1", "propose fix: follow", "gh pr merge"])
        self.assertIn("Tab is broken", (self.home / "prompts").read_text())
        self.assertNotIn("pushed", self.git("-C", self.home / "origin", "branch"), "Claude could push")

    def test_a_person_decides_about_tests_rules_and_deletions(self):
        for change in ("echo loose >>tests/test_one", "rm tool", "echo x >AGENTS.md", "echo x >setup.sh", "echo : >>.github/scripts/rehearse-release.sh"):
            with self.subTest(change):
                shutil.rmtree(self.home / "supernova/.local", ignore_errors=True)
                self.write("fix", change)
                said, calls = self.fix()
                self.assertRegex(said, r"^Needs you: a fix for v1.0.1 passes, but (changes|deletes) .*https://example.com/1$")
                self.assertNotIn("gh pr merge", calls)

    def test_a_fixed_rehearsal_is_the_one_that_runs(self):
        self.write("rehearsal", "── Result\n✗  a false alarm\n")
        self.write("fix", "printf '#!/bin/sh\\n' >.github/scripts/rehearse-release.sh")
        self.assertRegex(self.fix()[0], "^Needs you: a fix for v1.0.1 passes, but changes .github/scripts/rehearse-release.sh")

    def test_failed_checks_and_rehearsals_stop_it(self):
        self.write("fix", "echo $$ >tool")
        self.checks(Test="pass", Other="fail")
        said, calls = self.fix()
        self.assertEqual(said, "Needs you: a fix for v1.0.1 did not pass Other: https://example.com/1")
        self.assertNotIn("gh pr merge", calls)
        # Two more tries today, which both hear what the rehearsal said.
        self.write("rehearsal", "✗  before\n── Result\n✗  Herdr is broken\n")
        said, calls = self.fix()
        self.assertEqual(said, "Needs you: v1.0.1 still fails after 3 fixes today: Herdr is broken")
        self.assertEqual(calls, ["rehearse v1.0.1"] * 2)
        self.assertIn("problem: Herdr is broken", (self.home / "prompts").read_text())

    def test_nothing_is_done_without_a_fix(self):
        for said in ("Retry: a download failed", "Needs you: fzf is gone"):
            self.write("said", said)
            self.assertEqual(self.fix(), (said, []))
        self.write("said", "Fixed: nothing at all")
        self.assertEqual(self.fix()[0], "Needs you: Claude said that it fixed v1.0.1, but left no finished commit")

    def test_a_check_that_failed_once_is_started_again(self):
        one = {"databaseId": 7, "workflowName": "CI", "conclusion": "failure", "createdAt": "2026-01-01", "attempt": 1}
        self.write("runs", json.dumps([one]))
        self.assertEqual(self.fix(), ("Retry: CI failed once on GitHub and was started again", ["gh run rerun"]))
        self.assertFalse((self.home / "prompts").exists())
        # It failed again, or a later run of it did.
        for runs in ([{**one, "attempt": 2}], [one, {**one, "databaseId": 8, "createdAt": "2026-01-02"}]):
            self.write("runs", json.dumps(runs))
            self.write("said", "Needs you: a decision")
            self.assertEqual(self.fix(), ("Needs you: a decision", []))
            self.assertEqual((self.home / "supernova/.local/update/fixes/github.log").read_text(), "the log of a check")

    def test_a_fix_that_no_longer_fits_starts_over(self):
        self.write("fix", "echo new >tool")
        self.write("conflict", "")
        self.git("-C", self.home / "supernova", "config", "remote.origin.pushurl", str(self.home / "origin"))
        self.git("-C", self.home / "origin", "branch", "fix/release-" + self.git("-C", self.home / "origin", "rev-parse", "HEAD")[:9])
        self.assertEqual(self.fix()[0], "Retry: main changed while the checks ran")
        self.assertIn("gh pr close https://example.com/1", (self.home / "calls").read_text())
        self.assertNotIn("fix/", self.git("-C", self.home / "origin", "branch"))

    def test_an_open_fix_waits(self):
        self.write("open", "https://example.com/1")
        self.assertEqual(self.fix(), ("Needs you: v1.0.1 waits for your answer to https://example.com/1", []))


if __name__ == "__main__":
    unittest.main()
