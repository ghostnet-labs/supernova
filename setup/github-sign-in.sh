#!/usr/bin/env bash
# setup-help: none (run by setup/guide.sh, setup.sh --fix and supernova update)
# Signs in to GitHub on one screen: the code, and a button that opens the page. With
# --if-missing it asks first, only when there is no account, or a single one on a
# work machine, and not again after a no. With --now it signs in without asking.
# setup/guide.sh sources this, because a new Mac has neither gh nor Git yet.

sign_in_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "$sign_in_dir/setup/dependencies.sh"
source "$sign_in_dir/setup/ui.sh"
SIGN_IN_PAGE=https://github.com/login/device
SIGN_IN_GH="" SIGN_IN_PID="" SIGN_IN_TEMP="" SIGN_IN_CODE="" SIGN_IN_DOWNLOAD=""

# The accounts signed in, one per line. This needs neither gh nor Git.
github_accounts() { "$sign_in_dir/dotfiles/.bin/gh" --accounts; }

sign_in_temp() { [[ -n "$SIGN_IN_TEMP" ]] || SIGN_IN_TEMP="$(mktemp -d)"; }

sign_in_clean_up() {
  # shellcheck disable=SC2086
  kill $SIGN_IN_PID $SIGN_IN_DOWNLOAD 2>/dev/null || true
  [[ -z "$SIGN_IN_TEMP" ]] || rm -rf -- "$SIGN_IN_TEMP"
}

# Set SIGN_IN_GH to the installed gh. Fails when there is none.
installed_gh() {
  local dir IFS=:
  for dir in $PATH /opt/homebrew/bin /usr/local/bin /home/linuxbrew/.linuxbrew/bin; do
    # Not the wrapper dotfiles/.bin/gh, of this checkout or another.
    [[ -x "$dir/gh" ]] && ! head -n 2 "$dir/gh" | grep -aq 'the real gh prints its own help' || continue
    SIGN_IN_GH="$dir/gh"
    return 0
  done
  return 1
}

# Set SIGN_IN_GH to the installed gh, or else to one downloaded for this run.
find_gh() {
  [[ -z "$SIGN_IN_GH" ]] && ! installed_gh || return 0
  [[ -n "$SIGN_IN_DOWNLOAD" ]] || prefetch_gh
  wait "$SIGN_IN_DOWNLOAD" 2>/dev/null
  SIGN_IN_DOWNLOAD=""
  [[ -x "$SIGN_IN_TEMP/gh" ]] || return 1
  SIGN_IN_GH="$SIGN_IN_TEMP/gh"
}

# Start downloading gh in the background, if there is none.
prefetch_gh() {
  sign_in_temp
  ! installed_gh || return 0
  (trap - EXIT; name="$(setup_gh_download_name)" && download_gh "$name" "$SIGN_IN_TEMP") >/dev/null 2>&1 &
  SIGN_IN_DOWNLOAD=$!
}

# Download GitHub's release NAME of gh into DIR, and check that it is the known one.
download_gh() {
  local name="$1" dir="$2" url
  url="https://github.com/cli/cli/releases/download/v$SETUP_GH_VERSION/$name"
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 -o "$dir/$name" "$url"; else wget -qO "$dir/$name" "$url"; fi || return 1
  [[ "$(setup_file_sha256 "$dir/$name")" == "$(setup_gh_download_sha256 "$name")" ]] || return 1
  # The tar of macOS reads zip files too.
  tar -xf "$dir/$name" -C "$dir" || return 1
  name="${name%.zip}"
  mv -- "$dir/${name%.tar.gz}/bin/gh" "$dir/gh"
}

# Start gh's sign-in in the background and set SIGN_IN_CODE. Without a terminal, gh
# asks nothing: it prints a code and waits until GitHub says that it was approved.
start_sign_in() {
  local _ path="$PATH"
  sign_in_temp
  SIGN_IN_CODE=""
  if [[ "${OSTYPE:-}" == darwin* ]] && ! xcode-select -p >/dev/null 2>&1; then
    # gh looks at Git's settings, and the git of a new Mac opens Apple's installer.
    mkdir -p "$SIGN_IN_TEMP/no-git"
    printf '#!/bin/sh\nexit 1\n' >"$SIGN_IN_TEMP/no-git/git"
    chmod +x "$SIGN_IN_TEMP/no-git/git"
    path="$SIGN_IN_TEMP/no-git:$path"
  fi
  # Without the workflow scope, a push that changes a GitHub workflow is refused.
  PATH="$path" "$SIGN_IN_GH" auth login --hostname github.com --git-protocol https --web --clipboard \
    --scopes workflow </dev/null >"$SIGN_IN_TEMP/output" 2>&1 &
  SIGN_IN_PID=$!
  for _ in {1..200}; do
    SIGN_IN_CODE="$(grep -oE '[A-Z0-9]{4}-[A-Z0-9]{4}' "$SIGN_IN_TEMP/output" | head -n 1)" || true
    [[ -z "$SIGN_IN_CODE" ]] || return 0
    kill -0 "$SIGN_IN_PID" 2>/dev/null || break
    sleep 0.1
  done
  stop_sign_in
  return 1
}

stop_sign_in() {
  kill "$SIGN_IN_PID" 2>/dev/null || true
  wait "$SIGN_IN_PID" 2>/dev/null || true
  SIGN_IN_PID=""
}

can_open_pages() {
  if [[ "${OSTYPE:-}" == darwin* ]]; then [[ -z "${SSH_CONNECTION:-}" ]]; else
    [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] && command -v xdg-open >/dev/null 2>&1
  fi
}

open_page() { if [[ "${OSTYPE:-}" == darwin* ]]; then open "$1"; else xdg-open "$1"; fi >/dev/null 2>&1; }

# One account: show the code until GitHub accepts it. $1 is the note at the right of
# the title. Fails when the user skips it, and returns 2 when they go back.
sign_in_screen() {
  local note="${1:-}" copied button opened at=open status
  while :; do
    ui_screen "Sign in to GitHub" "$note"
    ui_add "Getting a code from GitHub…"
    ui_show
    if ! find_gh || ! start_sign_in; then
      ui_screen "Sign in to GitHub" "$note"
      ui_add "GitHub didn't answer, so there is no code yet." "Check the internet connection, then try again." ""
      ui_list again "again|Try again|" "skip|Skip for now|sign in later with: supernova setup" || return 2
      [[ "$UI_ANSWER" == again ]] || return 1
      continue
    fi
    copied="" opened=false
    ! grep -q 'copied to clipboard' "$SIGN_IN_TEMP/output" || copied="   already copied"
    # The screen changes by itself, so this waits for a key only a moment at a time.
    while kill -0 "$SIGN_IN_PID" 2>/dev/null; do
      ui_screen "Sign in to GitHub" "$note"
      ui_add "This lets you push your changes and open your private repositories."
      [[ -z "$(github_accounts)" ]] ||
        ui_add "If the browser is signed in to an account you already added, switch there."
      ui_add "" "Your code:  $UI_GOLD$UI_BOLD$SIGN_IN_CODE$UI_END$copied" ""
      if can_open_pages; then
        button="Press Enter to open GitHub in your browser"
        [[ "$opened" == false ]] || button="Open GitHub again"
        if [[ "$at" == open ]]; then
          ui_add "${UI_PINK}❯$UI_END $UI_BOLD$button$UI_END" "  Skip for now"
        else
          ui_add "  ${button/Press Enter to open/Open}" "${UI_PINK}❯$UI_END ${UI_BOLD}Skip for now$UI_END"
        fi
      else
        at=skip
        ui_add "On any device, open $UI_BOLD$SIGN_IN_PAGE$UI_END" "and type the code." "" \
          "${UI_PINK}❯$UI_END ${UI_BOLD}Skip for now$UI_END"
      fi
      ui_add ""
      if [[ "$opened" == true ]]; then
        ui_add "Waiting for GitHub. Paste the code there and approve." "This screen moves on by itself."
      else
        ui_add "When GitHub says it worked, this screen moves on by itself."
      fi
      ui_add_keys
      ui_show
      ui_key poll
      case "$UI_KEY" in
        up | down) if [[ "$at" == open ]]; then at=skip; else at=open; fi ;;
        enter)
          if [[ "$at" == skip ]]; then stop_sign_in; return 1; fi
          open_page "$SIGN_IN_PAGE" || true
          opened=true
          ;;
        b | escape) if [[ "$UI_BACK" == true ]]; then stop_sign_in; return 2; fi ;;
      esac
    done
    status=0
    wait "$SIGN_IN_PID" || status=$?
    SIGN_IN_PID=""
    ((status != 0)) || return 0
    ui_screen "Sign in to GitHub" "$note"
    if grep -qi 'expired' "$SIGN_IN_TEMP/output"; then
      ui_add "That code is too old. GitHub gives each one 15 minutes." ""
    else
      ui_add "GitHub didn't finish the sign-in. It says:" ""
      ui_add_wrapped "$(tail -n 1 "$SIGN_IN_TEMP/output")"
      ui_add ""
    fi
    ui_list again "again|Get a new code|" "skip|Skip for now|sign in later with: supernova setup" || return 2
    [[ "$UI_ANSWER" == again ]] || return 1
  done
}

# Let Git use the accounts, which needs Git and this checkout.
use_accounts_for_git() {
  [[ -n "$(github_accounts)" ]] || return 0
  find_gh && PATH="${SIGN_IN_GH%/*}:$PATH" "$sign_in_dir/dotfiles/.bin/gh" auth setup-git --hostname github.com
}

sign_in_is_missing() {
  local accounts="$1" env_file="$2" declined="$3"
  if [[ -n "$accounts" ]]; then
    [[ "$accounts" != *$'\n'* ]] || return 1
    # shellcheck disable=SC1090
    (unset WORK_ENV; [[ ! -r "$env_file" ]] || source "$env_file"; [[ "${WORK_ENV:-false}" == true ]]) || return 1
  fi
  [[ ! -e "$declined" || "$(<"$declined")" != "$accounts" ]]
}

sign_in_main() {
  local accounts env_file="${SETUP_LOCAL_ENV_FILE:-$sign_in_dir/.local/.env.zsh}" declined status=0
  # The accounts there were when the answer was no.
  declined="${env_file%/*}/github-sign-in-declined"
  accounts="$(github_accounts)" || accounts=""
  if [[ "${1:-}" == --if-missing ]]; then sign_in_is_missing "$accounts" "$env_file" "$declined" || return 0; fi
  ui_colors
  trap 'ui_close; sign_in_clean_up' EXIT
  ui_open
  if [[ "${1:-}" == --if-missing && -n "$accounts" ]]; then
    ui_screen "Add your second GitHub account?"
    ui_add "You're signed in as $UI_BOLD$accounts$UI_END. A work computer usually has two accounts:" \
      "your own, and the one for work. Each repository gets the right one." ""
    ui_list add "add|Add it|" "skip|Not now|" || UI_ANSWER=skip
    [[ "$UI_ANSWER" == add ]] || status=1
  fi
  ((status != 0)) || sign_in_screen || status=$?
  ui_close
  if ((status != 0)); then
    mkdir -p "${declined%/*}"
    printf '%s\n' "$accounts" >"$declined"
    setup_status_info "Not signed in to GitHub. To do it later, run: supernova setup"
    [[ "${1:-}" == --if-missing ]]
    return
  fi
  use_accounts_for_git || return 1
  accounts="$(github_accounts)"
  setup_status_pass "Signed in to GitHub as ${accounts//$'\n'/ and }"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -u -o pipefail
  sign_in_main "$@"
fi
