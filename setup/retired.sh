#!/usr/bin/env bash
# Take away what Herdr replaced: Zellij, and the trial of Herdr that came before it.
# State checks and repairs both source this. Keep it compatible with macOS's Bash 3.2.
#
# Nothing that is in use is closed. While a session shows on a screen, or runs more
# than waiting shells, it stays, and the next update looks again.

SETUP_TRIAL_BRANCH="refs/heads/feat/tw-herdr"
SETUP_TRIAL_SESSION="supernova"

# Print none, idle or busy for the sessions of Zellij.
setup_zellij_state() {
  { ps -U "$(id -u)" -o pid= -o ppid= -o command= 2>/dev/null || true; } |
    awk '
      {
        pid = $1; parent[pid] = $2
        $1 = $2 = ""; sub(/^ +/, "")
        if ($0 ~ /^([^ ]*\/)?zellij .*--server/) { inside[pid] = 1; servers++; next }
        if ($0 ~ /^-?([^ ]*\/)?zellij( |$)/) busy = 1
        # A shell that waits for a command has only options, such as "-zsh" or "/bin/zsh -l".
        if ($0 !~ /^-?([^ ]*\/)?(zsh|bash|fish|sh)( -[^ ]+)*$/) working[pid] = 1
      }
      END {
        do {
          more = 0
          for (pid in parent) if (!(pid in inside) && (parent[pid] in inside)) { inside[pid] = more = 1 }
        } while (more)
        for (pid in working) if (pid in inside) busy = 1
        print busy ? "busy" : servers ? "idle" : "none"
      }'
}

setup_zellij_installed() {
  setup_resolve_brew && [[ -d "$(dirname "$(dirname "$SETUP_BREW_BIN")")/Cellar/zellij" ]]
}

# Print the worktree that the trial of Herdr ran from, if this checkout still has it.
setup_trial_worktree() {
  git -C "$1" worktree list --porcelain 2>/dev/null |
    awk -v branch="$SETUP_TRIAL_BRANCH" '/^worktree / { path = substr($0, 10) } $0 == "branch " branch { print path }'
}

# Print none, idle or busy for the trial's session. Herdr itself knows what runs in
# it, since the command line of its server doesn't always name the session.
setup_trial_state() {
  local panes pane

  panes="$(herdr --session "$SETUP_TRIAL_SESSION" pane list 2>/dev/null)" || { echo none; return; }
  if ps -U "$(id -u)" -o command= 2>/dev/null | grep -qE "^([^ ]*/)?herdr --session $SETUP_TRIAL_SESSION\$"; then
    echo busy
    return
  fi
  for pane in $(jq -r '.result.panes[].pane_id' <<<"$panes"); do
    # A shell that waits for a command is what its terminal has in the foreground.
    herdr --session "$SETUP_TRIAL_SESSION" pane process-info --pane "$pane" 2>/dev/null |
      jq -e '.result.process_info | .shell_pid == .foreground_process_group_id' >/dev/null || { echo busy; return; }
  done
  echo idle
}

# Succeeds when the worktree at $1 holds only what the trial put there.
setup_trial_untouched() {
  local changes
  changes="$(git -C "$1" status --porcelain --untracked-files=all 2>/dev/null)" || return 1
  ! grep -qvE '^.. (README\.md|dotfiles/functions/multiplexer\.zsh|dotfiles/herdr/(config\.toml|arrows\.py|cycle-panes\.py)|tests/dotfiles/test_tw_backends\.zsh|tw-herdr\.patch|.*/?\.DS_Store)$' <<<"${changes:-   README.md}"
}
