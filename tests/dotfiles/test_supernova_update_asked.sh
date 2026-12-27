#!/usr/bin/env bash
# setup-test: Update when asked
# supernova-update --asked does what a request in the report repository says, once.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/update_machine.sh"

reports="$tmp/reports"
git init -q --bare "$reports"
git -C "$machine" config supernova.reportRemote "$reports"

# ask SUBJECT leaves a request for this machine.
ask() {
  git -C "$reports" update-ref refs/heads/requests/test-mac \
    "$(git -C "$reports" commit-tree "$(git -C "$reports" hash-object -w -t tree /dev/null)" -m "$1")"
}
request() { git -C "$reports" for-each-ref --format='%(contents:subject)' refs/heads/requests; }
result() { git -C "$reports" for-each-ref --format='%(contents:subject)' refs/heads/machines; }
# look EXPECTED_STATUS leaves what it printed in output and its calls in $CALLS.
look() {
  local status=0
  : >"$CALLS"
  output="$(/bin/bash "$updater" --asked </dev/null 2>&1)" || status=$?
  [[ "$status" == "$1" ]] || fail_test "expected exit $1, got $status: $output"
}
# ignored says that the last look did nothing, and said nothing.
ignored() { assert_equals "$output$(cat "$CALLS")$(result)" ''; }

# Without a request, a report repository, or a network, nothing happens.
release "$origin" v0.2.0
look 0
ignored
git -C "$machine" config supernova.reportRemote "$tmp/gone"
look 0
ignored
git -C "$machine" config --unset supernova.reportRemote
look 0
ignored
git -C "$machine" config supernova.reportRemote "$reports"

# Only two words are requests. Anything else is thrown away unread.
for words in $'touch ran\t2026-12-27 12:00' $'update; touch ran\t2026-12-27 12:00' $'update\ttouch ran' update; do
  ask "$words"
  look 0
  ignored
  assert_equals "$(request)" ''
done
assert_equals "$(version "$machine")" v0.1.0

# A request waits while another update runs.
ask $'update\t2026-12-27 12:00'
mkdir -p "$machine/.local/update/lock"
echo "$$" >"$machine/.local/update/lock/pid"
look 0
ignored
assert_equals "$(request)" $'update\t2026-12-27 12:00'
rm -r "$machine/.local/update/lock"

# Then it is taken, and the result comes back as after any update.
look 0
assert_equals "$(request)" ''
assert_equals "$(version "$machine")" v0.2.0
assert_contains "$(cat "$CALLS")" 'setup --fix --unattended at v0.2.0'
assert_contains "$(result)" $'test-mac\tok\tv0.2.0\t'
assert_contains "$(result)" 'Updated to supernova v0.2.0'
[[ ! -e "$machine/.local/update/lock" ]] || fail_test 'the lock stayed'

# Going back works the same way, and says so when it can't.
ask $'undo\t2026-12-27 12:00'
look 0
assert_equals "$(version "$machine")" v0.1.0
assert_contains "$(result)" 'Went back from v0.2.0 to v0.1.0'
ask $'undo\t2026-12-27 12:05'
look 1
assert_equals "$(request)" ''
assert_contains "$(result)" $'test-mac\tfailed\tv0.1.0\t'
assert_contains "$(result)" 'Not undone: There is no release before v0.1.0'

# A request is taken once, also when the update breaks off.
release "$origin" v0.3.0
ask $'update\t2026-12-27 12:10'
touch "$HOME/die-in-fix"
{ /bin/bash "$updater" --asked </dev/null || true; } >/dev/null 2>&1
rm "$HOME/die-in-fix"
assert_equals "$(version "$machine")" v0.3.0
assert_equals "$(request)" ''

# A work machine takes none.
add_overlay
ask $'update\t2026-12-27 12:15'
look 0
assert_equals "$output$(cat "$CALLS")" ''
assert_equals "$(request)" $'update\t2026-12-27 12:15'

printf 'PASS: Update when asked\n'
