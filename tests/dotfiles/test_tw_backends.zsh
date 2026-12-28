#!/usr/bin/env zsh
# setup-test: tw backends
# Regression coverage for tw's Herdr and tmux backend dispatch.
emulate -L zsh
setopt pipefail
exec </dev/null

SCRIPT_DIR="${0:A:h}"
REPO_DIR="${SCRIPT_DIR:A:h:h}"
for functions_file in "$REPO_DIR"/dotfiles/functions/*.zsh; do source "$functions_file"; done

source "${0:A:h:h}/lib/assert.sh"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/tw-backends-test.XXXXXX")" || exit 1
cleanup() {
  rm -rf -- "$tmp_root"
}
trap cleanup EXIT INT TERM

DOTFILE_DIR="$tmp_root/dotfiles"
navigator_dir="$DOTFILE_DIR/.bin"
call_log="$tmp_root/calls"
mkdir -p "$navigator_dir"
export TW_TEST_CALL_LOG="$call_log"

{
  print -r -- '#!/bin/sh'
  print -r -- "printf '%s\\n' \"tmux-fzf \$*\" >>\"\$TW_TEST_CALL_LOG\""
} >"$navigator_dir/tmux-fzf"
chmod +x "$navigator_dir/tmux-fzf"

tmux() {
  [[ "$1" == "list-sessions" ]] && { print -r -- '$3:validation:1 win'; return 0 }
  print -r -- "tmux $*" >>"$call_log"
}

mkdir -p "$tmp_root/bin" "$tmp_root/dev/alpha/.git" "$tmp_root/dev/notes"
{
  print -r -- '#!/bin/sh'
  print -r -- 'printf "%s\n" "herdr${*:+ $*} outer=${TMUX-}${TMUX_PANE-}" >>"$TW_TEST_CALL_LOG"'
  print -r -- 'case "$*" in *"workspace list") printf "%s\n" "{\"result\":{\"workspaces\":[{\"label\":\"open\",\"workspace_id\":\"w7\"}]}}" ;; esac'
} >"$tmp_root/bin/herdr"
print -r -- $'#!/bin/sh\nhead -1' >"$tmp_root/bin/fzf"
chmod +x "$tmp_root/bin/herdr" "$tmp_root/bin/fzf"
path=("$tmp_root/bin" $path)

assert_call() {
  local expected="$1"
  local actual="$(<$call_log)"
  [[ "$actual" == "$expected" ]] || fail_test "expected '$expected', got '$actual'"
  : >"$call_log"
}

unset TMUX TMUX_PANE TW_BACKEND HERDR_ENV
suffix=" outer="

# Herdr is the default, and gets nothing from a tmux that this shell was started from.
tw
assert_call "herdr$suffix"
TMUX_PANE=%1 tw
assert_call "herdr$suffix"
TW_BACKEND=zellij tw
assert_call "herdr$suffix"
[[ "$(tw -ls)" == open ]] || fail_test "Herdr workspaces are not listed by name"
: >"$call_log"

list="herdr workspace list$suffix"
tw open
assert_call "$list"$'\n'"$list"$'\n'"herdr workspace focus w7$suffix"$'\n'"herdr$suffix"
tw new
assert_call "$list"$'\n'"$list"$'\n'"herdr workspace create --cwd $PWD --label new --focus$suffix"$'\n'"herdr$suffix"
TW_PROJECT_ROOT="$tmp_root/dev" tw -p
assert_call "$list"$'\n'"$list"$'\n'"herdr workspace create --cwd $tmp_root/dev/alpha --label alpha --focus$suffix"$'\n'"herdr$suffix"

# Herdr workspaces are killed by ID, because several can have one name.
tkill open >/dev/null || fail_test "tkill did not kill a Herdr workspace"
assert_call "$list"$'\n'"herdr workspace close w7$suffix"
tw -k open >/dev/null || fail_test "tw -k did not kill a Herdr workspace"
assert_call "$list"$'\n'"herdr workspace close w7$suffix"
tkill ope 2>/dev/null && fail_test "tkill killed a workspace by the start of its name"
assert_call "$list"

# Inside Herdr, tw doesn't attach again.
HERDR_ENV=1
assert_contains "$(tw)" "Already in Herdr"
tw open
assert_call "$list"$'\n'"$list"$'\n'"herdr workspace focus w7$suffix"

# Herdr and tmux share Ctrl-a, so they are not nested, but can still list.
nested_status=0
nested_output="$(tw --tmux 2>&1)" || nested_status=$?
[[ "$nested_status" == 1 ]] || fail_test "tw --tmux inside Herdr returned $nested_status"
assert_contains "$nested_output" "inside herdr; detach with Ctrl-a d, then run: tw --tmux"
tw --tmux -ls >/dev/null
unset HERDR_ENV

tw -t
assert_call "tmux-fzf navigate"
tw --tmux projects
assert_call "tmux-fzf projects"
TW_BACKEND=tmux tw -p
assert_call "tmux-fzf projects"
tw -t validation
assert_call "tmux has-session -t =validation:"$'\n'"tmux attach-session -t =validation:"
tw -t -k validation >/dev/null || fail_test "tw -t -k did not kill a tmux session"
assert_call 'tmux kill-session -t $3'
TMUX=/tmp/tmux-fixture
tw
assert_call "tmux-fzf navigate"
nested_output="$(tw --herdr 2>&1)" && fail_test "Herdr was started inside tmux"
assert_contains "$nested_output" "inside tmux; detach"
[[ ! -s "$call_log" ]] || fail_test "a refused switch contacted a backend"
unset TMUX

help_output="$(tw --tmux --help)" || fail_test "backend-qualified help failed"
[[ "${help_output%%$'\n'*}" == "Usage:" ]] || fail_test "help does not begin with Usage"
assert_contains "$help_output" $'\n\nDescription:'
assert_contains "$help_output" $'\n\nOptions:'
assert_contains "$help_output" $'\n\nExamples:'
assert_contains "$help_output" $'\n\nEnvironment:'
assert_contains "$help_output" "TW_BACKEND"
assert_contains "$help_output" "-t, --tmux"
assert_contains "$help_output" "-H, --herdr"
[[ ! -s "$call_log" ]] || fail_test "help contacted a backend"

TW_BACKEND=invalid
invalid_status=0
invalid_output="$(tw 2>&1)" || invalid_status=$?
[[ "$invalid_status" == 2 ]] || fail_test "invalid backend returned $invalid_status"
assert_contains "$invalid_output" "must be 'herdr' or 'tmux'"

print -r -- "PASS: tw backend dispatch checks"
