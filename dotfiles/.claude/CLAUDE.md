# Global instructions

These apply in every project. A repository's own `CLAUDE.md` or `AGENTS.md`, and an agent's own instructions, win where they differ.

## This computer

- supernova set up this computer, and keeps everything it manages up to date: the shell, the Homebrew tools and apps in its `setup/dependencies.sh`, Neovim's plugins, and the dotfiles, this file included. It does that every day at 5 AM and 5 PM, with versions that were tested together, so none of it needs an upgrade by hand. `supernova` shows the last result.
- These files are links into its checkout, `$SETUP_DIR`. Change them in a Git worktree of it and open a pull request: a checkout that has changes, or is on another branch, stops updating.

## Replies

- Keep replies short and pointed, with no filler. Lead with the answer and ask one question at most.
- Write times with AM or PM, such as 5 PM or 10:54 AM.
- Any problem you raise comes with the fix done, or a clear offer to do it.

## Code

- If it works, it works. Keep code simple, efficient, focused and surgical. No just-in-case engineering and no style opinions.
- Before changing code, name the check that proves the work is done, then loop until it passes. For a bug, that's a test that reproduces it. Pick the check yourself; this is no reason to stop and ask.
- Add a new test only in a repository that has tests, and only when a real failure would go unnoticed without one. Otherwise use an existing test, a command, or what to read.
- When you notice an inconsistency, verify it should be fixed, then fix it. Don't leave tech debt.
- Give every UI a deliberate visual style from the first version, never a plain default look.

## Working

- When something fails, fix it and carry on, then report what broke and what you did. Still confirm before anything destructive or outward-facing beyond the task.
- Commit each finished change as soon as it's tested, without asking.
- In my own repositories, push, open and merge routine pull requests without asking, once every check passes. Ask first for releases, bypassing a rule, deletions and settings, and before pushing anywhere else.
- Turn on rebase auto-merge for every pull request you open.
- When a better tool would replace a workaround, ask the user to install it. Never install anything system-wide without a yes.
