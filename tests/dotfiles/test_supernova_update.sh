#!/usr/bin/env bash
# setup-test: Update from releases
# setup-test-order: first
# supernova-update installs releases, undoes them, and goes back from bad ones.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/update_machine.sh"

# The updater reads the failure count and the indented messages --check prints.
grep -qF 'setup_status_summary "$FAILURES failure(s), ' "$root/setup.sh" ||
  fail_test "setup.sh --check no longer ends with the count supernova-update reads"
grep -qF 'LAST_SPINNER_FAILURE_OUTPUT="sudo needs your password' "$root/setup/repair.sh" ||
  fail_test "a repair no longer says that it needs your password, which supernova-update reads"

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
assert_contains "$(/bin/bash "$updater")" '✓  test-mac (this one)   up to date   v0.10.0   checked today at '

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
echo "~/.zshrc link is missing" >"$HOME/warnings"
output="$(/bin/bash "$supernova")"
assert_contains "$output" $'!  The checks have 1 warning(s). To see all of it: supernova check
   ~/.zshrc link is missing'
rm "$HOME/warnings"

# supernova update takes the options of the updater, so there is one name to remember.
/bin/bash "$supernova" update --tools off >/dev/null
assert_equals "$(git -C "$machine" config supernova.updateTools)" false
/bin/bash "$supernova" update --tools on >/dev/null
: >"$CALLS"
assert_contains "$(/bin/bash "$supernova" update </dev/null 2>&1)" 'Nothing newer'
assert_contains "$(/bin/bash "$supernova" update --nope 2>&1 || true)" 'supernova update: unknown option: --nope'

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
assert_contains "$output" 'Went back from supernova v0.12.0: command new is missing. To retry, run supernova update in a terminal'

# When a repair needed a password, the result says so.
touch "$HOME/password"
run_update 1
assert_contains "$output" 'Went back from supernova v0.12.0: command new is missing. A repair needs your password: run supernova update in a terminal'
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

# An undo that was cut off is finished, not undone.
touch "$HOME/die-in-fix"
{ /bin/bash "$updater" --undo </dev/null || true; } >/dev/null 2>&1
assert_equals "$(version "$machine")" v0.13.0
rm "$HOME/die-in-fix"
run_update 0
assert_contains "$output" 'Went back from v0.14.0 to v0.13.0'
assert_contains "$(cat "$CALLS")" 'setup --fix --unattended at v0.13.0'
run_update 0
assert_contains "$output" 'Nothing newer than v0.14.0, which was undone here'

printf 'PASS: Update from releases\n'
