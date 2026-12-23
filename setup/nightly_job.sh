#!/usr/bin/env bash
# Sourced by supernova-update and .github/scripts/publish-release.sh, the jobs
# that launchd or systemd runs at night.

# Send LINE to the Git repository REMOTE as its machines/NAME branch, through the
# bare repository STORE: one empty commit, replaced each time, so there are no
# files, history or conflicts.
send_result() {
  local store="$1" remote="$2" name="$3" line="$4" commit
  git init -q --bare "$store"
  commit="$(GIT_AUTHOR_NAME=supernova-update GIT_AUTHOR_EMAIL=supernova-update@localhost \
    GIT_COMMITTER_NAME=supernova-update GIT_COMMITTER_EMAIL=supernova-update@localhost \
    git -C "$store" commit-tree "$(git -C "$store" hash-object -w -t tree /dev/null)" -m "$line")"
  git -C "$store" push -q --force "$remote" "$commit:refs/heads/machines/$name" ||
    setup_status_warning "The result could not be sent to $remote"
}

# Say when WHEN, "YYYY-MM-DD HH:MM", was, such as "today at 5:00".
days_ago() {
  local day="${1%% *}" time="${1##* }" then days
  if ! then="$(date -d "$day" +%s 2>/dev/null)" && ! then="$(date -j -f '%Y-%m-%d %H:%M' "$day 00:00" +%s 2>/dev/null)"; then
    printf '%s' "$1"
    return
  fi
  days=$((($(date +%s) - then) / 86400))
  case "$days" in
    0) printf 'today at %s' "${time#0}" ;;
    1) printf 'yesterday at %s' "${time#0}" ;;
    *) printf '%s days ago' "$days" ;;
  esac
}

# Show a macOS notification.
notify() {
  osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
    -e 'end run' "$1" "$2" >/dev/null 2>&1 || true
}

# Remove launchd job LABEL, if it is loaded.
unload_agent() {
  local job _
  job="gui/$(id -u)/$1"
  launchctl bootout "$job" 2>/dev/null || return 0
  # bootout returns before launchd has removed the job.
  for _ in {1..100}; do
    launchctl print "$job" >/dev/null 2>&1 || return 0
    sleep 0.1
  done
}
