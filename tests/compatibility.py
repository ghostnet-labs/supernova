#!/usr/bin/env python3
"""Use the installed tools for real, together, and with supernova's settings.

./setup.sh --test tests what is in this repository; this tests what Homebrew
installed. Every tool and app that supernova installs is named by at least one
check, and most checks are where tools meet: Tab in the shell needs Zsh, fzf and
fzf-tab, and the sidebar in Zellij is a plugin built for one version of it.

rehearse-release.sh runs it on a new virtual Mac before a release, and
.github/workflows/compatibility.yml on Ubuntu. Each check gets a home folder of
its own, linked to this checkout as setup links the real one, so it is safe to
run on any computer; only --apps opens anything.
"""

from __future__ import annotations

import argparse
import base64
import glob
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
MACOS = sys.platform == "darwin"
REAL_HOME = Path.home()
CHECKS = []
SERVERS = itertools.count()


class Failed(Exception):
    pass


def check(label, *tools, apps=False):
    """Register a check. TOOLS are what it uses, as setup/dependencies.sh names them."""

    def register(function):
        CHECKS.append((label, tools, apps, function))
        return function

    return register


def bash(script):
    """What a snippet prints that uses setup/dependencies.sh."""
    command = f'source "{REPO}/setup/dependencies.sh"; {script}'
    return subprocess.run(["bash", "-c", command], text=True, capture_output=True, check=True).stdout.split("\n")[:-1]


APPS = set(bash('printf "%s\n" "${SETUP_MACOS_APPS[@]}" "${SETUP_CLAUDE_APPS[@]}"'))


APPS = set(bash('printf "%s\\n" "${SETUP_MACOS_APPS[@]}" "${SETUP_CLAUDE_APPS[@]}"'))


def managed():
    """The tools and apps that supernova installs on this kind of computer."""
    tools = set()
    for row in bash('printf "%s\\n" "${SETUP_DEPENDENCIES[@]}"'):
        _, platform, provider, package, *_ = row.split("|")
        if provider == "brew" and platform in ("all", "macos" if MACOS else "linux"):
            tools.add(package)
    return tools | APPS if MACOS else tools


def held_tools():
    lines = (REPO / "setup/held-tools").read_text().splitlines()
    return {line.split()[0] for line in lines if line and not line.startswith("#")}


def without_check():
    return managed() - {tool for _, tools, *_ in CHECKS for tool in tools}


PREFIX = Path(os.environ.get("HOMEBREW_PREFIX") or next(
    (p for p in ("/opt/homebrew", "/home/linuxbrew/.linuxbrew", "/usr/local") if os.access(f"{p}/bin/brew", os.X_OK)), "/usr/local"))
ZSH = "/bin/zsh" if MACOS else str(PREFIX / "bin/zsh")


class Home:
    """A home folder linked to this checkout, with a small Git repository to work in."""

    def __init__(self, path):
        self.path = path
        self.work = path / "work"
        self.work.mkdir(parents=True)
        for name in bash('printf "%s\\n" "${SETUP_HOME_LINKS[@]}"'):
            (path / name).parent.mkdir(exist_ok=True)
            (path / name).symlink_to(REPO / "dotfiles" / name)
        (path / ".config").mkdir()
        for name in bash('printf "%s\\n" "${SETUP_CONFIG_LINKS[@]}"'):
            (path / ".config" / name).symlink_to(REPO / "dotfiles" / name)
        if (REAL_HOME / ".fzf-tab").is_dir():
            (path / ".fzf-tab").symlink_to(REAL_HOME / ".fzf-tab")
        (path / ".gitconfig").write_text("[user]\n\tname = Compatibility\n\temail = compatibility@localhost\n")
        # What a first shell shows once, and what setup asks people to answer once.
        self.env = {
            "HOME": str(path), "SHELL": ZSH, "LANG": "en_US.UTF-8", "TERM": "xterm-256color", "USER": os.environ.get("USER", ""),
            "PATH": f"{REPO}/dotfiles/.bin:{PREFIX}/bin:{PREFIX}/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOMEBREW_NO_AUTO_UPDATE": "1", "SETUP_LOCAL_ENV_FILE": "/dev/null", "TMPDIR": str(path),
        }
        (self.work / "alpha-one.txt").write_text("the first compatibility file\n")
        (self.work / "alpha-two.txt").write_text("the second compatibility file\n")
        self.run("git", "init", "-q", "-b", "compat-branch")
        self.run("git", "add", "-A")
        self.run("git", "commit", "-q", "-m", "feat: compatibility commit")

    def run(self, *command, stdin=None, expect=None, seconds=90):
        """Run a command in the repository, and fail unless it works and prints EXPECT."""
        try:
            # Some tools read a pipe, even an empty one, in place of their arguments.
            given = {"stdin": subprocess.DEVNULL} if stdin is None else {"input": stdin}
            done = subprocess.run(command, cwd=self.work, env=self.env, text=True, timeout=seconds,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **given)
        except FileNotFoundError:
            raise Failed(f"{command[0]} is not installed") from None
        except subprocess.TimeoutExpired:
            raise Failed(f"{command[0]} did not finish in {seconds} seconds") from None
        if done.returncode:
            raise Failed(f"{' '.join(command)[:120]} ended with {done.returncode}:\n{done.stdout[-1500:]}")
        if expect is not None and expect not in done.stdout:
            raise Failed(f"{' '.join(command)[:120]} did not print {expect!r}:\n{done.stdout[-1500:]}")
        return done.stdout

    def shell(self, line, expect=None):
        """Run a line in a login shell, which has the aliases and functions."""
        return self.run(ZSH, "-lic", line, expect=expect)


class Terminal:
    """A program in a terminal window. tmux plays the terminal, with none of our settings."""

    def __init__(self, home, *command, columns=150, rows=45):
        self.name = f"compatibility-{os.getpid()}-{next(SERVERS)}"
        settings = home.path / f"{self.name}.conf"
        settings.write_text("set -g default-terminal xterm-256color\nset -g remain-on-exit on\nset -g status off\nset -s escape-time 0\n")
        self.env = home.env
        self.tmux("-f", str(settings), "new-session", "-d", "-x", str(columns), "-y", str(rows), "-c", str(home.work),
                  "env", "-u", "TMUX", "-u", "TMUX_PANE", *command)

    def tmux(self, *arguments):
        done = subprocess.run(["tmux", "-L", self.name, *arguments], env=self.env, text=True, capture_output=True, timeout=30)
        if done.returncode:
            raise Failed(f"tmux {arguments[0]}: {done.stderr.strip()}")
        return done.stdout

    def __enter__(self):
        return self

    def __exit__(self, *_):
        subprocess.run(["tmux", "-L", self.name, "kill-server"], env=self.env, capture_output=True, check=False)

    def screen(self, colors=False):
        return self.tmux("capture-pane", "-p", *(["-e"] if colors else []))

    def wait(self, *patterns, gone=False, colors=False, seconds=30):
        """Wait until the screen matches every pattern, or with GONE none of them."""
        end = time.time() + seconds
        while True:
            screen = self.screen(colors)
            missing = [p for p in patterns if bool(re.search(p, screen)) == gone]
            if not missing:
                return screen
            if time.time() > end:
                raise Failed(f"the screen {'still shows' if gone else 'never showed'} {missing[0]!r}:\n{screen.rstrip()}")
            time.sleep(0.15)

    def type(self, text):
        self.tmux("send-keys", "-l", text)

    def keys(self, *names):
        self.tmux("send-keys", *names)


def ready_shell(home, **size):
    """A login shell in the repository that has drawn its prompt without a complaint."""
    terminal = Terminal(home, ZSH, "-li", **size)
    try:
        screen = terminal.wait("❯")
        complaint = re.search(r"(?im)^.*(command not found|no such file|parse error|⚠|\berror\b|insecure).*$", screen)
        if complaint:
            raise Failed(f"a new shell complains: {complaint[0].strip()}")
    except Failed:
        terminal.__exit__()
        raise
    return terminal


# =====[ The shell ]============================================================
# What every new shell loads, so what can break all of these checks.
SHELL = ("zsh", "starship", "fzf", "atuin", "zsh-autosuggestions", "zsh-syntax-highlighting")


@check("A new shell starts clean, with its prompt", *SHELL)
def prompt(home):
    with ready_shell(home) as t:
        t.wait("compat-branch", r"\d\d:\d\d")
        t.type("print -r -- sum-$((40 + 2)); false")
        t.keys("Enter")
        # The prompt after a command that failed is red.
        t.wait("(?m)^sum-42$")
        t.wait("38;5;196m[^\n]*❯", colors=True)


@check("Tab opens the list of matches", *SHELL)
def tab(home):
    if not (home.path / ".fzf-tab").exists():
        raise Failed("fzf-tab is not installed in ~/.fzf-tab")
    with ready_shell(home) as t:
        t.type("cat alpha-")
        t.keys("Tab")
        t.wait("alpha-one.txt", "2/2")
        # Tab again goes to the next match.
        t.keys("Tab")
        t.keys("Enter")
        t.wait("cat alpha-two.txt")
        t.wait("2/2", gone=True)


@check("Ctrl+T finds a file and previews it", *SHELL, "bat")
def files(home):
    with ready_shell(home) as t:
        t.type("cat ")
        t.keys("C-t")
        t.wait("alpha-one.txt")
        t.type("alpha-two")
        t.wait("the second compatibility file")
        t.keys("Enter")
        t.wait("cat alpha-two.txt")


@check("Ctrl+R finds an earlier command", *SHELL)
def history(home):
    with ready_shell(home) as t:
        t.type("print earlier-command-4711")
        t.keys("Enter")
        t.wait("(?m)^earlier-command-4711$")
        t.keys("C-l")
        t.wait("earlier-command", gone=True)
        t.keys("C-r")
        t.type("earlier-comm")
        t.wait("print earlier-command-4711")
        t.keys("Enter")
        t.wait("❯ print earlier-command-4711")


@check("The shell suggests and colors what you type", *SHELL)
def suggestions(home):
    with ready_shell(home) as t:
        t.type("print suggested-command-815")
        t.keys("Enter")
        t.wait("(?m)^suggested-command-815$")
        t.keys("C-l")
        t.wait("suggested", gone=True)
        t.type("print sugg")
        # The rest of the command is a suggestion, and print is green.
        t.wait("print suggested-command-815")
        t.wait("\x1b\\[32mprint", colors=True)
        t.keys("C-u")
        t.type("nosuchcommand")
        t.wait("\x1b\\[(1;)?31mnosuchcommand|\x1b\\[1m\x1b\\[31mnosuchcommand", colors=True)


@check("The toolbox picker finds a command", *SHELL, "python")
def toolbox(home):
    home.shell("toolbox git", expect="gstaged")
    with ready_shell(home) as t:
        t.type("toolbox --pick gstaged")
        t.keys("Enter")
        t.wait("1/1|1/\\d+", "gstaged")
        t.keys("Enter")
        t.wait("❯ gstaged")


@check("The search and Git functions work", *SHELL, "ripgrep", "fd")
def functions(home):
    home.shell("rfind 'second compat'", expect="alpha-two.txt:1:")
    home.shell("rcount compatibility", expect="alpha-one.txt:1")
    home.shell("ffind ALPHA-T", expect="alpha-two.txt")
    home.shell("flines", expect="alpha-one.txt")
    home.shell("rg 'the second' alpha-two.txt", expect="the second")
    home.shell("fd alpha-o", expect="alpha-one.txt")
    home.shell("glog", expect="compatibility commit")


@check("supernova's own commands work", "python", "bash")
def commands(home):
    home.run("tmux-git-status", expect="work:compat-branch")
    session = home.path / ".claude/projects/work/00000000-0000-4000-8000-000000000001.jsonl"
    session.parent.mkdir(parents=True)
    session.write_text(json.dumps({
        "type": "user", "sessionId": session.stem, "uuid": "1", "cwd": str(home.work), "timestamp": "2026-01-01T00:00:00.000Z",
        "message": {"role": "user", "content": "a compatibility question"}}) + "\n")
    home.run("claude-sessions", expect="a compatibility question")
    home.run("supernova-update", "--status", expect="This computer")
    if MACOS:
        home.run("reinstall-apps", "--list", expect="awake\t")


# =====[ tmux and Zellij ]======================================================
@check("tmux opens with its status bar, splits and navigator", *SHELL, "tmux", "python")
def tmux(home):
    server = f"compatibility-{os.getpid()}-inner"
    try:
        with Terminal(home, "tmux", "-L", server, "new-session", "-s", "compat-session") as t:
            t.wait("❯", "work:compat-branch", "compat-session", r"\[↔\]")
            t.keys("C-a", "|")
            t.wait("❯.*│.*❯")
            t.keys("C-a", ":")
            t.type("status-navigate")
            t.keys("Enter")
            t.wait("Tmux navigator", "compat-session.*zsh|zsh.*compat-session")
    finally:
        subprocess.run(["tmux", "-L", server, "kill-server"], env=home.env, capture_output=True, check=False)


def allow_plugins(home):
    """Answer yes to what Zellij asks once about the sidebar and the tab picker."""
    cache = home.path / ("Library/Caches/org.Zellij-Contributors.Zellij" if MACOS else ".cache/zellij")
    cache.mkdir(parents=True)
    allowed = "ReadCliPipes ChangeApplicationState MessageAndLaunchOtherPlugins ReadApplicationState RunCommands".split()
    (cache / "permissions.kdl").write_text("".join(
        f'"{home.path}/.config/zellij/plugins/{name}.wasm" {{\n' + "".join(f"    {item}\n" for item in allowed) + "}\n"
        for name in ("zj_radar", "tab-picker")))


@check("Zellij opens with the sidebar, the tab picker and the navigator", *SHELL, "zellij", "python")
def zellij(home):
    allow_plugins(home)
    # A socket has a short longest path, so its folder can't be in the home folder.
    sockets = tempfile.mkdtemp(prefix="zj", dir="/tmp")
    home.env["ZELLIJ_SOCKET_DIR"] = sockets
    session = "compat-session"
    try:
        with Terminal(home, "zellij", "--session", session) as t:
            # The sidebar lists the tabs; a plugin that doesn't fit this Zellij says so there.
            t.wait("❯", "Radar", "compat-branch")
            t.wait("│.*1 work.*││", seconds=60)
            # What is new in this version, which it shows once.
            t.wait("Release Notes")
            t.keys("Escape")
            t.wait("Release Notes", gone=True)
            t.keys("C-a", "|")
            t.wait("Pane #2", "(?s)❯.*❯")
            t.keys("C-a", "w")
            t.wait("Tab Manager", seconds=60)
            t.keys("Escape")
            t.wait("Tab Manager", gone=True)
            # Alt+Left goes into the sidebar, and Alt+Up and Down then change tabs.
            t.keys("C-a", "c")
            t.wait("▌. 2 ", "❯")
            t.keys("M-Left")
            time.sleep(1)
            t.keys("M-Up")
            t.wait("▌. 1 ")
            t.keys("M-Down")
            t.wait("▌. 2 ")
            t.keys("M-Right")
            t.type("tw")
            t.keys("Enter")
            t.wait(session + ".*zsh|zsh.*" + session)
    finally:
        subprocess.run(["zellij", "delete-session", "--force", session], env=home.env, capture_output=True, check=False)
        shutil.rmtree(sockets, ignore_errors=True)


# =====[ Neovim ]===============================================================
@check("Neovim opens with its plugins and without an error", "neovim", "python")
def neovim(home):
    # A new computer downloads the plugins at the first start. Where they are
    # already, a copy saves that.
    data, plugins = home.path / ".local/share/nvim", REAL_HOME / ".local/share/nvim"
    if (plugins / "lazy").is_dir():
        data.parent.mkdir(parents=True)
        subprocess.run(["cp", "-Rc" if MACOS else "-R", str(plugins), str(data)], check=True)
    lock = REPO / "dotfiles/nvim/lazy-lock.json"
    locked = lock.read_bytes()
    (home.work / "sample.py").write_text("def total(values):\n    return sum(values)\n")
    # LazyVim shows most errors as a notice, which :messages leaves out.
    (home.work / "report.lua").write_text("""
        local lines = vim.split(vim.fn.execute("messages"), "\\n")
        for _, notice in ipairs(Snacks.notifier.get_history()) do
          if notice.level == "error" then vim.list_extend(lines, vim.split("Error: " .. notice.msg, "\\n")) end
        end
        vim.fn.writefile(lines, "messages")
        vim.cmd("qa!")
    """)
    try:
        home.run("nvim", "--headless", "+Lazy! restore", "+qa", seconds=600)
        with Terminal(home, "nvim", "sample.py") as t:
            t.wait("NORMAL", "def total", seconds=120)
            time.sleep(3)
            # A notice of an error can wait for a key first.
            t.keys("Escape")
            t.type(":luafile report.lua")
            t.keys("Enter")
            t.wait("Pane is dead|dead")
        messages = (home.work / "messages").read_text()
        if re.search(r"(?m)^E\d+:|Error|stack traceback", messages):
            raise Failed(f"Neovim reports an error:\n{messages.strip()[-1500:]}")
        installed = {p.name for p in (data / "lazy").iterdir()}
        missing = set(json.loads(locked)) - installed
        if missing:
            raise Failed(f"plugins are missing: {', '.join(sorted(missing))}")
        # Otherwise supernova-update would find changes here and leave the computer alone.
        if lock.read_bytes() != locked:
            raise Failed("starting Neovim changes lazy-lock.json")
    finally:
        lock.write_bytes(locked)


# =====[ Tools on their own ]===================================================
@check("The secret scan stops a commit with a key in it", "gitleaks", "python")
def secrets(home):
    home.run("git", "config", "core.hooksPath", str(REPO / ".githooks"))
    (home.work / "fine.txt").write_text("nothing secret\n")
    home.run("git", "add", "fine.txt")
    scan = ["python3", "-I", "-S", str(REPO / "dotfiles/lib/toolbox_secrets.py"), "--staged", str(home.work)]
    home.run(*scan)
    body = base64.b64encode(bytes(range(64))).decode()
    (home.work / "key.txt").write_text("-----BEGIN " + f"RSA PRIVATE KEY-----\n{body}\n-----END " + "RSA PRIVATE KEY-----\n")
    home.run("git", "add", "key.txt")
    try:
        home.run(*scan)
    except Failed:
        return
    raise Failed("a commit with a private key in it went through")


@check("bat, eza, tree and glow show files", "bat", "eza", "tree", "glow")
def viewers(home):
    home.run("bat", "--style=plain", "--theme=gruvbox-dark", "--color=always", "alpha-one.txt", expect="the first")
    home.run("eza", "--long", "--git", "--icons=always", ".", expect="alpha-one.txt")
    home.run("tree", "-a", "-I", ".git", expect="alpha-two.txt")
    (home.work / "page.md").write_text("# Heading\n\n- an item\n")
    home.run("glow", "page.md", expect="an item")


@check("btop and watch draw their screens", "btop", "watch")
def monitors(home):
    with Terminal(home, "btop") as t:
        t.wait("cpu", "mem", "proc")
        t.type("q")
    with Terminal(home, "watch", "-n", "60", "echo", "watched-words") as t:
        t.wait("Every 60", "(?m)^watched-words")


@check("jq and yq read what setup gives them", "jq", "yq")
def data(home):
    home.run("jq", "-r", ".items[] | select(.n > 1) | .name", stdin='{"items":[{"n":1,"name":"a"},{"n":2,"name":"found"}]}', expect="found")
    settings = home.run("yq", "-p=toml", "-o=json", ".", str(REPO / "dotfiles/codex/config.toml"))
    json.loads(settings)
    home.run("yq", "-p=json", "-o=toml", ".", stdin=settings, expect="[tui]")


@check("GNU parallel runs jobs", "parallel", "bash")
def parallel(home):
    home.run("parallel", "--will-cite", "-k", "echo", "job-{}", ":::", "1", "2", expect="job-1\njob-2")
    home.run("bash", "-c", 'declare -A map=([key]=value); echo "${map[key]^^} ${BASH_VERSINFO[0]}"', expect="VALUE ")


@check("Python, pipx, Ruff and Pyright work", "python", "pipx", *(["ruff"] if MACOS else []), "pyright")
def python(home):
    (home.work / "typed.py").write_text('count: int = "words"\n')
    home.run("python3", "-c", "import ssl, sqlite3, venv; print(ssl.OPENSSL_VERSION)", expect="SSL")
    home.run("pipx", "environment", "--value", "PIPX_HOME", expect=str(home.path))
    if MACOS:
        home.run("ruff", "check", "--config", str(REPO / "ruff.toml"), "typed.py", expect="All checks passed")
    try:
        home.run("pyright", "typed.py", seconds=180)
    except Failed as failure:
        if "reportAssignmentType" in str(failure):
            return
        raise
    raise Failed("Pyright did not find a wrong type")


@check("gh runs through supernova's own gh", "gh")
def github(home):
    home.run("gh", "--version", expect="gh version")
    home.run("gh", "completion", "-s", "zsh", expect="#compdef gh")


# =====[ macOS apps ]===========================================================
def app_bundle(token):
    """Where Homebrew put the app of cask TOKEN."""
    for link in glob.glob(f"{PREFIX}/Caskroom/{token}/*/*.app"):
        return Path(os.path.realpath(link))
    raise Failed(f"{token} is not installed")


@check("Ghostty accepts its settings", "ghostty")
def ghostty(home):
    program = app_bundle("ghostty") / "Contents/MacOS/ghostty"
    home.run(str(program), "+validate-config", f"--config-file={REPO}/dotfiles/ghostty/config")


@check("Claude Code starts", "claude-code")
def claude_code(home):
    program = glob.glob(f"{PREFIX}/Caskroom/claude-code/*/claude")
    if not program:
        raise Failed("claude-code is not installed")
    home.run(program[0], "--version", expect="Claude Code")


@check("The icon font is there", "font-symbols-only-nerd-font")
def font(_):
    if not glob.glob(f"{REAL_HOME}/Library/Fonts/SymbolsNerdFont*.ttf"):
        raise Failed("the Nerd Font symbols are not in ~/Library/Fonts")


def stays_open(app):
    """Open an app in the background, and fail unless it still runs after ten seconds."""
    def running():
        return subprocess.run(["pgrep", "-f", f"^{re.escape(str(app))}/Contents/MacOS/"], capture_output=True, check=False).returncode == 0

    was_open = running()
    if not was_open:
        subprocess.run(["open", "-g", "-j", str(app)], check=True)
    end = time.time() + 60
    while not running():
        if time.time() > end:
            raise Failed(f"{app.stem} did not open")
        time.sleep(0.5)
    time.sleep(10)
    if not running():
        raise Failed(f"{app.stem} opened and closed again")
    if not was_open:
        subprocess.run(["osascript", "-l", "JavaScript", "-e", 'ObjC.import("AppKit"); $.NSWorkspace.sharedWorkspace'
                        f'.runningApplications.js.filter(app => app.bundleURL.path.js === {json.dumps(str(app))}).forEach(app => app.terminate())'],
                       capture_output=True, check=False)


for token in ("chatgpt", "claude", "ghostty", "obsidian", "rectangle"):
    check(f"{token} opens and stays open", token, apps=True)(lambda _, token=token: stays_open(app_bundle(token)))


@check("supernova's own apps open and stay open", apps=True)
def own_apps(home):
    names = re.findall(r"(?m)^([\w-]+)\t", home.run("reinstall-apps", "--list"))
    if not shutil.which("codex"):
        names.remove("codex-bal-bar")  # It is only installed where Codex is.
    apps = [p for p in (*glob.glob("/Applications/*.app"), *glob.glob(f"{REAL_HOME}/Applications/*.app"))
            if (Path(p) / "Contents/Info.plist").exists() and any(
                (REPO / f"apps/{name}/Info.plist").exists() and
                bundle_id(Path(p) / "Contents/Info.plist") == bundle_id(REPO / f"apps/{name}/Info.plist") for name in names)]
    if len(apps) < len(names):
        raise Failed(f"only {len(apps)} of {len(names)} apps are installed: {', '.join(Path(p).stem for p in apps)}")
    for app in apps:
        stays_open(Path(app))


def bundle_id(plist):
    return subprocess.run(["plutil", "-extract", "CFBundleIdentifier", "raw", str(plist)], text=True, capture_output=True, check=False).stdout.strip()


# =====[ Running them ]=========================================================
def attempt(entry, scratch):
    label, _, _, function = entry
    began = time.time()
    try:
        function(Home(scratch / function.__name__.strip("<>").replace("lambda", re.sub(r"\W", "", label))))
        return entry, None, time.time() - began
    except Failed as failure:
        return entry, str(failure), time.time() - began
    except Exception:  # A check that breaks is a failed check, not the end of the others.
        return entry, traceback.format_exc(limit=-3), time.time() - began


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="*", metavar="TOOL", help="only the checks that use one of these tools")
    parser.add_argument("--apps", action="store_true", help="also open each app, and close it again")
    parser.add_argument("--versions", metavar="FILE", help="write the versions of the tools that passed to FILE")
    options = parser.parse_args()

    held = held_tools()
    known = managed()
    entries = [e for e in CHECKS if (MACOS or not APPS & set(e[1])) and (options.apps or not e[2])
               and (not options.names or set(options.names) & set(e[1]))]
    failed, broken = 0, set()
    if without_check() and not options.names:
        failed += 1
        print(f"✗  No check uses {', '.join(sorted(without_check()))}")

    with tempfile.TemporaryDirectory(prefix="compatibility-", ignore_cleanup_errors=True) as folder:
        scratch = Path(folder).resolve()
        # Apps one at a time, because they share the screen.
        with ThreadPoolExecutor(max_workers=6) as pool:
            quiet = [pool.submit(attempt, e, scratch) for e in entries if not e[2]]
            for (label, tools, _, _), problem, seconds in itertools.chain(
                    (future.result() for future in quiet), (attempt(e, scratch) for e in entries if e[2])):
                if problem is None:
                    print(f"✓  {label} ({seconds:.0f} s)", flush=True)
                    continue
                broken |= set(tools) & held
                if set(tools) & held:
                    print(f"!  {label}: fails, but {', '.join(sorted(set(tools) & held))} is held", flush=True)
                else:
                    failed += 1
                    first, _, rest = problem.partition("\n")
                    print(f"✗  {label}: {first}", flush=True)
                    print("".join(f"   | {line}\n" for line in rest.splitlines()), end="", flush=True)

    if options.versions:
        write_versions(Path(options.versions), known - broken)
    print(f"\n{len(entries) - failed} of {len(entries)} compatibility checks passed" if not failed else f"\n{failed} compatibility checks failed")
    return 1 if failed else 0


def write_versions(path, tools):
    """The Homebrew version of each tool, which supernova-update brings the other computers to."""
    installed = json.loads(subprocess.run([str(PREFIX / "bin/brew"), "info", "--json=v2", "--installed"],
                                          text=True, stdout=subprocess.PIPE, check=True).stdout)
    # python is another name for python@3.15.
    lines = [f"formula {f['name']} {f['installed'][-1]['version']}\n" for f in installed["formulae"] if tools & {f["name"], *f["aliases"]}]
    lines += [f"cask {c['token']} {c['installed']}\n" for c in installed["casks"] if c["token"] in tools]
    path.write_text("".join(sorted(lines)))


if __name__ == "__main__":
    sys.exit(main())
