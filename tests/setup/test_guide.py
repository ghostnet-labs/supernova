#!/usr/bin/env python3
# setup-test: Guided setup
# setup-test-order: first
"""Runs setup/guide.sh in a terminal, as on a new Mac.

Everything it would change has a stand-in: sudo, gh, Apple's tools, Homebrew and the
supernova checkout it clones. TEST_GUIDE_SCREENS=DIR saves every screen there.
"""

import os
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCREENS = os.environ.get("TEST_GUIDE_SCREENS")
ESCAPE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
UP, DOWN, RIGHT, ENTER, ESC = "\x1b[A", "\x1b[B", "\x1b[C", "\r", "\x1b"

STANDINS = {
    # Asks like the real one, until someone typed something.
    "sudo": """
        if [ "$1" = -n ]; then shift; [ -e "$FAKE/password" ] || { echo "sudo: a password is required" >&2; exit 1; }
        elif [ ! -e "$FAKE/password" ]; then
          printf '  Password: ' >/dev/tty; read -r typed </dev/tty
          [ "$typed" != wrong ] || exit 1
          touch "$FAKE/password"
        fi
        case "$1" in -v | true) ;; *) exec "$@" ;; esac""",
    "xcode-select": '[ -e "$FAKE/apple-tools" ]',
    # Only a Mac has it: plutil -extract KEY raw FILE.
    "plutil": """exec python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[4], "rb"))[sys.argv[2]])' "$@" """,
    "softwareupdate": """
        if [ "$1" = --list ]; then echo '* Label: Command Line Tools for Xcode 27.0-27.0'; exit; fi
        echo "installing $2"; touch "$FAKE/apple-tools" """,
    "gh": """
        hosts="$HOME/.config/gh/hosts.yml"
        case "$1 $2" in
          "auth login")
            command -v git >/dev/null && git --version >/dev/null && [ ! -e "$FAKE/apple-tools" ] && echo "Git was used before Apple's tools were there" >>"$FAKE/mistakes"
            printf '! One-time code (4F7K-29QD) copied to clipboard\\n'
            until [ -e "$FAKE/approved" ]; do sleep 0.05; done
            login="$(cat "$FAKE/approved")"; rm "$FAKE/approved"; mkdir -p "$HOME/.config/gh"
            [ "$login" != expired ] || { echo "failed to authenticate: this 'device_code' has expired."; exit 1; }
            [ -e "$hosts" ] || printf 'github.com:\\n    users:\\n' >"$hosts"
            printf '        %s:\\n' "$login" >>"$hosts" ;;
          "auth token") echo "token-$6" ;;
          "auth setup-git") echo "setup-git" >>"$FAKE/calls" ;;
          "api graphql") cat "$FAKE/work-tools" 2>/dev/null ;;
          "api user") printf 'Alex Rivera\\n1234+alexrivera@users.noreply.github.com\\n' ;;
          "api repos/"*) [ "$GH_TOKEN" = token-alexrivera ] && echo true ;;
        esac""",
    "open": 'echo "open $*" >>"$FAKE/calls"',
    "osascript": 'echo "notification" >>"$FAKE/calls"',
    "caffeinate": "",
    # Nothing here may change the settings of the Mac that runs this test.
    **dict.fromkeys(("defaults", "hidutil", "killall", "launchctl"), 'echo "${0##*/} $*" >>"$FAKE/mistakes"; exit 1'),
}

# What the guide clones as supernova.
CHECKOUT = {
    "setup.sh": """
        say() { printf '%s\\t%s\\t%s\\n' "$1" "$2" "$3" >>"$SETUP_PROGRESS_FILE"; }
        skip="$(git -C "$(dirname "$0")" config --local supernova.skip)"
        echo "setup.sh $*, skip:$skip" >>"$FAKE/calls"
        case "$1" in --check) cat "$FAKE/check" 2>/dev/null || echo '[SUMMARY] 0 failure(s), 0 warning(s)'; exit ;; esac
        say begin homebrew; sleep 0.2
        say begin commands; say want commands "atuin neovim"
        if [ -e "$FAKE/broken" ] && [ "$skip" != neovim ]; then
          echo "curl: (6) Could not resolve host: ghcr.io" >>"$SETUP_LOG_FILE"
          say fail "neovim installation failed or is unavailable" "Error: neovim: curl: (6) Could not resolve host"; exit 1
        fi
        printf '%s\n' '==> Fetching downloads for: atuin and neovim' '✔︎ Bottle Manifest neovim (0.13.0)' '✔︎ Bottle atuin@18 (18.29.0)' >>"$SETUP_LOG_FILE"
        sleep "${FAKE_SLOW:-0.2}"
        say begin settings
        if [ -e "$FAKE/forget" ]; then rm "$FAKE/forget"; say fail "The login shell" "sudo needs your password"; exit 1; fi
        mkdir -p .local "$(dirname "$0")/.local"
        printf 'WORK_ENV=%s\\n' "$([ "$4" = --work ] && echo true || echo false)" >"$(dirname "$0")/.local/.env.zsh"
        [ "$4" != --work ] || printf 'JOB=%s\\nWORK_ROOT=%s\\n' "$6" "$8" >>"$(dirname "$0")/.local/.env.zsh"
        say begin apps
        for _ in $(seq 100); do ! grep -q reinstall-apps "$FAKE/calls" || break; sleep 0.05; done
        echo "setup.sh ended" >>"$FAKE/calls" """,
    "setup/mac-settings.sh": 'echo mac-settings >>"$FAKE/calls"',
    "dotfiles/.bin/reinstall-apps": 'echo "reinstall-apps $* job:$JOB" >>"$FAKE/calls"',
    "dotfiles/.bin/git-identity": 'echo "git-identity $*" >>"$FAKE/calls"',
    "dotfiles/.bin/supernova-update": 'echo "supernova-update $*" >>"$FAKE/calls"',
}


def script(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.unlink(missing_ok=True)
    path.write_text("#!/bin/sh\n" + body.strip() + "\n")
    path.chmod(0o755)


def git(*args: object, cwd: Path) -> None:
    identity = ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
    subprocess.run(["git", *identity, *map(str, args)], cwd=cwd, check=True, capture_output=True)


class Terminal:
    def __init__(self, command: list[str], env: dict[str, str], name: str):
        self.output, self.name, self.count = "", name, 0
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            # Tests that run in the background are started with Control-C ignored.
            signal.signal(signal.SIGINT, signal.SIG_DFL)
            os.chdir(env["HOME"])
            os.execvpe(command[0], command, env)
        import fcntl
        import struct
        import termios
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

    def read(self, seconds: float) -> bool:
        ready, _, _ = select.select([self.fd], [], [], seconds)
        if not ready:
            return True
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            return False
        self.raw = getattr(self, "raw", b"") + data
        self.output = self.raw.decode("utf-8", "replace")
        return bool(data)

    @property
    def screen(self) -> str:
        """The screen that is shown now, or what came after the last one."""
        return ESCAPE.sub("", self.output.split("\x1b[H")[-1]).replace("\r", "")

    def wait(self, text: str, seconds: float = 20) -> str:
        end = time.time() + seconds
        while text not in self.screen or "\x1b[J" not in self.output.split("\x1b[H")[-1]:
            alive = self.read(0.05)
            if text in self.screen and not alive:
                break
            if not alive or time.time() > end:
                raise AssertionError(f"waited for {text!r}, but the screen is:\n{self.screen}")
        if SCREENS:
            self.count += 1
            Path(SCREENS, f"{self.name}-{self.count:02}.ansi").write_text(self.output.split("\x1b[H")[-1])
        return self.screen

    def press(self, *keys: str) -> None:
        os.write(self.fd, "".join(keys).encode())

    def end(self) -> tuple[int, str]:
        end = time.time() + 20
        while self.read(0.1):
            if time.time() > end:
                os.kill(self.pid, signal.SIGKILL)
                raise AssertionError(f"it never ended:\n{self.screen}")
        return os.waitstatus_to_exitcode(os.waitpid(self.pid, 0)[1]), ESCAPE.sub("", self.output.split("\x1b[?1049l")[-1]).replace("\r", "")


class GuideTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home, self.fake, bin_dir = self.tmp / "home", self.tmp / "fake", self.tmp / "bin"
        for directory in (self.home, self.fake, bin_dir):
            directory.mkdir()
        for name, body in STANDINS.items():
            script(bin_dir / name, body)
        # The downloaded copy, which has no .git, and never the real mac-settings.sh.
        self.download = self.tmp / "download"
        shutil.copytree(ROOT / "setup", self.download / "setup", ignore=shutil.ignore_patterns("mac-settings.sh"))
        script(self.download / "setup/mac-settings.sh", CHECKOUT["setup/mac-settings.sh"])
        shutil.copytree(ROOT / "apps", self.download / "apps", ignore=lambda _, names: [n for n in names if n.endswith((".swift", ".png", ".rs"))])
        (self.download / "dotfiles/.bin").mkdir(parents=True)
        shutil.copy(ROOT / "dotfiles/.bin/gh", self.download / "dotfiles/.bin/gh")
        self.repository("supernova", {**CHECKOUT, "dotfiles/.bin/gh": '[ "$1" = --accounts ] || exec "$FAKE/../bin/gh" "$@"'})
        config = self.tmp / "gitconfig"
        config.write_text(f'[url "{self.tmp}/github/"]\n\tinsteadOf = https://github.com/\n')
        self.env = {
            "HOME": str(self.home), "FAKE": str(self.fake), "TMPDIR": str(self.tmp), "TERM": "xterm-256color",
            "LANG": "en_US.UTF-8", "OSTYPE": "darwin27", "PATH": f"{bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin",
            "BOOTSTRAP_OWNER": "acme-labs", "BOOTSTRAP_REF": "v1.0.0", "GIT_CONFIG_SYSTEM": str(config),
        }

    def repository(self, name: str, scripts: dict[str, str]) -> None:
        path = self.tmp / "github/acme-labs" / f"{name}.git"
        path.mkdir(parents=True)
        git("init", "-q", "-b", "main", cwd=path)
        for file, body in scripts.items():
            script(path / file, body)
        git("add", "-A", cwd=path)
        git("commit", "-qm", "feat: x", cwd=path)
        git("tag", "v1.0.0", cwd=path)
        git("commit", "-q", "--allow-empty", "-m", "feat: not released", cwd=path)

    def tearDown(self) -> None:
        mistakes = self.fake / "mistakes"
        self.assertEqual(mistakes.read_text() if mistakes.exists() else "", "")

    def start(self, name: str, **env: str) -> Terminal:
        # The real one changes the Mac that runs this test, so nothing starts next to it.
        for copy in self.tmp.rglob("mac-settings.sh"):
            self.assertFalse(copy.is_symlink(), f"{copy} is a link")
            self.assertEqual(copy.read_text(), "#!/bin/sh\n" + CHECKOUT["setup/mac-settings.sh"] + "\n", f"{copy} is the real one")
        guide = self.home / "dev/supernova/setup/guide.sh"
        guide = guide if guide.exists() else self.download / "setup/guide.sh"
        return Terminal(["/bin/bash", str(guide)], {**self.env, **env}, name)

    def approve(self, login: str) -> None:
        (self.fake / "approved.new").write_text(login)
        (self.fake / "approved.new").rename(self.fake / "approved")

    def calls(self) -> str:
        path = self.fake / "calls"
        return path.read_text() if path.exists() else ""

    def answer_personal(self, t: Terminal) -> None:
        """Every recommended answer on a personal Mac, up to the list."""
        t.wait("Let's set up this Mac")
        t.press(ENTER)
        self.assertIn("Question 1 of 5", t.wait("What is this Mac for?"))
        t.press(ENTER)
        t.wait("4F7K-29QD   already copied")
        t.wait("Press Enter to open GitHub")
        t.press(ENTER)
        t.wait("Open GitHub again")
        self.approve("alexrivera")
        self.assertIn("Question 3 of 5", t.wait("Alex Rivera"))
        t.press(ENTER)
        t.wait("How should this Mac look?")
        t.press(ENTER)
        self.assertIn("Question 5 of 5", t.wait("Keep this Mac up to date?"))
        t.press(ENTER)
        t.wait("Ready to install")

    def test_personal(self) -> None:
        t = self.start("personal")
        self.answer_personal(t)
        for text in ("Personal", "alexrivera", "with your hidden GitHub email", "Dark, fast key repeat", "ChatGPT, Ghostty, Obsidian, Rectangle"):
            self.assertIn(text, t.screen)
        # Codex Balance needs Codex, which a new Mac doesn't have.
        self.assertIn(" 4  supernova apps", t.screen)
        self.assertEqual(self.calls(), "open https://github.com/login/device\n", "something was installed before the yes")
        t.press(RIGHT, RIGHT, ENTER)
        self.assertIn("neovim", t.wait("Everything you get"))
        t.press(ENTER)
        t.wait("Ready to install")
        t.press(ENTER)
        t.wait("Password:")
        t.press("secret", ENTER)
        self.assertIn("Commands", t.wait("Setting up this Mac"))
        self.assertIn("Three things only you can do", t.wait("This Mac is ready"))
        t.press("2")
        t.press(ENTER)
        status, left = t.end()
        self.assertEqual(status, 0, left)
        self.assertRegex(left, r"\d+ commands, \d+ apps, \d+ supernova apps")
        calls = self.calls()
        self.assertLess(calls.index("reinstall-apps --stale"), calls.index("setup.sh ended"), "supernova's apps waited for the downloads")
        for text in ("setup-git", "setup.sh --fix --unattended --personal", "reinstall-apps --stale", "mac-settings",
                     "git-identity --set Alex Rivera 1234+alexrivera@users.noreply.github.com", "supernova-update --install",
                     "open /Applications/ChatGPT.app", "open -a Ghostty", "notification"):
            self.assertIn(text, calls)
        state = self.home / ".local/state/supernova"
        self.assertTrue((state / "tour").exists())
        self.assertFalse((state / "answers").exists())
        checkout = self.home / "dev/supernova"
        version = subprocess.run(["git", "describe", "--tags"], cwd=checkout, capture_output=True, text=True).stdout
        self.assertEqual(version, "v1.0.0\n", "a new computer starts on the release")

    def test_work(self) -> None:
        self.repository("tools", {"acme/bin-acme/hello": "", "globex/bin-globex/hello": ""})
        (self.fake / "work-tools").write_text("acme-labs/tools acme globex\n")
        t = self.start("work")
        t.wait("Let's set up this Mac")
        t.press(ENTER)
        t.wait("What is this Mac for?")
        t.press(DOWN, ENTER)
        t.wait("4F7K-29QD")
        self.approve("alexrivera")
        self.assertIn("Question 2 of 7", t.wait("A work computer usually has two accounts"))
        t.press(ENTER)
        t.wait("If the browser is signed in to an account you already added")
        self.approve("alex-at-acme")
        t.wait("Signed in as alexrivera and alex-at-acme")
        t.press(ENTER)
        self.assertIn("for acme, globex", t.wait("acme-labs/tools"))
        t.press(ENTER)
        t.wait("Which job?")
        t.press(DOWN, ENTER)
        t.wait("Everyone who can read a repository")
        t.press(ENTER)
        t.wait("work email")
        t.press("alex", ENTER)
        t.wait("That is not an email address.")
        t.press("@acme.example", ENTER)
        self.assertIn("1234+alexrivera@users.noreply.github.com", t.wait("personal email"))
        t.press(ENTER)
        t.wait("How should this Mac look?")
        t.press(DOWN, ENTER)
        t.wait("Keep this Mac up to date?")
        t.press(ENTER)
        t.wait("Is Claude allowed on this Mac?")
        t.press(ENTER)
        self.assertIn("Work, globex, from acme-labs/tools", t.wait("Ready to install"))
        t.press(ENTER)
        t.wait("Password:")
        t.press("secret", ENTER)
        self.assertIn("Two things only you can do", t.wait("This Mac is ready"))
        t.press(RIGHT, ENTER)
        self.assertEqual(t.end()[0], 0)
        calls = self.calls()
        self.assertIn(f"--unattended --work --job globex --work-root {self.home}/dev/tools", calls)
        self.assertIn("git-identity --set Alex Rivera alex@acme.example 1234+alexrivera@users.noreply.github.com", calls)
        self.assertIn("reinstall-apps --stale job:globex", calls)
        self.assertNotIn("mac-settings", calls)
        claude = subprocess.run(["git", "config", "supernova.claude"], cwd=self.home / "dev/supernova", capture_output=True, text=True)
        self.assertEqual(claude.stdout, "false\n")

    def test_back_skip_and_quit(self) -> None:
        t = self.start("back")
        t.wait("Let's set up this Mac")
        t.press(ENTER)
        t.wait("What is this Mac for?")
        t.press("b")
        t.wait("Let's set up this Mac")
        t.press(ENTER)
        t.wait("What is this Mac for?")
        t.press(ENTER)
        t.wait("4F7K-29QD")
        self.approve("expired")
        t.wait("That code is too old")
        t.press(ENTER)
        t.wait("Your code:")
        t.press(DOWN, ENTER)
        self.assertNotIn("hidden GitHub email", t.wait("Your commits"))
        t.press(DOWN, ENTER)
        t.wait("How should this Mac look?")
        t.press(ESC)
        t.wait("Your commits")
        t.press(DOWN, ENTER)
        t.wait("How should this Mac look?")
        t.press(ENTER)
        t.wait("Keep this Mac up to date?")
        t.press(ENTER)
        self.assertIn("Not signed in", t.wait("Ready to install"))
        t.press(RIGHT, ENTER)
        t.wait("Change an answer")
        t.press(DOWN, DOWN, DOWN, DOWN, ENTER)
        t.wait("Keep this Mac up to date?")
        t.press(DOWN, ENTER)
        self.assertIn("When you ask", t.wait("Ready to install"))
        t.press(RIGHT, RIGHT, RIGHT, ENTER)
        self.assertEqual(t.end()[0], 0)
        self.assertEqual(self.calls(), "")
        self.assertFalse((self.home / "dev").exists())

    def test_failure_and_going_on(self) -> None:
        (self.fake / "broken").touch()
        t = self.start("failure")
        self.answer_personal(t)
        t.press(ENTER)
        t.wait("Password:")
        t.press("wrong", ENTER)
        t.wait("The password was wrong")
        t.press(ENTER)
        t.wait("Password:")
        t.press("secret", ENTER)
        self.assertIn("or the server it comes from.", " ".join(t.wait("✗  neovim").split()))
        t.press(ENTER)
        t.wait("Setting up this Mac")
        t.wait("✗  neovim")
        # Closing it keeps the answers, and the next start goes on with them.
        t.press(RIGHT, RIGHT, RIGHT, ENTER)
        status, left = t.end()
        self.assertEqual(status, 1)
        self.assertIn("Your answers are kept", left)
        t = self.start("going-on")
        t.wait("Setup isn't finished yet")
        t.press(ENTER)
        t.wait("✗  neovim")
        (self.fake / "check").write_text("✗  Dependencies — 1 failure(s)\n   command tmux is missing\n")
        t.press(RIGHT, ENTER)
        self.assertIn("Left out: neovim\n", t.wait("This Mac is ready"))
        self.assertIn("command tmux is missing", t.screen)
        self.assertIn("25 commands", t.screen)
        t.press(RIGHT, ENTER)
        self.assertEqual(t.end()[0], 0)
        self.assertIn("skip:neovim", self.calls())
        self.assertEqual(self.left_out(), "neovim")

    def left_out(self) -> str:
        """What the checkout remembers that this computer does without."""
        command = ["git", "config", "--local", "supernova.skip"]
        return subprocess.run(command, cwd=self.home / "dev/supernova", capture_output=True, text=True).stdout.strip()

    def set_up(self) -> Path:
        checkout = self.home / "dev/supernova"
        checkout.parent.mkdir()
        git("clone", "-q", self.tmp / "github/acme-labs/supernova.git", checkout, cwd=self.tmp)
        shutil.copytree(self.download / "setup", checkout / "setup", dirs_exist_ok=True)
        shutil.copytree(self.download / "apps", checkout / "apps")
        (checkout / ".local/update").mkdir(parents=True)
        (checkout / ".local/.env.zsh").write_text("WORK_ENV=false\n")
        (checkout / ".local/update/last").write_text(f"mac\tok\tv1.0.0\t{time.strftime('%Y-%m-%d')} 05:00\tNothing newer\n")
        (self.fake / "password").touch()
        (self.fake / "apple-tools").touch()
        return checkout

    def test_apps_and_tools(self) -> None:
        self.set_up()
        t = self.start("apps", SETUP_BREW_BIN="/usr/bin/true")
        t.wait("nothing to do")
        t.press(DOWN, DOWN, DOWN, ENTER)
        t.wait("Space to change")
        self.assertRegex(t.screen, "✓ ChatGPT +app")
        self.assertRegex(t.screen, "✓ Awake +supernova app")
        self.assertIn("already here stays", " ".join(t.screen.split()))
        t.press(" ")
        self.assertRegex(t.wait("· ChatGPT"), "✓ Ghostty")
        t.press(UP, " ")
        self.assertNotIn("ChatGPT", t.wait("· ruff"), "a long list doesn't fit on the screen")
        self.assertNotIn("jq", t.screen, "setup itself needs this one")
        t.press(" ", UP, " ")
        t.wait("· zsh-syntax-highlighting")
        self.assertIn("✓ ruff", t.screen)
        t.press(*[DOWN] * 10, " ")
        t.wait("· Awake")
        t.press(ENTER)
        self.assertRegex(t.wait("Your answers"), "Left out +ChatGPT, Awake, zsh-syntax-highlighting")
        t.press(RIGHT, RIGHT, ENTER)
        self.assertNotIn("ChatGPT", t.wait("Everything you get"))
        t.press(ENTER)
        t.wait("Your answers")
        t.press(ENTER)
        self.assertIn("Left out: ChatGPT, Awake, zsh-syntax-highlighting\n", t.wait("This Mac is ready"))
        self.assertNotIn("Sign in to ChatGPT", t.screen)
        t.press(RIGHT, ENTER)
        self.assertEqual(t.end()[0], 0)
        self.assertEqual(self.left_out(), "chatgpt awake zsh-syntax-highlighting")
        # The choice is still there the next time, and choosing one again installs it.
        t = self.start("apps-again", SETUP_BREW_BIN="/usr/bin/true")
        t.wait("nothing to do")
        t.press(DOWN, DOWN, ENTER)
        self.assertIn("Left out", t.wait("Your answers"))
        t.press(RIGHT, ENTER)
        t.wait("Change an answer")
        t.press(DOWN, DOWN, DOWN, DOWN, DOWN, ENTER)
        t.wait("· ChatGPT")
        t.press(" ", ENTER)
        self.assertRegex(t.wait("Your answers"), "Left out +Awake, zsh-syntax-highlighting")
        t.press(ENTER)
        t.wait("This Mac is ready")
        t.press(RIGHT, ENTER)
        self.assertEqual(t.end()[0], 0)
        self.assertEqual(self.left_out(), "awake zsh-syntax-highlighting")
        self.assertIn("--fix --unattended --personal, skip:awake zsh-syntax-highlighting", self.calls())

    def test_already_set_up(self) -> None:
        checkout = self.set_up()
        t = self.start("again")
        self.assertIn("Everything works. Last updated today at 5:00.", t.wait("nothing to do"))
        t.press(ENTER)
        self.assertEqual(t.end()[0], 0)
        self.assertNotIn("--fix", self.calls())
        t = self.start("answers", SETUP_BREW_BIN="/usr/bin/true")
        t.wait("nothing to do")
        t.press(DOWN, DOWN, ENTER)
        self.assertIn("As it is now", t.wait("Your answers"))
        # Nothing is left that usually needs the password, but then something does.
        (self.fake / "password").unlink()
        (self.fake / "forget").touch()
        t.press(ENTER)
        t.wait("It needs your password again.")
        t.press(ENTER)
        t.wait("Password:")
        t.press("secret", ENTER)
        t.wait("This Mac is ready")
        t.press(RIGHT, ENTER)
        self.assertEqual(t.end()[0], 0)
        self.assertNotIn("mac-settings", self.calls())
        # A repair must not ask for the sign-in that was just left out here.
        self.assertEqual((checkout / ".local/github-sign-in-declined").read_text(), "\n")

    def test_stopping(self) -> None:
        t = self.start("stopping", FAKE_SLOW="30")
        self.answer_personal(t)
        t.press(ENTER)
        t.wait("Password:")
        t.press("secret", ENTER)
        # This computer can have the two commands, so the count is not always 0.
        t.wait("of 2 downloaded")
        t.wait("Downloading neovim")
        t.press("\x03")
        status, left = t.end()
        self.assertEqual(status, 130)
        self.assertIn("Setup stopped. To go on where it was, run the same command again.", left)
        time.sleep(0.3)
        running = subprocess.run(["pgrep", "-f", str(self.home)], capture_output=True, text=True).stdout
        self.assertEqual(running, "", "the installation went on")


if __name__ == "__main__":
    sys.path.insert(0, str(ROOT / "tests/lib"))
    import side_by_side
    side_by_side.main()
