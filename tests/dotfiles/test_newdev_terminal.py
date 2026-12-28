#!/usr/bin/env python3
# setup-test: newdev in a terminal
"""What newdev updates, and a password and Ctrl+C, in an interactive shell with a fake Homebrew."""
import json
import os
import pty
import select
import shutil
import signal
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
output = b""


def read_until(token, timeout=20):
    """Read what the shell prints up to TOKEN, or for the whole TIMEOUT without one."""
    global output
    start, deadline = len(output), time.monotonic() + timeout
    while time.monotonic() < deadline:
        if select.select([terminal], [], [], 0.1)[0]:
            output += os.read(terminal, 65536)
            if token and token in output[start:]:
                return
    assert not token, f"no {token!r} in the terminal: {output!r}"


with tempfile.TemporaryDirectory() as home:
    brew = Path(home, "brew")
    # Like the real one, it can ask for a password, and catches Ctrl+C and exits by itself.
    brew.write_text("""#!/bin/sh
trap "exit 130" INT
echo "$*" >>"$HOME/calls"
case "$*" in
  update) stty -echo; read -r answer; stty echo; echo "$answer" >>"$HOME/calls" ;;
  outdated*) cat "$HOME/outdated" ;;
  *--cask*) echo "==> Downloading"; sleep 5 ;;
esac
""")
    brew.chmod(0o755)
    # supernova updates the first two of each itself. Homebrew has python under another name.
    names = {"formulae": ["jq", "python@3.15", "python@3.14", "held", "tap/mine"], "casks": ["ghostty", "claude", "held", "mine"]}
    Path(home, "outdated").write_text(json.dumps({kind: [{"name": n, "pinned": n == "held"} for n in some] for kind, some in names.items()}))
    Path(home, "Cellar/python@3.15/3.15.3").mkdir(parents=True)
    Path(home, "opt").mkdir()
    Path(home, "opt/python").symlink_to("../Cellar/python@3.15/3.15.3")
    Path(home, "jq").symlink_to(shutil.which("jq"))
    pid, terminal = pty.fork()
    if pid == 0:
        os.environ.pop("NO_COLOR", None)
        os.environ.update(HOME=home, TMPDIR=home, HOMEBREW_PREFIX=home, PATH=f"{home}:/usr/bin:/bin", TERM="xterm-256color")
        os.execvp("zsh", ["zsh", "-dfi"])
    try:
        functions = " ".join(f"'{ROOT}/dotfiles/functions/{name}.zsh'" for name in ("output", "git", "maintenance"))
        os.write(terminal, f"for f in {functions}; do source $f; done; PROMPT='READY''> '\n".encode())
        read_until(b"READY> ")
        os.write(terminal, b"newdev\n")
        # The spinner would hide the question.
        read_until("brew update · enter your password".encode())
        os.write(terminal, b"secret\n")
        read_until("brew upgrade --cask · Downloading".encode())
        os.write(terminal, b"\x03")
        read_until(b"READY> ")
        stopped = len(output)
        read_until(None, 0.5)
        assert len(output) - stopped < 20, f"something still prints after Ctrl+C: {output[stopped:]!r}"
        os.write(terminal, b"print CODE $?\n")
        read_until(b"CODE 130")
    finally:
        os.kill(pid, signal.SIGKILL)
        os.close(terminal)  # macOS keeps the shell until its output is read or dropped.
        os.waitpid(pid, 0)
    text = output.decode().partition("Updating all the things")[2]
    assert "✓\x1b[0m  brew update\r\n" in text, text
    assert not any(message in text for message in ("[1]", "terminated", "done")), text
    calls = Path(home, "calls").read_text().splitlines()
    assert calls == ["update", "secret", "outdated --json=v2", "upgrade --formula --no-ask python@3.14 tap/mine",
                     "upgrade --cask --no-ask mine"], calls
    assert not list(Path(home).glob("spinner*")), "temporary files are left"
print("PASS: newdev in a terminal")
