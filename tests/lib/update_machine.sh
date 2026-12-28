#!/usr/bin/env bash
# For the supernova-update tests, which source this with root set to the checkout:
# a scratch HOME, a scratch origin whose setup.sh only records its calls and
# reports the failures listed in the checkout, and a machine cloned from it at
# v0.1.0. Everything is in $tmp, which is removed at the end.
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT

export HOME="$tmp/home" CALLS="$tmp/calls" XDG_CONFIG_HOME="$tmp/home/.config"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@localhost GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@localhost
unset SETUP_LOCAL_ENV_FILE WORK_ENV JOB WORK_ROOT
mkdir -p "$HOME/.local/bin"
: >"$CALLS"
# The updater puts ~/.local/bin ahead of the system's commands.
for stub in launchctl systemctl loginctl osascript sleep; do
  printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n[ "$1" != print ]\n' "$stub" >"$HOME/.local/bin/$stub"
done
printf '#!/bin/sh\necho test-mac\n' >"$HOME/.local/bin/scutil"
printf '#!/bin/sh\n[ "$1" = -n ] && { echo test-mac; exit; }\nexec /usr/bin/uname "$@"\n' >"$HOME/.local/bin/uname"
chmod +x "$HOME/.local/bin/"*
export PATH="$HOME/.local/bin:$PATH"

# release REPO TAG commits the working tree on main, and tags it unless TAG is "-".
release() {
  git -C "$1" add -A
  git -C "$1" commit -q --allow-empty -m "release $2"
  [[ "$2" == - ]] || git -C "$1" tag "$2"
}

origin="$tmp/origin/supernova"
mkdir -p "$origin/dotfiles/.bin" "$origin/dotfiles/codex" "$origin/dotfiles/.claude" "$origin/setup"
git init -q -b main "$origin"
cp "$root/dotfiles/.bin/supernova-update" "$root/dotfiles/.bin/supernova" "$origin/dotfiles/.bin/"
cp "$root/setup/status_output.sh" "$root/setup/nightly_job.sh" "$root/setup/ui.sh" "$origin/setup/"
printf '.local/\n' >"$origin/.gitignore"
: >"$origin/failures"
echo one >"$origin/dotfiles/codex/config.toml"
echo one >"$origin/dotfiles/.claude/settings.managed.json"
printf '%s\n' '#!/usr/bin/env bash' 'cd "$(dirname "$0")"' \
  'if [[ "$1" == --check ]]; then' \
  '  [[ ! -e crash ]] || exit 9' \
  '  cat failures "$HOME/failures" 2>/dev/null | sed "s/^/   /"' \
  '  [[ ! -e "$HOME/warnings" ]] || { echo "!  Paths"; sed "s/^/   /" "$HOME/warnings"; }' \
  '  printf "\n[SUMMARY] %s failure(s), %s warning(s)\n" "$(cat failures "$HOME/failures" 2>/dev/null | grep -c .)" "$(cat "$HOME/warnings" 2>/dev/null | grep -c .)"' \
  '  exit 1' 'fi' \
  'echo "setup $* at $(git describe --tags) skip=${SETUP_FIX_SKIP:-}" >>"$CALLS"' \
  '[[ ! -e "$HOME/password" ]] || echo "  | sudo needs your password"' \
  '[[ ! -e "$HOME/die-in-fix" ]] || kill -9 "$PPID"' >"$origin/setup.sh"
printf '#!/bin/sh\necho "reinstall-apps $* WORK_ROOT=${WORK_ROOT:-}" >>"$CALLS"\n[ ! -e "$HOME/apps-fail" ]\n' \
  >"$origin/dotfiles/.bin/reinstall-apps"
chmod +x "$origin/setup.sh" "$origin/dotfiles/.bin/"*
release "$origin" v0.1.0

machine="$tmp/dev/supernova"
git clone -q "$origin" "$machine"
updater="$machine/dotfiles/.bin/supernova-update"

# run_update EXPECTED_STATUS leaves what it printed in output and its calls in $CALLS.
run_update() {
  local status=0
  : >"$CALLS"
  output="$(/bin/bash "$updater" --now </dev/null 2>&1)" || status=$?
  [[ "$status" == "$1" ]] || fail_test "expected exit $1, got $status: $output"
}
version() { git -C "$1" describe --tags; }
if [[ "$(uname -s)" == Darwin ]]; then macos=true; else macos=false; fi

# add_overlay makes this a work machine, whose overlay has no releases.
add_overlay() {
  mkdir -p "$tmp/origin/overlay" "$machine/.local"
  git init -q -b main "$tmp/origin/overlay"
  release "$tmp/origin/overlay" -
  git clone -q "$tmp/origin/overlay" "$tmp/dev/overlay"
  printf '%s\n' 'WORK_ENV=true' 'JOB=acme' "WORK_ROOT=$tmp/dev/overlay" >"$machine/.local/.env.zsh"
}
