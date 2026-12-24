#!/usr/bin/env bash
# setup-test: Retired tools
# What supernova no longer uses goes away by itself, but never while it is in use.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/setup-retired-test.XXXXXX")"
TMP_ROOT="$(cd -- "$TMP_ROOT" && pwd -P)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT INT TERM
source "$REPO_DIR/tests/lib/assert.sh"

export HOME="$TMP_ROOT/home"
export FAKE="$TMP_ROOT/fake"
bin="$TMP_ROOT/homebrew/bin"
mkdir -p "$FAKE" "$bin" "$HOME"
printf '#!/bin/sh\ncat "$FAKE/processes"\n' >"$bin/ps"
printf '#!/bin/sh\necho "zellij $*" >>"$FAKE/calls"\n' >"$bin/zellij"
: >"$FAKE/uses"
: >"$FAKE/running"
# The trial's session runs while $FAKE/trial exists, which holds what its only pane shows.
# shellcheck disable=SC2016 # Expanded by the fake herdr.
printf '%s\n' '#!/bin/sh' 'case "$*" in
  *"pane list") [ -e "$FAKE/trial" ] && echo "{\"result\":{\"panes\":[{\"pane_id\":\"w1:p1\"}]}}" ;;
  *process-info*) echo "{\"result\":{\"process_info\":{\"shell_pid\":7,\"foreground_process_group_id\":$(cat "$FAKE/trial")}}}" ;;
  *) echo "herdr $*" >>"$FAKE/calls" ;;
esac' >"$bin/herdr"
# It only writes down what it is told to uninstall.
# shellcheck disable=SC2016 # Expanded by the fake brew.
printf '%s\n' '#!/bin/sh' 'case "$1" in
  uses) cat "$FAKE/uses" ;;
  info) echo "{\"casks\":[{\"artifacts\":[{\"uninstall\":[]},{\"app\":[\"Old App.app\"]}]}]}" ;;
  *) echo "brew $*" >>"$FAKE/calls" ;;
esac' >"$bin/brew"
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
  PATH="$bin:${SEARCH:-$PATH}" SETUP_RETIRED_DRY_RUN="${1:-false}" /bin/bash -c '
    source "$1/setup/repair.sh"
    SETUP_DIR="$2" DRY_RUN="$SETUP_RETIRED_DRY_RUN" SETUP_BREW_BIN="$3"
    setup_resolve_brew() { :; }
    [[ -z "${RETIRED:-}" ]] || read -ra SETUP_RETIRED <<<"$RETIRED"
    setup_running_files() { cat "$FAKE/running"; }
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
assert_contains "$dry_output" "Uninstall zellij"
assert_contains "$dry_output" "Remove the Herdr trial in $worktree"
[[ -d "$worktree" && ! -s "$FAKE/calls" ]] || fail_test "a dry run removed something"

: >"$worktree/notes.txt"
run_repair >/dev/null
[[ -d "$worktree" ]] || fail_test "a trial with a file of the user's was removed"
assert_equals "$(cat "$FAKE/calls")" $'zellij kill-all-sessions --yes\nbrew uninstall --formula --force zellij' "Zellij removed"
rm "$worktree/notes.txt"

start_over
run_repair >/dev/null
[[ ! -e "$worktree" ]] || fail_test "the unused trial was not removed"
assert_contains "$(cat "$FAKE/calls")" $'herdr session stop supernova\nherdr session delete supernova'
[[ -z "$(git -C "$checkout" branch --list feat/tw-herdr)" ]] || fail_test "the trial's branch was not removed"

: >"$FAKE/calls"
RETIRED='formula|never-installed' run_repair >/dev/null
[[ ! -s "$FAKE/calls" ]] || fail_test "a finished cleanup did something again"

# Any tool or app: one that is open, in use or needed stays, and the others go.
prefix="$TMP_ROOT/homebrew"
mkdir -p "$prefix/Cellar/old-tool" "$prefix/Caskroom/old-app"
retire() {
  : >"$FAKE/calls"
  RETIRED='formula|old-tool cask|old-app formula|never-installed' run_repair >/dev/null
  cat "$FAKE/calls"
}
echo "$prefix/Cellar/old-tool/1.0/bin/old-tool" >"$FAKE/running"
assert_equals "$(retire)" "brew uninstall --cask old-app" "a tool that runs stays"
echo "/Applications/Old App.app/Contents/MacOS/old" >"$FAKE/running"
assert_equals "$(retire)" "brew uninstall --formula --force old-tool" "an app that is open stays"
: >"$FAKE/running"
echo other-tool >"$FAKE/uses"
assert_equals "$(retire)" "brew uninstall --cask old-app" "a tool that another one needs stays"
: >"$FAKE/uses"
assert_equals "$(retire)" $'brew uninstall --formula --force old-tool\nbrew uninstall --cask old-app' "the rest goes"

# What they left in the home folder goes too, but a tool's only once it is gone.
caches="$HOME/Library/Caches"
leave_files() {
  mkdir -p "$caches/org.Zellij-Contributors.Zellij/session" "$caches/local.worktree-manager" \
    "$caches/local.agent-workspace" "$HOME/Library/Application Support/Hardware Planner"
}
leave_files
dry_output="$(run_repair true)"
assert_contains "$dry_output" "Remove ~/Library/Caches/local.worktree-manager"
assert_not_contains "$dry_output" "org.Zellij"
[[ -d "$caches/local.worktree-manager" ]] || fail_test "a dry run removed files"
run_repair >/dev/null
[[ ! -e "$caches/local.worktree-manager" ]] || fail_test "a removed app's cache stayed"
[[ -d "$caches/org.Zellij-Contributors.Zellij" ]] || fail_test "the files of a tool that is still there were removed"
mv "$bin/zellij" "$TMP_ROOT/zellij"
SEARCH=/usr/bin:/bin run_repair >/dev/null # This computer may still have the real one.
[[ ! -e "$caches/org.Zellij-Contributors.Zellij" ]] || fail_test "Zellij's cache stayed"
[[ -d "$caches/local.agent-workspace" && -d "$HOME/Library/Application Support/Hardware Planner" ]] ||
  fail_test "files that are still of use were removed"

# Nothing is both installed and dropped, and nothing is dropped without a decision.
installs() { # Everything that the dependencies.sh at $1 installs, as rows of SETUP_RETIRED.
  /bin/bash -c 'source "$1"
    for row in "${SETUP_DEPENDENCIES[@]}"; do
      IFS="|" read -r _ _ provider package _ <<<"$row"
      [[ "$provider" != brew ]] || echo "formula|$package"
    done
    printf "cask|%s\n" "${SETUP_MACOS_APPS[@]}" "${SETUP_CLAUDE_APPS[@]}"' _ "$1" | sort -u
}
installs "$REPO_DIR/setup/dependencies.sh" >"$TMP_ROOT/now"
/bin/bash -c 'source "$1"; printf "%s\n" "${SETUP_RETIRED[@]}" "${SETUP_LEFT_INSTALLED[@]}"' _ "$REPO_DIR/setup/dependencies.sh" | sort -u >"$TMP_ROOT/dropped"
assert_equals "$(comm -12 "$TMP_ROOT/now" "$TMP_ROOT/dropped")" "" "installed and dropped at once"
# CI's checkout has no releases to compare with, but the rehearsal before a release does.
release="$(git -C "$REPO_DIR" tag --list 'v[0-9]*' --merged HEAD --sort=-v:refname | sed -n 1p)"
if [[ -n "$release" ]]; then
  git -C "$REPO_DIR" show "$release:setup/dependencies.sh" >"$TMP_ROOT/dependencies.sh"
  installs "$TMP_ROOT/dependencies.sh" | comm -23 - "$TMP_ROOT/now" | comm -23 - "$TMP_ROOT/dropped" >"$TMP_ROOT/forgotten"
  [[ ! -s "$TMP_ROOT/forgotten" ]] ||
    fail_test "add to SETUP_RETIRED or SETUP_LEFT_INSTALLED what was dropped since $release: $(tr '\n' ' ' <"$TMP_ROOT/forgotten")"
fi

printf 'PASS: retired tools\n'
