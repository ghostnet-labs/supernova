#!/usr/bin/env bash
# setup-test: Publish a release
# Runs .github/scripts/publish-release.sh in a clone of a scratch origin, with a
# fake gh and rehearsal, checking that nothing is published unless all is well.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
export HOME="$tmp/home" CALLS="$tmp/calls" ORIGIN="$tmp/origin"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@localhost GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@localhost

assert_contains "$("$root/.github/scripts/publish-release.sh" --help)" 'Usage:'

mkdir -p "$HOME/.local/bin" "$ORIGIN/.github/scripts" "$ORIGIN/setup" "$ORIGIN/apps" "$ORIGIN/docs"
# The script puts ~/.local/bin ahead of the system's commands.
printf '%s\n' '#!/usr/bin/env bash' 'case "$1 $2" in' \
  '"run list") cat "$HOME/runs" ;;' \
  '"release create") echo "gh $*" >>"$CALLS"; git -C "$ORIGIN" tag "$3" "$5"; echo "https://example.com/$3" ;;' \
  'esac' >"$HOME/.local/bin/gh"
for stub in osascript launchctl sleep; do
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n[ "$1" != print ]\n' "$stub" >"$HOME/.local/bin/$stub"
done
chmod +x "$HOME/.local/bin/"*
passed() { printf 'CI\tcompleted\tsuccess\nCommit and PR format\tcompleted\tsuccess\n' >"$HOME/runs"; }
passed

git init -q -b main "$ORIGIN"
cp "$root/.github/scripts/publish-release.sh" "$ORIGIN/.github/scripts/"
cp "$root/setup/status_output.sh" "$root/setup/nightly_job.sh" "$ORIGIN/setup/"
printf '%s\n' '#!/bin/sh' 'echo "rehearse $*" >>"$CALLS"' '[ -e "$HOME/bad-release" ] || exit 0' \
  'echo "✗  32 failures from before"' 'echo "── Result"' 'echo "✗  Awake was closed and is open now"' 'exit 1' \
  >"$ORIGIN/.github/scripts/rehearse-release.sh"
chmod +x "$ORIGIN/.github/scripts/"*
printf '.local/\n' >"$ORIGIN/.gitignore"
# change FILE commits a change on the origin's main.
change() { echo more >>"$ORIGIN/$1"; git -C "$ORIGIN" add -A; git -C "$ORIGIN" commit -q -m "change $1"; }
change apps/one
git -C "$ORIGIN" tag v0.1.9

git clone -q "$ORIGIN" "$tmp/supernova"
script="$tmp/supernova/.github/scripts/publish-release.sh"
state="$tmp/supernova/.local/update"
mkdir -p "$state"
# updated RESULT VERSION is the last result of supernova-update here.
updated() { printf 'test-mac\t%s\t%s\t2026-01-01 05:00\tmessage of the update\n' "$1" "$2" >"$state/last"; }
updated ok v0.1.9

# publish EXPECTED_STATUS [ACTION] leaves what it printed in output and its calls in $CALLS.
publish() {
  local status=0
  : >"$CALLS"
  output="$("$script" "${2:---now}" </dev/null 2>&1)" || status=$?
  [[ "$status" == "$1" ]] || fail_test "expected exit $1, got $status: $output"
}
assert_unpublished() { assert_not_contains "$(cat "$CALLS")" 'gh release create'; }

status=0
"$script" >/dev/null 2>&1 || status=$?
assert_equals "$status" 2

# Changes that no machine gets are no reason for a release.
change README.md
change docs/map
publish 0
assert_contains "$output" 'Nothing new since v0.1.9'
assert_equals "$(cat "$CALLS")" ''

# A dry run does everything but publish.
change apps/one
sha="$(git -C "$ORIGIN" rev-parse main)"
publish 0 --dry-run
assert_contains "$output" 'v0.1.10 is ready'
assert_contains "$(cat "$CALLS")" "rehearse v0.1.10 $sha"
assert_unpublished
assert_contains "$(cat "$state/last-release")" 'Nothing new since v0.1.9'

# Checks that failed, still run or never started, an update that failed here, and
# a failed rehearsal all stop it.
printf 'CI\tcompleted\tfailure\nCommit and PR format\tcompleted\tsuccess\n' >"$HOME/runs"
publish 1
assert_contains "$output" 'Not published: CI did not pass on GitHub'
assert_unpublished
printf 'CI\tin_progress\t\nCommit and PR format\tcompleted\tsuccess\n' >"$HOME/runs"
publish 0
assert_contains "$output" 'CI is not done on GitHub'
assert_unpublished
printf 'Commit and PR format\tcompleted\tsuccess\n' >"$HOME/runs"
publish 0
assert_contains "$output" 'CI is not done on GitHub'
assert_unpublished
passed
updated failed v0.1.9
publish 1
assert_contains "$output" 'Not published: the last update of this machine failed: message of the update'
assert_unpublished
updated ok v0.1.9
touch "$HOME/bad-release"
publish 1
assert_contains "$output" 'Not published: v0.1.10 failed its rehearsal: Awake was closed and is open now'
assert_not_contains "$(cat "$state/last-release")" '32 failures'
assert_unpublished
[[ "$(uname -s)" != Darwin ]] || assert_contains "$(cat "$CALLS")" 'osascript'
rm "$HOME/bad-release"

# Otherwise it publishes exactly the commit it rehearsed, and says so everywhere.
git init -q --bare "$tmp/reports"
git -C "$tmp/supernova" config supernova.reportRemote "$tmp/reports"
publish 0
assert_contains "$output" 'Published v0.1.10: https://example.com/v0.1.10'
assert_contains "$(cat "$CALLS")" "gh release create v0.1.10 --target $sha --title v0.1.10 --generate-notes"
assert_equals "$(git -C "$tmp/reports" log -1 --format=%s machines/releases | cut -f 1-3)" $'releases\tok\tv0.1.10'
[[ "$(uname -s)" != Darwin ]] || assert_contains "$(cat "$CALLS")" 'osascript'

# The next one waits until this machine runs the last one. A checkout that was
# pulled further has it too.
change apps/one
publish 0
assert_contains "$output" 'Waiting until this machine runs v0.1.10'
assert_unpublished
updated ok v0.1.10-1-gabcdef0
publish 0
assert_contains "$output" 'Published v0.1.11'

if [[ "$(uname -s)" == Darwin ]]; then
  # From a linked worktree, it schedules the main checkout's script.
  git -C "$tmp/supernova" worktree add -q "$tmp/linked"
  plist="$HOME/Library/LaunchAgents/local.supernova-publish.plist"
  "$tmp/linked/.github/scripts/publish-release.sh" --install >/dev/null
  assert_equals "$(plutil -extract ProgramArguments json -o - "$plist")" "[\"\\/bin\\/bash\",\"${script//\//\\/}\",\"--now\"]"
  assert_equals "$(plutil -extract StartCalendarInterval.Hour raw "$plist")" 4
  "$script" --uninstall >/dev/null
  [[ ! -e "$plist" ]] || fail_test '--uninstall left the nightly job'
fi

printf 'PASS: Publish a release\n'
