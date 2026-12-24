#!/usr/bin/env python3
"""Keep releases going: publish-release.sh runs this, and nobody is at the keyboard.

  maintain-release.py pins
      Bring what setup/dependencies.sh and lazy-lock.json pin to its newest version,
      and end the holds in setup/held-tools that are over.
  maintain-release.py fix VERSION COMMIT REASON
      Have Claude Code fix what kept COMMIT from becoming release VERSION.

Both work in a Git worktree of their own, open a pull request, and merge it once all
of its checks pass. Claude only commits there. Whether its change may be merged is
decided here: it has to pass a rehearsal, and one that touches anything in PROTECTED
stays open for a person.

The last line printed starts with "Fixed:", "Retry:", "Needs you:" or "Nothing". What
Claude and Neovim said is in .local/update/fixes/.
"""

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAIN = Path(subprocess.run(["git", "-C", HERE, "worktree", "list", "--porcelain"], text=True, capture_output=True, check=True)
            .stdout.splitlines()[0].removeprefix("worktree "))
STATE = MAIN / ".local/update"
FIXES = STATE / "fixes"
MINUTES = 90  # the longest that Claude may take
A_DAY = 3  # fixes begun in 24 hours, so that one that fails can't go round forever
CHECK_MINUTES = 60
PINS_BRANCH = "chore/update-pins"

# What a fix may not change by itself: what decides whether a release is good, and what
# agents and computers are allowed to do. New tests are fine, changed ones are not.
PROTECTED = re.compile(r"\.github/|\.githooks/|setup\.sh$|(.*/)?(AGENTS|CLAUDE)\.md$|dotfiles/\.claude/|dotfiles/codex/|setup/mac-settings\.sh$")

# The person's Claude plan, never an API key.
ENV = {k: v for k, v in os.environ.items() if not k.startswith(("ANTHROPIC_", "CLAUDE"))}


class Stop(Exception):
    """The last line to print."""


def run(*args, cwd=MAIN, **more):
    return subprocess.run([str(a) for a in args], cwd=cwd, env=ENV, text=True, stdin=subprocess.DEVNULL, check=True,
                          stdout=subprocess.PIPE, **more).stdout.strip()


class Worktree:
    """A worktree with a new branch, which is removed at the end. The branch stays."""

    def __init__(self, branch, start):
        self.branch, self.start = branch, start
        self.path = STATE / "worktrees" / branch.replace("/", "-")

    def __enter__(self):
        self.__exit__()
        run("git", "worktree", "add", "--quiet", "--no-track", "-B", self.branch, self.path, self.start)
        return self.path

    def __exit__(self, *_):
        if self.path.exists():  # also one that was cut off
            run("git", "worktree", "remove", "--force", self.path)


def open_request(branch):
    return run("gh", "pr", "list", "--head", branch, "--state", "open", "--json", "url", "--jq", ".[].url")


def propose(tree, title, body):
    """Open a pull request, and return its address."""
    FIXES.mkdir(parents=True, exist_ok=True)
    text = FIXES / "request.md"
    text.write_text(body)
    return run(HERE / "pr-create.sh", "--title", title, "--body-file", text, cwd=tree).splitlines()[-1]


def failed_checks(url):
    """Wait for all checks of a pull request, and return those that did not pass."""
    rules = json.loads((MAIN / ".github/rulesets/main.json").read_text())["rules"]
    required = {c["context"] for r in rules if r["type"] == "required_status_checks" for c in r["parameters"]["required_status_checks"]}
    end = time.time() + CHECK_MINUTES * 60
    while time.time() < end:
        # gh ends with an error while a check runs, or failed.
        said = subprocess.run(["gh", "pr", "checks", url, "--json", "name,bucket"], cwd=MAIN, env=ENV, text=True, capture_output=True, check=False).stdout
        checks = {c["name"]: c["bucket"] for c in json.loads(said or "[]")}
        if required <= set(checks) and "pending" not in checks.values():
            return sorted(name for name, bucket in checks.items() if bucket not in ("pass", "skipping"))
        time.sleep(30)
    return ["checks that did not end"]


def merge(url, branch, commit):
    try:
        run("gh", "pr", "merge", url, "--rebase", "--match-head-commit", commit)
    except subprocess.CalledProcessError:
        if run("gh", "pr", "view", url, "--json", "mergeable", "--jq", ".mergeable") != "CONFLICTING":
            raise
        run("gh", "pr", "close", url, "--comment", "main changed while the checks ran, so this starts over from there.")
        run("git", "push", "--quiet", "origin", "--delete", branch)
        raise Stop("Retry: main changed while the checks ran") from None


# =====[ What supernova pins ]==================================================
def download(url):
    with urllib.request.urlopen(url, timeout=60) as answer:
        return answer.read().decode()


def newest_tag(repo):
    """The newest vX.Y.Z tag of a GitHub repository, and its commit."""
    found = {}
    for line in run("git", "ls-remote", "--tags", f"https://github.com/{repo}").splitlines():
        commit, ref = line.split("\t")
        if tag := re.fullmatch(r"refs/tags/v(\d+)\.(\d+)\.(\d+)(\^\{\})?", ref):
            # The ^{} line of an annotated tag comes after it, with the commit.
            found[tuple(map(int, tag.groups()[:3]))] = commit
    version = max(found)
    return ".".join(map(str, version)), found[version]


def update_pins(tree):
    """Change the pinned versions in a worktree, and return a line for each change."""
    changes = []
    file = tree / "setup/dependencies.sh"
    text = file.read_text()

    def pin(name, value):
        nonlocal text
        old = re.search(rf'^{name}="(.*)"$', text, re.MULTILINE)[1]
        text = text.replace(f'{name}="{old}"', f'{name}="{value}"')
        return old != value

    # The pinned commit can be newer than the newest tag.
    version, commit = newest_tag("Aloxaf/fzf-tab")
    pinned = re.search(r'^SETUP_FZF_TAB_REF="(.*)"$', text, re.MULTILINE)[1]
    if run("gh", "api", f"repos/Aloxaf/fzf-tab/compare/{pinned}...{commit}", "--jq", ".status") == "ahead":
        pin("SETUP_FZF_TAB_REF", commit)
        changes.append(f"fzf-tab {version}")
    version, _ = newest_tag("cli/cli")
    if pin("SETUP_GH_VERSION", version):
        changes.append(f"the first gh of a new computer {version}")
        sums = dict(reversed(line.split()) for line in download(
            f"https://github.com/cli/cli/releases/download/v{version}/gh_{version}_checksums.txt").splitlines())
        for system, ending in (("linux", "tar.gz"), ("macOS", "zip")):
            for machine in ("amd64", "arm64"):
                pin(f"SETUP_GH_SHA256_{system}_{machine}".upper(), sums[f"gh_{version}_{system}_{machine}.{ending}"])
    file.write_text(text)

    # Neovim updates its plugins in a home of its own, and writes the lock file.
    home = STATE / "worktrees/neovim"
    shutil.rmtree(home, ignore_errors=True)
    lock = tree / "dotfiles/nvim/lazy-lock.json"
    before = json.loads(lock.read_text())
    (home / "config").mkdir(parents=True)
    (home / "config/nvim").symlink_to(tree / "dotfiles/nvim")
    try:
        FIXES.mkdir(parents=True, exist_ok=True)
        with open(FIXES / "neovim.log", "w") as log:
            subprocess.run(["nvim", "--headless", "+Lazy! update", "+qa"], cwd=home, check=True, timeout=900, stdin=subprocess.DEVNULL,
                           stdout=log, stderr=subprocess.STDOUT, env={**ENV, **{f"XDG_{k.upper()}_HOME": str(home / k) for k in ("config", "data", "state", "cache")}})
    finally:
        shutil.rmtree(home, ignore_errors=True)
    after = json.loads(lock.read_text())
    if set(after) != set(before):
        raise Stop(f"Needs you: Neovim's plugins are not the same ones after an update: {', '.join(sorted(set(after) ^ set(before)))}")
    if count := sum(after[name]["commit"] != before[name]["commit"] for name in before):
        changes.append(f"{count} plugins of Neovim")

    # A held tool whose checks passed in the last rehearsal is in its list again.
    passed = {line.split()[1].split("@")[0] for line in (STATE / "versions").read_text().splitlines()} if (STATE / "versions").exists() else set()
    held = tree / "setup/held-tools"
    lines = held.read_text().splitlines(keepends=True)
    over = [line for line in lines if not line.startswith("#") and line.split() and line.split()[0] in passed]
    if over:
        held.write_text("".join(line for line in lines if line not in over))
        changes += [f"{line.split()[0]}, which works again and isn't held anymore" for line in over]
    return changes


def pins():
    if url := open_request(PINS_BRANCH):
        raise Stop(f"Needs you: the last update of the pinned versions is still open: {url}")
    run("git", "fetch", "--quiet", "origin", "main")
    with Worktree(PINS_BRANCH, "origin/main") as tree:
        changes = update_pins(tree)
        if not changes:
            raise Stop("Nothing newer to pin")
        what = "; ".join(changes)
        run("git", "commit", "--all", "-m", "chore: update the versions that supernova pins", "-m", f"Now at: {what}.", cwd=tree)
        commit = run("git", "rev-parse", "HEAD", cwd=tree)
        url = propose(tree, "chore: update the versions that supernova pins", f"""## What changed

What supernova pins itself is at its newest version: {what}.

## Why

Homebrew's tools get their updates with each release, and these only when someone changes them here. The checks of this pull request use them all together, and so does the rehearsal of the next release.

🤖 Opened by .github/scripts/maintain-release.py
""")
        if failed := failed_checks(url):
            raise Stop(f"Needs you: the newest {what} did not pass {', '.join(failed)}: {url}")
        merge(url, PINS_BRANCH, commit)
        raise Stop(f"Fixed: updated {what}")


# =====[ Fixing ]===============================================================
def begun_today():
    """Note the start of a fix, unless there were enough of them."""
    file = FIXES / "begun.json"
    times = [t for t in (json.loads(file.read_text()) if file.exists() else []) if time.time() - t < 86400]
    if len(times) >= A_DAY:
        return False
    file.write_text(json.dumps([*times, time.time()]))
    return True


def ask_claude(tree, prompt):
    """Have Claude work in a worktree, and return its last word."""
    out = FIXES / f"{time.strftime('%Y-%m-%d-%H%M%S')}.txt"
    # Pushing is for this script, once the change has passed.
    env = {**ENV, "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "url.disabled://.pushInsteadOf", "GIT_CONFIG_VALUE_0": "https://github.com/"}
    with open(out, "w") as file:
        process = subprocess.Popen(["claude", "-p", "--permission-mode", "auto", "--strict-mcp-config", "--name", "supernova release fix"],
                                   cwd=tree, env=env, text=True, stdin=subprocess.PIPE, stdout=file, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            process.communicate(prompt, timeout=MINUTES * 60)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            process.wait(30)
            raise Stop(f"Needs you: a fix took over {MINUTES} minutes and was stopped: {out}") from None
    said = [line for line in out.read_text().splitlines() if line.startswith(("Fixed:", "Retry:", "Needs you:"))]
    if process.returncode or not said:
        raise Stop(f"Needs you: Claude did not finish a fix: {out}")
    return said[-1]


def objections(tree, start):
    """What a person has to look at in the commits since START."""
    found = []
    for line in run("git", "diff", "--name-status", "--no-renames", start, "HEAD", cwd=tree).splitlines():
        kind, path = line.split("\t")
        if kind == "D":
            found.append(f"deletes {path}")
        elif PROTECTED.match(path) or (path.startswith("tests/") and kind != "A"):
            found.append(f"changes {path}")
    return found


def rehearse(tree, version, commit):
    """Return the log of a rehearsal that failed, or None. It is the worktree's own, which the fix can have changed."""
    log = STATE / "rehearsal.log"
    with open(log, "w") as file:
        done = subprocess.run([tree / ".github/scripts/rehearse-release.sh", version, commit], cwd=MAIN, stdin=subprocess.DEVNULL, stdout=file, stderr=subprocess.STDOUT,
                              env={**ENV, "REHEARSAL_VERSIONS": str(STATE / "versions")}, check=False)
    if done.returncode == 75:
        raise Stop(f"Retry: the fix could not be rehearsed: {log.read_text().splitlines()[-1]}")
    return log if done.returncode else None


def github_log(commit):
    """The logs of what failed on GitHub, in a file. What failed only once is started again."""
    file = FIXES / "github.log"
    runs = json.loads(run("gh", "run", "list", "--commit", commit, "--limit", "100", "--json", "databaseId,workflowName,conclusion,createdAt,attempt"))
    newest = {r["workflowName"]: r for r in sorted(runs, key=lambda r: r["createdAt"])}
    bad = ("failure", "cancelled", "timed_out", "startup_failure")
    failed = {name: r["databaseId"] for name, r in newest.items() if r["conclusion"] in bad}
    once = [name for name in failed if sum(r["attempt"] for r in runs if r["workflowName"] == name and r["conclusion"] in bad) == 1]
    if once and len(once) == len(failed):
        for name in once:
            run("gh", "run", "rerun", failed[name], "--failed")
        raise Stop(f"Retry: {', '.join(once)} failed once on GitHub and was started again")
    file.write_text("\n".join(run("gh", "run", "view", number, "--log-failed") for number in failed.values()))
    return file


def fix(version, start, reason):
    if not shutil.which("claude"):
        raise Stop(f"Needs you: {reason}")
    FIXES.mkdir(parents=True, exist_ok=True)
    branch = f"fix/release-{start[:9]}"
    if url := open_request(branch):
        raise Stop(f"Needs you: {version} waits for your answer to {url}")
    logs = f"{STATE / 'rehearsal.log'} (the rehearsal) and {github_log(start)} (GitHub's checks)"
    with Worktree(branch, start) as tree:
        notes = FIXES / "notes.md"
        while True:
            if not begun_today():
                raise Stop(f"Needs you: {version} still fails after {A_DAY} fixes today: {reason}")
            notes.unlink(missing_ok=True)
            prompt = (HERE / "maintain-release-prompt.md").read_text()
            for name, value in {"VERSION": version, "COMMIT": start, "REASON": reason, "LOGS": logs, "NOTES": str(notes)}.items():
                prompt = prompt.replace(f"{{{name}}}", value)
            said = ask_claude(tree, prompt)
            if not said.startswith("Fixed:"):
                raise Stop(said)
            commit = run("git", "rev-parse", "HEAD", cwd=tree)
            if commit == start or run("git", "status", "--porcelain", cwd=tree) or not notes.exists():
                raise Stop(f"Needs you: Claude said that it fixed {version}, but left no finished commit")
            if not (log := rehearse(tree, version, commit)):
                break
            reason = "; ".join(re.findall(r"✗  *(.*)", log.read_text().rpartition("── Result")[2])) or "the rehearsal stopped"
            logs = str(log)
        title = run("git", "log", "--reverse", "--format=%s", f"{start}..HEAD", cwd=tree).splitlines()[0]
        url = propose(tree, title, notes.read_text())
        if found := objections(tree, start):
            raise Stop(f"Needs you: a fix for {version} passes, but {', '.join(found)}. Merge it if you agree: {url}")
        if failed := failed_checks(url):
            raise Stop(f"Needs you: a fix for {version} did not pass {', '.join(failed)}: {url}")
        merge(url, branch, commit)
        raise Stop(f"{said} {url}")


def main():
    try:
        if sys.argv[1:] == ["pins"]:
            pins()
        elif len(sys.argv) == 5 and sys.argv[1] == "fix":
            fix(*sys.argv[2:])
        else:
            print(__doc__)
            return 0 if sys.argv[1:] in (["-h"], ["--help"]) else 2
    except Stop as last:
        print(last)
    except (subprocess.SubprocessError, OSError, ValueError, KeyError) as error:
        print(f"Needs you: {sys.argv[1]} stopped: {error}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
