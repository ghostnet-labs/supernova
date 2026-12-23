#!/usr/bin/env bash
# setup-test: Update from releases
# setup-test-order: first
# Runs supernova-update in scratch clones of a scratch origin whose setup.sh only
# records its calls and reports the failures listed in the checkout.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT

export HOME="$tmp/home" CALLS="$tmp/calls" XDG_CONFIG_HOME="$tmp/home/.config"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@localhost GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@localhost
unset SETUP_LOCAL_ENV_FILE WORK_ENV JOB WORK_ROOT
mkdir -p "$HOME/.local/bin"
: >"$CALLS"
# The updater puts ~/.local/bin ahead of the system's commands.
for stub in launchctl systemctl loginctl osascript sleep; do
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n[ "$1" != print ]\n' "$stub" >"$HOME/.local/bin/$stub"
done
printf '#!/bin/sh\necho test-mac\n' >"$HOME/.local/bin/scutil"
printf '#!/bin/sh\n[ "$1" = -n ] && { echo test-mac; exit; }\nexec /usr/bin/uname "$@"\n' >"$HOME/.local/bin/uname"
chmod +x "$HOME/.local/bin/"*
export PATH="$HOME/.local/bin:$PATH"

# The updater reads the failure count and the indented messages --check prints.
grep -qF 'setup_status_summary "$FAILURES failure(s), ' "$root/setup.sh" ||
  fail_test "setup.sh --check no longer ends with the count supernova-update reads"
grep -qF 'LAST_SPINNER_FAILURE_OUTPUT="sudo needs your password' "$root/setup/repair.sh" ||
  fail_test "a repair no longer says that it needs your password, which supernova-update reads"

# release REPO TAG commits the working tree on main, and tags it unless TAG is "-".
release() {
  git -C "$1" add -A
  git -C "$1" commit -q --allow-empty -m "release $2"
  [[ "$2" == - ]] || git -C "$1" tag "$2"
}

origin="$tmp/origin/supernova"
mkdir -p "$origin/dotfiles/.bin" "$origin/dotfiles/codex" "$origin/dotfiles/.claude" "$origin/setup"
git init -q -b main "$origin"
cp "$root/dotfiles/.bin/supernova-update" "$root/dotfiles/.bin/supernova" "$origin/dotfiles/.bin/"
cp "$root/setup/status_output.sh" "$root/setup/nightly_job.sh" "$root/setup/ui.sh" "$origin/setup/"
printf '.local/\n' >"$origin/.gitignore"
: >"$origin/failures"
echo one >"$origin/dotfiles/codex/config.toml"
echo one >"$origin/dotfiles/.claude/settings.managed.json"
printf '%s\n' '#!/usr/bin/env bash' 'cd "$(dirname "$0")"' \
  'if [[ "$1" == --check ]]; then' \
  '  [[ ! -e crash ]] || exit 9' \
  '  cat failures "$HOME/failures" 2>/dev/null | sed "s/^/   /"' \
  '  printf "\n[SUMMARY] %s failure(s), 0 warning(s)\n" "$(cat failures "$HOME/failures" 2>/dev/null | grep -c .)"' \
  '  exit 1' 'fi' \
  'echo "setup $* at $(git describe --tags) skip=${SETUP_FIX_SKIP:-}" >>"$CALLS"' \
  '[[ ! -e "$HOME/password" ]] || echo "  | sudo needs your password"' \
  '[[ ! -e "$HOME/die-in-fix" ]] || kill -9 "$PPID"' >"$origin/setup.sh"
printf '#!/bin/sh\necho "reinstall-apps $* WORK_ROOT=${WORK_ROOT:-}" >>"$CALLS"\n[ ! -e "$HOME/apps-fail" ]\n' \
  >"$origin/dotfiles/.bin/reinstall-apps"
chmod +x "$origin/setup.sh" "$origin/dotfiles/.bin/"*
release "$origin" v0.1.0

machine="$tmp/dev/supernova"
git clone -q "$origin" "$machine"
updater="$machine/dotfiles/.bin/supernova-update"

# run_update EXPECTED_STATUS leaves what it printed in output and its calls in $CALLS.
run_update() {
  local status=0
  : >"$CALLS"
  output="$(/bin/bash "$updater" --now </dev/null 2>&1)" || status=$?
  [[ "$status" == "$1" ]] || fail_test "expected exit $1, got $status: $output"
}
version() { git -C "$1" describe --tags; }
if [[ "$(uname -s)" == Darwin ]]; then macos=true; else macos=false; fi

assert_contains "$(/bin/bash "$updater" --help)" 'Usage:'
status=0
/bin/bash "$updater" --install --report >/dev/null 2>&1 || status=$?
assert_equals "$status" 2

# Commits without a release, prereleases, and tags that never reached main don't count.
release "$origin" -
release "$origin" v0.3.0-rc1
git -C "$origin" checkout -q -b side
release "$origin" v9.0.0
git -C "$origin" checkout -q main
run_update 0
assert_contains "$output" 'Nothing newer'
assert_equals "$(version "$machine")" v0.1.0
assert_not_contains "$(cat "$CALLS")" 'setup --fix'

# A release is applied unattended, stops at the tag, and leaves app settings it
# didn't change alone. v0.10.0 is newer than v0.9.0.
release "$origin" v0.9.0
echo two >"$origin/dotfiles/codex/config.toml"
release "$origin" v0.10.0
release "$origin" -
run_update 0
assert_contains "$output" 'Updated to supernova v0.10.0'
assert_equals "$(version "$machine")" v0.10.0
assert_equals "$(git -C "$machine" branch --show-current)" main
assert_contains "$(cat "$CALLS")" 'setup --fix --unattended at v0.10.0 skip=claude'
[[ "$macos" == false ]] || assert_contains "$(cat "$CALLS")" 'reinstall-apps --stale'
assert_contains "$(/bin/bash "$updater")" '✓  test-mac             v0.10.0   today at '

# supernova shows that too, and what the check says about this computer.
supernova="$machine/dotfiles/.bin/supernova"
output="$(/bin/bash "$supernova")"
assert_contains "$output" 'supernova v0.10.0'
assert_contains "$output" '✓  test-mac '
assert_contains "$output" 'Everything works here'
echo "neovim is missing" >"$HOME/failures"
output="$(/bin/bash "$supernova")"
assert_contains "$output" '1 of the checks found something to repair. To repair it: supernova fix'
rm "$HOME/failures"

# --undo goes back one release. The scheduled run stays there until a newer one.
status=0
output="$(/bin/bash "$updater" --undo </dev/null 2>&1)" || status=$?
assert_equals "$status" 0
assert_contains "$output" 'Went back from v0.10.0 to v0.9.0'
assert_equals "$(git -C "$machine" status --porcelain --branch | head -n 1)" '## main...origin/main [behind 2]'
assert_contains "$(cat "$CALLS")" 'at v0.9.0'
run_update 0
assert_contains "$output" 'Nothing newer than v0.10.0, which was undone here'
assert_equals "$(version "$machine")" v0.9.0
/bin/bash "$updater" --undo </dev/null >/dev/null 2>&1
assert_equals "$(version "$machine")" v0.1.0
run_update 0
assert_equals "$(version "$machine")" v0.1.0
status=0
output="$(/bin/bash "$updater" --undo </dev/null 2>&1)" || status=$?
assert_equals "$status" 1
assert_contains "$output" 'There is no release before v0.1.0'
release "$origin" v0.10.1
run_update 0
assert_equals "$(version "$machine")" v0.10.1

# A checkout past the newest release never moves backwards.
git -C "$machine" merge -q --ff-only origin/main
ahead="$(git -C "$machine" rev-parse HEAD)"
run_update 0
assert_equals "$(git -C "$machine" rev-parse HEAD)" "$ahead"

# A failure the machine already had doesn't stop an update; a new one undoes it,
# before any app is rebuilt.
echo 'command old is missing' >"$HOME/failures"
release "$origin" v0.11.0
run_update 0
assert_equals "$(version "$machine")" v0.11.0
echo 'command new is missing' >"$origin/failures"
release "$origin" v0.12.0
run_update 1
assert_equals "$(version "$machine")" v0.11.0
assert_contains "$output" 'Went back from supernova v0.12.0: command new is missing. To retry, run supernova-update --now in a terminal'

# When a repair needed a password, the result says so.
touch "$HOME/password"
run_update 1
assert_contains "$output" 'Went back from supernova v0.12.0: command new is missing. A repair needs your password: run supernova-update --now in a terminal'
rm "$HOME/password"
assert_contains "$(cat "$CALLS")" 'setup --fix --unattended at v0.12.0'
assert_contains "$(cat "$CALLS")" 'setup --fix --unattended at v0.11.0'
assert_not_contains "$(cat "$CALLS")" 'reinstall-apps'
[[ "$macos" == false ]] || assert_contains "$(cat "$CALLS")" 'osascript'
assert_contains "$(/bin/bash "$updater")" '✗  test-mac'
# So does a release whose own check can't even start.
: >"$origin/failures"
touch "$origin/crash"
release "$origin" v0.12.1
run_update 1
assert_equals "$(version "$machine")" v0.11.0
assert_contains "$output" 'Went back from supernova v0.12.1: setup.sh --check failed'
# A release published again under the same tag replaces the one already fetched.
rm "$origin/crash"
release "$origin" -
git -C "$origin" tag -f v0.12.1 >/dev/null
run_update 0
assert_equals "$(version "$machine")" v0.12.1
release "$origin" v0.13.0
run_update 0
assert_equals "$(version "$machine")" v0.13.0

# An update that was cut off is undone and done again.
release "$origin" v0.14.0
touch "$HOME/die-in-fix"
{ /bin/bash "$updater" --now </dev/null || true; } >/dev/null 2>&1
assert_equals "$(version "$machine")" v0.14.0
rm "$HOME/die-in-fix"
run_update 0
assert_contains "$output" 'Updated to supernova v0.14.0'
assert_contains "$(cat "$CALLS")" 'setup --fix --unattended at v0.14.0'

# Work in progress is never touched. It is reported as a failure only when it has
# been there for three days, and an unreachable origin right away.
release "$origin" v0.15.0
echo mine >>"$machine/setup.sh"
run_update 0
assert_contains "$output" 'Waiting for your work: supernova has uncommitted changes (setup.sh)'
assert_equals "$(version "$machine")" v0.14.0
assert_not_contains "$(cat "$CALLS")" 'osascript'
git -C "$machine" checkout -q -- setup.sh
git -C "$machine" checkout -q -b topic
run_update 0
assert_contains "$output" 'supernova is on topic, not main'
echo $(($(date +%s) - 4 * 86400)) >"$machine/.local/update/waiting-since"
run_update 1
assert_contains "$output" 'Not updated. Waiting for your work for 4 days: supernova is on topic, not main'
git -C "$machine" checkout -q main
mv "$origin" "$origin.away"
run_update 1
assert_contains "$output" 'supernova could not be fetched'
mv "$origin.away" "$origin"

# An app that doesn't build is reported, and the update stays.
if [[ "$macos" == true ]]; then
  touch "$HOME/apps-fail"
  run_update 1
  assert_contains "$output" 'Updated to supernova v0.15.0, but an app did not rebuild'
  rm "$HOME/apps-fail"
fi
run_update 0
assert_equals "$(version "$machine")" v0.15.0
# The three days start over once the work is done. A branch that has the newest
# release waits for nothing, but its apps aren't built.
git -C "$machine" checkout -q -b new-topic
run_update 0
assert_contains "$output" 'Nothing newer'
assert_not_contains "$(cat "$CALLS")" 'reinstall-apps'
git -C "$machine" checkout -q topic
run_update 0
assert_contains "$output" 'Waiting for your work: supernova is on topic, not main'
git -C "$machine" checkout -q main

# A work overlay with no releases follows its main, and holds up only itself.
mkdir -p "$tmp/origin/overlay"
git init -q -b main "$tmp/origin/overlay"
release "$tmp/origin/overlay" -
git clone -q "$tmp/origin/overlay" "$tmp/dev/overlay"
printf '%s\n' 'WORK_ENV=true' 'JOB=acme' "WORK_ROOT=$tmp/dev/overlay" >"$machine/.local/.env.zsh"
echo tool >"$tmp/origin/overlay/tool"
release "$tmp/origin/overlay" -
run_update 0
assert_contains "$output" 'Updated to overlay '
[[ -f "$tmp/dev/overlay/tool" ]] || fail_test 'the overlay did not follow its main'
assert_contains "$(cat "$CALLS")" 'skip=codex claude'
echo mine >>"$tmp/dev/overlay/tool"
release "$tmp/origin/overlay" -
release "$origin" v0.16.0
run_update 0
assert_contains "$output" 'Updated to supernova v0.16.0. Waiting for your work: overlay has uncommitted changes (tool)'
assert_contains "$(/bin/bash "$updater")" 'Waiting for your work'
[[ "$macos" == false ]] || grep -qx 'reinstall-apps --stale WORK_ROOT=' "$CALLS" || fail_test "the overlay's apps were rebuilt"
git -C "$tmp/dev/overlay" checkout -q -- tool

# With a report repository, any machine shows the last result of all of them.
git init -q --bare "$tmp/reports"
: >"$CALLS"
/bin/bash "$updater" --install --report "$tmp/reports" >/dev/null
run_update 0
run_update 0
assert_equals "$(git -C "$tmp/reports" for-each-ref --format='%(refname)')" refs/heads/machines/test-mac
assert_equals "$(git -C "$tmp/reports" rev-list --count machines/test-mac)" 1
git clone -q "$origin" "$tmp/other/supernova"
git -C "$tmp/other/supernova" config supernova.reportRemote "$tmp/reports"
assert_contains "$(/bin/bash "$tmp/other/supernova/dotfiles/.bin/supernova-update" --status)" '✓  test-mac             v0.16.0'
# When it can't be read, a machine still shows its own.
git -C "$machine" config supernova.reportRemote "$tmp/gone"
rm -rf "$machine/.local/update/reports.git"
assert_contains "$(/bin/bash "$updater" 2>&1)" '✓  test-mac             v0.16.0'
git -C "$machine" config supernova.reportRemote "$tmp/reports"

# Without --report, a personal machine connects to the private repository named
# machines beside supernova's. Folders stand in for GitHub: one for what anyone
# can read, one for what a signed-in machine can write, and one for an SSH key.
hub="$tmp/hub"
mkdir -p "$hub/anyone/me" "$hub/ssh/me"
printf '[url "%s/anyone/"]\n\tinsteadOf = https://github.com/\n[url "%s/ssh/"]\n\tinsteadOf = git@github.com:\n' "$hub" "$hub" >"$tmp/gitconfig"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
# connect ORIGIN installs from a checkout of ORIGIN, and leaves the result in output
# and remote.
connect() {
  git -C "$machine" config --unset supernova.reportRemote || true
  git -C "$machine" config remote.origin.url "$1"
  output="$(/bin/bash "$updater" --install </dev/null 2>&1)" || fail_test "--install failed: $output"
  remote="$(git -C "$machine" config supernova.reportRemote)" || remote=none
}

# This is a work machine until here. Its results could name work tools, so they
# stay on it.
git init -q --bare "$hub/ssh/me/machines.git"
connect git@github.com:me/supernova.git
assert_equals "$remote" none
assert_contains "$output" 'This is a work machine'
export SETUP_LOCAL_ENV_FILE=/dev/null
# On a personal one, an SSH key that can write there is enough.
connect git@github.com:me/supernova.git
assert_equals "$remote" git@github.com:me/machines.git
assert_contains "$output" 'Results go to me/machines'
assert_equals "$(git -C "$hub/ssh/me/machines.git" for-each-ref)" ""
git -C "$machine" config remote.origin.url "$origin"
run_update 0
assert_contains "$(git -C "$hub/ssh/me/machines.git" for-each-ref --format='%(refname)')" refs/heads/machines/test-mac
# A repository it was given stays.
git -C "$machine" config supernova.reportRemote "$tmp/reports"
/bin/bash "$updater" --install >/dev/null
assert_equals "$(git -C "$machine" config supernova.reportRemote)" "$tmp/reports"

# That key is used too when supernova itself was cloned over HTTPS.
connect https://github.com/me/supernova.git
assert_equals "$remote" git@github.com:me/machines.git
rm -rf "$hub/ssh/me/machines.git"

# Without access, results stay on the machine and updates are still turned on.
connect https://github.com/me/supernova.git
assert_equals "$remote" none
assert_contains "$output" "can't write to me/machines"
assert_contains "$output" 'updates every day at 5:00 and 17:00'
# With a GitHub sign-in, Git gets in.
git init -q --bare "$hub/signed-in/me/machines.git"
printf '[url "%s/signed-in/"]\n\tpushInsteadOf = https://github.com/\n' "$hub" >>"$tmp/gitconfig"
connect https://github.com/me/supernova.git
assert_equals "$remote" https://github.com/me/machines.git
git init -q --bare "$hub/anyone/me/machines.git"
# Now anyone can read it, as with a public repository, so it isn't used.
connect https://github.com/me/supernova.git
assert_equals "$remote" none
assert_contains "$output" 'me/machines is public'
export GIT_CONFIG_GLOBAL=/dev/null
git -C "$machine" config remote.origin.url "$origin"

# Installing schedules the runs; uninstalling removes them.
: >"$CALLS"
/bin/bash "$updater" --install >/dev/null
assert_contains "$(/bin/bash "$updater")" 'updates every day at 5:00 and 17:00'
if [[ "$macos" == true ]]; then
  job="$HOME/Library/LaunchAgents/local.supernova-update.plist"
  assert_equals "$(plutil -extract ProgramArguments json -o - "$job")" "[\"${updater//\//\\/}\",\"--now\"]"
  assert_equals "$(plutil -extract StartCalendarInterval.0.Hour raw "$job")" 5
  assert_equals "$(plutil -extract StartCalendarInterval.1.Hour raw "$job")" 17
  assert_contains "$(cat "$CALLS")" "launchctl bootstrap gui/$(id -u) $job"
else
  job="$HOME/.config/systemd/user/supernova-update.timer"
  assert_contains "$(cat "${job%.timer}.service")" "ExecStart=\"$updater\" --now"
  assert_contains "$(cat "$CALLS")" 'systemctl --user enable --now supernova-update.timer'
fi
# A schedule from an older release is replaced once the run is over, and only then.
cp "$job" "$tmp/schedule"
run_update 0
assert_not_contains "$(cat "$CALLS")" 'launchctl bootstrap'
assert_not_contains "$(cat "$CALLS")" 'systemctl'
echo old >>"$job"
run_update 0
for _ in {1..100}; do ! cmp -s "$job" "$tmp/schedule" || break; /bin/sleep 0.1; done
cmp "$job" "$tmp/schedule" || fail_test 'an old schedule stayed'
/bin/bash "$updater" --uninstall >/dev/null
[[ ! -e "$job" ]] || fail_test '--uninstall left the job'

# The tools come after the release. A problem with one shows, and the release stays.
printf '%s\n' '#!/bin/sh' 'echo "update-tools at $(git -C "${0%/*}" describe --tags)" >>"$CALLS"' 'cat "$HOME/tools"' \
  >"$origin/setup/update-tools.sh"
chmod +x "$origin/setup/update-tools.sh"
printf 'updated\tfzf\t0.75.0\nupdated\tthe plugins\t\nopen\ttmux\n' >"$HOME/tools"
release "$origin" v1.0.0
run_update 0
assert_contains "$output" 'Updated to supernova v1.0.0, with fzf 0.75.0; the plugins. Updated once you close it: tmux'
assert_contains "$(cat "$CALLS")" 'update-tools at v1.0.0'
assert_contains "$(/bin/bash "$updater")" 'Updated once you close it: tmux'
printf 'problem\tfzf could not be updated to 0.76.0\n' >"$HOME/tools"
run_update 1
assert_contains "$output" 'Nothing newer, but fzf could not be updated to 0.76.0'
assert_equals "$(version "$machine")" v1.0.0
assert_contains "$(/bin/bash "$updater")" ': fzf 0.75.0; the plugins'
/bin/bash "$updater" --tools off >/dev/null
run_update 0
assert_not_contains "$(cat "$CALLS")" 'update-tools'
/bin/bash "$updater" --tools on >/dev/null
: >"$HOME/tools"
run_update 0
assert_contains "$(cat "$CALLS")" 'update-tools at v1.0.0'

# A release with newer tools and nothing else is left out after --undo too.
status=0
/bin/bash "$updater" --undo </dev/null >/dev/null 2>&1 || status=$?
assert_equals "$status" 0
git -C "$origin" tag -a -m 'formula fzf 0.76.0' v1.0.1 v1.0.0
undone_at="$(version "$machine")"
run_update 0
assert_contains "$output" 'which was undone here'
assert_equals "$(version "$machine")" "$undone_at"

printf 'PASS: Update from releases\n'
