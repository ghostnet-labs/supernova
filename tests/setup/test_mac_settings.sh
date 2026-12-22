#!/usr/bin/env bash
# setup-test: Mac settings offer
# Runs setup/mac-settings.sh with stand-ins for defaults and killall.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

mkdir "$tmp/bin"
printf '#!/bin/sh\necho "defaults $*"\nexit "${FAKE_DEFAULTS:-0}"\n' >"$tmp/bin/defaults"
printf '#!/bin/sh\necho "killall $*"\n' >"$tmp/bin/killall"
printf '#!/bin/sh\necho "hidutil $*" >&2\n' >"$tmp/bin/hidutil"
printf '#!/bin/sh\nexit "${FAKE_OSASCRIPT:-0}"\n' >"$tmp/bin/osascript"
chmod +x "$tmp/bin"/*
# offer OSTYPE ANSWER
offer() {
  PATH="$tmp/bin:$PATH" /bin/bash -c 'OSTYPE="$1"; source "$2"' "$root/setup/mac-settings.sh" "$1" "$root/setup/mac-settings.sh" <<<"$2" 2>&1
}

[[ -z "$(offer linux-gnu y)" ]] || fail_test "Mac settings were offered on Linux"
output="$(offer darwin27 "")" || fail_test "declining the settings failed"
assert_contains "$output" 'Use these Mac settings? [y/N]'
assert_contains "$output" "To use them later, run: $root/setup/mac-settings.sh"
assert_not_contains "$output" 'defaults write'
output="$(offer darwin27 y)" || fail_test "applying the settings failed"
assert_contains "$output" 'defaults write NSGlobalDomain AppleInterfaceStyle -string Dark'
assert_contains "$output" 'defaults write NSGlobalDomain InitialKeyRepeat -int 15'
assert_contains "$output" 'defaults write NSGlobalDomain KeyRepeat -int 2'
assert_contains "$output" 'defaults write com.apple.dock autohide -bool true'
assert_contains "$output" 'killall Dock'
assert_contains "$output" 'hidutil property --set {"HIDInitialKeyRepeat":250000000,"HIDKeyRepeat":33333333}'
assert_contains "$output" 'Mac settings applied'
assert_not_contains "$output" 'Log out'
output="$(FAKE_OSASCRIPT=1 offer darwin27 y)" || fail_test "settings that need a new login failed"
assert_contains "$output" 'Mac settings saved. Log out and back in to use all of them.'
output="$(FAKE_DEFAULTS=1 offer darwin27 y)" && fail_test "a setting that failed passed"
assert_not_contains "$output" 'applied'

printf '[PASS] Mac settings checks\n'
