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
  to this checkout) and the job. Bootstrap itself installs no packages. It ends
  by offering to sign in to GitHub, asking for the name and email for your
  commits if Git has none, and offering to update this computer every night and,
  on a Mac that can run orchy, to install it. Enter skips each.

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

bootstrap_check_prerequisites() {
  if [[ "${OSTYPE:-}" == darwin* ]]; then
    # /usr/bin/git exists without the Command Line Tools but only opens their installer.
    xcode-select -p >/dev/null 2>&1 ||
      bootstrap_fail "Apple Command Line Tools are required." "Run: xcode-select --install, then rerun bootstrap."
  elif ! command -v git >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
      bootstrap_fail "Git is required." "Run: sudo apt-get update && sudo apt-get install -y git, then rerun bootstrap."
    else
      bootstrap_fail "Git is required." "Run: sudo dnf install -y git, then rerun bootstrap."
    fi
  fi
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

# Reuse an existing checkout unchanged; git clone refuses a non-empty directory.
bootstrap_clone() {
  if [[ -f "$BOOTSTRAP_DESTINATION/setup.sh" ]]; then
    printf '•  Using the existing checkout at %s\n' "$BOOTSTRAP_DESTINATION"
    return 0
  fi
  bootstrap_choose_url || return 1
  mkdir -p "$(dirname "$BOOTSTRAP_DESTINATION")" &&
    git clone "$BOOTSTRAP_URL" "$BOOTSTRAP_DESTINATION" ||
    bootstrap_fail "Could not clone $BOOTSTRAP_URL into $BOOTSTRAP_DESTINATION."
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

# Sign in to a GitHub account, and let Git use it. The checkout's gh runs the
# real one, which setup installs.
bootstrap_sign_in() {
  local gh="$BOOTSTRAP_DESTINATION/dotfiles/.bin/gh"
  "$gh" auth login --hostname github.com --git-protocol https --web &&
    "$gh" auth setup-git --hostname github.com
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
        (cd "$BOOTSTRAP_DESTINATION" && ./setup.sh --fix --personal) || return 1
      fi
      bootstrap_sign_in || return 1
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
  if ! (cd "$BOOTSTRAP_DESTINATION" && ./setup.sh --fix "${BOOTSTRAP_SETUP_ARGS[@]}"); then
    bootstrap_fail "Setup did not finish." "Rerun it with: cd $BOOTSTRAP_DESTINATION && ./setup.sh --fix ${BOOTSTRAP_SETUP_ARGS[*]}"
    return 1
  fi
  printf '✓  Done. Open a new terminal window to start the configured shell.\n'
}

# These offers are made here because setup.sh --fix is rerun and would ask again
# after every no.
bootstrap_offer_extras() {
  local status=0
  bootstrap_offer_sign_in || status=1
  bootstrap_offer_identity || status=1
  bootstrap_offer_updates || status=1
  bootstrap_offer_orchy || status=1
  return "$status"
}

# Offer to sign in to GitHub, once for each account.
bootstrap_offer_sign_in() {
  local response account gh="$BOOTSTRAP_DESTINATION/dotfiles/.bin/gh"

  # An existing checkout can be older than its gh.
  "$gh" --version >/dev/null 2>&1 || return 0

  printf '\n•  Optional: sign in to GitHub, to push and to use private repositories.\n'
  printf '   You can add a personal and a work account; each repository gets the right one.\n'
  while :; do
    account="$("$gh" --active-account)" || account=""
    if [[ -n "$account" ]]; then
      printf 'Signed in as %s. Add another account? [y/N] ' "$account"
    else
      printf 'Sign in to GitHub? [y/N] '
    fi
    IFS= read -r response || response=""
    case "$response" in
      y|Y|yes|Yes|YES) ;;
      *)
        [[ -n "$account" ]] || printf '•  Skipped. To sign in later, run: gh auth login\n'
        return 0
        ;;
    esac
    bootstrap_sign_in || { bootstrap_fail "The GitHub sign-in did not finish; the rest of setup is done." "Try again with: gh auth login"; return 1; }
  done
}

# Ask for the name and email Git needs for commits, where it has none. The active
# GitHub account suggests both, with the address GitHub gives out to keep the real
# one private.
bootstrap_offer_identity() {
  local name="" email="" suggested response
  [[ -z "$(git config user.email)" ]] || return 0
  # When this fails, gh prints GitHub's error where the answer would be.
  if suggested="$("$BOOTSTRAP_DESTINATION/dotfiles/.bin/gh" api user \
    --jq '.name // .login, "\(.id)+\(.login)@users.noreply.github.com"' 2>/dev/null)"; then
    name="${suggested%%$'\n'*}"
    email="${suggested##*$'\n'}"
  fi

  printf '\n•  Commits show a name and an email to everyone who can read the repository.\n'
  printf 'Name for your commits%s: ' "${name:+ [$name]}"
  IFS= read -r response || response=""
  name="${response:-$name}"
  if [[ -n "$name" ]]; then
    printf 'Email for your commits%s: ' "${email:+ [$email]}"
    IFS= read -r response || response=""
    email="${response:-$email}"
  fi
  if [[ -z "$name" || -z "$email" ]]; then
    printf '•  Skipped. Git asks for both at your first commit.\n'
    return 0
  fi
  git config --global user.name "$name" && git config --global user.email "$email"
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

  bootstrap_check_prerequisites || return 1
  bootstrap_clone || return 1
  bootstrap_select_scope || return 1
  bootstrap_run_setup || return 1
  bootstrap_offer_extras
}

if [[ "${BOOTSTRAP_SOURCE_ONLY:-false}" != true ]]; then
  bootstrap_main "$@"
fi
