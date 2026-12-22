#!/usr/bin/env bash
# setup-help: none (run by bootstrap.sh and setup.sh --fix)
# Offers to sign in to GitHub until the answer is no, so that a work computer can
# have a personal and a work account. With --if-missing it asks only when there is
# no account, or a single one on a work machine, and not again after a no. With
# --now it signs in without asking.
set -euo pipefail

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
gh="$repo_dir/dotfiles/.bin/gh"
env_file="${SETUP_LOCAL_ENV_FILE:-$repo_dir/.local/.env.zsh}"
# The accounts there were when the answer was no.
declined_file="${env_file%/*}/github-sign-in-declined"

sign_in() {
  "$gh" auth login --hostname github.com --git-protocol https --web &&
    "$gh" auth setup-git --hostname github.com
}

is_work_machine() (
  unset WORK_ENV
  # shellcheck disable=SC1090
  [[ ! -r "$env_file" ]] || source "$env_file"
  [[ "${WORK_ENV:-false}" == true ]]
)

is_missing() {
  [[ -z "$accounts" ]] || { [[ "$accounts" != *$'\n'* ]] && is_work_machine; } || return 1
  [[ ! -e "$declined_file" || "$(<"$declined_file")" != "$accounts" ]]
}

[[ "${1:-}" != --now ]] || { sign_in; exit; }
"$gh" --version >/dev/null 2>&1 || exit 0
accounts="$("$gh" --accounts)" || accounts=""
[[ "${1:-}" != --if-missing ]] || is_missing || exit 0

printf '\n•  Optional: sign in to GitHub, to push and to use private repositories.\n'
printf '   You can add a personal and a work account; each repository gets the right one.\n'
while :; do
  if [[ -n "$accounts" ]]; then
    printf 'Signed in as %s. Add another account? [y/N] ' "${accounts//$'\n'/ and }"
  else
    printf 'Sign in to GitHub? [y/N] '
  fi
  IFS= read -r response || response=""
  case "$response" in
    y|Y|yes|Yes|YES) ;;
    *)
      [[ -n "$accounts" ]] || printf '•  Skipped. To sign in later, run: gh auth login --web\n'
      mkdir -p "${declined_file%/*}"
      printf '%s\n' "$accounts" >"$declined_file"
      exit 0
      ;;
  esac
  [[ -z "$accounts" ]] || printf "•  If the browser is signed in to an account you already added, switch there before you approve.\n"
  sign_in || {
    printf '✗  The GitHub sign-in did not finish; the rest of setup is done.\n   Try again with: gh auth login --web\n' >&2
    exit 1
  }
  accounts="$("$gh" --accounts)" || accounts=""
done
