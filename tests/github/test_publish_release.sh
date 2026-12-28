#!/usr/bin/env bash
# setup-test: Publish a release
# setup-test-order: first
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
  '"release view") grep -qx "$3" "$HOME/pages" ;;' \
  '"release create") [ ! -e "$HOME/no-pages" ] || exit 1' \
  '  echo "gh $*" >>"$CALLS"; echo "$3" >>"$HOME/pages"; echo "https://example.com/$3" ;;' \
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
printf '%s\n' '#!/bin/sh' 'echo "rehearse $*" >>"$CALLS"' '[ ! -e "$HOME/no-space" ] || { echo "✗  Needs 25 GB"; exit 75; }' \
  '[ -e "$HOME/bad-release" ] || { echo "formula fzf 0.75.0" >"$REHEARSAL_VERSIONS"; exit 0; }' \
  'echo "✗  32 failures from before"' 'echo "── Result"' 'echo "✗  Awake was closed and is open now"' 'exit 1' \
  >"$ORIGIN/.github/scripts/rehearse-release.sh"
printf '%s\n' '#!/bin/sh' 'echo "maintain $*" >>"$CALLS"' 'echo working' 'cat "$HOME/maintained"' >"$ORIGIN/.github/scripts/maintain-release.py"
echo 'Nothing newer to pin' >"$HOME/maintained"
chmod +x "$ORIGIN/.github/scripts/"*
printf '.local/\n' >"$ORIGIN/.gitignore"
echo "the released bootstrap" >"$ORIGIN/bootstrap.sh"
# change FILE commits a change on the origin's main.
change() { echo more >>"$ORIGIN/$1"; git -C "$ORIGIN" add -A; git -C "$ORIGIN" commit -q -m "change $1"; }
change apps/one
git -C "$ORIGIN" tag v0.1.9
echo v0.1.9 >"$HOME/pages"

git clone -q "$ORIGIN" "$tmp/supernova"
# The rehearsal that counts is the one of the release, not the one installed here.
printf '%s\n' '#!/bin/sh' 'echo "✗  the old rehearsal"' 'exit 1' >"$tmp/supernova/.github/scripts/rehearse-release.sh"
script="$tmp/supernova/.github/scripts/publish-release.sh"
state="$tmp/supernova/.local/update"
mkdir -p "$state"
# updated RESULT VERSION is the last result of supernova update here.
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
assert_equals "$(cat "$CALLS")" 'maintain pins'
publish 0
assert_equals "$(cat "$CALLS")" ''
echo 'Retry: main changed' >"$HOME/maintained"
rm "$state/pins"
publish 0
publish 0
assert_equals "$(cat "$CALLS")" 'maintain pins'
echo 'Nothing newer to pin' >"$HOME/maintained"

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
echo 'Needs you: a decision' >"$HOME/maintained"
publish 1
assert_contains "$output" 'Not published, and being fixed: CI did not pass on GitHub'
assert_contains "$(cat "$CALLS")" "maintain fix v0.1.10 $sha CI did not pass on GitHub"
assert_contains "$(cat "$state/last-release")" $'failed\tv0.1.9'
assert_contains "$(cat "$state/last-release")" 'Needs you: a decision'
assert_unpublished
printf 'CI\tin_progress\t\nCommit and PR format\tcompleted\tsuccess\n' >"$HOME/runs"
publish 0
assert_contains "$output" 'CI is not done on GitHub'
assert_equals "$(grep -c '^sleep 30' "$CALLS")" 30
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
assert_contains "$output" 'Not published, and being fixed: v0.1.10 failed its rehearsal: Awake was closed and is open now'
assert_not_contains "$output" '32 failures'
assert_equals "$(grep -c ^rehearse "$CALLS")" 2
assert_unpublished
[[ "$(uname -s)" != Darwin ]] || assert_equals "$(grep -c osascript "$CALLS")" 1
echo 'Fixed: Awake stays closed' >"$HOME/maintained"
publish 0
assert_contains "$(cat "$state/last-release")" $'ok\tv0.1.9'
assert_contains "$(cat "$state/last-release")" 'Fixed: Awake stays closed'
assert_unpublished
rm "$HOME/bad-release"

# One that could not start is tried again by the next run, and tells only then.
touch "$HOME/no-space"
publish 0
assert_contains "$output" 'v0.1.10 could not be rehearsed, and the next run tries again: ✗  Needs 25 GB'
assert_equals "$(grep -c ^rehearse "$CALLS")" 1
assert_not_contains "$(cat "$CALLS")" 'osascript'
publish 0
[[ "$(uname -s)" != Darwin ]] || assert_contains "$(cat "$CALLS")" 'osascript'
assert_unpublished
rm "$HOME/no-space"

# Otherwise it publishes exactly the commit it rehearsed, and says so everywhere.
git init -q --bare "$tmp/reports"
git -C "$tmp/supernova" config supernova.reportRemote "$tmp/reports"
publish 0
assert_contains "$output" 'Published v0.1.10: https://example.com/v0.1.10'
assert_contains "$(cat "$CALLS")" "gh release create v0.1.10 --verify-tag --title v0.1.10 --generate-notes $state/supernova.sh"
assert_equals "$(git -C "$ORIGIN" rev-parse 'v0.1.10^{commit}')" "$sha"
assert_contains "$(git -C "$ORIGIN" tag -l --format='%(contents)' v0.1.10)" 'formula fzf 0.75.0'
assert_equals "$(cat "$state/supernova.sh")" "the released bootstrap"
assert_equals "$(git -C "$tmp/reports" log -1 --format=%s machines/releases | cut -f 1-3)" $'releases\tok\tv0.1.10'
[[ "$(uname -s)" != Darwin ]] || assert_contains "$(cat "$CALLS")" 'osascript'

# The next one doesn't wait until this machine has installed the last one.
change apps/one
touch "$HOME/no-pages"
publish 0
assert_contains "$output" 'Published v0.1.11: its page on GitHub follows'
rm "$HOME/no-pages"
publish 0
assert_contains "$output" 'Nothing new since v0.1.11'
assert_contains "$(cat "$CALLS")" 'gh release create v0.1.11'

# A week later the tools have new versions, so there is a release with nothing else.
git -C "$tmp/supernova" tag -d v0.1.11 >/dev/null
git -C "$ORIGIN" tag -d v0.1.11 >/dev/null
GIT_COMMITTER_DATE="$(($(date +%s) - 8 * 86400)) +0000" git -C "$ORIGIN" tag -a -m old v0.1.11 main
publish 0
assert_contains "$output" 'Published v0.1.12'
assert_equals "$(git -C "$ORIGIN" rev-parse 'v0.1.12^{commit}')" "$(git -C "$ORIGIN" rev-parse main)"

if [[ "$(uname -s)" == Darwin ]]; then
  # From a linked worktree, it schedules the main checkout's script.
  git -C "$tmp/supernova" worktree add -q "$tmp/linked"
  plist="$HOME/Library/LaunchAgents/local.supernova-publish.plist"
  "$tmp/linked/.github/scripts/publish-release.sh" --install >/dev/null
  assert_equals "$(plutil -extract ProgramArguments json -o - "$plist")" "[\"\\/bin\\/bash\",\"${script//\//\\/}\",\"--now\"]"
  assert_equals "$(plutil -extract StartCalendarInterval.0.Hour raw "$plist")" 4
  assert_equals "$(plutil -extract StartCalendarInterval.1.Hour raw "$plist")" 16

  # supernova release starts that job and says how it went.
  printf '%s\n' '#!/bin/sh' 'echo "launchctl $*" >>"$CALLS"' 'case "$1" in' \
    '  kickstart) "$PUBLISHER" --now >"$HOME/log" 2>&1 & echo $! >"$HOME/pid" ;;' \
    '  print) pid="$(cat "$HOME/pid" 2>/dev/null)"; kill -0 "$pid" 2>/dev/null || exit 113; printf "\tstate = running\n\tpid = %s\n" "$pid" ;;' \
    'esac' >"$HOME/.local/bin/launchctl"
  export PUBLISHER="$script"
  change apps/one
  publish 0 --start
  assert_contains "$(cat "$CALLS")" "launchctl kickstart gui/$(id -u)/local.supernova-publish"
  assert_contains "$output" 'Published v0.1.13: https://example.com/v0.1.13'
  assert_contains "$output" 'supernova update'
  publish 0 --start
  assert_contains "$output" 'Nothing new since v0.1.13'
  change apps/one
  touch "$HOME/no-space"
  publish 1 --start
  assert_contains "$output" 'To try again: supernova release'
  rm "$HOME/no-space"
  "$script" --uninstall >/dev/null
  [[ ! -e "$plist" ]] || fail_test '--uninstall left the nightly job'
  publish 1 --start
  assert_contains "$output" "This computer doesn't make releases"
  assert_not_contains "$(cat "$CALLS")" 'kickstart'
fi

printf 'PASS: Publish a release\n'
