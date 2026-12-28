#!/usr/bin/env bash
# Sourced by update.sh, update-tools.sh, live.sh and
# .github/scripts/publish-release.sh, the jobs that launchd or systemd runs.

# Save what setup.sh --check of the checkout in repo_dir prints as file $1, and
# print its number of failures. A check that can't finish counts as more than any
# other.
count_failures() {
  local count
  "$repo_dir/setup.sh" --check >"$1" 2>&1 </dev/null || true
  count="$(sed -n 's/^\[SUMMARY\] \([0-9]*\) failure(s).*/\1/p' "$1")"
  printf '%s\n' "${count:-999}"
}

# The first failure that is in file $2 of count_failures and not in $1.
new_failure() {
  local line
  # grep finds nothing when the check printed nothing.
  line="$(grep -Fvxf "$1" "$2" | sed -n 's/^   //p' | head -n 1)" || true
  printf '%s\n' "${line:-setup.sh --check failed}"
}

# Send LINE to the Git repository REMOTE as its machines/NAME branch, through the
# bare repository STORE: one empty commit, replaced each time, so there are no
# files, history or conflicts. FACTS, if any, are the rest of its message.
send_result() {
  local store="$1" remote="$2" name="$3" line="$4" facts="${5:-}" commit
  git init -q --bare "$store"
  commit="$(GIT_AUTHOR_NAME=supernova-update GIT_AUTHOR_EMAIL=supernova-update@localhost \
    GIT_COMMITTER_NAME=supernova-update GIT_COMMITTER_EMAIL=supernova-update@localhost \
    git -C "$store" commit-tree "$(git -C "$store" hash-object -w -t tree /dev/null)" -m "$line" ${facts:+-m "$facts"})"
  git -C "$store" push -q --force "$remote" "$commit:refs/heads/machines/$name" ||
    setup_status_warning "The result could not be sent to $remote"
}

# "KIND NAME VERSION" for each tool and app that this checkout's release was tested with.
tested_with() {
  local release
  release="$(git -C "$repo_dir" tag --list 'v[0-9]*' --merged HEAD --sort=-v:refname | awk '!/-/ && !found++')"
  git -C "$repo_dir" for-each-ref --format='%(contents)' "refs/tags/${release:-none}" | grep -E '^(formula|cask) [^ ]+ [^ ]+$' || true
}

# Say HH:MM, as files have it, the way people here read a clock: "5 AM", "10:54 PM".
clock_time() {
  local hour=$((10#${1%%:*})) minute=":${1#*:}" half=AM
  ((hour < 12)) || half=PM
  hour=$(((hour + 11) % 12 + 1))
  [[ "$minute" != :00 ]] || minute=""
  printf '%s%s %s' "$hour" "$minute" "$half"
}

# Say when WHEN, "YYYY-MM-DD HH:MM", was, such as "today at 5 AM".
days_ago() {
  local day="${1%% *}" time="${1##* }" then days
  if ! then="$(date -j -f '%Y-%m-%d %H:%M' "$day 00:00" +%s 2>/dev/null)" && ! then="$(date -d "$day" +%s 2>/dev/null)"; then
    printf '%s' "$1"
    return
  fi
  days=$(((${EPOCHSECONDS:-$(date +%s)} - then) / 86400))
  case "$days" in
    0) printf 'today at %s' "$(clock_time "$time")" ;;
    1) printf 'yesterday at %s' "$(clock_time "$time")" ;;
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

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }

# Whether env_file says that this is a work machine.
is_work_machine() (
  unset WORK_ENV
  # shellcheck disable=SC1090
  [[ ! -r "$env_file" ]] || source "$env_file"
  [[ "${WORK_ENV:-false}" == true ]]
)
