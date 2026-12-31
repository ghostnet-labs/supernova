#!/usr/bin/env python3
# setup-test: Login shell in a terminal
"""Start real login shells in a pseudo-terminal from a temporary home."""

import fcntl
import os
from pathlib import Path
import pty
import select
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
ZSH = shutil.which("zsh")
FZF = shutil.which("fzf")
STARSHIP = shutil.which("starship")
MARKER = "LOGIN-SHELL-DONE"


@unittest.skipUnless(ZSH, "Zsh required")
class LoginShellTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="login shell ")
        self.root = Path(self.temporary.name)

    def tearDown(self):
        # Atuin's init may still be writing its search index from a detached
        # process as the shell exits.
        for attempt in range(20):
            try:
                self.temporary.cleanup()
                break
            except OSError:
                if attempt == 19:
                    raise
                time.sleep(0.05)

    def login(self, name, commands, env_lines=("WORK_ENV=false",)):
        """Run COMMANDS as the first input of a login shell in a terminal."""
        home = self.root / name
        if not home.exists():
            (home / ".cache").mkdir(parents=True)
            for dotfile in (".zshenv", ".zshrc", ".zprofile"):
                (home / dotfile).symlink_to(ROOT / "dotfiles" / dotfile)
            (home / "env.zsh").write_text("\n".join(env_lines) + "\n")
            # Some CI images have group-writable completion directories, and
            # compinit would stop at its "insecure directories" question. A
            # fresh dump makes .zshrc run compinit -C, which skips that audit.
            subprocess.run([ZSH, "-fc", f"autoload -Uz compinit; compinit -u -d {shlex.quote(str(home / '.zcompdump'))}"],
                           check=True, env={"HOME": str(home), "PATH": os.environ["PATH"]})
        environment = {
            key: value for key, value in os.environ.items()
            if not key.startswith(("ATUIN_", "SETUP_", "STARSHIP_", "XDG_", "WORK_", "ZDOTDIR"))
        }
        # A shell that supernova set up has the apple-git of its own checkout in PATH.
        environment["PATH"] = ":".join(p for p in os.environ["PATH"].split(":") if not p.endswith("/apple-git"))
        environment.update(HOME=str(home), SETUP_LOCAL_ENV_FILE=str(home / "env.zsh"),
                           TERM="xterm-256color", JOB="")
        pid, terminal = pty.fork()
        if pid == 0:
            # A real terminal has a size, which the prompt's line fills.
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
            # The system zlogin of some distributions runs after .zshrc and
            # would hide its status, so only the user's startup files run.
            os.chdir(home)
            os.execve(ZSH, [ZSH, "-o", "no_global_rcs", "-li"], environment)
        # Type only once the first prompt is drawn, as a person does.
        output = self.read_quiet(terminal)
        script = f"{commands}; print -r -- {MARKER[:5]}''{MARKER[5:]}; exit\n"
        os.write(terminal, script.encode())
        deadline = time.monotonic() + 30
        while MARKER.encode() not in output and time.monotonic() < deadline:
            ready, _, _ = select.select([terminal], [], [], 1)
            if ready:
                try:
                    chunk = os.read(terminal, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                output += chunk
        os.waitpid(pid, 0)
        os.close(terminal)
        text = output.decode(errors="replace").replace("\r", "")
        self.assertIn(MARKER, text, text[-2000:])
        return text

    @staticmethod
    def read_quiet(terminal, quiet=0.5, limit=15):
        """Read until the shell has printed and then goes QUIET seconds."""
        output = b""
        deadline = time.monotonic() + limit
        while time.monotonic() < deadline:
            ready, _, _ = select.select([terminal], [], [], quiet)
            if not ready:
                if output:
                    break
                continue
            chunk = os.read(terminal, 65536)
            if not chunk:
                break
            output += chunk
        return output

    def test_personal_shell_starts_with_status_zero(self):
        output = self.login("personal", 'print -r -- "STATUS:$?"')
        self.assertIn("STATUS:0\n", output)

    def test_personal_shell_has_the_kubernetes_helpers(self):
        # They stay in dotfiles/functions, not in a work overlay.
        output = self.login("kubernetes", "print -r -- KC:$aliases[kc]; "
                            "for f in kcontext klabels knotready ktaints knodes kpods; "
                            "do print -r -- $f:$+functions[$f]; done")
        self.assertIn("KC:kubectl\n", output)
        for name in ("kcontext", "klabels", "knotready", "ktaints", "knodes", "kpods"):
            self.assertIn(f"{name}:1\n", output)

    def test_work_overlay_without_startup_files_starts_with_status_zero(self):
        overlay = self.root / "overlay"
        (overlay / "acme").mkdir(parents=True)
        output = self.login("work", 'print -r -- "STATUS:$?"; print -r -- "WORK:$WORK_ENV"',
                            ("WORK_ENV=true", "JOB=acme", f"WORK_ROOT={shlex.quote(str(overlay))}"))
        self.assertIn("STATUS:0\n", output)
        self.assertIn("WORK:true\n", output)

    @unittest.skipUnless(sys.platform == "darwin", "Only macOS starts Git through a launcher")
    def test_git_starts_without_apples_launcher(self):
        output = self.login("git", "print -r -- NEXT:$path[$path[(i)*/apple-git]+1]; path=($path[(r)*/apple-git] /usr/bin /bin); "
                            "print -r -- USED:$commands[git]; [[ ${$(git --exec-path):A} == ${$(/usr/bin/git --exec-path):A} ]] && print SAME")
        for expected in ("NEXT:/usr/bin", f"USED:{ROOT}/dotfiles/lib/apple-git/git", "SAME"):
            self.assertIn(expected + "\n", output)

    def test_old_fzf_gets_one_clear_warning(self):
        # Ubuntu's apt fzf 0.44 has no --zsh. The shell names the fix instead
        # of printing fzf's error and sourcing an empty cache.
        self.login("old fzf", ":")
        stub = self.root / "old fzf/.local/bin/fzf"
        stub.parent.mkdir(parents=True)
        stub.write_text('#!/bin/sh\necho "unknown option: $1" >&2\nexit 2\n')
        stub.chmod(0o755)
        (self.root / "old fzf/.cache/fzf-init.zsh").unlink(missing_ok=True)
        output = self.login("old fzf", 'print -r -- "STATUS:$?"; [[ -e ~/.cache/fzf-init.zsh ]]; print -r -- CACHE:${+commands[fzf]}:$?')
        self.assertIn(f"{stub} is too old for the fzf key bindings; run supernova fix", output)
        self.assertNotIn("unknown option", output)
        self.assertIn("STATUS:0\n", output)
        self.assertIn("CACHE:1:1\n", output)  # fzf found, no cache file

    def test_cached_init_notices_a_new_version_with_an_older_date(self):
        # Homebrew keeps build dates, so an upgrade can look older than the cache.
        program = self.root / "program"
        script = (f"source {shlex.quote(str(ROOT / 'dotfiles/functions/cached_init.zsh'))}; "
                  f"_setup_cached_init demo {shlex.quote(str(program))} -- {shlex.quote(str(program))} && eval \"$REPLY\"")

        def load(version, modified):
            program.write_text(f"#!/bin/sh\necho run >> {shlex.quote(str(self.root / 'runs'))}\necho 'print {version}'\n")
            program.chmod(0o755)
            os.utime(program, (modified, modified))
            return [subprocess.run([ZSH, "-fc", script], env={"HOME": str(self.root), "PATH": "/usr/bin:/bin"},
                                   text=True, capture_output=True, check=True).stdout for _ in range(2)]

        self.assertEqual(load("one", 2_000_000), ["one\n"] * 2)
        self.assertEqual(load("two", 1_000_000), ["two\n"] * 2)
        self.assertEqual((self.root / "runs").read_text(), "run\n" * 2)

    @unittest.skipUnless(FZF, "fzf required for its key bindings")
    def test_fzf_key_bindings_load_in_a_terminal(self):
        output = self.login("fzf", "bindkey '^T'; bindkey '^[c'; "
                            "print -r -- COMPLETION:$+functions[fzf-completion]")
        self.assertIn('"^T" fzf-file-widget', output)
        self.assertIn('"^[c" fzf-cd-widget', output)
        self.assertIn("COMPLETION:1", output)

    @unittest.skipUnless(STARSHIP, "Starship required for its prompt")
    def test_starship_prompt_survives_reloads(self):
        # Starship reports a mistake in its config as a warning above the
        # prompt. Its key handler would call itself after two reloads.
        output = self.login("starship", "source ~/.zshrc; source ~/.zshrc; "
                            "print -r -- CONFIG:$STARSHIP_CONFIG; print -r -- KEYS:$widgets[zle-keymap-select]")
        self.assertIn("❯", output)
        self.assertNotRegex(output, r"\[(WARN|ERROR)\]")
        self.assertIn(f"CONFIG:{ROOT / 'dotfiles/starship.toml'}\n", output)
        self.assertIn("KEYS:user:starship_zle-keymap-select\n", output)


if __name__ == "__main__":
    sys.path.insert(0, str(ROOT / "tests/lib"))
    import side_by_side
    side_by_side.main()
