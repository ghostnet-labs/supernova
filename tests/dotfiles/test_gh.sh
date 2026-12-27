#!/usr/bin/env bash
# setup-test: gh account for each repository
# Runs dotfiles/.bin/gh in front of a stand-in for the real one, which knows two
# accounts: me owns me/*, and me_work can write to corp/*.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT

export HOME="$tmp/home" CALLS="$tmp/calls" GH_CONFIG_DIR="$tmp/gh" GIT_CONFIG_NOSYSTEM=1 SETUP_LOCAL_ENV_FILE=/dev/null
unset GH_TOKEN GITHUB_TOKEN GH_HOST GH_REPO XDG_CONFIG_HOME GIT_CONFIG_GLOBAL
mkdir -p "$HOME" "$tmp/bin" "$GH_CONFIG_DIR" "$tmp/repo" "$tmp/plain"
: >"$CALLS"
printf '%s\n' '#!/bin/bash' \
  'echo "$*" >>"$CALLS"' \
  'command="$1 $2"; [[ "$*" != "api "*" --jq .permissions.push" ]] || command=access' \
  'case "$command" in' \
  '  "auth token") user=me_work; while (($#)); do [[ "$1" != --user ]] || user="$2"; shift; done' \
  '    grep -q "^        $user:" "$GH_CONFIG_DIR/hosts.yml" && echo "token-$user" ;;' \
  '  access) [[ ! -e "$HOME/offline" ]] || exit 1' \
  '    case "$GH_TOKEN $2" in' \
  '      "token-me_work repos/corp/"* | "token-me repos/club/tool") echo true ;;' \
  '      *" repos/public/"* | "token-me repos/club/read-only") echo false ;;' \
  '      *) exit 1 ;;' \
  '    esac ;;' \
  '  "auth login" | "auth setup-git")' \
  '    [[ -e "$HOME/no-git" ]] || for host in github.com gist.github.com; do git config --global --replace-all credential.https://$host.helper "!$0 auth git-credential"; done ;;' \
  '  *) echo "as ${GH_TOKEN:-the active account}: $*" ;;' \
  'esac' >"$tmp/bin/gh"
chmod +x "$tmp/bin/gh"
gh="$root/dotfiles/.bin/gh"
export PATH="$root/dotfiles/.bin:$tmp/bin:$PATH"

# accounts LOGIN... signs in to each; the last is the active one.
accounts() {
  printf 'example.com:\n    users:\n        elsewhere:\n    user: elsewhere\ngithub.com:\n    git_protocol: https\n    users:\n' >"$GH_CONFIG_DIR/hosts.yml"
  printf '        %s:\n' "$@" >>"$GH_CONFIG_DIR/hosts.yml"
  printf '    user: %s\n' "${!#}" >>"$GH_CONFIG_DIR/hosts.yml"
}
git init -q "$tmp/repo"
# as EXPECTED ORIGIN ARG... runs gh in a checkout of ORIGIN.
as() {
  local expected="$1" origin="$2"
  shift 2
  git -C "$tmp/repo" config remote.origin.url "$origin"
  assert_equals "$(cd "$tmp/repo" && gh "$@" 2>&1)" "as $expected: $*"
}

# With one account, the real gh runs as it is, after nothing else.
accounts me
as 'the active account' https://github.com/corp/app.git pr list
assert_equals "$(cat "$CALLS")" 'pr list'
# Reading a public repository doesn't make it that account's own.
assert_equals "$(gh --account-for git@github.com:me/dots.git)" me
assert_equals "$(gh --account-for https://github.com/club/tool.git)" me
git config --global --unset gh-account.club.login
! gh --account-for https://github.com/public/tool.git || fail_test "a reader was taken for the owner"

# With two, the checkout's owner decides, whatever the address looks like.
accounts me me_work
as token-me https://github.com/me/dots.git pr list
as token-me git@github-personal:Me/dots.git pr create --title 'fix: x'
as token-me ssh://git@github.com/me/dots pr list
as 'the active account' https://github.com/corp/app pr list
accounts Me me_work
as token-Me https://github.com/me/dots.git pr list
accounts me me_work
# An owner that isn't an account goes to the one account that can write there, or
# read it, and is remembered.
as token-me https://github.com/club/tool.git pr list
assert_equals "$(git config --global gh-account.club.login)" me
touch "$HOME/offline"
as token-me https://github.com/club/other.git pr list
rm "$HOME/offline"
git config --global --unset gh-account.club.login
as token-me https://github.com/club/read-only.git pr list
# Nothing is remembered when both can read it, or neither.
as 'the active account' https://github.com/public/tool.git pr list
as 'the active account' https://github.com/nobody/tool.git pr list
assert_equals "$(git config --global --get-regexp '^gh-account\.' | awk '{ print $1 }' | sort | tr '\n' ' ')" 'gh-account.club.login gh-account.corp.login '

# A repository named in the command wins over the checkout.
for named in '-R me/dots' '--repo me/dots' '--repo=github.com/me/dots'; do
  # shellcheck disable=SC2086
  as token-me https://github.com/corp/app.git pr list $named
done
as token-me https://github.com/corp/app.git pr view https://github.com/me/dots/pull/3
as token-me https://github.com/corp/app.git api repos/me/dots/pulls
as token-me https://github.com/corp/app.git api --method POST /repos/me/dots/issues
as token-me https://github.com/corp/app.git repo clone me/dots
as 'the active account' https://github.com/me/dots.git -R corp/app pr list
assert_equals "$(cd "$tmp/plain" && gh pr list)" 'as the active account: pr list'
assert_equals "$(cd "$tmp/plain" && GH_REPO=me/dots gh pr list)" 'as token-me: pr list'
# A token or another host that was asked for is left alone.
git -C "$tmp/repo" config remote.origin.url https://github.com/me/dots.git
assert_equals "$(cd "$tmp/repo" && GH_TOKEN=mine gh pr list)" 'as mine: pr list'
assert_equals "$(cd "$tmp/repo" && GH_HOST=example.com gh pr list)" 'as the active account: pr list'
# The choice can be made by hand, and an account that was signed out is ignored.
git config --global gh-account.me.login me_work
as 'the active account' https://github.com/me/dots.git pr list
git config --global gh-account.me.login gone
as 'the active account' https://github.com/me/dots.git pr list
git config --global --unset gh-account.me.login

# Git gets the same account, through the helper gh sets up for it.
assert_equals "$(gh --active-account)" me_work
! gh --git-is-ready || fail_test "Git was ready for two accounts without gh"
git config --global credential.https://github.com.helper '!/opt/homebrew/bin/gh auth git-credential'
! gh --git-is-ready || fail_test "Git was ready while it asks the real gh"
gh auth setup-git --hostname github.com
gh --git-is-ready || fail_test "Git was not ready after gh auth setup-git"
assert_equals "$(git config --global --get-all credential.https://github.com.helper)" $'\n'"!$gh auth git-credential"
password_for() { printf 'url=%s\n\n' "$1" | GIT_TERMINAL_PROMPT=0 git credential fill 2>&1 | grep -E '^(username|password)=' | tr '\n' ' '; }
assert_equals "$(password_for https://github.com/me/dots.git)" 'username=me password=token-me '
assert_equals "$(password_for https://github.com/corp/app.git)" 'username=me_work password=token-me_work '
assert_equals "$(password_for https://github.com/public/tool.git)" 'username=me_work password=token-me_work '
assert_equals "$(password_for https://me@github.com/corp/app.git)" 'username=me password=token-me '
assert_equals "$(password_for https://gist.github.com/me/0123abcd.git)" 'username=me password=token-me '
assert_equals "$(password_for https://gist.github.com/0123abcd.git)" 'username=me_work password=token-me_work '
# A gist helper from the real gh can name a version that an upgrade removes.
git config --global --replace-all credential.https://gist.github.com.helper '!/brew/Cellar/gh/1.0/bin/gh auth git-credential'
! gh --git-is-ready || fail_test "Git was ready while it asks the real gh for gists"
gh auth setup-git --hostname github.com
gh --git-is-ready || fail_test "gh auth setup-git left the gist helper as it was"
# Agent Workspace asks for the token itself.
assert_equals "$(gh --token-for me/dots)" token-me
assert_equals "$(gh --token-for corp/app)" token-me_work
assert_equals "$(gh --token-for nobody/tool)" token-me_work
accounts me
assert_equals "$(password_for https://github.com/corp/app.git)" 'username=me password=token-me '
assert_equals "$(gh --token-for corp/app)" token-me
# Signing in sets that up too, unless Git was declined or uses another helper.
git config --global --remove-section credential.https://gist.github.com
git config --global --unset-all credential.https://github.com.helper
gh auth login --hostname github.com
assert_contains "$(git config --global --get-all credential.https://github.com.helper)" "!$gh auth git-credential"
touch "$HOME/no-git"
git config --global --unset-all credential.https://github.com.helper
git config --global --unset-all credential.https://gist.github.com.helper
gh auth login --hostname github.com
assert_equals "$(git config --global --get-all credential.https://github.com.helper)" ''
gh --git-is-ready || fail_test "one account needs no helper"
git config --global credential.https://github.com.helper store
gh --git-is-ready || fail_test "a helper chosen by hand was not left alone"
gh auth login --hostname github.com
assert_equals "$(git config --global --get-all credential.https://github.com.helper)" store

# Another checkout's copy on PATH is not the real gh. Two that take each other for
# it never end, and only SIGKILL stops them.
mkdir "$tmp/other"
cp "$gh" "$tmp/other/gh"
PATH="$tmp/other:$PATH" gh pr list >"$tmp/output" 2>&1 &
for _ in {1..50}; do kill -0 $! 2>/dev/null || break; sleep 0.1; done
kill -9 $! 2>/dev/null || true
assert_equals "$(cat "$tmp/output")" 'as the active account: pr list'

# Without the real gh, it says how to get it. /usr/bin can have one.
mkdir "$tmp/tools"
ln -s "$(command -v bash)" "$(command -v dirname)" "$tmp/tools"
status=0
output="$(PATH="$root/dotfiles/.bin:$tmp/tools" GH_SEARCH_PATH='' gh --version 2>&1)" || status=$?
assert_equals "$status" 127
assert_contains "$output" './setup.sh --fix'

printf 'PASS: gh account for each repository\n'
