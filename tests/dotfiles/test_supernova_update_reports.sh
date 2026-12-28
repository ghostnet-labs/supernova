#!/usr/bin/env bash
# setup-test: Update reports, schedule and tools
# setup-test-order: first
# supernova update sends its results, installs its schedule, and updates tools.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/update_machine.sh"

# With a report repository, any machine shows the last result of all of them.
add_overlay
git init -q --bare "$tmp/reports"
: >"$CALLS"
/bin/bash "$updater" --install --report "$tmp/reports" >/dev/null
run_update 0
run_update 0
assert_equals "$(git -C "$tmp/reports" for-each-ref --format='%(refname)')" refs/heads/machines/test-mac
assert_equals "$(git -C "$tmp/reports" rev-list --count machines/test-mac)" 1
git clone -q "$origin" "$tmp/other/supernova"
git -C "$tmp/other/supernova" config supernova.reportRemote "$tmp/reports"
assert_contains "$(/bin/bash "$tmp/other/supernova/dotfiles/.bin/supernova" update --status)" '✓  test-mac (this one)   up to date   v0.1.0   checked today at '
# When it can't be read, a machine still shows its own.
git -C "$machine" config supernova.reportRemote "$tmp/gone"
rm -rf "$machine/.local/update/reports.git"
assert_contains "$(/bin/bash "$updater" 2>&1)" '✓  test-mac (this one)   up to date   v0.1.0'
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
# job NAME is the file that schedules update or asked.
if [[ "$macos" == true ]]; then job() { printf '%s' "$HOME/Library/LaunchAgents/local.supernova-$1.plist"; }
else job() { printf '%s' "$HOME/.config/systemd/user/supernova-$1.timer"; }; fi
[[ -e "$(job update)" && ! -e "$(job asked)" ]] || fail_test 'a work machine takes requests'
export SETUP_LOCAL_ENV_FILE=/dev/null
# On a personal one, an SSH key that can write there is enough.
connect git@github.com:me/supernova.git
assert_equals "$remote" git@github.com:me/machines.git
assert_contains "$output" 'Results go to me/machines'
assert_equals "$(git -C "$hub/ssh/me/machines.git" for-each-ref)" ""
git -C "$machine" config remote.origin.url "$origin"
run_update 0
assert_contains "$(git -C "$hub/ssh/me/machines.git" for-each-ref --format='%(refname)')" refs/heads/machines/test-mac
# A machine that becomes a work machine keeps that address, and sends nothing there.
sent="$(git -C "$hub/ssh/me/machines.git" rev-parse machines/test-mac)"
git -C "$machine" config remote.origin.url git@github.com:me/supernova.git
git init -q --bare "$hub/ssh/me/supernova.git"
git -C "$machine" push -q origin origin/main:refs/heads/main
SETUP_LOCAL_ENV_FILE="$machine/.local/.env.zsh" run_update 0
assert_equals "$(git -C "$hub/ssh/me/machines.git" rev-parse machines/test-mac)" "$sent"
git -C "$machine" config remote.origin.url "$origin"
# A repository it was given stays.
git -C "$machine" config supernova.reportRemote "$tmp/reports"
/bin/bash "$updater" --install >/dev/null
assert_equals "$(git -C "$machine" config supernova.reportRemote)" "$tmp/reports"

# That key is used too when supernova itself was cloned over HTTPS.
connect https://github.com/me/supernova.git
assert_equals "$remote" git@github.com:me/machines.git
rm -rf "$hub/ssh/me/machines.git"

# Without access, results stay on the machine and updates are still turned on.
/bin/bash "$updater" --uninstall >/dev/null
connect https://github.com/me/supernova.git
assert_equals "$remote" none
[[ ! -e "$(job asked)" ]] || fail_test 'a machine without a report repository takes requests'
assert_contains "$output" "can't write to me/machines"
assert_contains "$output" 'updates every day at 5 AM and 5 PM'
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
/bin/bash "$updater" --uninstall >/dev/null
: >"$CALLS"
/bin/bash "$updater" --install >/dev/null
assert_contains "$(/bin/bash "$updater")" 'then every day at 5 AM and 5 PM'
job="$(job update)"
command="$machine/dotfiles/.bin/supernova"
if [[ "$macos" == true ]]; then
  assert_equals "$(plutil -extract ProgramArguments json -o - "$job")" "[\"${command//\//\\/}\",\"update\"]"
  assert_equals "$(plutil -extract StartCalendarInterval.0.Hour raw "$job")" 5
  assert_equals "$(plutil -extract StartCalendarInterval.1.Hour raw "$job")" 17
  assert_contains "$(cat "$CALLS")" "launchctl bootstrap gui/$(id -u) $job"
else
  assert_contains "$(cat "${job%.timer}.service")" "ExecStart=\"$command\" update"
  assert_contains "$(cat "$CALLS")" 'systemctl --user enable --now supernova-update.timer'
fi
# setup.sh --fix, which the update of an older release runs from the new one, replaces
# a schedule that starts a file which is gone, once that update is over.
grep -qF '"$REPO_DIR/setup/update.sh" --refresh' "$root/setup.sh" || fail_test 'setup.sh --fix leaves the old schedule'
cp "$job" "$tmp/schedule"
sed 's|dotfiles/.bin/supernova|&-update|' "$job" >"$tmp/old"
cp "$tmp/old" "$job"
: >"$CALLS"
/usr/bin/tail -f /dev/null &
mkdir "$machine/.local/update/lock"
echo "$!" >"$machine/.local/update/lock/pid"
/bin/bash "$updater" --refresh
if [[ "$macos" == true ]]; then
  /bin/sleep 1.5
  cmp "$job" "$tmp/old" || fail_test 'the schedule changed during an update'
fi
kill "$!"
rm -r "$machine/.local/update/lock"
for _ in {1..100}; do ! grep -qE 'launchctl bootstrap|enable --now' "$CALLS" || break; /bin/sleep 0.1; done
cmp "$job" "$tmp/schedule" || fail_test 'the schedule still starts the old file'
: >"$CALLS"
# A copy of the checkout, such as one that runs the tests, never takes the schedule over.
cp -R "$machine" "$tmp/copy"
/bin/bash "$tmp/copy/setup/update.sh" --refresh
/bin/sleep 0.5
cmp "$job" "$tmp/schedule" || fail_test 'a copy of the checkout took the schedule'
[[ ! -s "$CALLS" ]] || fail_test "a copy of the checkout started $(cat "$CALLS")"
assert_contains "$(/bin/bash "$tmp/copy/setup/update.sh")" "The updates here are for the one in $machine"
# One that is gone, such as after its folder was renamed, is replaced.
sed "s|$machine|$tmp/gone|" "$job" >"$tmp/old"
cp "$tmp/old" "$job"
[[ "$macos" == true ]] || sed -i "s|$machine|$tmp/gone|" "${job%.timer}.service"
/bin/bash "$updater" --refresh
for _ in {1..100}; do ! grep -qE 'launchctl bootstrap|enable --now' "$CALLS" || break; /bin/sleep 0.1; done
cmp "$job" "$tmp/schedule" || fail_test 'the schedule still starts a checkout that is gone'
: >"$CALLS"
# A schedule from an older release is replaced once the run is over, and only then.
cp "$job" "$tmp/schedule"
run_update 0
assert_not_contains "$(cat "$CALLS")" 'launchctl bootstrap'
assert_not_contains "$(cat "$CALLS")" 'systemctl'
echo old >>"$job"
run_update 0
for _ in {1..100}; do ! cmp -s "$job" "$tmp/schedule" || break; /bin/sleep 0.1; done
cmp "$job" "$tmp/schedule" || fail_test 'an old schedule stayed'
# A machine that updates by itself and shares its results starts to take requests
# the same way, every five minutes.
git -C "$machine" config supernova.reportRemote "$tmp/reports"
[[ ! -e "$(job asked)" ]] || fail_test 'it took requests before'
run_update 0
for _ in {1..100}; do [[ ! -s "$(job asked)" ]] || break; /bin/sleep 0.1; done
if [[ "$macos" == true ]]; then
  assert_equals "$(plutil -extract ProgramArguments json -o - "$(job asked)")" "[\"${command//\//\\/}\",\"update\",\"--asked\"]"
  assert_equals "$(plutil -extract StartInterval raw "$(job asked)")" 300
  cmp "$job" "$tmp/schedule" || fail_test 'the update has another schedule'
else
  assert_contains "$(cat "$HOME/.config/systemd/user/supernova-asked.service")" "ExecStart=\"$command\" update --asked"
  assert_contains "$(cat "$CALLS")" 'systemctl --user enable --now supernova-asked.timer'
fi
assert_contains "$(git -C "$tmp/reports" log -1 --format=%b machines/test-mac)" $'asks\tyes'
/bin/bash "$updater" --uninstall >/dev/null
[[ ! -e "$job" && ! -e "$(job asked)" ]] || fail_test '--uninstall left a job'
run_update 0
assert_not_contains "$(git -C "$tmp/reports" log -1 --format=%b machines/test-mac)" asks
[[ ! -e "$(job asked)" ]] || fail_test 'a machine that does not update by itself takes requests'
git -C "$machine" config --unset supernova.reportRemote

# The tools come after the release. A problem with one shows, and the release stays.
printf '%s\n' '#!/bin/sh' 'echo "update-tools at $(git -C "${0%/*}" describe --tags)" >>"$CALLS"' 'cat "$HOME/tools"' \
  '[ ! -e "$HOME/interrupt" ] || { kill -TERM "$(cat "${0%/*}/../.local/update/lock/pid")"; /bin/sleep 1; }' \
  >"$origin/setup/update-tools.sh"
chmod +x "$origin/setup/update-tools.sh"
printf 'updated\tfzf\t0.75.0\nupdated\tthe plugins\t\nopen\ttmux\n' >"$HOME/tools"
release "$origin" v1.0.0
run_update 0
assert_contains "$output" 'Updated to supernova v1.0.0, with fzf 0.75.0; the plugins. Updated once you close it: tmux'
assert_contains "$(cat "$CALLS")" 'update-tools at v1.0.0'
assert_contains "$(/bin/bash "$updater")" 'Gets updated once you close it: tmux'
printf 'problem\tfzf could not be updated to 0.76.0\n' >"$HOME/tools"
run_update 1
assert_contains "$output" 'Nothing newer, but fzf could not be updated to 0.76.0'
assert_equals "$(version "$machine")" v1.0.0
shown="$(/bin/bash "$updater")"
assert_contains "$shown" '✗  test-mac (this one)   has a problem   v1.0.0'
assert_contains "$shown" $'\n   fzf could not be updated to 0.76.0\n'
assert_contains "$shown" $'\n   fzf 0.75.0   the plugins'
# A person gets a line for each thing that happened.
printf 'updated\tfzf\t0.76.0\nupdated\tbat\t0.27.0\nproblem\tgh could not be updated\nproblem\tan app did not rebuild\nopen\ttmux\n' >"$HOME/tools"
export SETUP_STATUS_FORCE_TTY=true NO_COLOR=1 TERM=xterm
run_update 1
assert_contains "$output" $'✓  Already on the newest version, v1.0.0\n✓  Updated fzf 0.76.0, bat 0.27.0\n✗  gh could not be updated\n✗  an app did not rebuild\n•  Gets updated once you close it: tmux'
unset SETUP_STATUS_FORCE_TTY NO_COLOR
# One that is stopped while it reads still renews each job by its own name.
git -C "$machine" config supernova.reportRemote "$tmp/reports"
/bin/bash "$updater" --install >/dev/null
echo old >>"$job"
echo old >>"$(job asked)"
touch "$HOME/interrupt"
status=0
/bin/bash "$updater" --now </dev/null >/dev/null 2>&1 || status=$?
rm "$HOME/interrupt"
[[ "$status" != 0 ]] || fail_test 'the update was not stopped'
for _ in {1..100}; do ! grep -q '^old$' "$job" "$(job asked)" || break; /bin/sleep 0.1; done
! grep '^old$' "$job" "$(job asked)" || fail_test 'a stopped update left an old schedule'
[[ -z "$(find "$HOME" -name $'*\n*')" ]] || fail_test 'a stopped update made a job of two names'
/bin/bash "$updater" --uninstall >/dev/null
git -C "$machine" config --unset supernova.reportRemote
# The releases aren't a computer, and a computer that is behind or silent says so.
report() { git -C "$tmp/reports" update-ref "refs/heads/machines/$1" "$(printf '%s\t' "$@" | git -C "$tmp/reports" commit-tree "$(git -C "$tmp/reports" mktree </dev/null)")"; }
today="$(date +%F)"
report other ok v0.9.0 "$today 05:00" 'Updated to supernova v0.9.0, with a 1; b 2; c 3; d 4'
report quiet ok v0.9.0 '2026-01-02 05:00' 'Nothing newer'
report releases ok v1.0.0 "$today 04:20" 'Published v1.0.0: https://example.com'
git -C "$machine" config supernova.reportRemote "$tmp/reports"
shown="$(/bin/bash "$updater")"
git -C "$machine" config --unset supernova.reportRemote
assert_contains "$shown" $'•  other                 gets v1.0.0 next   v0.9.0   checked today at 5 AM\n   Updated 4 tools and apps\n!  quiet                 may be off '
assert_contains "$shown" '•  Newest release: v1.0.0, published today at 4:20 AM'
assert_not_contains "$shown" '  releases '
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

# A result also says what the machine has: its system, its room, and each tested tool
# with its version. Homebrew's record of an app that updates itself is too old.
printf '%s\n' '#!/bin/sh' "printf '%s' '{\"formulae\": [{\"name\": \"fzf\", \"linked_keg\": \"0.77.0\"}, {\"name\": \"own\", \"linked_keg\": \"1.0\"}],
  \"casks\": [{\"token\": \"app\", \"installed\": \"1.0,5\", \"artifacts\": [{\"uninstall\": []}, {\"app\": [\"An App.app\"]}]}, {\"token\": \"font\", \"installed\": \"3.0\", \"artifacts\": [{\"font\": []}]}]}'" >"$HOME/.local/bin/brew"
printf '%s\n' '#!/bin/sh' '[ "$2" = "/Applications/An App.app/Contents/Info" ] && echo 1.2' >"$HOME/.local/bin/defaults"
chmod +x "$HOME/.local/bin/brew" "$HOME/.local/bin/defaults"
release "$origin" -
git -C "$origin" tag -a -m $'supernova v2.0.0\n\nformula fzf 0.76.0\nformula gone 1.0\ncask app 1.1\ncask font 3.0' v2.0.0
git -C "$machine" config supernova.reportRemote "$tmp/reports"
run_update 0
assert_equals "$(git -C "$tmp/reports" log -1 --format=%s machines/test-mac)" "$(cat "$machine/.local/update/last")"
facts="$(git -C "$tmp/reports" log -1 --format=%b machines/test-mac)"
assert_contains "$facts" $'tool\tfzf\t0.77.0\ntool\tapp\t1.2\ntool\tfont\t3.0'
assert_equals "$(grep -c '^tool' <<<"$facts")" 3
[[ "$facts" =~ ^os$'\t'[^$'\n']+$'\n'disk$'\t'[0-9]+$'\t'[0-9]+$'\n' ]] || fail_test "no system or room in: $facts"
# What can't be read is left out, and the update still counts.
printf '#!/bin/sh\nexit 1\n' | tee "$HOME/.local/bin/brew" "$HOME/.local/bin/df" >"$HOME/.local/bin/sw_vers"
chmod +x "$HOME/.local/bin/df" "$HOME/.local/bin/sw_vers"
run_update 0
facts="$(git -C "$tmp/reports" log -1 --format=%b machines/test-mac)"
[[ "$macos" == false ]] || assert_equals "$facts" ''
assert_not_contains "$facts" tool
assert_not_contains "$facts" disk

printf 'PASS: Update reports, schedule and tools\n'
