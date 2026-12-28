#!/usr/bin/env bash
# setup-test: Rehearse a release
# Runs .github/scripts/rehearse-release.sh with a folder as the disk of the virtual
# Mac, and checks what it does with Homebrew's downloads between two rehearsals.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'chmod -R u+rwx "$tmp"; rm -rf -- "$tmp"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
export HOME="$tmp/home" PATH="$tmp/bin:$PATH" REHEARSAL_VERSIONS="$tmp/versions"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@localhost GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@localhost

mkdir -p "$HOME" "$tmp/bin" "$tmp/supernova/.github/scripts" "$tmp/supernova/setup"
stub() { printf '%s\n' '#!/bin/sh' "${@:2}" >"$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
# $HOME/mac is what the virtual Mac does, in its home folder. It stays on until the
# script has seen it and looks at the free space.
stub tart 'disk="$HOME/.tart/vms/${3:-}/disk.img"' 'case "$1" in' \
  '  list) echo supernova-rehearsal-base ;;' \
  '  clone) mkdir -p "$disk/Users/admin/Library/Caches" ;;' \
  '  run) cd "$disk/Users/admin"; bash -e "$HOME/mac"; rm -f "$HOME/seen"; until [ -e "$HOME/seen" ]; do /bin/sleep 0.02; done ;;' \
  '  delete) rm -rf "$HOME/.tart/vms/$2" ;;' 'esac'
stub diskutil 'case "$1 $2" in' \
  '  "image attach") echo "$4" >"$HOME/attached"; printf "%s\n" "disk8 GUID_partition_scheme" "disk9 Apple_APFS_Container" ;;' \
  '  "list disk9") echo "1: APFS Volume Data 9.0 GB disk9s1" ;;' \
  '  "mount -mountOptions") rmdir "$5"; ln -s "$(cat "$HOME/attached")" "$5"; echo "$5" >"$HOME/mounted" ;;' \
  '  "unmount disk9s1") rm "$(cat "$HOME/mounted")" ;;' 'esac'
stub df 'touch "$HOME/seen"' 'printf "Filesystem 1G-blocks Used Available\ndisk 460 0 %s\n" "$(cat "$HOME/free")"'
stub sleep 'exec /bin/sleep 0.02'
stub plutil
stub lockf

cp "$root/.github/scripts/rehearse-release.sh" "$tmp/supernova/.github/scripts/"
cp "$root/setup/status_output.sh" "$tmp/supernova/setup/"
echo 'the released bootstrap' >"$tmp/supernova/bootstrap.sh"
git init -q -b main "$tmp/supernova"
git -C "$tmp/supernova" add -A
git -C "$tmp/supernova" commit -q -m one
git -C "$tmp/supernova" tag v0.1.0
git -C "$tmp/supernova" commit -q --allow-empty -m two
# As publish-release.sh does it, from a worktree.
git -C "$tmp/supernova" worktree add -q "$tmp/supernova/.local/update/worktrees/rehearsal"
kept="$tmp/supernova/.local/update/rehearsal-downloads"
cache=Library/Caches/Homebrew

# rehearse EXPECTED_STATUS [LINE...] rehearses with a virtual Mac that does each LINE.
rehearse() {
  local status=0 expected="$1"
  shift
  printf '%s\n' 'ls Library/Caches/Homebrew/downloads >"$HOME/given" 2>/dev/null || true' \
    'use() { [ -e "$cache/downloads/$1" ] || echo "$1" >"$cache/downloads/$1"; ln -sf "../downloads/$1" "$cache/Cask/$1"; }' \
    "cache=$cache; mkdir -p \$cache/Cask \$cache/downloads" "$@" 'cd rehearsal' 'rm stopped' 'echo v0.1.1 >version' 'touch quit' \
    'touch open-before open-after failures-before failures-after' 'echo "formula fzf 0.75.0" >versions' \
    '[ -e tools-log ] || echo "All repository tests passed" >tools-log' >"$HOME/mac"
  rm -f -- "$REHEARSAL_VERSIONS" "$HOME/given"
  output="$("$tmp/supernova/.local/update/worktrees/rehearsal/.github/scripts/rehearse-release.sh" v0.1.1 HEAD </dev/null 2>&1)" || status=$?
  [[ "$status" == "$expected" ]] || fail_test "expected exit $expected, got $status: $output"
  assert_equals "$(ls "$HOME/.tart/vms")" ''
}

# One that passed leaves what Homebrew used, with its date, which Homebrew compares.
echo 40 >"$HOME/free"
rehearse 0 'use atuin-1' 'use obsidian-1' 'touch -t 202601020304 $cache/downloads/atuin-1' 'echo part >$cache/downloads/ghostty.incomplete'
assert_equals "$(cat "$HOME/given")" ''
assert_equals "$(ls "$kept")" $'atuin-1\nobsidian-1'
[[ "$kept/atuin-1" -ot "$tmp/supernova/bootstrap.sh" ]] || fail_test 'a kept download lost its date'
assert_equals "$(cat "$REHEARSAL_VERSIONS")" 'formula fzf 0.75.0'

# The next one has them from the start, each with a link, and drops the version that it didn't use.
rehearse 0 'readlink $cache/rehearsal--* >"$HOME/links"' '[ $cache/downloads/atuin-1 -ot rehearsal/run.sh ]' 'use atuin-1' 'use obsidian-2'
assert_equals "$(cat "$HOME/given")" $'atuin-1\nobsidian-1'
assert_equals "$(cat "$HOME/links")" $'downloads/atuin-1\ndownloads/obsidian-1'
assert_equals "$(ls "$kept")" $'atuin-1\nobsidian-2'

# One that failed leaves nothing, so the next try goes without them.
rehearse 1 'use atuin-3' 'echo "✗  Tests" >rehearsal/tools-log'
assert_contains "$output" './setup.sh --test failed'
assert_equals "$(cat "$HOME/given")" $'atuin-1\nobsidian-2'
[[ ! -e "$REHEARSAL_VERSIONS" && ! -e "$kept" ]] || fail_test 'a failed rehearsal left versions or downloads'
rehearse 0 'use atuin-3'
assert_equals "$(cat "$HOME/given")" ''
assert_equals "$(ls "$kept")" atuin-3

# Copies that fail don't stop a rehearsal that passes, and neither does a full disk.
chmod 000 "$kept/atuin-3"
rehearse 0 'use atuin-4' 'echo 9 >"$HOME/free"'
assert_contains "$output" 'The downloads of the last rehearsal could not be used'
assert_equals "$(cat "$HOME/given")" ''
assert_contains "$output" "Homebrew's downloads are not kept"
[[ ! -e "$kept" ]] || fail_test 'downloads were kept with less than 10 GB free'
echo 40 >"$HOME/free"
chmod 500 "$tmp/supernova/.local/update"
rehearse 0 'use atuin-5'
assert_contains "$output" "Homebrew's downloads could not be kept"
chmod 700 "$tmp/supernova/.local/update"

# What was kept makes room when a rehearsal needs it.
mkdir "$kept"
echo 24 >"$HOME/free"
rehearse 75
assert_contains "$output" 'Needs 25 GB of free disk space, and there is 24 GB'
[[ ! -e "$kept" ]] || fail_test 'the kept downloads took space that a rehearsal needs'

printf 'PASS: Rehearse a release\n'
