#!/usr/bin/env python3
# setup-test: Agent status for the Zellij sidebar
"""Tests for the zj-radar command the Codex and Claude hooks run.

The expected Codex messages were recorded from the zj-radar 0.4.1 program it replaced.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from collections.abc import Callable
from pathlib import Path


SCRIPT = Path(__file__).parents[2] / "dotfiles" / ".bin" / "zj-radar"


def tool(name: str, command: str = "", event: str = "PreToolUse") -> dict[str, object]:
    return {"hook_event_name": event, "tool_name": name, "tool_input": {"command": command}}


def prompt(text: str) -> dict[str, object]:
    return {"hook_event_name": "UserPromptSubmit", "prompt": text}


def stop(message: str) -> dict[str, object]:
    return {"hook_event_name": "Stop", "last_assistant_message": message}


# Each event with the status, message and task the sidebar gets for it.
EXPECTED = (
    (prompt("\n  fix the tests  \nand lint"), "running", "working", "fix the tests"),
    (prompt("Yes!"), "running", "working", ""),
    (prompt("/side what is this"), "running", "working", ""),
    (prompt("<task-notification>done"), "running", "working", ""),
    (tool("Bash", "cd /x && git push"), "running", "pushing", ""),
    (tool("Bash", "cargo test --all", "PostToolUse"), "running", "running tests", ""),
    (tool("Bash", "/usr/bin/ls latest"), "running", "running ls", ""),
    (tool("apply_patch"), "running", "editing files", ""),
    (tool("mcp__linear__list_issues"), "running", "using list_issues", ""),
    (tool("update_plan"), "running", "working", ""),
    ({"hook_event_name": "PermissionRequest"}, "pending", "approval requested", ""),
    (
        {"hook_event_name": "PermissionRequest", "tool_input": {"description": "Push it"}},
        "pending",
        "Push it",
        "",
    ),
    ({"hook_event_name": "SubagentStart"}, "running", "delegating", ""),
    ({"hook_event_name": "SubagentStop", "last_assistant_message": "Found it"}, "running", "Found it", ""),
    (stop("All done"), "done", "All done", ""),
    (stop("All done.\nShall I push?\n"), "pending", "Shall I push?", ""),
    (stop("é" * 600), "done", "é" * 512, ""),
)

# The same for Claude, with the event fields Claude Code 2.1.318 sends.
CLAUDE_EXPECTED = (
    (prompt("fix the tests"), "running", "working", "fix the tests"),
    (tool("Edit"), "running", "editing files", ""),
    (tool("Agent"), "running", "delegating", ""),
    (
        {"hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": {"description": "Push it"}},
        "pending",
        "Push it",
        "",
    ),
    (
        {
            "hook_event_name": "PermissionRequest",
            "tool_name": "AskUserQuestion",
            "tool_input": {"questions": [{"question": "Tabs or spaces?"}, {"question": "Why?"}]},
        },
        "pending",
        "Tabs or spaces?",
        "",
    ),
    (stop("All done"), "done", "All done", ""),
    ({"hook_event_name": "StopFailure", "error": "rate_limit"}, "error", "rate_limit", ""),
    ({"hook_event_name": "SessionEnd", "reason": "clear"}, "idle", "", ""),
    # Esc on a question, from 2.1.335 on. Nothing else follows it.
    ({"hook_event_name": "Interrupt", "reason": "permission_denied"}, "idle", "", ""),
)


class ZjRadarTest(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.environment = {
            "PATH": f"{self.root}:{os.environ['PATH']}",
            "HOME": str(self.root),
            "ZELLIJ": "0",
            "ZELLIJ_PANE_ID": "7",
        }

    def notify(self, event: object, *options: str, agent: str = "codex", **environment: str) -> str:
        completed = subprocess.run(
            [str(SCRIPT), "notify", agent, *options],
            input=event if isinstance(event, str) else json.dumps(event),
            env=self.environment | environment,
            cwd=self.root,
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=True,
        )
        return completed.stdout

    def message(self, event: dict[str, object], cwd: Path, agent: str = "codex") -> dict[str, object]:
        return json.loads(self.notify({"cwd": str(cwd), **event}, "--dry-run", agent=agent))

    def fake_zellij(self, body: str) -> None:
        zellij = self.root / "zellij"
        zellij.write_text(f"#!/bin/sh\n{body}\n")
        zellij.chmod(0o755)

    def test_events_become_the_recorded_messages(self) -> None:
        expected = [("codex", *row) for row in EXPECTED] + [("claude", *row) for row in CLAUDE_EXPECTED]
        for agent, event, status, message, task in expected:
            with self.subTest(agent=agent, event=event):
                self.assertEqual(
                    self.message(event, self.root, agent),
                    {
                        "v": 1,
                        "source": agent,
                        "pane": {"type": "terminal", "id": 7},
                        "status": status,
                        "repo": "",
                        "branch": "",
                        "msg": message,
                        "task": task,
                    },
                )

    def test_nothing_is_sent_without_a_usable_event_or_pane(self) -> None:
        self.assertEqual(self.notify({**stop("x"), "transcript_path": None}, "--dry-run"), "")
        for event in ("", "{", "[]", '{"hook_event_name": "SessionStart"}'):
            self.assertEqual(self.notify(event, "--dry-run"), "", event)
        self.assertEqual(self.notify(stop("x"), "--dry-run", ZELLIJ_PANE_ID="plugin_3"), "")
        del self.environment["ZELLIJ"]
        self.assertEqual(self.notify(stop("x"), "--dry-run"), "")

    def test_the_claude_hooks_leave_a_finished_session_done(self) -> None:
        settings = json.loads((SCRIPT.parents[1] / ".claude" / "settings.managed.json").read_text())
        command = '[ -z "$ZELLIJ" ] || zj-radar notify claude'
        events = {
            event
            for event, groups in settings["hooks"].items()
            if any(hook["command"] == command for group in groups for hook in group["hooks"])
        }
        # Claude sends SubagentStop after Stop too, which would undo "done".
        self.assertEqual(
            events,
            {
                "Interrupt",
                "PermissionRequest",
                "PostToolUse",
                "PreToolUse",
                "SessionEnd",
                "Stop",
                "StopFailure",
                "UserPromptSubmit",
            },
        )
        # Sessions outside Zellij must not pay for Python on every tool call.
        outside = subprocess.run(["sh", "-c", command], env={"PATH": "/nonexistent"}, executable="/bin/sh")
        self.assertEqual(outside.returncode, 0)

    def test_the_shells_codex_starts_hooks_with_find_the_command(self) -> None:
        # Its background server keeps the PATH it was started with, which can be
        # months old, and it uses "-c" or "-lc", which both skip .zshrc.
        for name in (".zshenv", ".zprofile"):
            (self.root / name).symlink_to(SCRIPT.parents[1] / name)
        for option in ("-c", "-lc"):
            completed = subprocess.run(
                ["zsh", option, "whence -p zj-radar"],
                env={"HOME": str(self.root), "PATH": "/usr/bin:/bin"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(completed.stdout.strip(), str(SCRIPT.resolve()), completed.stderr)

    def test_a_linked_worktree_reports_the_main_repository(self) -> None:
        def git(*arguments: str) -> None:
            identity = ("-c", "user.name=Test", "-c", "user.email=test@example.com")
            subprocess.run(
                ["git", *identity, *arguments], cwd=self.root, env=self.environment, check=True, capture_output=True
            )

        git("init", "-b", "main", "shop")
        git("-C", "shop", "commit", "--allow-empty", "-m", "first")
        git("-C", "shop", "worktree", "add", "-b", "feat/cart", "../cart")
        for directory, branch in (("shop", "main"), ("cart", "feat/cart")):
            message = self.message(stop("x"), self.root / directory)
            self.assertEqual((message["repo"], message["branch"]), ("shop", branch))

    def test_the_message_goes_to_the_sidebar_pipe(self) -> None:
        self.fake_zellij(f"printf '%s\\n' \"$@\" >'{self.root}/sent'")
        self.assertEqual(self.notify({**stop("it's $HOME"), "cwd": str(self.root)}), "")
        *arguments, payload = (self.root / "sent").read_text().splitlines()
        self.assertEqual(arguments, ["pipe", "--name", "zj_radar.status.v1", "--"])
        self.assertEqual(json.loads(payload)["msg"], "it's $HOME")

    def test_the_shared_server_reports_to_the_pane_showing_the_session(self) -> None:
        # The server's own pane, 7, is only the one that happened to start it.
        shutil.copy(SCRIPT, self.root / "zj-radar")
        (self.root / "codex-sessions").write_text(
            "import time\n"
            "from pathlib import Path\n"
            "from types import SimpleNamespace\n"
            "def live_rollouts(sessions):\n"
            f"    with open({str(self.root / 'searches')!r}, 'a') as searches:\n"
            "        searches.write(f'{sessions}\\n')\n"
            "    deadline = time.monotonic() + 20\n"
            f"    while not Path({str(self.root / 'finish-search')!r}).exists() and time.monotonic() < deadline:\n"
            "        time.sleep(0.02)\n"
            "    shown = SimpleNamespace(zellij_pane_id='3', zellij_session='my work')\n"
            "    return {Path('/rollout-2026-12-22-shown.jsonl'): shown}\n"
        )
        self.fake_zellij(f"printf '%s\\n' \"$ZELLIJ_SESSION_NAME\" \"$5\" >>'{self.root}/sent'")
        # Codex starts a hook through a shell, which can stay between the two.
        (self.root / "app-server").write_text('sh -c "zj-radar notify codex; exit 0"\nexit 0\n')

        sent = self.root / "sent"

        def notify_from_server(session: str, event: dict[str, object]) -> list[str]:
            sent.write_text("")
            subprocess.run(
                ["codex", "app-server"],
                executable="/bin/sh",
                input=json.dumps({"session_id": session, "cwd": str(self.root), **event}),
                env=self.environment,
                cwd=self.root,
                text=True,
                capture_output=True,
                check=True,
            )
            return sent.read_text().splitlines()

        def wait_for(condition: Callable[[], bool]) -> None:
            deadline = time.monotonic() + 30
            while not condition() and time.monotonic() < deadline:
                time.sleep(0.02)

        # The search takes 0.1 s, so Codex gets its hook back before it is done.
        self.assertEqual(notify_from_server("shown", prompt("fix it")), [])
        (self.root / "finish-search").touch()
        wait_for(lambda: sent.read_text().count("\n") == 2)
        updates = [sent.read_text().splitlines()]
        updates += [notify_from_server("shown", event) for event in (tool("Bash", "ls"), stop("Done"))]
        for (name, payload), state in zip(updates, ("running", "running", "done")):
            update = json.loads(payload)
            self.assertEqual((name, update["pane"]["id"], update["status"]), ("my work", 3, state))
        # Each turn searches once, and nothing is left behind.
        self.assertEqual((self.root / "searches").read_text(), f"{self.root}/.codex/sessions\n")
        saved = self.root / ".cache" / "zj-radar"
        self.assertEqual(list(saved.iterdir()), [])
        notify_from_server("hidden", prompt("fix it"))
        wait_for(lambda: (saved / "hidden").exists() and (saved / "hidden").read_text() != "")
        self.assertEqual(notify_from_server("hidden", tool("Bash", "ls")), [])

    def test_a_stuck_send_ends_even_when_codex_kills_the_hook(self) -> None:
        started = self.root / "started"
        self.fake_zellij(f"echo $$ >'{started}.new'; mv '{started}.new' '{started}'; exec sleep 60")
        hook = subprocess.Popen(
            [str(SCRIPT), "notify", "codex"], stdin=subprocess.PIPE, env=self.environment, cwd=self.root
        )
        assert hook.stdin
        hook.stdin.write(json.dumps(tool("Bash", "ls")).encode())
        hook.stdin.close()
        deadline = time.monotonic() + 30
        while not started.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        sender = int(started.read_text())
        hook.kill()
        hook.wait()
        while time.monotonic() < deadline:
            try:
                os.kill(sender, 0)
            except ProcessLookupError:
                return
            time.sleep(0.05)
        os.kill(sender, 9)
        self.fail("the stuck zellij was never stopped")


if __name__ == "__main__":
    unittest.main()
