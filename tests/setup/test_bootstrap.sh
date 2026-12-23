#!/usr/bin/env bash
# setup-test: bootstrap.sh
# Runs bootstrap.sh in a terminal, with a stand-in for GitHub's downloads.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/home" TMPDIR="$tmp/downloads" GITHUB="$tmp/github"
unset BOOTSTRAP_REF BOOTSTRAP_OWNER BOOTSTRAP_REPOSITORY BOOTSTRAP_DESTINATION
mkdir -p "$HOME" "$TMPDIR" "$GITHUB" "$tmp/bin" "$tmp/repo/setup"

# shellcheck disable=SC2016
printf '%s\n' '#!/bin/sh' 'for url; do :; done' 'case "$url" in' \
  '*/me/supernova/releases/latest) cat "$GITHUB/page" ;;' \
  'https://codeload.github.com/me/supernova/tar.gz/*) cat "$GITHUB/${url##*/}" ;;' \
  '*) exit 22 ;;' 'esac' >"$tmp/bin/curl"
# shellcheck disable=SC2016
printf '%s\n' '#!/bin/sh' 'echo "guide $BOOTSTRAP_REF of $BOOTSTRAP_OWNER for $BOOTSTRAP_DESTINATION"' 'exit 3' \
  >"$tmp/repo/setup/guide.sh"
chmod +x "$tmp/bin/curl" "$tmp/repo/setup/guide.sh"
export PATH="$tmp/bin:$PATH" BOOTSTRAP_OWNER=me
tar -czf "$GITHUB/v0.10.0" -C "$tmp" repo
cp "$GITHUB/v0.10.0" "$GITHUB/main"

# start EXPECTED_STATUS leaves what it showed in output.
start() {
  local status=0
  output="$(python3 -c 'import os, pty, sys
sys.exit(os.waitstatus_to_exitcode(pty.spawn(["/bin/bash", sys.argv[1]])))' "$root/bootstrap.sh" </dev/null 2>&1)" || status=$?
  [[ "$status" == "$1" ]] || fail_test "expected exit $1, got $status: $output"
}

assert_contains "$(/bin/bash "$root/bootstrap.sh" --help)" 'bash ~/Downloads/supernova.sh'
status=0
/bin/bash "$root/bootstrap.sh" --bogus >/dev/null 2>&1 || status=$?
assert_equals "$status" 2
status=0
output="$(/bin/bash "$root/bootstrap.sh" </dev/null 2>&1)" || status=$?
assert_equals "$status" 2
assert_contains "$output" 'needs a terminal'

# It starts the guide of the newest release, and leaves nothing behind.
printf '<a href="/me/supernova/releases/tag/v0.10.0">v0.10.0</a> <a href="/me/supernova/releases/tag/v0.9.0">\n' >"$GITHUB/page"
start 3
assert_contains "$output" "guide v0.10.0 of me for $HOME/dev/supernova"
[[ -z "$(ls -A "$TMPDIR")" ]] || fail_test "the download was left behind"
# A fork without releases has only main, and BOOTSTRAP_REF tries a branch.
: >"$GITHUB/page"
start 3
assert_contains "$output" 'guide main of me'
BOOTSTRAP_REF=my-branch start 1
assert_contains "$output" 'supernova could not be downloaded.'

# A computer that has supernova uses its own guide, once it has one.
mkdir -p "$HOME/dev/supernova/setup"
: >"$HOME/dev/supernova/setup.sh"
start 1
assert_contains "$output" "$HOME/dev/supernova/dotfiles/.bin/supernova-update --now"
printf '#!/bin/sh\necho "its own guide"\n' >"$HOME/dev/supernova/setup/guide.sh"
chmod +x "$HOME/dev/supernova/setup/guide.sh"
start 0
assert_contains "$output" 'its own guide'

printf '[PASS] bootstrap checks\n'
