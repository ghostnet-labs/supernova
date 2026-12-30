# supernova

Sets up a new Mac in about 15 minutes, or a Linux computer in about 5, and then
keeps it up to date: the terminal, about 30 commands, the apps, and their
settings. It works on macOS, Ubuntu, Rocky and RHEL.

[![Download supernova](docs/images/download.svg)](https://github.com/ghostnet-labs/supernova/releases/latest/download/supernova.sh)

Then open Terminal, type this, and press Enter:

```sh
bash ~/Downloads/supernova.sh
```

![The list that setup shows before it installs anything](docs/images/setup.png)

It asks a few questions, shows what it will install, and then runs by itself. More
about it is in [First machine setup](#first-machine-setup). On a computer that has
it already, `supernova` shows how all your computers are doing.

Every day at 5 AM and 5 PM, supernova brings a computer to the newest
release, and with it everything supernova manages: the settings, the Homebrew tools,
the apps, and Neovim's plugins, at the versions that were tested together. More is in
[Keeping machines up to date](#keeping-machines-up-to-date).

For a plain-language walkthrough of Toolbox, Atuin, the shell functions, and
Agent Workspace, start with
[Your tooling guide](docs/tooling-guide.md). Coding agents should read
[AGENTS.md](AGENTS.md), which holds the design rules.

## Repository layout

| Path | Contents |
| --- | --- |
| `setup.sh` | The tests, and what `supernova check` and `supernova fix` run |
| `bootstrap.sh` | Downloads the newest release on a new computer and starts `setup/guide.sh`; each release has it as `supernova.sh` |
| `setup/` | The guided setup (`guide.sh`), and internal modules sourced by `setup.sh` |
| `tests/` | Tests run by `./setup.sh --test`, grouped as `setup/`, `dotfiles/`, and `github/`; `fixtures/overlay/` is a fake work overlay |
| `dotfiles/` | Configs symlinked into `$HOME` and `~/.config`, general commands in `.bin/`, and shell functions in `functions/` (one file per topic) |
| `apps/` | Source for the macOS apps the dotfiles install (Codex Balance, Agent Workspace, Setup Doctor, GitHub Activity, and Awake), and the Swift code they share in `apps/lib/` |
| `docs/` | The tooling guide |
| `.githooks/` | Secret scan and commit message checks, enabled by `supernova fix` |
| `.github/workflows/` | CI: secret scan, lint, the test suite, and pull request format checks |

## First machine setup

The button at the top downloads `bootstrap.sh` of the newest [release](#releases) as
`supernova.sh`. A new Mac asks once whether Terminal may open your Downloads folder;
allow it. The file only downloads that release and starts its guided setup:

1. **Questions**, about two minutes. What the computer is for; your GitHub
   [account or accounts](#github-accounts), where it copies a code and opens the
   page to paste it into; the name and email of your commits; on a Mac, whether to
   use [a few macOS settings](#macos-preferences); and whether to
   [keep it up to date](#keeping-machines-up-to-date). A work computer also asks
   which [work tools](#work-overlays) to use, which it finds in your repositories,
   and whether Claude is allowed there. Every question has a way back.
2. **The list.** It shows your answers and everything it will install. Nothing is
   installed before you choose Install. **Change an answer** also has
   [**Apps and tools**](#apps-and-tools) and the extras: on a Mac with Apple
   silicon and macOS 14 or later, that is
   [orchy](https://github.com/ghostnet-labs/orchy), which runs crews of AI agents
   and needs an Anthropic API key. Setup doesn't manage orchy afterwards;
   `orchy --install` updates it.
3. **Installing.** It asks for the computer's password once and then runs by
   itself: Git (with Apple's developer tools on a Mac), this repository in
   `~/dev/supernova`, and everything that `supernova fix` does. A notification says when it is done.
4. **The end.** It shows what is there now, and the few things that only you can do.

When something fails, it says what and why, and offers to try again, to skip it, or
to show the log (`~/.local/state/supernova/setup.log`). Your answers are kept until
setup is done, so running the same command again goes on where it stopped. On a
computer that is set up already, the same command, or `supernova setup`, offers to
update it, change an answer, choose its apps and tools, or repair it.

### Apps and tools

**Apps and tools** in `supernova setup` shows what this computer has, and lets you
leave out an app, one of supernova's own apps, or a command. **Skip it** does the same
for one that Homebrew couldn't install. What you leave out is no longer installed,
updated, built or checked on this computer. It isn't uninstalled: remove a copy that
is already there with `brew uninstall NAME`, or put it in the Trash. Choose it again
to install it.

The names are in the checkout's `git config supernova.skip`. The tools in
`SETUP_ESSENTIAL` (`setup/dependencies.sh`), such as `jq`, are always there.

### Settings for one computer

Your settings files are links into this checkout, and an update waits while one of
them has changes that aren't committed. So put what you want on one computer only in
these files. Git ignores them, setup never changes them, and each is optional:

| File in the checkout | Loaded by |
| --- | --- |
| `.local/zshrc.zsh` | Zsh, after everything else in `.zshrc` |
| `.local/tmux.conf` | tmux, at the end of its settings |
| `.local/ghostty.conf` | Ghostty, over its settings |

In a fork, set `BOOTSTRAP_OWNER` (and `BOOTSTRAP_REPOSITORY` if you renamed it)
before running bootstrap, for example
`BOOTSTRAP_OWNER=you bash ~/Downloads/supernova.sh`; the checkout then goes to
`~/dev/REPOSITORY`, and `BOOTSTRAP_DESTINATION` picks another path.
`bash bootstrap.sh --help` lists these settings. `BOOTSTRAP_REF` sets a computer up
from a branch instead of the newest release, to try it.

## Everyday commands

```sh
supernova          # how this computer and your others are doing
supernova update   # get the newest release now
supernova fix      # repair what is broken
supernova setup    # change your answers, and the apps and tools here
supernova undo     # go back to the release before this one
supernova check    # run every check and show each result
supernova live     # let a page of your own show what this Mac does right now
```

`supernova --help` lists all of them. Two take options:

```sh
supernova check --work       # include work setup
supernova fix --dry-run      # preview repairs
supernova fix --work --job acme --work-root ~/dev/acme-overlay
```

`setup.sh` in the checkout does the work behind `check` and `fix`. You only need it
yourself to test a change to this repository:

```sh
./setup.sh --test               # run all repository tests
./setup.sh --test --personal    # skip Work-scope tests
```

`--test` also lints with Ruff and ShellCheck when they are installed (setup
installs Ruff on a Mac; `brew install shellcheck` adds the other); without them
those two rows are skipped. CI
pins exact versions of both (`RUFF_VERSION` and `SHELLCHECK_VERSION` in
`.github/workflows/ci.yml`), so a newer local copy can occasionally disagree
with CI.

The tests and `supernova check` are read-only and never contact remote services or
telemetry. `supernova fix` shows the health report and repair plan, requires a typed
`y` or `yes` in an interactive terminal (`--unattended` skips that, for
[`supernova update`](#keeping-machines-up-to-date)), and rechecks afterward. It only
repairs managed state: it installs missing Homebrew or system packages, links
dotfiles, enables the Git hooks, pins shell plugins, and creates work
scaffolding. It upgrades a Homebrew package only when the installed one lacks
what setup needs: gitleaks older than 8.29.0, fzf without `--zsh` (0.48.0 or
newer), Atuin without `init zsh --disable-ai`, or a yq that cannot round-trip
the Codex TOML. `supernova check` fails on each of these. It does not upgrade unrelated
software.

`supernova check` also warns about links in `~`, `~/.config` and `~/.local/bin` that
dangle or point into another setup checkout, and counts the
`~/.config/NAME.bak.TIMESTAMP` backups `supernova fix` made of replaced configs. It
never removes them.

After a repair, open a new shell or run `source_zsh`.

## Keeping machines up to date

`supernova update` keeps a machine on the newest [release](#releases). The guided
setup turns it on; `supernova setup` changes that. By hand:

```sh
supernova                    # show how your computers are doing
supernova update             # update right away
supernova undo               # go back one release
supernova release            # test and publish what is on main now, on the Mac that makes the releases
supernova update --install   # update every day at 5 AM and 5 PM, or at the next wake or start
```

Each update moves the checkout to the release's tag, repairs what
`supernova fix` would, without asking, and compares `supernova check` with the
result from before. If more checks fail, the machine goes back to the version it
was on; packages the release installed stay. Otherwise the macOS apps whose
source changed are rebuilt, and those this Mac doesn't have yet are installed. A
work overlay is updated the same way, or follows its `main` when it has no
`vX.Y.Z` tags.

Then the Homebrew tools and apps in `setup/dependencies.sh`, and Neovim's plugins,
follow. Each release lists the versions it was tested with, and a machine updates to
exactly those:

- One that has a newer version on Homebrew by then waits for the next release, which
  comes at least once a week. Homebrew has no older versions, so there is no easy way
  back from an update of a tool. If one breaks a check here, setup repairs it, or the
  result says what is broken.
- An app that is open waits until you close it, and so do tmux and Herdr with a
  session. Rectangle is always open, so it is started again. Apps that update
  themselves can be ahead of this.
- To leave one alone on a machine, run `brew pin NAME`; to leave all of them alone,
  `supernova update --tools off`. One that is [left out](#apps-and-tools) isn't updated
  either. Tools you installed yourself are only updated when Homebrew has to, because
  they use one of these.
- What your work overlay installs isn't part of this.

- On a Mac, `--install` also updates right away, and again at each login.
- You can edit this repository on a machine that updates itself. A checkout that
  is on another branch, or has uncommitted changes or commits of its own, is left
  alone, and updates again once it is back on a clean `main`. Work that has kept
  a newer release waiting for three days is reported as a failed update.
- A file that an app rewrites by itself doesn't hold up an update. It is put back, and
  the app's version is kept in `~/.dotfiles-backup`; the result says so. These are
  `btop.conf`, where btop no longer saves what you change in its menu, and
  `git/ignore`, where Claude Code adds lines: edit `dotfiles/btop/btop.conf` and
  `dotfiles/git/ignore` instead.
- A release that needs your password, for example for a new Linux system
  package, isn't kept, and the result says so. Run `supernova update` in a
  terminal to type it.
- Codex and Claude settings you changed on a machine stay, unless the release
  changes `dotfiles/codex/config.toml` or `dotfiles/.claude/settings.managed.json`.
- A failed update shows a macOS notification. Three days without a connection to
  GitHub count as one.
- After `--undo`, the machine stays on that release until there is a newer one than
  the one you left. `--now` in a terminal takes the one you left after all.
- To see every machine in one place, create a private GitHub repository named
  `machines` with the same owner as the one you cloned. `--install` connects a
  personal machine to it when that machine can write there, which it can after the
  GitHub sign-in of the guided setup. A work machine's
  results stay on it, as they could name work tools. For a repository
  elsewhere, run `supernova update --install --report URL`; keep it private too,
  because results name the machine, its system, free disk space, the tools and apps
  it has at which version, and what failed.
- To update a machine from another one, ask it in that repository. A personal machine
  that updates by itself and sends its results there looks every five minutes for a
  branch `requests/NAME`, with the name that its results have. The subject of its last
  commit is `update` or `undo`, a tab, and the time as `2026-12-31 17:00`. The machine
  deletes the branch, does what it says, and sends the result as usual. Nothing else can
  be asked, but anyone who can write to that repository can ask for these.
- To see the results from a machine that doesn't update by itself, run
  `git config supernova.reportRemote URL` in its checkout.
- The log is `.local/update/update.log` on macOS and
  `journalctl --user -u supernova-update` on Linux (`-u supernova-asked` for updates
  that were asked for).

To replace a bad release, publish a newer one; deleting its tag on GitHub
doesn't remove it from machines that already fetched it. Anyone who can merge to
`main` and tag a release can change every machine that follows it. Tags that
aren't on `main` are ignored.

## Live readings

A page of your own, such as a dashboard on another computer, can show what a Mac does
right now. That is off until you turn it on there, with the page's address:

```sh
supernova live                                          # what it sends, and who sees it
supernova live --install https://dashboard.example.com  # turn it on, now and at each login
supernova live --uninstall                              # turn it off
```

- It sends how busy the processor, its cores and the graphics are, the memory, disk,
  network traffic and battery, the model, chip and version of macOS, and when it
  started. The names of the four busiest programs only go along while somebody looks.
- It sends a reading every second while somebody looks, and otherwise about one a
  minute. Waiting uses next to no processor time.
- The Mac only sends. Nobody can connect to it, and an answer can't make it do anything.
- Readings leave the computer encrypted: the address has to start with `https`. It is
  kept in this checkout's Git config and never sent anywhere else.
- A work computer sends nothing.

The page takes each reading as `POST /api/reading` with a JSON body, and answers
`{"watched": true}` while somebody looks. When `wait` in the reading is true, it can
keep the question open for up to a minute until somebody does. It has to find out by
itself who sent a reading, for example from the private network they share. Any other
answer is a refusal, and its `{"error": "…"}` is shown to the person.

## GitHub accounts

A machine can be signed in to a personal and a work GitHub account at once,
without `gh auth switch`. The guided setup asks for them, and so does `supernova
fix` when there is no account, or only one on a work machine; it doesn't ask
again after a no. `supernova setup` adds one at any time; switch the browser
to that account first. `dotfiles/.bin/gh` then runs the real `gh` as the right
account for each repository, and Git gets the same one for `https://github.com`
addresses:

- A repository goes to the account that owns it, or else to the only account that
  can write to it, or the only one that can read it. The choice is remembered for
  that owner.
- Where that doesn't settle it, such as in someone else's public repository or
  outside a checkout, the active account is used, as with plain `gh`. `gh auth
  switch` changes which one that is.
- To choose by hand, run `git config --global gh-account.OWNER.login ACCOUNT`, then
  `git identity --refresh`.
- SSH addresses, `GH_TOKEN`, and other GitHub hosts work as before. So do programs
  that start Homebrew's `gh` by its full path: they get the active account.

The guided setup asks for the name and email of your commits, and `supernova fix`
does when one is missing. A work machine has two emails:

- The personal one is for the repositories of this repository's owner, of your
  personal account (the one that can write to this repository), and of any owner
  whose repositories go to that account.
- Every other repository gets the work one, and so does a new one until it has a
  GitHub remote. The work account also stays the active one.

`git identity` changes them. The emails are in `~/.gitconfig` and
`~/.gitconfig-personal`; `~/.gitconfig-personal-owners` lists the owners.

## What setup manages

- **Dependencies** are declared in `setup/dependencies.sh`: Homebrew formulae,
  Linux packages, macOS apps (Claude and Claude Code only with a yes on a work
  Mac), and the pinned `fzf-tab` checkout. A work overlay adds its own rows
  (packages, Python requirements that go into `.local/JOB-venv`, and external
  commands that setup only reports as manual follow-up).
- **Links**: the home configs in `dotfiles/` (`.zshenv`, `.zshrc`,
  `.zprofile`, `.aliases`, `.tmux.conf`, `.vimrc`, `.vim/`, `.claude/CLAUDE.md`,
  `.claude/compact-hook.py`, and `.config/herdr/config.toml`) are symlinked into `$HOME`, and app configs (Neovim, Ghostty, btop, Git) into
  `~/.config`. Anything they replace is backed up first.
- **Claude Code**: `dotfiles/.claude/settings.managed.json` is merged into
  `~/.claude/settings.json` (not symlinked, as Claude Code writes to it too), so
  keys setup doesn't own, such as the model, are kept. A managed key changed in the app
  goes back on the next fix. It sets global compaction hooks: `compact-hook.py`
  saves the last task list and any `.swarm/` ledger state, brings them back, and
  points the session to the project's `PROGRESS.md`. It does nothing where there's nothing to save.
- **Rectangle**: `supernova fix` applies `SETUP_RECTANGLE_SETTINGS` from
  `setup/dependencies.sh` and starts the app, which the guided setup does at its
  end. Allow it under Accessibility when it asks; a script can't grant that. Change a setting in that list, not in
  the app, or `--check` reports it and `--fix` puts it back.
- **Git**: shared settings live in `dotfiles/git/config`. Put identity,
  credentials, and machine-specific settings in `~/.gitconfig`, which overrides
  the shared file. Setup keeps `~/.gitconfig` present so `git config --global`
  never edits the tracked file.
- **Codex**: where Codex is in use (the `codex` command is installed or
  `~/.codex` exists), `dotfiles/codex/config.toml` is merged into
  `~/.codex/config.toml` (not symlinked), keeping machine-local trust and state.
  The previous file is saved under `~/.dotfiles-backup/codex/` before any
  change. The tracked file holds opinionated defaults (plugins, hooks, theme)
  but not the model or reasoning effort; edit it in a fork, or set `SETUP_CODEX_SYNC=false` to leave
  `~/.codex` alone (`true` manages it even before Codex is installed).
- **Secret scanning**: `.githooks/pre-commit` runs `gitleaks` on staged changes
  and blocks commits that contain credentials. Setup requires gitleaks 8.29.0
  or newer: `supernova check` fails when it is missing or older, and
  `supernova fix` installs or upgrades it (`brew install gitleaks`).
- **Commit messages**: `.githooks/commit-msg` and `.githooks/pre-push` check
  each commit's first line with `.github/scripts/check_pr.sh`, the same check
  pull requests get.
- **Pull requests**: `.github/scripts/pr-create.sh --title TITLE --body-file FILE`
  runs that check on the title, description, and commits, and pushes and opens
  the pull request only when it passes.
- **Private terms**: to keep words such as an employer or internal host names
  out of a public fork, list them in a file named `denylist`, one
  case-insensitive regular expression per line. `pre-commit` and `pre-push`
  then refuse any added line that matches, unless it also matches a line of
  `denylist.allow`. `.githooks/check-denylist --tree` checks every tracked file,
  as `./setup.sh --test` does.
  - For every computer, put both files in the private `machines` repository
    [beside this one](#keeping-machines-up-to-date). The hooks copy them to
    `.local/shared`, and get the newest ones before each push.
  - For one computer, put them in the untracked `.local/`. Both places count.
  - Without any list, a push says that nothing was checked. A work computer
    refuses to push; if you have no such terms, create a `.local/denylist` with
    only a `# none` comment.

## Work overlays

Work tools live in a separate checkout, the work overlay, so this repository
stays free of them. `supernova fix` writes `.local/.env.zsh` with the selected scope
(`WORK_ENV`, `JOB`, and `WORK_ROOT`, the overlay checkout) and platform
(`SETUP_OS`, `SETUP_PLATFORM`, `SETUP_INSTALL_METHOD`):

```sh
supernova fix --work --job acme --work-root ~/dev/acme-overlay
```

With work scope, `WORK_DIR` is `$WORK_ROOT/$JOB`, and each shared config also
loads the overlay's version of it. Every file is optional and a missing one is
skipped silently. If the overlay checkout itself is missing, the shell warns
and falls back to Personal scope; with no overlay configured nothing extra
loads.

| This repository | Loads from the overlay |
| --- | --- |
| `dotfiles/.zshrc` | `bin-$JOB/` on PATH, then `$WORK_DIR/.env.zsh` (credentials, never committed), `.aliases-$JOB`, `bin-$JOB/functions-$JOB.sh`, `functions/*.zsh`, then `zshrc.zsh` |
| `dotfiles/.zprofile` | `zprofile.zsh` |
| `dotfiles/.tmux.conf` | `tmux.conf`; it can add a status bar dashboard by setting `@setup_dashboard` and `command-alias[108]` |
| `dotfiles/git/config` | `git/config`, through the `dotfiles/git/work.config` link that `supernova fix` creates |
| `toolbox` | Functions, commands and aliases from the overlay files above |
| `setup/dependencies.sh` | `dependencies.sh`, which appends rows to `SETUP_DEPENDENCIES` |
| `./setup.sh --test` | `$WORK_ROOT/tests/$JOB/test_*` as Work scope, plus Syntax and Help rows for `bin-$JOB/` and the overlay functions |
| `supernova check`, `supernova fix` | Work checks and scaffolding in `$WORK_DIR` |
| `reinstall-apps` | `$WORK_ROOT/apps/*/Info.plist`, installed by the matching command in `bin-$JOB/` |
| `setup/guide.sh` | The jobs to choose from: each `JOB/bin-JOB/`, without those named in `.archived-jobs`, one per line |
| `supernova update` | The checkout itself, moved to its newest `vX.Y.Z` tag, or to `main` when it has none |

`tests/fixtures/overlay/` is a complete example with job `acme`, and
`tests/setup/test_overlay.sh` checks every hook with it on and off. Put
credentials in the overlay's `$JOB/.env.zsh`; `supernova fix` creates it from
`$JOB/env.zsh.example`. `.env*` files and `.local/` are never committed.
[Settings for one computer](#settings-for-one-computer) go in `.local/`, and settings
that every work machine shares belong in the overlay's `zshrc.zsh` as
exports, such as `CODEX_BAL_BAR_CREDIT_USD` for Codex Balance's dollar view,
so each machine's `--install` and `reinstall-apps` pick them up.
Tracked general commands live in `dotfiles/.bin`, machine-local commands in
`~/.local/bin`, and job commands in `$WORK_DIR/bin-$JOB`.

## Command index

Every command below has a side-effect-free `--help` screen, and
`./setup.sh --test` checks each one. The app commands are macOS only. Run with
no option, each shows whether its app is installed; `--install` builds it from
`apps/` and starts it.

| Task | Command |
| --- | --- |
| Codex sessions | `codex-sessions` |
| Agents, conversations, and Git worktrees in one app | `agent-workspace --install`, `agent-workspace --open` |
| Codex and Claude usage menu bar app | `codex-bal-bar --install` |
| Claude Code sessions | `claude-sessions` |
| Focus the Ghostty split showing a process | `ghostty-focus --pid PID` |
| Setup health and drift app | `setup-doctor --install`, `setup-doctor --open` |
| Keep the Mac and displays awake; optional mouse jiggle | `awake --install` |
| Cloned GitHub repo activity menu bar app | `gh-activity-bar --install` |
| Rebuild and restart every macOS app, including a work overlay's | `reinstall-apps`, `reinstall-apps --list` |
| See how your computers are doing; update, repair, check, change or undo this one; make a release | `supernova`, `supernova update`, `supernova fix`, `supernova check`, `supernova setup`, `supernova undo`, `supernova release` |
| Update this machine by itself, or stop that; leave its tools alone | `supernova update --install`, `supernova update --uninstall`, `supernova update --tools off` |
| Let a page of your own show what this Mac does right now | `supernova live`, `supernova live --install URL`, `supernova live --uninstall` |
| Rebuild only the apps whose source changed since they were installed | `reinstall-apps --stale`, `reinstall-apps --stale --list` |
| Find available helpers and commands; insert an editable example | `toolbox`, `toolbox --pick` |

Shell functions (Git state, ports and processes, disk usage, archives, network
and SSH diagnostics, Herdr and tmux sessions, Homebrew and repo updates,
Kubernetes contexts, nodes and pods, and Codex usage, plus a work overlay's
helpers) are listed by `toolbox` with a one-line description each. Filter with
any word: `toolbox git`, `toolbox network`, `toolbox kubernetes`, or the job
name (work helpers appear in a work shell). The description and filter words come
from a contiguous metadata comment block above each function; without one, the first
sentence of the comment there is the description, and an alias shows what it is
short for. Aliases, `git` aliases such as `git lg`, and functions in
`.local/zshrc.zsh` are listed too, so there is nothing to register: what a shell
can run from these files is what it shows. Executables in
the managed command directories appear when their directory is on PATH and
the command is usable. Work commands require `WORK_ENV=true` and the selected
`JOB`; discovery never loads another environment or executes a command. With
no arguments at an interactive prompt, `toolbox` opens the picker instead.

Use `toolbox --describe NAME` for a command's source location, examples, and
argument hints, and for what an alias is short for. When an alias or another
command with the same name hides a managed one, `--describe` says which one
actually runs and lists the hidden one, and the picker doesn't offer the hidden command's examples.
`toolbox --json [FILTER]` prints the same data as JSON (`schema_version: 1`,
with a `commands` array); no matches gives an empty array, while the table
form exits 1.

`toolbox --pick [FILTER]` uses fzf to choose an example and place it at the next
editable prompt. The list has one row per command; the preview pane shows its
examples, and ←/→ choose the one to insert. Searching matches example text too.
Ctrl+X then Ctrl+T opens the same picker while you are typing
a command, when nothing else uses that key, and replaces the line with your
choice. Enter selects text without executing it; Escape
preserves the original buffer and cursor. Existing bindings, fzf file search,
and tab completion remain available. Missing fzf produces an error; listing,
describing, and JSON output need only Python 3. Reloading the shell is safe.

Optional metadata (also supported in executable header comments):

```zsh
# toolbox: git review | Inspect a repository change.
# toolbox-args: [REVISION]
# toolbox-example: review HEAD
# toolbox-example: review main
review() { ... }
```

Examples are literal, single-line shell text intended for inspection and
editing. Metadata is never evaluated or obtained by running `--help`.

With `--history`, Toolbox also searches every distinct command in the enabled
local Atuin history, and `--catalog` adds saved catalog entries; by default it
shows only loaded helpers and managed commands. There is no history collection
or approval step. Personal shells read only Personal history; Work shells also
read their active job's history. Raw commands stay local and are never written
to the tracked catalog. Exact spelling, arguments, and multiline text are retained.

Common patterns from history are ordinary functions with positional arguments:

| Task | Helpers |
| --- | --- |
| Git diffs, logs, upstream comparison, and file history | `gdiff`, `gstaged`, `glog`, `gahead`, `gbehind`, `gfiles`, `gfilelog` |
| Text search, file finding, and line counts | `rfind`, `rcontext`, `rcount`, `ffind`, `flines` |
| HTTP inspection and SSH tunnels | `httpstatus`, `httpjson`, `sshproxy`, `sshtunnel` |

```zsh
glog
gstaged --check
rfind TODO
toolbox                              # Pick a helper; ←/→ choose its example
toolbox --history --pick 'git diff'  # Also find exact prior invocations
toolbox --history --json history:    # Inspect only local history entries
```

Use a helper's `--help` for arguments and defaults. The picker inserts the
selected command for editing; it does not run it. History may contain old
commands or tools that are no longer installed.

Optional catalogs are still available through `toolbox --save`, `--collect-history`,
`--review`, `--pending`, `--accept`, and `--reject`. They are not needed for history search.
Pass `--catalog` to list or pick saved entries.
Saving a catalog entry requires a successful secret scan; raw history is not
published. `newdev` doesn't create another review queue.
See [catalog usage and local storage](dotfiles/toolbox/README.md) for these optional
operations and their Personal/Work boundaries.

Some `dotfiles/.bin` commands are launched for you rather than typed.
`dotfiles/.tmux.conf` runs `tmux-git-status` in the status bar and opens
`tmux-git-popup` and `tmux-fzf` in popups. `dotfiles/.tmux.native-activity.conf`
starts `tmux-codex-status`. `tw` runs `tmux-fzf` inside tmux.
Herdr runs `herdr-arrows` for Alt+arrows, and one of its keybindings opens
`tmux-git-popup`. Codex runs `codex-turn-bell` after each turn, unless a Mac has the Computer Use
client, whose own turn-ended notifier is used instead.

Atuin is a managed dependency for local command history. In a new shell,
**Ctrl+R** opens history search; Enter inserts the selected command for editing.
Up-arrow, fzf file search, tab completion, and autosuggestions keep their existing
bindings. Set `SETUP_ATUIN_ENABLED=false`
before `source_zsh` to restore the previous fzf/Zsh history search. A missing
Atuin executable also leaves the previous binding available.

History follows the shell's selected environment, not the current directory:
Personal uses `personal`, and each enabled Work job uses `work-JOB`, beneath
`${XDG_CONFIG_HOME:-~/.config}/atuin/scopes/` for configuration and
`${XDG_DATA_HOME:-~/.local/share}/atuin/scopes/` for databases and metadata.
`print -r -- "$_SETUP_ATUIN_ACTIVE: $ATUIN_DB_PATH"` shows the active destination.
Each new shell copies `dotfiles/atuin/config.toml` into those scope folders,
replacing only copies that setup made (they start with a `# Managed by setup`
line). If a config without that line is already there, setup leaves it alone
and turns the integration off until you move it aside. Sync, update checks, AI
integration, and the daemon are disabled. Reloading the shell abandons a
command whose history entry is still being written, so that entry never lands
in the wrong scope's database.

A machine runs one scope, so `supernova fix` imports `~/.zsh_history` into
that scope's Atuin history once, after installing Atuin, and leaves a
`zsh-history-imported` marker in the scope's data folder so later runs skip it.
`supernova check` reports a pending import as a warning. Delete the marker to import
again. The normal Zsh history file and Up-arrow history continue working
independently of Atuin.

## Pull requests

Pull requests are merged by rebase, so each commit lands on `main` exactly as
written. Titles and commit messages use `type: summary` (for example
`fix: keep SSH sockets short`); [AGENTS.md](AGENTS.md) has the full rules.
The PR format check fails a pull request whose title or commits break them, or
whose description doesn't answer `What changed` and `Why` in a sentence or two.

`.github/rulesets/main.json` records the ruleset that makes those checks block
merging. A fork applies it once with an admin account, after the PR format
workflow is on `main`; [docs/repository-map.md](docs/repository-map.md#the-main-ruleset)
shows how to update or pause it.

```sh
gh api --method POST repos/OWNER/REPO/rulesets --input .github/rulesets/main.json
```

## macOS preferences

The guided setup offers these, and `setup/mac-settings.sh` sets them on a Mac you
already have. `supernova fix` never touches them, so what you change later in
System Settings stays:

- Dark mode.
- The fastest key repeat, with the shortest delay before it starts.
- The Dock on the right, hidden until you need it.

Do these by hand:

- Enable Touch ID.
- Sign in with your Apple ID.
- To stay active in Slack, right-click Awake in the menu bar (`awake --install`
  adds it), turn on Mouse Jiggle, and allow it under Accessibility.

## Releases

`main` is always usable. Tested points are tagged as releases; the first is
[v0.1.0](https://github.com/ghostnet-labs/supernova/releases/tag/v0.1.0), and
the [Releases page](https://github.com/ghostnet-labs/supernova/releases) says
what changed in each. A release sends what is on `main` to every machine that
runs [`supernova update`](#keeping-machines-up-to-date).

A Mac can publish them by itself, every day at 4 AM and 4 PM, an hour before the
machines update. `supernova release` on that Mac publishes one right away:

```sh
.github/scripts/publish-release.sh --install     # --uninstall stops it
.github/scripts/publish-release.sh --dry-run     # say whether main is ready
supernova release                                # don't wait for 4 o'clock
supernova update                                 # then get it on this computer
```

It publishes only when `main` has a change that reaches a machine or the last release
is a week old, all checks passed, the last update of this Mac went well, and a
rehearsal passes. The rehearsal needs [Tart](https://tart.run): it updates a new
virtual Mac from the last release to the next one, with the newest version of every
tool and app, and then uses them together (`tests/compatibility.py`). A workflow does
the same on Ubuntu. The versions that passed go into the message of the release's tag.
`supernova` shows the newest release, and why the next one failed. Nobody reads
a change between its merge and the release, all machines take it within hours, and the
rehearsal covers neither a work overlay nor what needs a sign-in.

When a rehearsal or a check on GitHub fails, that Mac has Claude Code fix it, up to
three times a day (`.github/scripts/maintain-release.py`). A fix is merged once it
passes a rehearsal and all checks, and goes out with the next release. One that changes
an existing test, a rule, a release script or a setting, or deletes a file, stays open as
a pull request for you. You get a notification either way, and what Claude said is in
`.local/update/fixes/`. This uses your Claude plan, and needs `claude` signed in there.

When the newest version of a tool is broken, it goes into `setup/held-tools`: its checks
then don't stop a release, and machines keep the version they have until it passes. The
same Mac looks once a week for new versions of what supernova pins itself (fzf-tab,
Neovim's plugins and the first `gh` of a new computer), and ends holds that are over.

For a release right after a merge, run it with `--now`, and then
`supernova update` on the machine that needs it.

To make one yourself, for example with notes of your own, or to fix a release that
broke this Mac:

```sh
.github/scripts/rehearse-release.sh v0.2.0
cp bootstrap.sh supernova.sh     # the download button needs it in every release
gh release create v0.2.0 --generate-notes supernova.sh
```

To pin a machine to one, run `git checkout v0.1.0` in the checkout before
`supernova fix`, and `git checkout main` to follow `main` again.

## How to undo

`supernova fix` never deletes your files. It moves what it replaces aside, and every
other change is a new file, link, directory, or install that you can remove by
hand:

- **Home links**: `~/.zshenv`, `~/.zshrc`, `~/.zprofile`, `~/.aliases`,
  `~/.tmux.conf`, `~/.vimrc`, `~/.vim`, `~/.claude/CLAUDE.md`,
  `~/.claude/compact-hook.py`, and `~/.config/herdr/config.toml` become symlinks into `dotfiles/`. A file or directory that was there before is moved to
  `~/.dotfiles-backup/NAME.TIMESTAMP`. To restore one, remove the link and move
  the backup back, for example
  `rm ~/.zshrc && mv ~/.dotfiles-backup/.zshrc.20261010120000 ~/.zshrc`.
- **App configs**: `~/.config/nvim`, `ghostty`, `btop`, and `git`
  become symlinks. A previous config is moved to
  `~/.config/NAME.bak.TIMESTAMP`; remove the link and rename the backup to
  restore it.
- **Claude Code**: the old `~/.claude/settings.json` is copied to
  `~/.dotfiles-backup/claude/settings.json.TIMESTAMP.PID` before the merge.
- **Codex**: the old `~/.codex/config.toml` is copied to
  `~/.dotfiles-backup/codex/config.toml.TIMESTAMP` before the merge. Copy it
  back to undo the merge.
- **`~/.gitconfig`** is created only when missing, with two comment lines. `git
  identity` puts your commit name and email there and, on a work machine, an
  include of `~/.gitconfig-personal-owners`; remove those lines to undo it.
- **Login shell**: on macOS it becomes `/bin/zsh`; on Linux it becomes
  Homebrew's zsh, which is also added to `/etc/shells`. To switch back, for
  example to bash, run `chsh -s /bin/bash` on macOS or
  `sudo usermod -s /bin/bash "$USER"` on Linux.
- **Installs**: Homebrew (and on Linux its apt or dnf prerequisites), the
  packages and macOS apps in `setup/dependencies.sh`, `~/.fzf-tab`, an empty
  `~/.local/bin` if there is none, and on Linux the MesloLGS NF fonts in
  `~/.local/share/fonts`. Remove them with `brew uninstall NAME` or `rm`.
- **A release**: `supernova undo` goes back to the one before it.
- **Updates by itself**: `supernova update --uninstall` stops them.
- **This checkout**: `core.hooksPath` is set to `.githooks`
  (`git config --unset core.hooksPath`), and `.local/.env.zsh` records the
  chosen scope. Work scope also adds the `.local/JOB-venv` Python environment,
  the `dotfiles/git/work.config` link, and the overlay's `JOB/.env.zsh`.

The guided setup itself only clones the checkout (and your work tools), and does
what you said yes to: the macOS settings, nightly updates, and orchy. Its log is in
`~/.local/state/supernova`. Everything else listed above comes from
`supernova fix`.

`supernova check` warns about dangling links and counts the `~/.config`
backups. Setup never removes backups, so delete them yourself once you are
happy with the result.

## License

[MIT](LICENSE). Vendored third-party files keep their own licenses: the GitHub
Octicons (`apps/lib/octicons/LICENSE`), the LazyVim starter in `dotfiles/nvim/`
(`dotfiles/nvim/LICENSE`, Apache 2.0), and the Vim colour schemes in
`dotfiles/.vim/colors/`: gruvbox (`LICENSE-gruvbox`, MIT) and Tokyo Night
(`LICENSE-tokyonight`, MIT).
