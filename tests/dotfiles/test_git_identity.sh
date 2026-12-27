#!/usr/bin/env bash
# setup-test: commit identity for each repository
# Runs dotfiles/.bin/git-identity in a stand-in supernova checkout of Org/dots,
# in front of a stand-in for the real gh that knows two accounts: Me can write to
# Org/* and Club/*, and me_work to corp/*.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
trap 'rm -rf -- "$tmp"' EXIT

export HOME="$tmp/home" GH_CONFIG_DIR="$tmp/gh" GIT_CONFIG_NOSYSTEM=1
unset GH_TOKEN GITHUB_TOKEN GH_HOST GH_REPO XDG_CONFIG_HOME GIT_CONFIG_GLOBAL SETUP_LOCAL_ENV_FILE
checkout="$tmp/supernova"
mkdir -p "$HOME" "$tmp/bin" "$GH_CONFIG_DIR" "$checkout/dotfiles/.bin" "$checkout/.local" "$checkout/setup"
cp "$root/setup/status_output.sh" "$checkout/setup"
cp "$root/dotfiles/.bin/gh" "$root/dotfiles/.bin/git-identity" "$checkout/dotfiles/.bin"
git init -q "$checkout"
git -C "$checkout" config remote.origin.url git@github-personal:Org/dots.git
printf '%s\n' '#!/bin/bash' \
  'case "$1 $2" in' \
  '  "auth token") while (($#)); do [[ "$1" != --user ]] || user="$2"; shift; done; echo "token-$user" ;;' \
  '  "auth switch") sed -i.old "s/^    user: .*/    user: ${!#}/" "$GH_CONFIG_DIR/hosts.yml" ;;' \
  '  "auth login") cp "$HOME/next-hosts" "$GH_CONFIG_DIR/hosts.yml" ;;' \
  '  "api user") touch "$HOME/asked-github"; [[ ! -e "$HOME/offline" ]] || { echo "{ \"message\": \"Bad credentials\" }"; exit 1; }' \
  '    printf "Name of %s\n1+%s@users.noreply.github.com\n" "$GH_TOKEN" "$GH_TOKEN" ;;' \
  '  "api repos/"*) case "$GH_TOKEN $2" in' \
  '    "token-Me repos/org/"* | "token-Me repos/club/"* | "token-me_work repos/corp/"*) echo true ;;' \
  '    *" repos/org/"* | *" repos/public/"*) echo false ;;' \
  '    *) exit 1 ;; esac ;;' \
  'esac' >"$tmp/bin/gh"
chmod +x "$tmp/bin/gh"
export PATH="$checkout/dotfiles/.bin:$tmp/bin:$PATH"

# hosts LOGIN... prints gh's list of accounts; the last is the active one.
hosts() {
  printf 'github.com:\n    users:\n'
  printf '        %s:\n' "$@"
  printf '    user: %s\n' "${!#}"
}
# email_for ADDRESS prints the email of commits in a checkout of ADDRESS.
email_for() {
  rm -rf "$tmp/repo"
  git init -q "$tmp/repo"
  [[ -z "$1" ]] || git -C "$tmp/repo" remote add origin "$1"
  git -C "$tmp/repo" config user.email
}
reset_home() { rm -rf "$HOME" "$GH_CONFIG_DIR/hosts.yml"; mkdir "$HOME"; }

# On a personal machine there is one email. GitHub suggests the address it gives
# out instead of the real one, and Enter takes it.
printf 'WORK_ENV=false\n' >"$checkout/.local/.env.zsh"
! git identity --is-ready || fail_test "ready without a name and an email"
hosts Me >"$GH_CONFIG_DIR/hosts.yml"
output="$(git identity <<<$'\n')"
assert_contains "$output" 'Name for your commits [Name of token-Me]: '
assert_contains "$output" 'Email for your commits [1+token-Me@users.noreply.github.com]: '
assert_equals "$(email_for https://github.com/corp/app.git)" '1+token-Me@users.noreply.github.com'
git identity --is-ready || fail_test "not ready with a name and an email"
# With both set, there is nothing to ask GitHub.
rm "$HOME/asked-github"
assert_contains "$(git identity <<<$'\n')" 'Email for your commits [1+token-Me@users.noreply.github.com]: '
[[ ! -e "$HOME/asked-github" ]] || fail_test "asked GitHub for what was already set"
git identity --refresh
[[ ! -e "$HOME/.gitconfig-personal-owners" ]] || fail_test "a personal machine got a second email"

# Without an answer nothing is saved. gh prints GitHub's error where the answer
# would be, which is no suggestion.
reset_home
hosts Me >"$GH_CONFIG_DIR/hosts.yml"
touch "$HOME/offline"
output="$(git identity <<<$'\n')"
assert_contains "$output" 'Name for your commits: '
assert_contains "$output" 'Skipped. To set it later, run: git identity'
output="$(git identity <<<$'Someone\ny\nsomeone@localhost')"
assert_contains "$output" 'That is not an email address'
assert_equals "$(git config --global --get-regexp '^user\.' | tr '\n' ' ')" 'user.name Someone user.email someone@localhost '

# On a work machine that has one email so far, both are asked for.
reset_home
printf 'WORK_ENV=true\n' >"$checkout/.local/.env.zsh"
hosts Me me_work >"$GH_CONFIG_DIR/hosts.yml"
git config --global user.name Someone
git config --global user.email old@localhost
! git identity --is-ready || fail_test "a work machine was ready with one email"
output="$(git identity <<<$'\nme@work.example\n')"
assert_contains "$output" 'Name for your commits [Someone]: '
assert_contains "$output" 'Work email for your commits [old@localhost]: '
assert_contains "$output" 'Personal email, for your own repositories [1+token-Me@users.noreply.github.com]: '
assert_contains "$output" 'Commits use me@work.example, and 1+token-Me@users.noreply.github.com in repositories of: me org'
git identity --is-ready || fail_test "a work machine was not ready with both emails"
personal=1+token-Me@users.noreply.github.com
for address in https://github.com/Org/dots.git https://github.com/org/dots git@github-personal:Org/dots.git \
  git@github.com:me/dots.git ssh://git@github.com/Me/dots https://Me@github.com/ME/dots.git; do
  assert_equals "$(email_for "$address")" "$personal" "$address"
done
for address in https://github.com/corp/app.git git@github.com:corp/org.git https://github.com/public/me \
  https://github.com/organic/app https://git.example/org/app.git ""; do
  assert_equals "$(email_for "$address")" me@work.example "$address"
done

# An owner whose repositories go to the personal account becomes personal by
# itself, or by hand; a work one stays with the work email.
assert_equals "$(email_for https://github.com/Club/tool.git)" me@work.example
(cd "$tmp/repo" && gh pr list)
assert_equals "$(email_for https://github.com/Club/tool.git)" "$personal"
assert_equals "$(email_for https://github.com/corp/app.git)" me@work.example
(cd "$tmp/repo" && gh pr list)
assert_equals "$(email_for https://github.com/corp/app.git)" me@work.example
git config --global gh-account.club.login me_work
git identity --refresh
assert_equals "$(email_for https://github.com/Club/tool.git)" me@work.example
assert_equals "$(grep -c 'gitconfig-personal-owners' "$HOME/.gitconfig")" 1

# The work account stays the active one when the personal one signs in later, and
# its repositories become personal then.
reset_home
hosts me_work >"$GH_CONFIG_DIR/hosts.yml"
output="$(git identity <<<$'Someone\nme@work.example\nme@home.example')"
assert_contains "$output" 'Name for your commits: '
assert_contains "$output" 'Personal email, for your own repositories: '
assert_equals "$(email_for https://github.com/Org/dots.git)" me@home.example
assert_equals "$(email_for https://github.com/Me/dots.git)" me@work.example
hosts me_work Me >"$HOME/next-hosts"
gh auth login
assert_equals "$(gh --active-account)" me_work
assert_equals "$(email_for https://github.com/Me/dots.git)" me@home.example

printf '[PASS] commit identity checks\n'
