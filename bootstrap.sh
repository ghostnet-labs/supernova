#!/usr/bin/env bash
# First-machine bootstrap: clone this repository, then hand off to setup.sh.
set -u -o pipefail

# A fork sets BOOTSTRAP_OWNER (and BOOTSTRAP_REPOSITORY) in the environment.
[[ -n "${BOOTSTRAP_OWNER:-}" ]] || BOOTSTRAP_OWNER="ghostnet-labs"
BOOTSTRAP_REPOSITORY="${BOOTSTRAP_REPOSITORY:-supernova}"
BOOTSTRAP_DESTINATION="${BOOTSTRAP_DESTINATION:-$HOME/dev/$BOOTSTRAP_REPOSITORY}"
BOOTSTRAP_URL=""
BOOTSTRAP_SETUP_ARGS=()

bootstrap_usage() {
  printf '%s\n' 'Usage:
  bash ~/Downloads/bootstrap.sh
  bash ~/Downloads/bootstrap.sh --help

Description:
  Clone this repository on a new macOS or Linux machine and run
  ./setup.sh --fix in it. It clones over SSH when a GitHub key works, and
  otherwise read-only over HTTPS. It asks for Personal or Work scope; Work
  also asks for the work overlay checkout (a path, or a Git URL to clone next
  to this checkout) and the job. Where Git is missing, it installs it first: with
  the Apple Command Line Tools on a Mac, or with apt or dnf on Linux. It ends by
  offering to sign in to GitHub, asking for the name and email for your commits
  if Git has none, and offering a few Mac settings, to update this computer every
  night and, on a Mac that can run orchy, to install it. Enter skips each.

Options:
  -h, --help  Show this help menu and exit without changing the machine.

Examples:
  bash ~/Downloads/bootstrap.sh
  BOOTSTRAP_OWNER=you bash ~/Downloads/bootstrap.sh

Environment:
  BOOTSTRAP_OWNER        GitHub owner to clone from, for a fork (default:
                         the upstream owner).
  BOOTSTRAP_REPOSITORY   Repository name to clone (default: supernova).
  BOOTSTRAP_DESTINATION  Checkout path (default: ~/dev/REPOSITORY).'
}

bootstrap_fail() {
  printf '✗  %s\n' "$1" >&2
  [[ -z "${2:-}" ]] || printf '   %s\n' "$2" >&2
  return 1
}

# Install Git, which a new computer doesn't have.
bootstrap_install_git() {
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    # /usr/bin/git exists without the Command Line Tools but only opens their installer.
    ! xcode-select -p >/dev/null 2>&1 || return 0
    printf "•  Installing Apple's command line tools: Git, and what Homebrew and the apps are built with.\n"
    printf '   Apple calls them "Command Line Tools for Xcode"; this is not Xcode itself. It takes a few minutes.\n'
    printf '   Enter the password of this Mac if it asks; nothing shows while you type it.\n'
    bootstrap_install_apple_tools && xcode-select -p >/dev/null 2>&1 ||
      bootstrap_fail "Apple's command line tools were not installed." "Run: xcode-select --install, then rerun bootstrap."
    return
  fi
  ! command -v git >/dev/null 2>&1 || return 0
  printf '•  Installing Git. Enter your password for this computer if it asks; nothing shows while you type it.\n'
  if command -v apt-get >/dev/null 2>&1; then
    sudo apt-get update -qq && sudo apt-get install -y -qq git >/dev/null ||
      bootstrap_fail "Git was not installed." "Run: sudo apt-get update && sudo apt-get install -y git, then rerun bootstrap."
  else
    sudo dnf install -y -q git ||
      bootstrap_fail "Git was not installed." "Run: sudo dnf install -y git, then rerun bootstrap."
  fi
}

# softwareupdate lists the tools only while the marker file exists. One sudo for
# all of it, so the password is asked for once.
bootstrap_install_apple_tools() {
  sudo /bin/bash -c '
    marker=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    trap "rm -f $marker" EXIT
    touch "$marker"
    label="$(softwareupdate --list 2>&1 | sed -n "s/.*Label: \(Command Line Tools.*\)/\1/p" | sort -V | tail -n 1)"
    [[ -n "$label" ]] && softwareupdate --install "$label"'
}

bootstrap_ssh_url() {
  printf 'git@%s:%s/%s.git\n' "$1" "$BOOTSTRAP_OWNER" "$BOOTSTRAP_REPOSITORY"
}

bootstrap_https_url() {
  printf 'https://github.com/%s/%s.git\n' "$BOOTSTRAP_OWNER" "$BOOTSTRAP_REPOSITORY"
}

bootstrap_can_read() {
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=8" \
    git -c credential.helper= ls-remote "$1" HEAD >/dev/null 2>&1
}

# Use the first SSH host that can read the repository, else public HTTPS.
bootstrap_choose_url() {
  local host
  for host in github-personal github.com; do
    BOOTSTRAP_URL="$(bootstrap_ssh_url "$host")"
    bootstrap_can_read "$BOOTSTRAP_URL" && return 0
  done
  BOOTSTRAP_URL="$(bootstrap_https_url)"
  if bootstrap_can_read "$BOOTSTRAP_URL"; then
    printf '•  No GitHub SSH key can read %s/%s; cloning read-only over HTTPS.\n' "$BOOTSTRAP_OWNER" "$BOOTSTRAP_REPOSITORY"
    return 0
  fi
  bootstrap_fail "No GitHub SSH key can read $BOOTSTRAP_OWNER/$BOOTSTRAP_REPOSITORY." \
    "Add a key at https://github.com/settings/keys (ssh-keygen -t ed25519 makes one), then rerun bootstrap."
}

# Reuse an existing checkout unchanged; git clone refuses a non-empty directory. A
# new one starts on the newest release, as supernova-update keeps it, because main
# can have changes that were never rehearsed. A fork without releases stays on main.
bootstrap_clone() {
  local release
  if [[ -f "$BOOTSTRAP_DESTINATION/setup.sh" ]]; then
    printf '•  Using the existing checkout at %s\n' "$BOOTSTRAP_DESTINATION"
    return 0
  fi
  bootstrap_choose_url || return 1
  mkdir -p "$(dirname "$BOOTSTRAP_DESTINATION")" &&
    git clone "$BOOTSTRAP_URL" "$BOOTSTRAP_DESTINATION" ||
    { bootstrap_fail "Could not clone $BOOTSTRAP_URL into $BOOTSTRAP_DESTINATION."; return 1; }
  release="$(git -C "$BOOTSTRAP_DESTINATION" tag --list 'v[0-9]*' --merged HEAD --sort=-v:refname | awk '!/-/ && !found++')"
  [[ -z "$release" ]] || git -C "$BOOTSTRAP_DESTINATION" reset -q --hard "$release"
}

# Jobs an overlay checkout provides: each JOB/bin-JOB directory in it.
bootstrap_discover_work_jobs() {
  local bin_dir job
  for bin_dir in "$1"/*/bin-*; do
    [[ -d "$bin_dir" ]] || continue
    job="${bin_dir%/bin-*}"
    job="${job##*/}"
    [[ "${bin_dir##*/}" == "bin-$job" ]] && printf '%s\n' "$job"
  done | sort -u
}

# Clone the overlay at URL $1 into $2. A private one on a new computer needs a
# GitHub sign-in first, and so setup, which installs gh.
bootstrap_clone_work_root() {
  local url="$1"
  if ! bootstrap_can_clone "$url" && [[ "$url" == *github*[:/]*/* ]]; then
    url="https://github.com/${url#*github*[:/]}"
    if ! bootstrap_can_clone "$url"; then
      printf "•  This computer can't read %s yet, so it signs in to GitHub first.\n" "$url"
      if ! "$BOOTSTRAP_DESTINATION/dotfiles/.bin/gh" --version >/dev/null 2>&1; then
        printf '•  Setup runs now, to install gh for that, and once more afterwards for work.\n'
        (cd "$BOOTSTRAP_DESTINATION" && SETUP_OFFERS=false ./setup.sh --fix --personal) || return 1
      fi
      "$BOOTSTRAP_DESTINATION/setup/github-sign-in.sh" --now || return 1
    fi
  fi
  git clone "$url" "$2"
}

# Whether Git can read URL $1 with what this computer has, without asking.
bootstrap_can_clone() {
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=8" \
    git ls-remote "$1" HEAD >/dev/null 2>&1
}

# Print the overlay checkout's path: an existing directory, or a Git URL cloned
# (or already cloned) next to this checkout.
bootstrap_prepare_work_root() {
  local destination
  case "$1" in
    *://* | *@*:*)
      destination="$(dirname "$BOOTSTRAP_DESTINATION")/$(basename "${1%.git}")"
      [[ -d "$destination/.git" ]] || bootstrap_clone_work_root "$1" "$destination" >&2 || return 1
      ;;
    *) destination="${1/#\~/$HOME}" ;;
  esac
  [[ -d "$destination" ]] || { printf '•  Not a directory: %s\n' "$destination" >&2; return 1; }
  (cd -- "$destination" && pwd)
}

# Set BOOTSTRAP_SETUP_ARGS to the scope flags for ./setup.sh --fix.
bootstrap_select_scope() {
  local response work_root jobs default_job=""

  while :; do
    printf 'Choose a setup scope: [1] Personal  [2] Work: '
    IFS= read -r response || return 1
    case "$response" in
      1|p|P|personal|Personal) BOOTSTRAP_SETUP_ARGS=(--personal); return 0 ;;
      2|w|W|work|Work) break ;;
    esac
  done

  while :; do
    printf 'Work overlay checkout (path or Git URL): '
    IFS= read -r response || return 1
    [[ -n "$response" ]] && work_root="$(bootstrap_prepare_work_root "$response")" && break
  done

  jobs="$(bootstrap_discover_work_jobs "$work_root")"
  # Suggest a job only when the overlay has exactly one; with several, the
  # first by name may be an old one, so ask for it by name.
  [[ -n "$jobs" && "$jobs" != *$'\n'* ]] && default_job="$jobs"
  [[ -z "$jobs" ]] || printf 'Overlay work jobs: %s\n' "$(printf '%s' "$jobs" | tr '\n' ' ')"
  while :; do
    printf 'Work job%s: ' "${default_job:+ [$default_job]}"
    IFS= read -r response || return 1
    response="${response:-$default_job}"
    if [[ "$response" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      BOOTSTRAP_SETUP_ARGS=(--work --job "$response" --work-root "$work_root")
      return 0
    fi
    printf '•  Job names start with a letter or number and use letters, numbers, dots, underscores, or hyphens\n'
  done
}

bootstrap_run_setup() {
  # Setup would offer the sign-in and ask for the commit identity; that comes later here.
  if ! (cd "$BOOTSTRAP_DESTINATION" && SETUP_OFFERS=false ./setup.sh --fix "${BOOTSTRAP_SETUP_ARGS[@]}"); then
    bootstrap_fail "Setup did not finish." "Rerun it with: cd $BOOTSTRAP_DESTINATION && ./setup.sh --fix ${BOOTSTRAP_SETUP_ARGS[*]}"
    return 1
  fi
  printf '✓  Done. Open a new terminal window to start the configured shell.\n'
}

# setup.sh --fix makes the first two offers too, where something is missing. It is
# rerun and would ask again after every no, so the others are made only here.
bootstrap_offer_extras() {
  local status=0
  bootstrap_offer_sign_in || status=1
  bootstrap_offer_identity || status=1
  bootstrap_offer_mac_settings || status=1
  bootstrap_offer_updates || status=1
  bootstrap_offer_orchy || status=1
  return "$status"
}

# Offer to sign in to GitHub, once for each account.
bootstrap_offer_sign_in() {
  local sign_in="$BOOTSTRAP_DESTINATION/setup/github-sign-in.sh"
  # An existing checkout can be older than this step.
  [[ ! -x "$sign_in" ]] || "$sign_in"
}

# Ask for the name and email Git needs for commits, where something is missing.
bootstrap_offer_identity() {
  local identity="$BOOTSTRAP_DESTINATION/dotfiles/.bin/git-identity"
  # An existing checkout can be older than its git-identity.
  [[ -x "$identity" ]] || return 0
  "$identity" --is-ready || "$identity"
}

# Offer dark mode, fast key repeat and a hidden Dock on a Mac.
bootstrap_offer_mac_settings() {
  local mac_settings="$BOOTSTRAP_DESTINATION/setup/mac-settings.sh"
  # An existing checkout can be older than this step.
  [[ ! -x "$mac_settings" ]] || "$mac_settings"
}

# Offer nightly updates once, where they aren't on already.
bootstrap_offer_updates() {
  local response updater="$BOOTSTRAP_DESTINATION/dotfiles/.bin/supernova-update"

  # An existing checkout can be older than the updater.
  [[ -x "$updater" ]] || return 0
  [[ ! -e "$HOME/Library/LaunchAgents/local.supernova-update.plist" ]] || return 0
  [[ ! -e "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/supernova-update.timer" ]] || return 0

  printf '\n•  Optional: this computer can move to the newest release every night.\n'
  printf '   A release that breaks something here is undone.\n'
  [[ "${OSTYPE:-}" != darwin* ]] || printf '   It also installs the Mac apps in this repository and keeps them current.\n'
  printf 'Keep this computer updated? [y/N] '
  IFS= read -r response || response=""
  case "$response" in
    y|Y|yes|Yes|YES) ;;
    *) printf '•  Skipped. To turn it on later, run: supernova-update --install\n'; return 0 ;;
  esac
  "$updater" --install ||
    bootstrap_fail "Nightly updates are off; the rest of setup is done." "Try again with: supernova-update --install"
}

# Offer orchy once, on a Mac that can run it and doesn't have it.
bootstrap_offer_orchy() {
  local response install='curl -fsSL https://raw.githubusercontent.com/ghostnet-labs/orchy/main/bootstrap.sh | bash'

  [[ "${OSTYPE:-}" == darwin* && "$(uname -m)" == arm64 ]] || return 0
  (($(sw_vers -productVersion | cut -d. -f1) >= 14)) || return 0
  [[ ! -x "$HOME/.local/bin/orchy" ]] || return 0

  printf '\n•  Optional: orchy runs crews of AI agents that work with you in rooms.\n'
  printf '   It runs in the background and needs an Anthropic API key, which is billed separately.\n'
  printf 'Install orchy? [y/N] '
  IFS= read -r response || response=""
  case "$response" in
    y|Y|yes|Yes|YES) ;;
    *) printf '•  Skipped. To install it later, run: %s\n' "$install"; return 0 ;;
  esac
  # The configured shell has ~/.local/bin on PATH; this one may not yet.
  PATH="$HOME/.local/bin:$PATH" /bin/bash -o pipefail -c "$install" ||
    bootstrap_fail "orchy was not installed; the rest of setup is done." "Try again with: $install"
}

bootstrap_main() {
  case "$#:${1:-}" in
    1:-h|1:--help) bootstrap_usage; return 0 ;;
    0:) ;;
    *) bootstrap_usage >&2; return 2 ;;
  esac
  [[ -t 0 && -t 1 ]] || { bootstrap_fail "Bootstrap needs an interactive terminal."; return 2; }

  bootstrap_install_git || return 1
  bootstrap_clone || return 1
  bootstrap_select_scope || return 1
  bootstrap_run_setup || return 1
  bootstrap_offer_extras
}

if [[ "${BOOTSTRAP_SOURCE_ONLY:-false}" != true ]]; then
  bootstrap_main "$@"
fi
