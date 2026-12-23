#!/usr/bin/env python3
# setup-test: herdr-arrows
"""Drive dotfiles/.bin/herdr-arrows against a small stand-in for Herdr's socket."""

import json
import socket
import subprocess
import tempfile
import threading
import time
import tomllib
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
COMMAND = REPO / "dotfiles/.bin/herdr-arrows"
CONFIG = REPO / "dotfiles/.config/herdr/config.toml"


class Herdr:
    """Two spaces: w1 with panes p1 and p2 side by side, and w2 with an agent in its only pane."""

    def __init__(self, folder):
        self.focused = "w1:p2"
        self.calls = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.path = f"{folder}/herdr.sock"
        self.server.bind(self.path)
        self.server.listen()
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                connection, _ = self.server.accept()
            except OSError:
                return
            with connection, connection.makefile("rwb") as stream:
                request = json.loads(stream.readline())
                stream.write(json.dumps({"id": request["id"], "result": self.answer(**request)}).encode() + b"\n")

    def answer(self, id, method, params):
        if method == "session.snapshot":
            panes = [{"pane_id": pane} for pane in ("w1:p1", "w1:p2", "w2:p1")]
            return {"snapshot": {
                "focused_pane_id": self.focused, "focused_workspace_id": self.focused[:2], "panes": panes,
                "workspaces": [{"workspace_id": "w1"}, {"workspace_id": "w2"}],
                "tabs": [{"tab_id": "w1:t1", "number": 1}, {"tab_id": "w2:t1", "number": 1}],
                "agents": [{"workspace_id": "w2", "tab_id": "w2:t1", "pane_id": "w2:p1"}]}}
        self.calls.append((method, *(value for key, value in params.items() if key not in ("source", "sort"))))
        if method == "pane.focus_direction":
            target = {("w1:p2", "left"): "w1:p1", ("w1:p1", "right"): "w1:p2"}.get((self.focused, params["direction"]))
            self.focused = target or self.focused
            return {"focus": {"changed": bool(target)}}
        if method == "workspace.focus":
            self.focused = params["workspace_id"] + ":p1"
        if method == "pane.focus":
            self.focused = params["pane_id"]
        return {}


class ArrowTests(unittest.TestCase):
    def setUp(self):
        # A socket has a short longest path, which macOS's TMPDIR can use up.
        folder = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(folder.cleanup)
        self.herdr = Herdr(folder.name)
        self.addCleanup(self.herdr.server.close)
        self.running = []
        self.addCleanup(lambda: [process.kill() or process.wait() for process in self.running])

    def press(self, direction):
        """Press an arrow and return what it did, without waiting for the pause that ends the sidebar."""
        done = len(self.herdr.calls)
        process = subprocess.Popen([COMMAND, direction], env={"HERDR_SOCKET_PATH": self.herdr.path, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"})
        self.running.append(process)
        end = time.time() + 10
        while time.time() < end and process.poll() is None and not any(call[0] == "agent.view.set" for call in self.herdr.calls[done:]):
            time.sleep(0.02)
        return self.herdr.calls[done:]

    def test_arrows_move_between_panes(self):
        self.assertEqual(self.press("left"), [("pane.focus_direction", "left")])
        self.assertEqual(self.herdr.focused, "w1:p1")
        self.assertEqual(self.press("up"), [("pane.focus_direction", "up")])
        self.assertEqual(self.press("right"), [("pane.focus_direction", "right")])
        self.assertEqual(self.herdr.focused, "w1:p2")

    def test_left_of_the_panes_is_the_sidebar(self):
        self.press("left")
        self.assertEqual(self.press("left")[-1], ("agent.view.set", "⌥↑↓"))
        self.assertEqual(self.press("down")[0], ("workspace.focus", "w2"))
        self.assertEqual(self.press("down")[0], ("pane.focus", "w2:p1"))
        self.assertEqual(self.press("down")[0], ("workspace.focus", "w1"))
        self.assertEqual(self.press("up")[0], ("pane.focus", "w2:p1"))
        self.assertEqual(self.press("right"), [("agent.view.clear",)])
        self.assertEqual(self.press("down"), [("pane.focus_direction", "down")])

    def test_focus_moved_by_something_else_ends_the_sidebar(self):
        self.press("left")
        self.press("left")
        self.herdr.focused = "w1:p2"
        self.assertEqual(self.press("down")[0], ("pane.focus_direction", "down"))


class ConfigTests(unittest.TestCase):
    def test_commands_exist_beside_the_linked_config(self):
        config = tomllib.loads(CONFIG.read_text())
        self.assertEqual(config["keys"]["prefix"], "ctrl+a")
        with tempfile.TemporaryDirectory() as home:
            link = Path(home, ".config/herdr/config.toml")
            link.parent.mkdir(parents=True)
            link.symlink_to(CONFIG)
            for command in config["keys"]["command"]:
                if "readlink" in command["command"]:
                    found, program = command["command"].split("; ", 1)
                    program = program.split('" ')[0] + '"'
                    subprocess.run(["/bin/sh", "-c", f"{found}; [ -x {program} ]"], env={"HOME": home, "PATH": "/usr/bin:/bin"}, check=True)


if __name__ == "__main__":
    unittest.main()
