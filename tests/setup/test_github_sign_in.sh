#!/usr/bin/env bash
# setup-test: GitHub sign-in offer
# Runs setup/github-sign-in.sh in a stand-in checkout whose gh adds account1,
# account2 and so on.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
unset SETUP_LOCAL_ENV_FILE

checkout="$tmp/supernova"
mkdir -p "$checkout/setup" "$checkout/dotfiles/.bin"
cp "$root/setup/github-sign-in.sh" "$checkout/setup"
# offer ANSWERS ARG... answers the questions and prints what was shown.
offer() { local answers="$1"; shift; "$checkout/setup/github-sign-in.sh" "$@" <<<"$answers" 2>&1; }
personal() { mkdir -p "$checkout/.local"; printf 'WORK_ENV=false\n' >"$checkout/.local/.env.zsh"; }
work() { mkdir -p "$checkout/.local"; printf 'export WORK_ENV=true\n' >"$checkout/.local/.env.zsh"; }
reset() { rm -rf "$tmp/accounts" "$checkout/.local"; }

[[ -z "$(offer y)" ]] || fail_test "a sign-in was offered without gh"
printf '%s\n' '#!/bin/sh' "accounts='$tmp/accounts'" 'case "$1 $2" in' \
  '--version*) ;;' \
  '--accounts*) cat "$accounts" 2>/dev/null ;;' \
  '"auth login") [ -z "${FAKE_LOGIN_FAILS:-}" ] || exit 1; echo "account$(($(cat "$accounts" 2>/dev/null | wc -l) + 1))" >>"$accounts" ;;' \
  '"auth setup-git") echo "Git uses it" ;;' \
  '*) exit 1 ;;' \
  'esac' >"$checkout/dotfiles/.bin/gh"
chmod +x "$checkout/dotfiles/.bin/gh"

# It is offered until the answer is no.
output="$(offer "")" || fail_test "declining a sign-in failed"
assert_contains "$output" 'Sign in to GitHub? [y/N]'
assert_contains "$output" 'Skipped. To sign in later, run: gh auth login --web'
output="$(FAKE_LOGIN_FAILS=1 offer y)" && fail_test "a failed sign-in passed"
assert_contains "$output" 'Try again with: gh auth login --web'
output="$(offer $'y\ny\nn')" || fail_test "two sign-ins were reported as failed"
assert_contains "$output" 'Git uses it'
assert_contains "$output" 'Signed in as account1. Add another account? [y/N]'
assert_contains "$output" 'switch there before you approve'
assert_contains "$output" 'Signed in as account1 and account2. Add another account? [y/N]'
assert_not_contains "$output" 'Skipped'

# With --if-missing, a personal machine needs one account and a work machine two.
reset; personal
output="$(offer $'y\nn' --if-missing)"
assert_contains "$output" 'Sign in to GitHub? [y/N]'
[[ -z "$(offer y --if-missing)" ]] || fail_test "a second account was offered on a personal machine"
reset; work
echo account1 >"$tmp/accounts"
output="$(offer $'y\nn' --if-missing)"
assert_contains "$output" 'Signed in as account1. Add another account? [y/N]'
[[ -z "$(offer y --if-missing)" ]] || fail_test "a third account was offered on a work machine"

# After a no it doesn't ask again until the accounts change.
reset; work
assert_contains "$(offer n --if-missing)" 'Sign in to GitHub? [y/N]'
[[ -z "$(offer y --if-missing)" ]] || fail_test "it asked again after a no"
echo account1 >"$tmp/accounts"
assert_contains "$(offer n --if-missing)" 'Signed in as account1.'
[[ -z "$(offer y --if-missing)" ]] || fail_test "it asked again after a second no"
assert_contains "$(offer n)" 'Signed in as account1.'

# With --now it signs in without asking.
reset
assert_equals "$(offer "" --now)" 'Git uses it'
assert_equals "$(cat "$tmp/accounts")" account1

printf '[PASS] GitHub sign-in checks\n'
