#!/usr/bin/env bash
# setup-test: Update from releases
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
cp "$root/dotfiles/.bin/supernova-update" "$origin/dotfiles/.bin/"
cp "$root/setup/status_output.sh" "$origin/setup/"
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
assert_contains "$(/bin/bash "$updater")" 'Updated to supernova v0.10.0'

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

# Work in progress is never touched, and an unreachable origin is reported.
release "$origin" v0.15.0
echo mine >>"$machine/setup.sh"
run_update 1
assert_contains "$output" 'Not updated: supernova has uncommitted changes (setup.sh)'
assert_equals "$(version "$machine")" v0.14.0
git -C "$machine" checkout -q -- setup.sh
git -C "$machine" checkout -q -b topic
run_update 1
assert_contains "$output" 'supernova is not on main'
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
release "$origin" v0.16.0
run_update 1
assert_contains "$output" 'Updated to supernova v0.16.0, but overlay has uncommitted changes (tool)'
[[ "$macos" == false ]] || assert_contains "$(cat "$CALLS")" 'reinstall-apps --stale WORK_ROOT='$'\n'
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

# Installing schedules the nightly run; uninstalling removes it.
: >"$CALLS"
/bin/bash "$updater" --install >/dev/null
assert_contains "$(/bin/bash "$updater")" 'updates every night at 5:00'
if [[ "$macos" == true ]]; then
  job="$HOME/Library/LaunchAgents/local.supernova-update.plist"
  assert_equals "$(plutil -extract ProgramArguments json -o - "$job")" "[\"${updater//\//\\/}\",\"--now\"]"
  assert_equals "$(plutil -extract StartCalendarInterval.Hour raw "$job")" 5
  assert_contains "$(cat "$CALLS")" "launchctl bootstrap gui/$(id -u) $job"
else
  job="$HOME/.config/systemd/user/supernova-update.timer"
  assert_contains "$(cat "${job%.timer}.service")" "ExecStart=\"$updater\" --now"
  assert_contains "$(cat "$CALLS")" 'systemctl --user enable --now supernova-update.timer'
fi
/bin/bash "$updater" --uninstall >/dev/null
[[ ! -e "$job" ]] || fail_test '--uninstall left the nightly job'

printf 'PASS: Update from releases\n'
