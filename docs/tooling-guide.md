# Your tooling guide

This guide explains the Toolbox, history, and Agent Workspace tools, how to use them,
and what happens to your data. Start with the first two sections; use the rest
when you need a particular workflow.

Jump to [terminal history](#toolbox-and-atuin-what-is-automatic),
[the shell functions](#the-shell-functions),
[agents and worktrees](#agent-workspace-agents-and-worktrees-in-one-app),
[storage and Git](#what-is-in-git-and-what-stays-on-the-machine), or
[updates and other machines](#updates-and-other-machines).

## What each thing does

| Tool | Use it when you want to… | Open it with |
| --- | --- | --- |
| **Toolbox** | Find a helper and put one of its examples into your terminal for editing; `--catalog` adds saved recipes and `--history` old commands | `toolbox` |
| **Atuin** | Find something you previously typed in a terminal | **Ctrl+R** |
| **Shell functions** | Do a common job with a short command and normal arguments | For example, `glog` or `rfind TODO` |
| **Agent Workspace** | Watch live Codex and Claude agents, read their conversations, and manage Git worktrees and pull requests | `agent-workspace --open` |

Toolbox and Atuin overlap deliberately. Atuin supplies searchable local command
history. Toolbox reads that history when you pass `--history`, and also knows
about the helpers currently loaded in your shell, available managed commands,
and optional saved recipes (`--catalog`).
A function is the actual reusable command; Toolbox helps you discover it.

Agent Workspace is a macOS app.

## Start here

In a terminal using this setup checkout:

```zsh
source_zsh
toolbox
```

Type `git`, highlight a result, use ←/→ to pick one of the examples shown on the
right, and press Enter. The selected text appears in your prompt. Edit it if
needed, then press Enter again to run it. **Selecting a result does not run it.**
Escape cancels the picker and preserves your original input.

Try these ordinary functions inside a Git repository:

```zsh
glog                  # Recent commits
gdiff                 # Unstaged changes
gstaged --check       # Check staged changes for whitespace errors
```

Press **Ctrl+R** to search Atuin. Enter also inserts its selection for editing.

On macOS, open the app with:

```zsh
agent-workspace --open
```

If an app is absent or needs rebuilding from your current checkout, use its
`--install` command. This builds and installs that app and starts it. Updating
repository files alone does not rebuild an already installed app.

## Toolbox and Atuin: what is automatic

| Action | What happens |
| --- | --- |
| Run a command in an interactive shell with Atuin enabled | Atuin records it in that shell's active scope |
| Open Toolbox | It reads available helpers and managed commands; `--catalog` adds optional catalogs and `--history` the enabled local Atuin history |
| Run the same command repeatedly | `toolbox --history` offers one history entry per exact command text within each scope |
| Change arguments, whitespace, or quoting | That variation remains a separate history entry |
| Run `source_zsh`, or open a new shell | Updated function definitions and managed Atuin configuration are loaded |
| Use a command frequently | It remains searchable; a new named function is **not** generated automatically |

There is no model to train on your Bash or Zsh history. We inspected the existing
history and turned common patterns into the functions listed below. Future
commands appear through history automatically; creating more named functions is
a separate code change.

`supernova fix` imports the machine's own `~/.zsh_history` into its scope
once. An older Zsh archive that mixes Personal and Work commands belongs in the
Work history scope, not Personal. It is a one-time local operation, not an
import that runs on every shell startup.

Raw history has its original text, including multiline commands. It may refer
to an old directory, a different cluster, or an unavailable tool. Toolbox checks
availability for its managed-command inventory; it does not validate every old
history command. Malformed history databases produce a visible error. Invalid
text, NUL bytes, and individual commands over 1 MiB produce explicit omission
counts; none were omitted from the verified source archive.

### Find and inspect commands

```zsh
toolbox git                        # List matching helpers
toolbox --history git              # ...and matching history
toolbox --pick 'git diff'          # Choose a helper's example
toolbox --describe glog            # Description, arguments, examples, and source
glog --help                        # The function's own help
toolbox --history --json history:  # Structured output containing local history
```

**Ctrl+X, then Ctrl+T** opens the default Toolbox picker (helpers and managed
commands) from the current terminal input when that binding is available.
Existing bindings are preserved. The picker has one row per command; its
examples are in the preview, and ←/→ choose the one to insert. With `--catalog`
or `--history`, helpers appear before catalog entries and history. History and
catalog results have generated names; their preview shows the command text you
will insert.

### Personal and Work are separate

Scope comes from the shell's setup configuration, not the directory you `cd`
into. Work requires `WORK_ENV=true` and the selected `JOB`, such as `acme`.
Use the normal setup scope controls when configuring a machine.

| Current shell | Atuin Ctrl+R searches | Toolbox includes |
| --- | --- | --- |
| Personal | Personal history | Personal helpers, managed commands, catalog, and history |
| Work (`JOB`) | Work history for that job | Personal tools/catalog/history plus the job's overlay tools and its catalog/history |

Catalog and history entries appear only when you pass `--catalog` or `--history`.

Personal commands are not copied into Work history.

To inspect the active destination:

```zsh
print -r -- "$_SETUP_ATUIN_ACTIVE: $ATUIN_DB_PATH"
```

A Personal computer does not load work helpers or receive another machine's
Work history. Work helper source code lives in the separate work overlay
checkout, never in this repository, and Personal mode leaves it unloaded. Cloning the repo does not copy any Atuin database.
Normal Zsh history and Up-arrow recall continue independently. Atuin's scope
separation does not rewrite or separate an existing mixed `~/.zsh_history` file.

## The shell functions

These accept normal arguments. You do not need to define placeholder variables
before every use. Replace example paths and targets with your own, and use
`NAME --help` for details. Optional arguments appear in square brackets here;
do not type the brackets.

### Personal functions

| Function | What it does | Example |
| --- | --- | --- |
| `gdiff [PATH ...]` | Show unstaged changes, optionally for literal paths | `gdiff README.md` |
| `gstaged [--stat or --check] [PATH ...]` | Show staged changes, a file summary, or whitespace checks | `gstaged --stat` |
| `glog [COUNT]` | Show a commit graph; default 20 commits | `glog 50` |
| `gahead [REF]` | Show local commits missing from a reference; default upstream | `gahead origin/main` |
| `gbehind [REF]` | Show reference commits missing locally; default upstream | `gbehind` |
| `gfiles [REF]` | List branch files changed since the merge base; default upstream | `gfiles origin/main` |
| `gfilelog PATH ...` | Show commit history and statistics for literal paths | `gfilelog README.md` |
| `rfind PATTERN [PATH ...]` | Search file contents with line numbers | `rfind TODO` |
| `rcontext PATTERN [PATH ...]` | Search with five surrounding lines | `rcontext timeout logs` |
| `rcount PATTERN [PATH ...]` | Count matching lines per file | `rcount TODO` |
| `ffind PATTERN [DIRECTORY]` | Find filenames, including hidden and ignored files except `.git` | `ffind readme` |
| `flines [DIRECTORY]` | Count lines in visible, non-ignored files within five directory levels | `flines dotfiles/functions` |
| `httpstatus URL` | Print an HTTP status code with a 30-second timeout | `httpstatus https://example.com` |
| `httpjson URL` | Fetch and format JSON, reporting HTTP failures | `httpjson https://api.github.com` |
| `sshproxy HOST [LOCAL_PORT]` | Open a localhost SOCKS proxy; default port 1080 | `sshproxy example-host` |
| `sshtunnel HOST LOCAL_PORT [REMOTE_PORT] [REMOTE_HOST]` | Forward a localhost port through SSH | `sshtunnel example-host 8080` |

Git comparisons use locally cached references; they do not fetch remote changes.
Search patterns use the underlying `rg`/`fd` pattern syntax. The three `r*`
searches include hidden files, exclude `.git`, and otherwise respect ignore
rules. SSH helpers run in the foreground until you stop them with Ctrl+C;
`sshtunnel` defaults the remote port to the local port and remote host to
`localhost`; it listens locally on `127.0.0.1`. HTTP helpers make a request when
run; selecting them in Toolbox does not make that request.

A work overlay adds its own functions in `$WORK_DIR/bin-$JOB/functions-$JOB.sh`
and `$WORK_DIR/functions/*.zsh`; they appear in Toolbox in a Work shell.

## Do I still need a command catalog?

Usually, no. Functions cover reusable workflows, and history covers previous
commands. The earlier generated recipes with required environment placeholders
were replaced by named functions and direct history search. Existing user-saved
entries were preserved.

A catalog is useful when you want to keep a particular recipe with a description:

```zsh
toolbox --save 'git log -5 --oneline' --description 'Review recent commits' --tag git
toolbox --catalog --pick 'recent commits'
```

Saving uses the active shell's scope. In a Work shell, add `--scope personal`
only when intentionally saving a Personal recipe. Saving scans the complete
resulting catalog, including decoded command text, before writing it.

`--collect-history`, `--pending`, `--review`, `--accept`, and `--reject` remain
available for deliberate catalog curation. You do not need them to see history.
`newdev` no longer creates a review backlog. Saving a catalog entry does not
stage, commit, push, or add that entry to Atuin automatically.

See the [catalog reference](../dotfiles/toolbox/README.md) for optional workflows.

## Agent Workspace: agents and worktrees in one app

Agent Workspace shows every live Codex and Claude session, local and on SSH
hosts you configure, beside the repositories and Git worktrees they run in.
Switch the sidebar between **Sessions** and **Repositories**. Open a session to
read its conversation, jump to its terminal, or resume it. Open a repository to
see its worktrees, branches, and pull requests, select rows, and act on them
from the action bar: fetch, pull, rebase, show a diff, create a worktree, or
safely remove one. A worktree with a live agent is never removed or rebased.
Notifications for sessions that need you are on by default; change them in
**Settings**. The [Agent Workspace reference](../apps/agent-workspace/README.md)
covers every view and setting.

## What is in Git, and what stays on the machine?

| Data | Default location | Shared by pulling this repo? |
| --- | --- | --- |
| Personal function definitions | `dotfiles/functions/history_helpers.zsh` | Yes |
| Work function definitions | `$WORK_DIR/bin-$JOB/functions-$JOB.sh` in the work overlay | No; they travel with the overlay checkout and load only in the matching Work scope |
| Managed Atuin configuration template | `dotfiles/atuin/config.toml` | Yes |
| Optional Personal recipes | `dotfiles/toolbox/personal.jsonl` | Yes |
| Raw Atuin history | `~/.local/share/atuin/scopes/SCOPE/` | No |
| Normal Zsh history | `~/.zsh_history` (or your configured `HISTFILE`) | No |
| Scoped Atuin configuration | `~/.config/atuin/scopes/SCOPE/config.toml` | Locally refreshed from the tracked template |
| Work recipes and optional review state | `~/.local/share/toolbox/SCOPE/` | No |
| Optional catalog-location configuration | `~/.config/toolbox/config.json` | No |

`SCOPE` is `personal` or `work-JOB`. `XDG_DATA_HOME` and `XDG_CONFIG_HOME` can
override the terminal-tool defaults above. Work catalogs and local state remain
outside the setup repo. Ignore rules also exclude local Toolbox config, state
sidecars, and Work folders if placed under `dotfiles/toolbox/`.

Before publishing changes, scan the intended files. Catalog writes require
built-in screening and working Gitleaks; setup's pre-commit hook checks staged
changes again. These checks reduce accidental secret disclosure; they do not
make an arbitrary Work command appropriate for a Personal repository. Listing
or exporting history can include its original sensitive text, so raw history
does not belong in the shared catalog or documentation.

## Updates and other machines

You do not need to maintain a second command-history file by hand. Each machine
records its own new commands through Atuin. `toolbox --history` sees them on its
next use.
Automatic Atuin cloud synchronization is disabled in this setup.

A computer that keeps itself up to date does so every day at 5 AM and 5 PM, or at the
next wake or start. It gets the newest release of this repository, its macOS apps, and
the tools and apps that supernova installs, in versions that were tested together. In a
terminal:

```zsh
supernova          # how this computer and your others are doing
supernova update   # get the newest release now
supernova fix      # repair what is broken, after showing you the plan
```

Open a new shell or run `source_zsh` after an update to load new functions. A checkout
with changes, or on another branch, isn't updated until it is back on a clean `main`.
[Keeping machines up to date](../README.md#keeping-machines-up-to-date) has the rest.

`newdev` updates what is yours: the other Homebrew packages, and eligible ordinary
clones directly under `~/dev`. Linked worktrees are not included in its repository
scan. It skips repositories with conditions such as tracked changes, detached HEAD, or
an unavailable upstream. It does not switch or merge branches, or create a catalog
review queue. Check its output for skipped updates.

To set up another computer, follow [the README](../README.md#first-machine-setup). Its
guided setup asks what the computer is for and whether to keep it up to date.
`supernova setup` changes your answers later.

Functions and tracked Personal recipes travel with Git. Old raw history,
one-time helper-name imports, and local Work recipes do not. A fresh machine can
discover functions in Toolbox immediately after loading them; Atuin learns their
invocations as you use them. `supernova fix` imports only that machine's own
`~/.zsh_history`; history from another machine requires an explicit import into the
intended scope. Never automatically treat a mixed legacy history file as Personal
history.

## If something seems missing

| Symptom | First thing to check |
| --- | --- |
| A new function is unknown | Run `source_zsh`, then `supernova update` if it is still unknown |
| No work helpers on a Personal machine | Expected: they require the matching configured Work scope and overlay |
| Old history is absent on a second machine | History is local; Git did not transfer it |
| Toolbox lists commands but the picker fails | Check that `fzf` is installed; rendering also needs Python 3 |
| Atuin is disabled | Check `SETUP_ATUIN_ENABLED`, `atuin --version`, and the active destination; an existing unmarked scoped config is preserved rather than overwritten |
| An app still has the old interface | Check its `--status`, then rebuild with `--install` from the intended checkout |

Setting `SETUP_ATUIN_ENABLED=false` before reloading disables Atuin recording and
its Ctrl+R integration. It does not erase history; `toolbox --history` can still
read the existing scoped databases. Set it back to `true` and reload to resume recording.

For deeper details, see the [repository setup guide](../README.md),
[Toolbox catalog reference](../dotfiles/toolbox/README.md), and
[Agent Workspace reference](../apps/agent-workspace/README.md).
