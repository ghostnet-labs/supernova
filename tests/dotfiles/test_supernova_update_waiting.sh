#!/usr/bin/env bash
# setup-test: Updates wait for work
# setup-test-order: first
# supernova-update leaves work in progress alone, rebuilds apps, and updates an overlay.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/update_machine.sh"

# Work in progress is never touched. It is reported as a failure only when it has
# been there for three days, and an unreachable origin right away.
release "$origin" v0.2.0
echo mine >>"$machine/setup.sh"
run_update 0
assert_contains "$output" 'Waiting for your work: supernova has uncommitted changes (setup.sh)'
assert_equals "$(version "$machine")" v0.1.0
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

# A work overlay with no releases follows its main, and holds up only itself.
add_overlay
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

printf 'PASS: Updates wait for work\n'
