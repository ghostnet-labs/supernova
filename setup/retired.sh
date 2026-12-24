#!/usr/bin/env bash
# Find what supernova used to install and no longer does: the tools and apps in
# SETUP_RETIRED (setup/dependencies.sh), and the trial of Herdr that replaced Zellij.
# State checks and repairs both source this. Keep it compatible with macOS's Bash 3.2.
#
# Nothing that is in use is closed. It stays, and the next update looks again.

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

# Print the rows of SETUP_RETIRED that this computer still has. One that a work
# overlay installs is not retired there.
setup_retired_installed() {
  local row kind name prefix folder

  setup_resolve_brew || return 0
  prefix="$(dirname "$(dirname "$SETUP_BREW_BIN")")"
  for row in ${SETUP_RETIRED[@]+"${SETUP_RETIRED[@]}"}; do
    IFS='|' read -r kind name <<<"$row"
    [[ "$kind" == cask ]] && folder=Caskroom || folder=Cellar
    [[ -d "$prefix/$folder/$name" ]] || continue
    [[ "$kind" == formula && " ${SETUP_DEPENDENCIES[*]} " == *"|brew|$name|"* ]] || printf '%s\n' "$row"
  done
}

# Print the paths in SETUP_RETIRED_FILES that can go, from the home folder.
setup_retired_files() {
  local row tool path

  hash -r # The tool may have been uninstalled a moment ago.
  for row in "${SETUP_RETIRED_FILES[@]}"; do
    IFS='|' read -r tool path <<<"$row"
    [[ -e "$HOME/$path" ]] || continue
    [[ -n "$tool" ]] && command -v "$tool" >/dev/null 2>&1 || printf '%s\n' "$path"
  done
}

# Print the files of every program that runs now.
setup_running_files() {
  if [[ -d /proc/self ]]; then readlink /proc/[0-9]*/exe 2>/dev/null
  # Without -n, lsof can spend a minute looking up the hosts of open connections.
  else lsof -n -u "$(id -un)" -d txt -Fn 2>/dev/null | sed -n 's/^n//p'; fi || true
}

# Print why the tool or app KIND NAME has to stay for now, or nothing when it can go.
setup_retired_blocker() {
  local kind="$1" name="$2" users app apps running

  running="$(setup_running_files)"
  if [[ "$kind" == cask ]]; then
    apps="$("$SETUP_BREW_BIN" info --json=v2 --cask "$name" </dev/null 2>/dev/null |
      jq -r '.casks[0].artifacts[] | .app? // empty | .[0] | strings | split("/")[-1]')"
    while IFS= read -r app; do
      [[ -z "$app" || "$running" != *"/$app/Contents/"* ]] || { echo "is open"; return; }
    done <<<"$apps"
    return 0
  fi
  users="$("$SETUP_BREW_BIN" uses --installed "$name" </dev/null 2>/dev/null | tr '\n' ' ')"
  if [[ -n "${users// /}" ]]; then
    echo "is needed by ${users% }"
  elif [[ "$name" == zellij ]]; then
    # Its sessions run on after their window closes, so empty ones don't count.
    [[ "$(setup_zellij_state)" != busy ]] || echo "is in use"
  elif [[ "$running" == *"/Cellar/$name/"* ]]; then
    echo "is in use"
  fi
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
