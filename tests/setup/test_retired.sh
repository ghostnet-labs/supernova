#!/usr/bin/env bash
# setup-test: Retired tools
# Zellij and the Herdr trial go away by themselves, but never while they are in use.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/setup-retired-test.XXXXXX")"
TMP_ROOT="$(cd -- "$TMP_ROOT" && pwd -P)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT INT TERM
source "$REPO_DIR/tests/lib/assert.sh"

export FAKE="$TMP_ROOT/fake"
bin="$TMP_ROOT/homebrew/bin"
mkdir -p "$FAKE" "$bin"
printf '#!/bin/sh\ncat "$FAKE/processes"\n' >"$bin/ps"
for name in zellij brew; do
  printf '#!/bin/sh\necho "%s $*" >>"$FAKE/calls"\n' "$name" >"$bin/$name"
done
# The trial's session runs while $FAKE/trial exists, which holds what its only pane shows.
# shellcheck disable=SC2016 # Expanded by the fake herdr.
printf '%s\n' '#!/bin/sh' 'case "$*" in
  *"pane list") [ -e "$FAKE/trial" ] && echo "{\"result\":{\"panes\":[{\"pane_id\":\"w1:p1\"}]}}" ;;
  *process-info*) echo "{\"result\":{\"process_info\":{\"shell_pid\":7,\"foreground_process_group_id\":$(cat "$FAKE/trial")}}}" ;;
  *) echo "herdr $*" >>"$FAKE/calls" ;;
esac' >"$bin/herdr"
# shellcheck disable=SC2016 # Expanded by the fake brew.
printf '%s\n' '[ "$1" != uninstall ] || rmdir "$(dirname "$(dirname "$0")")/Cellar/zellij"' >>"$bin/brew"
chmod +x "$bin"/*

processes() { printf '%s\n' "$@" >"$FAKE/processes"; }
state() { PATH="$bin:$PATH" /bin/bash -c 'source "$1/setup/retired.sh"; "$2"' _ "$REPO_DIR" "$1"; }

server='10 1 /opt/homebrew/bin/zellij --server /tmp/zellij/work'
processes '1 0 /sbin/launchd' '20 1 -zsh' '21 20 vim zellij.txt'
assert_equals "$(state setup_zellij_state)" none "no session"
processes "$server" '11 10 -zsh' '12 10 /bin/zsh -l' '20 1 vim'
assert_equals "$(state setup_zellij_state)" idle "waiting shells"
processes "$server" '11 10 -zsh' '12 11 claude'
assert_equals "$(state setup_zellij_state)" busy "an agent in a pane"
processes '12 11 node server.js' '11 10 -zsh' "$server"
assert_equals "$(state setup_zellij_state)" busy "a program listed before its server"
processes "$server" '11 10 -zsh' '12 11 bash build.sh'
assert_equals "$(state setup_zellij_state)" busy "a script"
processes "$server" '11 10 -zsh' '30 29 zellij attach work'
assert_equals "$(state setup_zellij_state)" busy "a session on a screen"

processes '20 1 -zsh'
assert_equals "$(state setup_trial_state)" none "no trial session"
echo 7 >"$FAKE/trial"
assert_equals "$(state setup_trial_state)" idle "an empty trial"
echo 8 >"$FAKE/trial"
assert_equals "$(state setup_trial_state)" busy "an agent in the trial"
echo 7 >"$FAKE/trial"
printf 'herdr --session supernova\n' >"$FAKE/processes"
assert_equals "$(state setup_trial_state)" busy "a trial on a screen"

# A checkout with the trial's worktree, and Zellij from Homebrew.
checkout="$TMP_ROOT/checkout"
worktree="$TMP_ROOT/trial"
git init -q -b main "$checkout"
git -C "$checkout" -c user.name=t -c user.email=t@localhost commit -q --allow-empty -m 'feat: start'
start_over() {
  mkdir -p "$TMP_ROOT/homebrew/Cellar/zellij"
  [[ -d "$worktree" ]] || git -C "$checkout" worktree add -q -b feat/tw-herdr "$worktree" main
  mkdir -p "$worktree/dotfiles/herdr"
  : >"$worktree/dotfiles/herdr/config.toml"
  : >"$FAKE/calls"
}
run_repair() {
  PATH="$bin:$PATH" SETUP_RETIRED_DRY_RUN="${1:-false}" /bin/bash -c '
    source "$1/setup/repair.sh"
    SETUP_DIR="$2" DRY_RUN="$SETUP_RETIRED_DRY_RUN" SETUP_BREW_BIN="$3"
    setup_resolve_brew() { :; }
    run_spinner() { shift; "$@"; }
    header() { :; }
    remove_retired
  ' _ "$REPO_DIR" "$checkout" "$bin/brew" 2>&1
}

start_over
processes "$server" '11 10 claude'
echo 8 >"$FAKE/trial"
run_repair >/dev/null
[[ -d "$worktree" && ! -s "$FAKE/calls" ]] || fail_test "something in use was removed"

processes "$server" '11 10 -zsh'
echo 7 >"$FAKE/trial"
dry_output="$(run_repair true)"
assert_contains "$dry_output" "Uninstall Zellij"
assert_contains "$dry_output" "Remove the Herdr trial in $worktree"
[[ -d "$worktree" && ! -s "$FAKE/calls" ]] || fail_test "a dry run removed something"

: >"$worktree/notes.txt"
run_repair >/dev/null
[[ -d "$worktree" ]] || fail_test "a trial with a file of the user's was removed"
assert_equals "$(cat "$FAKE/calls")" $'zellij kill-all-sessions --yes\nbrew uninstall --formula zellij' "Zellij removed"
rm "$worktree/notes.txt"

start_over
run_repair >/dev/null
[[ ! -e "$worktree" ]] || fail_test "the unused trial was not removed"
assert_contains "$(cat "$FAKE/calls")" $'herdr session stop supernova\nherdr session delete supernova'
[[ -z "$(git -C "$checkout" branch --list feat/tw-herdr)" ]] || fail_test "the trial's branch was not removed"

: >"$FAKE/calls"
run_repair >/dev/null
[[ ! -s "$FAKE/calls" ]] || fail_test "a finished cleanup did something again"

printf 'PASS: retired tools\n'
