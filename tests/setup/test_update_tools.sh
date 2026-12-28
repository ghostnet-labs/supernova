#!/usr/bin/env bash
# setup-test: Tools at the tested versions
# Runs setup/update-tools.sh in a scratch checkout with a fake Homebrew, whose
# installed and newest versions are lines in files.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX XDG_DATA_HOME SETUP_SKIP SUPERNOVA_KEEP_DOWNLOADS
export HOME="$tmp/home" CALLS="$tmp/calls" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@localhost GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@localhost
export SETUP_BREW_BIN="$tmp/bin/brew" PATH="$tmp/bin:$PATH"
mkdir -p "$HOME" "$tmp/bin" "$tmp/supernova/setup" "$tmp/supernova/dotfiles/nvim" "$tmp/supernova/.local/update"

printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' \
  'packages() { jq -Rn "[inputs | split(\" \")] | {formulae: [.[] | select(.[0] == \"formula\")], casks: [.[] | select(.[0] == \"cask\")]}" "$1"; }' \
  'case "$*" in' \
  '"info --json=v2 --installed")' \
  '  packages "$HOME/installed" | jq "{formulae: [.formulae[] | {name: .[1], linked_keg: .[2]}], casks: [.casks[] | {token: .[1], installed: .[2]}]}" ;;' \
  '"outdated --json=v2 --greedy")' \
  '  grep -Fvxf "$HOME/installed" "$HOME/newest" | sed "s/$/ no/" >"$HOME/outdated" || true' \
  '  packages "$HOME/outdated" | jq --arg pinned "$(cat "$HOME/pinned" 2>/dev/null)" "[.[] | map({name: .[1], current_version: .[2], pinned: (.[1] == \$pinned)})] | {formulae: .[0], casks: .[1]}" ;;' \
  '"info --json=v2 --cask"*) printf "{\"casks\":[{\"artifacts\":[{\"app\":[\"%s.app\"]}]}]}" "$4" ;;' \
  '"list --formula --versions --multiple") cat "$HOME/multiple" 2>/dev/null || true ;;' \
  '"deps --union --formula"*) echo library ;;' \
  '--cache) echo "$HOME/cache" ;;' \
  '*) echo "brew $*" >>"$CALLS" ;;' \
  'esac' \
  '[[ "$1" != upgrade ]] || for name in "$@"; do' \
  '  [[ "$name" != "$(cat "$HOME/stuck" 2>/dev/null)" ]] || continue' \
  '  line="$(grep " $name " "$HOME/newest")" || continue' \
  '  grep -v " $name " "$HOME/installed" >"$HOME/rest" || true; { cat "$HOME/rest"; echo "$line"; } >"$HOME/installed"' \
  'done' >"$tmp/bin/brew"
printf '%s\n' '#!/bin/sh' 'grep -qx "$4" "$HOME/processes" 2>/dev/null' >"$tmp/bin/pgrep"
printf '%s\n' '#!/bin/sh' 'sed "s/^/n/" "$HOME/files" 2>/dev/null' >"$tmp/bin/lsof"
printf '%s\n' '#!/bin/sh' 'cat "$HOME/$(basename "${2%.app/Contents/Info}").version" 2>/dev/null' >"$tmp/bin/defaults"
for stub in pkill open; do printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' "$stub" >"$tmp/bin/$stub"; done
printf '%s\n' '#!/bin/sh' 'echo nvim "$@" >>"$CALLS"' \
  'git -C "$HOME/.local/share/nvim/lazy/one" checkout -q new' 'echo "{}" >"$LOCK"' >"$tmp/bin/nvim"
chmod +x "$tmp/bin/"*

repo="$tmp/supernova"
cp "$root/setup/update-tools.sh" "$root/setup/dependencies.sh" "$root/setup/nightly_job.sh" "$root/setup/retired.sh" "$repo/setup/"
printf '%s\n' '#!/bin/sh' 'echo "setup $*" >>"$CALLS"' '[ "$1" != --fix ] || rm -f "$HOME/failure"' \
  'cat "$HOME/failure" 2>/dev/null' 'echo "[SUMMARY] $(grep -c . "$HOME/failure" 2>/dev/null) failure(s), 0 warning(s)"' >"$repo/setup.sh"
chmod +x "$repo/setup.sh"
echo '{}' >"$repo/dotfiles/nvim/lazy-lock.json"
git init -q -b main "$repo"
git -C "$repo" add -A
git -C "$repo" commit -qm one

# tested LINE... is what the release was tested with.
tested() { git -C "$repo" tag -f -a v0.1.0 -m "$(printf '%s\n' 'supernova v0.1.0' '' "$@")" >/dev/null; }
# update_tools leaves what the script says in output and its calls in $CALLS.
update_tools() { : >"$CALLS"; output="$("$repo/setup/update-tools.sh" 2>"$tmp/log")" || fail_test "it failed: $(cat "$tmp/log")"; }
calls() { cat "$CALLS"; }

# A release from before these lists has nothing to say about the tools.
printf '%s\n' 'formula fzf 1.0' 'formula bat 1.0' 'formula tmux 1.0' 'formula own 1.0' 'cask app 1.0' >"$HOME/installed"
printf '%s\n' 'formula fzf 2.0' 'formula bat 3.0' 'formula tmux 2.0' 'formula own 2.0' 'cask app 2.0' >"$HOME/newest"
git -C "$repo" tag v0.1.0
update_tools
assert_equals "$output$(calls)" ''

# Only what is at the tested version now is updated: not bat, which has moved on,
# not tmux with a session, and not a tool of one's own.
tested 'formula fzf 2.0' 'formula bat 2.0' 'formula tmux 2.0' 'formula absent 2.0' 'cask app 2.0'
echo tmux >"$HOME/processes"
update_tools
assert_equals "$output" $'open\ttmux\nupdated\tfzf\t2.0\nupdated\tapp\t2.0'
assert_contains "$(calls)" $'brew pin bat tmux\nbrew upgrade --formula fzf\nbrew upgrade --cask --greedy app\nbrew unpin bat tmux'

# Then only tmux is left, once its last session ends.
update_tools
assert_equals "$output" $'open\ttmux'
assert_not_contains "$(calls)" upgrade
rm "$HOME/processes"
update_tools
assert_equals "$output" $'updated\ttmux\t2.0'
tested 'formula fzf 2.0' 'formula tmux 2.0'
update_tools
assert_equals "$output$(calls)" ''

# What a run that was cut off left pinned isn't the owner's doing.
echo 'bat tmux' >"$repo/.local/update/pinned"
update_tools
assert_equals "$(calls)" 'brew unpin bat tmux'
update_tools
assert_equals "$(calls)" ''

# Homebrew itself isn't updated for an app that updated itself, nor for one that it
# didn't install.
printf '%s\n' 'formula fzf 2.0' 'cask self 1.0' >"$HOME/installed"
tested 'formula fzf 2.0' 'cask self 2.0,1' 'cask absent 2.0'
echo 2.0 >"$HOME/self.version"
update_tools
assert_equals "$output$(calls)" ''
echo 1.5 >"$HOME/self.version"
update_tools
assert_equals "$(calls)" 'brew update --quiet'
rm "$HOME/self.version"
printf '%s\n' 'formula fzf 2.0' 'formula bat 1.0' 'formula tmux 2.0' 'formula own 1.0' 'cask app 2.0' >"$HOME/installed"

# One that Homebrew was told to leave alone, and one that didn't work.
printf '%s\n' 'formula fzf 3.0' 'formula bat 3.0' >"$HOME/newest"
tested 'formula fzf 3.0' 'formula bat 3.0'
echo fzf >"$HOME/pinned"
echo bat >"$HOME/stuck"
update_tools
assert_equals "$output" $'problem\tbat could not be updated to 3.0'
rm "$HOME/pinned" "$HOME/stuck"

# One that this computer does without is left as it is.
git -C "$repo" config supernova.skip "fzf bat"
update_tools
assert_equals "$output$(calls)" ''
git -C "$repo" config --unset supernova.skip

# Setup repairs what an update of a tool leaves broken, or says what is.
printf '%s\n' '#!/bin/sh' '[ "$1" != --fix ] || rm -f "$HOME/failure"' \
  'grep -q "fzf 3.0" "$HOME/installed" && [ -e "$HOME/breaks" ] && echo "   fzf is broken" >"$HOME/failure"' \
  '[ "$1" != --fix ] || rm -f "$HOME/breaks"' 'cat "$HOME/failure" 2>/dev/null' \
  'echo "[SUMMARY] $(cat "$HOME/failure" 2>/dev/null | grep -c .) failure(s), 0 warning(s)"' >"$repo/setup.sh"
touch "$HOME/breaks"
update_tools
assert_equals "$output" $'updated\tfzf\t3.0\nupdated\tbat\t3.0\nproblem\tsince the tools were updated: fzf is broken'

# The plugins of Neovim follow its lock file, which Neovim itself writes again.
export LOCK="$repo/dotfiles/nvim/lazy-lock.json"
plugin="$HOME/.local/share/nvim/lazy/one"
git init -q "$plugin"
git -C "$plugin" commit -q --allow-empty -m new
git -C "$plugin" tag new
printf '{"one": {"commit": "%s"}, "absent": {"commit": "1"}}\n' "$(git -C "$plugin" rev-parse new)" >"$LOCK"
update_tools
assert_equals "$output" ''
git -C "$plugin" commit -q --allow-empty -m other
git -C "$repo" config supernova.skip neovim
update_tools
assert_equals "$output$(calls)" ''
git -C "$repo" config --unset supernova.skip
lock="$(<"$LOCK")"
update_tools
assert_equals "$output" $'updated\tNeovim\'s plugins\t'
assert_equals "$(<"$LOCK")" "$lock"

# Old versions go once nothing uses them, also those of what the tools need, but
# not those of a tool of one's own.
printf '%s\n' 'fzf 2.0 3.0' 'library 1.0 2.0' 'own 1.0 2.0' >"$HOME/multiple"
update_tools
assert_equals "$(calls)" 'brew cleanup fzf library'

# So does the installer of an app that supernova manages, except in a rehearsal.
rm "$HOME/multiple"
mkdir -p "$HOME/cache/Cask"
touch "$HOME/cache/Cask/app--1.0.zip" "$HOME/cache/Cask/own--1.0.zip"
tested 'formula fzf 3.0' 'cask app 2.0' 'cask self 2.0'
SUPERNOVA_KEEP_DOWNLOADS=true update_tools
assert_equals "$(calls)" ''
update_tools
assert_equals "$(calls)" 'brew cleanup --prune=all app'
rm "$HOME/cache/Cask/app--1.0.zip"
printf '%s\n' 'fzf 2.0 3.0' 'library 1.0 2.0' >"$HOME/multiple"

if [[ "$(uname -s)" == Darwin ]]; then
  printf '/opt/homebrew/Cellar/%s\n' fzf/3.0/bin/fzf library/1.0/lib/library.dylib >"$HOME/files"
  update_tools
  assert_equals "$(calls)" 'brew cleanup fzf'

  # An app that is open waits, one that updated itself is done, and Rectangle,
  # which is always open, starts again.
  printf '%s\n' 'cask app 3.0' 'cask self 3.0,1' 'cask rectangle 3.0' >"$HOME/newest"
  printf '%s\n' 'cask app 2.0' 'cask self 2.0,1' 'cask rectangle 2.0' >"$HOME/installed"
  tested 'cask app 3.0' 'cask self 3.0,1' 'cask rectangle 3.0'
  echo 3.0.1 >"$HOME/self.version"
  printf '/Applications/%s.app/Contents/MacOS/x\n' app rectangle >"$HOME/files"
  update_tools
  assert_equals "$output" $'open\tapp\nupdated\trectangle\t3.0'
  assert_contains "$(calls)" $'pkill -x Rectangle\nbrew upgrade --cask --greedy rectangle\nopen /Applications/rectangle.app'
fi

printf 'PASS: Tools at the tested versions\n'
