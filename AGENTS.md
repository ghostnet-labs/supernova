# AGENTS.md

This file provides guidance to coding agents (Codex, Claude Code) working in this repository. [docs/repository-map.md](docs/repository-map.md) describes every directory, the test runner, CI, and the `main` ruleset in detail; read the part for the area you change.

## Project overview
Dotfiles and system setup repo. Manages shell/editor configs, install automation, and macOS menu bar apps. Every computer with it runs `supernova update` at 5 AM and 5 PM, which installs the newest release and keeps everything supernova manages up to date (Homebrew tools, apps, Neovim plugins, settings) at the versions that release was tested with. A personal computer also updates within five minutes when another one asks (`supernova update --asked`). A Mac publishes what is on `main` by itself at 4 AM and 4 PM, so a merge reaches every computer within hours. Work tools live in a separate overlay checkout (`WORK_ROOT`), never in this repository; see "Work overlay" below.

## Structure
- `dotfiles/` — Configs symlinked into `$HOME` by fix mode, utility commands in `.bin/`, the `toolbox` Python code in `lib/`, and home shell functions in `functions/` (one Zsh file per topic, each public function preceded by a `# toolbox: CATEGORIES | Description.` line)
- `setup.sh` — Single public command for tests, health checks, repair previews, and confirmed repairs; `setup/` holds its internal modules, and `setup/dependencies.sh` is the shared contract for managed links, apps, plugins, commands, and Python requirements
- `bootstrap.sh` — Downloads the newest release on a new computer and starts `setup/guide.sh`, the guided setup: every question first, one list to approve, then the installation with its progress. Installing and repairing themselves belong in `setup.sh`, not there
- `tests/` — Regression tests run by `./setup.sh --test`, by area (`setup/`, `dotfiles/`, `github/`, `infra/`); `tests/fixtures/overlay/` is the fake `acme` work overlay
- `apps/` — Swift menu bar apps (built and installed by their `NAME --install` command in `dotfiles/.bin/`), and shared code in `apps/lib/`
- `infra/runner-platform/` — Local ARM64 CI runner platform, independent of `setup.sh`; see its README
- `.githooks/` — pre-commit (gitleaks, denylist), commit-msg, pre-push, and post-merge hooks
- `.github/` — CI (`ci.yml` runs `./setup.sh --test`), the PR format check, the PR template, Dependabot, and the `main` ruleset

## Work overlay
- A work overlay is a separate checkout at `WORK_ROOT` holding `$JOB/` (`WORK_DIR`). This repository never names a particular overlay, job, or employer, and never depends on overlay files: it only reads `$WORK_ROOT`/`$WORK_DIR` through the hook points below, and every hook skips a missing file silently
- Hook points: `.zshrc` (`.env.zsh`, `bin-$JOB/` on PATH, `.aliases-$JOB`, `bin-$JOB/functions-$JOB.sh`, `functions/*.zsh`, then `zshrc.zsh`), `.zprofile` (`zprofile.zsh`), `.tmux.conf` (`tmux.conf`; `@setup_dashboard` and `command-alias[108]` add a status bar dashboard), `dotfiles/git/config` (includes `work.config`, the link fix mode makes to `git/config`), `toolbox`, `setup/guide.sh` (`.archived-jobs` in `WORK_ROOT`, jobs not to offer), `setup/dependencies.sh` (`dependencies.sh` appends rows; python rows name their requirements file by absolute path), `setup.sh --test` (`$WORK_ROOT/tests/$JOB/test_*`, Syntax and Help rows), `--check`/`--fix`, and `reinstall-apps` (`$WORK_ROOT/apps/*/Info.plist`)
- Adding a hook means adding a row to the README's overlay table, filling it in the fixture overlay under `tests/fixtures/overlay/`, and checking it on and off in `tests/setup/test_overlay.sh`
- `.zshrc` reads `WORK_ENV`, `JOB`, and `WORK_ROOT` from `.local/.env.zsh` (`SETUP_LOCAL_ENV_FILE` overrides the path) and exports `WORK_DIR=$WORK_ROOT/$JOB`. `./setup.sh --fix --work --job NAME --work-root PATH` saves `WORK_ROOT`; `SETUP_WORK_ROOT` overrides it for any mode, which tests rely on. After all of this, `zshrc.zsh` beside that file, `.local/tmux.conf` and `.local/ghostty.conf` load, for what the user wants on one computer only
- Test fixtures use the neutral job `acme`; keep employer names, internal hosts, and personal usernames out of fixtures and examples. `check-denylist` and `tests/setup/test_independence.sh` enforce this

## Where to make common changes
- Anything new that people type must show up in `toolbox`, their list of everything they have. It finds functions, `.bin` commands, aliases and Git aliases by itself, from this repository, the work overlay and `.local/zshrc.zsh`; there is no list to update. What it can't know is what they are for: put `# toolbox: CATEGORIES | Description.` directly above a function, an alias or a Git alias, or in the first comment of a command, with `# toolbox-args:` for its options (`[--one | --two VALUE]`, as in its `--help`) and at least one `# toolbox-example:`, which its `--help` has too. Change them when the options change; `tests/setup/test_help_layout.sh` checks all of it. Check with `toolbox --describe NAME`
- New shell function: put it in the matching `dotfiles/functions/<topic>.zsh` (or a new topic file), print through `_say` (`output.zsh`), and cover it in `tests/dotfiles/test_functions_<topic>.zsh`. If it takes options, give it a `_<name>_help` function and handle `--help`; the `Help: home shell functions` row then checks it automatically
- New command on PATH: add it to `dotfiles/.bin/` (work commands belong in the overlay's `bin-$JOB/`) with a `# toolbox:` line, a `--help` screen and a test under `tests/`; `./setup.sh --test` gives every executable there its own `Help:` row automatically. A background helper that takes no options opts out with a `# setup-help: none (why)` line in its first five lines instead. Add commands people type to the README command index; Python ones without a `.py` suffix also go in `ruff.toml` `extend-include`
- New managed dependency, link, or app: declare it in `setup/dependencies.sh`, extend `tests/setup/test_dependencies.sh`, and use it for real in a check in `tests/compatibility.py`, which runs before each release; `tests/setup/test_compatibility.py` fails without one. A tool that setup, updates or the shell can't do without also goes in `SETUP_ESSENTIAL`, because people can leave the others out (`setup_is_skipped`). When the dotfiles start using a newer option of an installed command, add a case to `setup_command_too_old` there
- Dropping a managed tool or app: take it out of `setup/dependencies.sh` and add it to `SETUP_RETIRED` there, which uninstalls it on every computer with the next update, unless something still uses it. `SETUP_RETIRED_FILES` lists the caches it leaves behind. `SETUP_LEFT_INSTALLED` is for what people may use themselves
- New repository check: add it to `run_repository_tests` in `setup.sh` so `./setup.sh --test` and CI both run it; don't add separate workflow steps
- New test: drop a `tests/<area>/test_*.{sh,zsh,py}` file with a `# setup-test: Label` header in its first five lines (plus `# setup-test-scope: work` when it exercises Work scope); it is picked up automatically. Never put tests in a PATH directory. Shell tests source `tests/lib/assert.sh` instead of defining their own asserts
- New Swift app: its `--install` must stop the running copy before replacing it; `reinstall-apps` picks it up automatically
- Changing `ghactivity` in `dotfiles/functions/github.zsh` or the GitHub Activity app's event descriptions: change both together

## Common commands
- Run all repository tests: `./setup.sh --test`
- Check local setup health: `./setup.sh --check`
- Preview repairs: `./setup.sh --fix --dry-run`
- Repair interactively: `./setup.sh --fix`
- Open a pull request: `.github/scripts/pr-create.sh --title 'fix: x' --body-file pr.md` checks the title, description, and commits first and pushes and opens nothing unless they pass; `--check` only checks
- Check a branch's commit messages: `.github/scripts/check_pr.sh --commits origin/main..HEAD`

## Pull requests
- Agents open pull requests only with `.github/scripts/pr-create.sh`, never with a tool's default title or an unfilled template
- Title: `type: summary` (optional `type(scope): summary`, both in lowercase), at most 72 characters, where type is one of `feat`, `fix`, `docs`, `test`, `ci`, `refactor`, `perf`, `style`, `chore`, `revert`. No period or space at the end, and no placeholder summary such as `fix: wip`. The list lives in `TYPES` in `check_pr.sh`, and `tests/github/test_check_pr.sh` fails when this copy differs
- Description: fill in the template's `## What changed` and `## Why` with a sentence or two each, in plain language. Placeholders, links, images, code blocks, checklists, the template's hints, and agent footers don't count; `## Checked` is optional
- Agent-written descriptions end with one attribution footer; if your tooling already appends one, don't add another
- `main` takes changes only through rebase-merged PRs whose checks pass. To change or pause the live ruleset, see [docs/repository-map.md](docs/repository-map.md#the-main-ruleset)

## Commit messages
- First line: `type: summary` with the same types as PR titles, at most 72 characters. PRs are rebase-merged, so commits land on `main` exactly as written
- One logical change per commit, with a short body explaining why when it isn't obvious. No `wip` or `fix review comments` commits; fold fixups in (`git rebase -i --autosquash origin/main`) before the PR is ready. Reword a `git revert` subject to `revert: <original subject>`
- The `commit-msg` and `pre-push` hooks check every message. Never skip them with `--no-verify` or `-n`; fix the message instead. Sessions that didn't run `./setup.sh --fix`, such as cloud agents, run `git config core.hooksPath .githooks` first
- Keep git's `[branch sha] subject` line in agent command output: don't run `git commit` or `git cherry-pick` with `-q`, and don't pipe or redirect their output away. After a merge, rebase, or any commit whose output was cut short, print `git log --oneline -1`

## CLI help conventions
- Every command and helper that `toolbox` lists has `--help`, also without flags of its own: `_help_only` answers for a function that takes no arguments. Aliases are exempt. Scripts print it with `setup_status_help`, shell functions with `_say help`, and Python CLIs with `argparse` through `look.Parser` or `show_help` of `dotfiles/lib/status_output.py`. That one renderer highlights it in a terminal and leaves it plain for programs
- Help layout: `Usage:`, `Description:`, then `Commands:`, `Modes:`, `Arguments:` and `Options:` as needed, `Examples:`, and `Environment:` when applicable. At most 80 columns, aligned descriptions that are sentences, values in capitals (`--limit COUNT`), `-h, --help  Show this help.` last in the options, and several examples for non-trivial commands. `tests/setup/test_help_layout.sh` checks this
- A wrong call prints one line and where to look with `setup_status_usage_error` or `_say usage`, not the whole help
- `--help` must exit successfully without contacting external systems, changing state, or launching an interactive UI
- Bash and sh scripts don't use here-documents (`<<EOF`), which can block forever on a busy macOS system: use `printf '%s\n' '...'`. Short here-strings (`<<<`) are fine. `tests/setup/test_heredocs.sh` enforces this
- Verify `--help` and the changed command behavior for every CLI-interface change

## Architecture rules
- People start `supernova` (`dotfiles/.bin/supernova`), which runs `setup/guide.sh`, `setup.sh` and `setup/update.sh`. It is the only command for supernova itself: add a subcommand or an option there, never a second command, and have schedules and other scripts call it too. The README, apps and messages name `supernova fix` and `supernova check`, not `setup.sh`, which people only need for `--test`. Behind it, `setup.sh` is the only entry point for tests, checks and repairs; keep `--test`, `--check`, and `--fix` mutually exclusive and all three represented in `tests/setup/test_setup.sh`. `setup/state.sh` and `setup/repair.sh` are sourced modules; `setup.sh` owns argument parsing, reporting, planning, confirmation, and summaries
- `setup.sh --fix` must show the health report and dry-run plan first, require explicit `y` or `yes` from an interactive terminal, refuse live non-interactive execution, and recheck afterward; `--fix --dry-run` stays read-only. Only `--unattended`, for `supernova update` and for `setup/guide.sh`, whose list the user approved, skips the question; a repair that then needs a password or an answer must fail, never wait. Always try repair changes with `--fix --dry-run` first
- `setup/guide.sh` and its screens (`setup/ui.sh`) run on a new Mac: only Bash 3.2 and what macOS comes with, and no Git before Apple's tools are there. Its worker runs in the background without a terminal, so nothing it starts may ask; what it does reaches the screen through `setup_progress`
- Collect state once for `--check` and `--fix --dry-run`. A confirmed repair may re-check individual items just before changing them, plus exactly one final state scan
- Treat an explicit `--personal` or `--job NAME` repair scope as desired state even when the health check passes; reuse a saved job for `--work` only when saved work mode is enabled
- Background repair tasks run through `run_spinner()`; privileged ones refresh sudo in the foreground through `run_sudo_spinner()`. The repair lock and signal cleanup must cover spinner children and temporary output
- Dependencies must be installed and verified before setup links any files. Dotfiles are symlinked, not copied
- Times that people read have AM or PM, such as `5 PM` or `10:54 AM`: `clock_time` in `setup/nightly_job.sh`, or `%-I:%M %p`. Logs, reports and schedules, which programs read, keep `2026-12-31 17:00`.
- Everything that prints uses `setup/status_output.sh`: setup, app commands, and shell functions; Python tools use `dotfiles/lib/status_output.py`. Don't print your own `error:`, `[TAG]`, emoji, or colors (markers and wording in the repository map)
- A command removes its temporary files however it ends, also when its window is closed. Bash: an `EXIT` trap, which `setup/status_output.sh` makes work for a closed window. Zsh functions: an `always` block for Ctrl+C and an `EXIT` trap for the window. Python: `finally` and a handler such as `hang_up` in `tmux-fzf`. Make them from a `${TMPDIR:-/tmp}` template, because a bare `mktemp` ignores `TMPDIR` on macOS
- `setup.sh --test` runs all checks before summarizing failures, with empty stdin, time limits, and several checks in parallel. Each check gets its own `HOME` and `TMPDIR`, which go with the run. A test keeps everything it writes in its own `mktemp` directory, never uses a fixed path, process name, or socket, and stubs `launchctl`, `pkill`, and `open`. Swift window tests must never show a window or take focus
- `setup.sh --check` mirrors the full managed install state; when setup starts managing something new, check it there too
- Keep general commands in `dotfiles/.bin`, machine-local ones in `~/.local/bin`, and job-specific ones in `$WORK_DIR/bin-$JOB`
- Keep the managed `fzf-tab` checkout free of group/other write access; state and repair checks enforce the same compaudit-safe contract
- Vim themes and application configs are tracked assets; validate them before provisioning instead of downloading replacements into the checkout
- Tracked configs reference `$SETUP_DIR`, which `.zshrc` derives from its symlink; new configs must not hard-code the checkout path
- `~/.gitconfig` stays machine-local; shared Git settings go in `dotfiles/git/`
- Tmux prefix is `Ctrl+A`

## Things to know
- Don't just claim changes work without actually running and testing them
- Before making a change, verify functionality and gather base metrics such as speed and line count
- For each change, tell me the number of line increases or decreases
- All changes should be performance aware - the faster the better
