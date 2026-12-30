#!/usr/bin/env bash
# setup-test: Updates wait for work
# setup-test-order: first
# supernova update leaves work in progress alone, rebuilds apps, and updates an overlay.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/update_machine.sh"

# Work in progress is never touched. It is reported as a failure only when it has
# been there for three days, and an unreachable origin right away.
btop=dotfiles/btop/btop.conf
ignore=dotfiles/git/ignore
mkdir -p "$origin/${btop%/*}" "$origin/${ignore%/*}"
echo one >"$origin/$btop"
echo one >"$origin/$ignore"
release "$origin" v0.2.0
echo mine >>"$machine/setup.sh"
run_update 0
assert_contains "$output" 'Waiting for your work: supernova has uncommitted changes (setup.sh)'
assert_equals "$(version "$machine")" v0.1.0
assert_not_contains "$(cat "$CALLS")" 'osascript'
# An undo that refuses changes nothing, so it isn't reported as a failed update.
status=0
output="$(/bin/bash "$updater" --undo </dev/null 2>&1)" || status=$?
assert_equals "$status" 1
assert_contains "$output" 'supernova has work of your own in it'
assert_not_contains "$output" 'stopped early'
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
# Without a connection the next run tries again, which is a failure after three days.
git -C "$machine" config remote.origin.url https://localhost:1/me/supernova.git
run_update 0
assert_contains "$output" 'Not updated. No connection to GitHub'
assert_not_contains "$(cat "$CALLS")" 'osascript'
echo $(($(date +%s) - 4 * 86400)) >"$machine/.local/update/offline-since"
run_update 1
assert_contains "$output" 'No connection to GitHub for 4 days'
git -C "$machine" config remote.origin.url "$origin"

# An app that doesn't build is reported, and the update stays.
if [[ "$macos" == true ]]; then
  touch "$HOME/apps-fail"
  run_update 1
  assert_contains "$output" 'Updated to supernova v0.2.0, but an app did not rebuild'
  rm "$HOME/apps-fail"
fi
run_update 0
assert_equals "$(version "$machine")" v0.2.0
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

# A work machine that has no work tools yet has an empty folder for them.
[[ ! -e "$machine/.local/update/offline-since" ]] || fail_test 'the days without a connection go on'
add_overlay
mkdir "$tmp/dev/none"
printf '%s\n' 'WORK_ENV=true' 'JOB=acme' "WORK_ROOT=$tmp/dev/none" >"$tmp/none.zsh"
SETUP_LOCAL_ENV_FILE="$tmp/none.zsh" run_update 0
assert_contains "$output" 'Nothing newer'

# A work overlay with no releases follows its main, and holds up only itself.
echo tool >"$tmp/origin/overlay/tool"
release "$tmp/origin/overlay" -
run_update 0
assert_contains "$output" 'Updated to overlay '
[[ -f "$tmp/dev/overlay/tool" ]] || fail_test 'the overlay did not follow its main'
assert_contains "$(cat "$CALLS")" 'skip=codex claude'
echo mine >>"$tmp/dev/overlay/tool"
release "$tmp/origin/overlay" -
release "$origin" v0.3.0
run_update 0
assert_contains "$output" 'Updated to supernova v0.3.0. Waiting for your work: overlay has uncommitted changes (tool)'
assert_contains "$(/bin/bash "$updater")" 'Waiting for your work'
[[ "$macos" == false ]] || grep -qx 'reinstall-apps --stale WORK_ROOT=' "$CALLS" || fail_test "the overlay's apps were rebuilt"
git -C "$tmp/dev/overlay" checkout -q -- tool

# What an app rewrote by itself stays until there is a newer release, or while there
# is other work. Then it is put back, and the app's version is kept.
echo app >"$machine/$btop"
echo claude >>"$machine/$ignore"
run_update 0
assert_not_contains "$output" 'supernova has'
assert_equals "$(cat "$machine/$btop")" app
echo two >"$origin/$btop"
release "$origin" v0.4.0
echo mine >>"$machine/setup.sh"
run_update 0
assert_contains "$output" 'Waiting for your work: supernova has uncommitted changes (setup.sh)'
assert_equals "$(version "$machine")$(cat "$machine/$btop")" v0.3.0app
[[ ! -e "$HOME/.dotfiles-backup" ]] || fail_test 'a file was backed up while other work waits'
git -C "$machine" checkout -q -- setup.sh
run_update 0
assert_contains "$output" 'Updated to supernova v0.4.0'
assert_contains "$output" 'An app had rewritten btop/btop.conf; its version is in ~/.dotfiles-backup/btop'
assert_contains "$output" 'An app had rewritten git/ignore; its version is in ~/.dotfiles-backup/git/ignore.'
assert_contains "$(/bin/bash "$updater")" 'An app had rewritten btop/btop.conf'
assert_equals "$(cat "$machine/$ignore")" one
assert_contains "$(cat "$HOME/.dotfiles-backup/git/ignore."*)" claude
assert_equals "$(version "$machine")$(cat "$machine/$btop")" v0.4.0two
assert_equals "$(cat "$HOME/.dotfiles-backup/btop/btop.conf."*)" app
rm -r "$HOME/.dotfiles-backup"
echo again >"$machine/$btop"
output="$(/bin/bash "$updater" --undo </dev/null 2>&1)" || fail_test "it was not undone: $output"
assert_equals "$(version "$machine")$(cat "$machine/$btop")" v0.3.0one
assert_equals "$(cat "$HOME/.dotfiles-backup/btop/btop.conf."*)" again
# A change that was staged is somebody's work.
echo mine >"$machine/$btop"
git -C "$machine" add "$btop"
release "$origin" v0.5.0
run_update 0
assert_contains "$output" "supernova has uncommitted changes ($btop)"

printf 'PASS: Updates wait for work\n'
