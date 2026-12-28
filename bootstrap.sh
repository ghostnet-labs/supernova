#!/usr/bin/env bash
# Download supernova's newest release and start its guided setup. This needs only
# what a new computer has, so not Git; everything else is in setup/guide.sh.
set -u -o pipefail

usage() {
  printf '%s\n' 'Usage:
  bash ~/Downloads/supernova.sh

Description:
  Set up this Mac, or this Ubuntu, Rocky or RHEL computer. It asks a few
  questions, shows what it will install, and then installs it by itself. On a
  computer that is already set up, it offers to update it, change an answer or
  repair it.

Options:
  -h, --help  Show this help.

Examples:
  bash ~/Downloads/supernova.sh
  BOOTSTRAP_REF=my-branch bash ~/Downloads/supernova.sh

Environment:
  BOOTSTRAP_REF          Set up this branch or tag, to try it
                         (default: the newest release).
  BOOTSTRAP_OWNER        GitHub owner to download from, for a fork
                         (default: ghostnet-labs).
  BOOTSTRAP_REPOSITORY   Name of the repository (default: supernova).
  BOOTSTRAP_DESTINATION  Where it goes (default: ~/dev/REPOSITORY).'
}

fail() {
  printf '✗  %s\n' "$1" >&2
  [[ -z "${2:-}" ]] || printf '   %s\n' "$2" >&2
  return 1
}

# A new Mac has curl, and a new Ubuntu desktop only wget.
fetch() {
  if command -v curl >/dev/null 2>&1; then curl -fsSL --retry 3 "$1"; else wget -qO- "$1"; fi
}

# From the page and not from GitHub's API, which refuses an office with many users.
newest_release() {
  fetch "https://github.com/$BOOTSTRAP_OWNER/$BOOTSTRAP_REPOSITORY/releases/latest" 2>/dev/null |
    grep -o '/releases/tag/v[0-9][0-9.]*' | awk -F / '!found++ { print $NF }'
}

main() {
  local status=0
  case "$#:${1:-}" in
    1:-h | 1:--help) usage; return 0 ;;
    0:) ;;
    *) usage >&2; return 2 ;;
  esac
  [[ -t 0 && -t 1 ]] || { fail "This needs a terminal."; return 2; }

  export BOOTSTRAP_OWNER="${BOOTSTRAP_OWNER:-ghostnet-labs}"
  export BOOTSTRAP_REPOSITORY="${BOOTSTRAP_REPOSITORY:-supernova}"
  export BOOTSTRAP_DESTINATION="${BOOTSTRAP_DESTINATION:-$HOME/dev/$BOOTSTRAP_REPOSITORY}"
  if [[ -x "$BOOTSTRAP_DESTINATION/setup/guide.sh" ]]; then
    "$BOOTSTRAP_DESTINATION/setup/guide.sh"
    return
  elif [[ -f "$BOOTSTRAP_DESTINATION/setup.sh" ]]; then
    fail "The supernova in $BOOTSTRAP_DESTINATION is older than this setup." \
      "Update it first: $BOOTSTRAP_DESTINATION/dotfiles/.bin/supernova-update --now"
    return
  fi

  printf '•  Getting supernova from GitHub\n'
  # A fork can have no releases.
  export BOOTSTRAP_REF="${BOOTSTRAP_REF:-$(newest_release)}"
  BOOTSTRAP_REF="${BOOTSTRAP_REF:-main}"
  download="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$download"' EXIT
  trap 'trap "" HUP; exit 129' HUP # status_output.sh says why.
  fetch "https://codeload.github.com/$BOOTSTRAP_OWNER/$BOOTSTRAP_REPOSITORY/tar.gz/$BOOTSTRAP_REF" |
    tar -xzf - -C "$download" --strip-components 1 2>/dev/null ||
    { fail "supernova could not be downloaded." "Check the internet connection, then run this again."; return 1; }
  [[ -x "$download/setup/guide.sh" ]] ||
    { fail "$BOOTSTRAP_REF of $BOOTSTRAP_OWNER/$BOOTSTRAP_REPOSITORY has no guided setup."; return 1; }
  "$download/setup/guide.sh" || status=$?
  return "$status"
}

main "$@"
exit
