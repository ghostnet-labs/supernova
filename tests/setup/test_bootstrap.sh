#!/usr/bin/env bash
# setup-test: bootstrap.sh
# setup-test-scope: work
# Isolated regression checks for browser-downloaded first-machine bootstrap.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
BOOTSTRAP="$REPO_DIR/bootstrap.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/setup-bootstrap-test.XXXXXX")"

cleanup() {
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/assert.sh"

# Run a snippet with bootstrap's functions loaded; $1 inside it is bootstrap.sh.
in_bootstrap() {
  local snippet="$1"
  shift
  BOOTSTRAP_SOURCE_ONLY=true /bin/bash -c 'source "$1"; shift; '"$snippet" _ "$BOOTSTRAP" "$@"
}

# Help is complete and has no side effects; the tracked script is executable.
help_home="$TMP_ROOT/help-home"
mkdir "$help_home"
help_output="$(HOME="$help_home" /bin/bash "$BOOTSTRAP" --help)"
assert_contains "$help_output" 'Usage:'
assert_contains "$help_output" 'bash ~/Downloads/bootstrap.sh'
assert_contains "$help_output" 'installs no packages'
assert_contains "$help_output" 'BOOTSTRAP_OWNER'
[[ -z "$(ls -A "$help_home")" ]] || fail_test "--help changed HOME"
[[ -x "$BOOTSTRAP" ]] || fail_test "tracked bootstrap is not executable"
bad_option_status=0
/bin/bash "$BOOTSTRAP" --bogus >/dev/null 2>&1 || bad_option_status=$?
[[ "$bad_option_status" -eq 2 ]] || fail_test "an unknown option did not exit 2"
not_interactive_status=0
not_interactive_output="$(/bin/bash "$BOOTSTRAP" </dev/null 2>&1)" || not_interactive_status=$?
[[ "$not_interactive_status" -eq 2 ]] || fail_test "a non-interactive run did not exit 2"
assert_contains "$not_interactive_output" 'interactive terminal'

# Missing prerequisites stop with the install command.
mac_prereq_output="$(in_bootstrap 'OSTYPE=darwin25; xcode-select() { return 1; }; bootstrap_check_prerequisites' 2>&1 || true)"
assert_contains "$mac_prereq_output" 'xcode-select --install'
apt_prereq_output="$(in_bootstrap '
  OSTYPE=linux-gnu
  command() { [[ "$2" == apt-get ]] && return 0; [[ "$2" == git ]] && return 1; builtin command "$@"; }
  bootstrap_check_prerequisites' 2>&1 || true)"
assert_contains "$apt_prereq_output" 'sudo apt-get update && sudo apt-get install -y git'
dnf_prereq_output="$(in_bootstrap '
  OSTYPE=linux-gnu
  command() { [[ "$2" == apt-get || "$2" == git ]] && return 1; builtin command "$@"; }
  bootstrap_check_prerequisites' 2>&1 || true)"
assert_contains "$dnf_prereq_output" 'sudo dnf install -y git'
in_bootstrap 'OSTYPE=linux-gnu; bootstrap_check_prerequisites' || fail_test "installed Git was reported missing"

# SSH hosts are tried in order and the first that reads the repository wins;
# without one, a public repository is cloned read-only over HTTPS.
ssh_output="$(in_bootstrap '
  bootstrap_can_read() { printf "tried %s\n" "$1"; [[ "$1" == git@github.com:* ]]; }
  bootstrap_choose_url; printf "url %s\n" "$BOOTSTRAP_URL"')"
assert_contains "$ssh_output" $'tried git@github-personal:ghostnet-labs/supernova.git\ntried git@github.com:ghostnet-labs/supernova.git\nurl git@github.com:ghostnet-labs/supernova.git'
https_output="$(in_bootstrap '
  bootstrap_can_read() { [[ "$1" == https://* ]]; }
  bootstrap_choose_url; printf "url %s\n" "$BOOTSTRAP_URL"')"
assert_contains "$https_output" 'cloning read-only over HTTPS'
assert_contains "$https_output" 'url https://github.com/ghostnet-labs/supernova.git'
private_status=0
private_output="$(in_bootstrap 'bootstrap_can_read() { return 1; }; bootstrap_choose_url' 2>&1)" || private_status=$?
[[ "$private_status" -ne 0 ]] || fail_test "an unreadable repository unexpectedly passed"
assert_contains "$private_output" 'https://github.com/settings/keys'

# A fork names its own owner and repository, and the default checkout follows it.
fork_output="$(HOME="$TMP_ROOT/fork-home" BOOTSTRAP_OWNER=someone BOOTSTRAP_REPOSITORY=dots \
  in_bootstrap 'printf "%s|%s|%s\n" "$(bootstrap_ssh_url github.com)" "$(bootstrap_https_url)" "$BOOTSTRAP_DESTINATION"')"
[[ "$fork_output" == "git@github.com:someone/dots.git|https://github.com/someone/dots.git|$TMP_ROOT/fork-home/dev/dots" ]] ||
  fail_test "fork owner and repository were not used: $fork_output"

# A fresh clone goes to the destination; an existing checkout is reused
# without touching the network; a failed clone reports the URL.
clone_root="$TMP_ROOT/clones"
fresh_output="$(BOOTSTRAP_DESTINATION="$clone_root/fresh" in_bootstrap '
  bootstrap_can_read() { return 0; }
  git() { printf "git %s\n" "$*"; }
  bootstrap_clone')"
assert_contains "$fresh_output" "git clone git@github-personal:ghostnet-labs/supernova.git $clone_root/fresh"
mkdir -p "$clone_root/existing"
touch "$clone_root/existing/setup.sh"
reuse_output="$(BOOTSTRAP_DESTINATION="$clone_root/existing" in_bootstrap '
  git() { printf "UNEXPECTED_GIT\n"; }
  bootstrap_clone')"
assert_contains "$reuse_output" 'Using the existing checkout'
assert_not_contains "$reuse_output" 'UNEXPECTED_GIT'
failed_clone_status=0
failed_clone_output="$(BOOTSTRAP_DESTINATION="$clone_root/failed" in_bootstrap '
  bootstrap_can_read() { return 0; }
  git() { return 128; }
  bootstrap_clone' 2>&1)" || failed_clone_status=$?
[[ "$failed_clone_status" -ne 0 ]] || fail_test "a failed clone unexpectedly passed"
assert_contains "$failed_clone_output" "Could not clone git@github-personal:ghostnet-labs/supernova.git"

# Scope selection asks for the work overlay checkout, discovers its jobs,
# suggests a job only when there is exactly one, and rejects bad names.
scope_overlay="$TMP_ROOT/scope-overlay"
mkdir -p "$scope_overlay/acme/bin-acme" "$scope_overlay/zeta/bin-zeta" "$scope_overlay/notes"
# bootstrap reports the overlay as cd and pwd resolve it, without a doubled slash
# from a TMPDIR that ends in one (as on macOS).
scope_overlay="$(cd -- "$scope_overlay" && pwd)"
show_args='printf "\nargs %s\n" "${BOOTSTRAP_SETUP_ARGS[*]}"'
personal_scope="$(in_bootstrap "bootstrap_select_scope <<<1; $show_args")"
assert_contains "$personal_scope" 'args --personal'
work_scope="$(in_bootstrap 'bootstrap_select_scope <<< "x
2
$2
$1

.bad
zeta
"; '"$show_args" "$scope_overlay" "$TMP_ROOT/missing-overlay" 2>&1)"
assert_contains "$work_scope" "Not a directory: $TMP_ROOT/missing-overlay"
assert_contains "$work_scope" 'Overlay work jobs: acme zeta'
assert_not_contains "$work_scope" 'Work job ['
assert_contains "$work_scope" 'Job names start'
assert_contains "$work_scope" "args --work --job zeta --work-root $scope_overlay"
single_overlay="$TMP_ROOT/single-overlay"
mkdir -p "$single_overlay/acme/bin-acme"
single_overlay="$(cd -- "$single_overlay" && pwd)"
single_scope="$(in_bootstrap 'bootstrap_select_scope <<< "2
$1
"; '"$show_args" "$single_overlay")"
assert_contains "$single_scope" 'Work job [acme]: '
assert_contains "$single_scope" "args --work --job acme --work-root $single_overlay"
in_bootstrap 'bootstrap_select_scope <<< "2"' >/dev/null && fail_test "end of input while choosing a scope did not stop"

# A Git URL overlay is cloned next to the checkout, or reused when already there.
url_root="$TMP_ROOT/url-root"
mkdir -p "$url_root/existing-overlay/.git"
url_reuse="$(BOOTSTRAP_DESTINATION="$url_root/supernova" in_bootstrap '
  git() { printf "UNEXPECTED_GIT\n"; }
  bootstrap_prepare_work_root git@example.com:me/existing-overlay.git')"
[[ "$url_reuse" == "$(cd -- "$url_root/existing-overlay" && pwd)" ]] || fail_test "an existing overlay clone was not reused: $url_reuse"
url_clone="$(BOOTSTRAP_DESTINATION="$url_root/supernova" in_bootstrap '
  git() { [[ "$1" != ls-remote ]] || return 0; printf "git %s\n" "$*" >&2; mkdir -p "$3"; }
  bootstrap_prepare_work_root https://example.com/me/new-overlay.git' 2>&1)"
assert_contains "$url_clone" "git clone https://example.com/me/new-overlay.git $url_root/new-overlay"

# A private overlay on a new computer: setup installs gh, a sign-in follows, and
# the clone uses HTTPS whatever address was given. An existing gh skips setup.
private_checkout="$TMP_ROOT/private/supernova"
mkdir -p "$private_checkout/dotfiles/.bin"
printf '#!/bin/sh\necho "setup $*"\ntouch "%s/gh-installed"\n' "$TMP_ROOT/private" >"$private_checkout/setup.sh"
printf '#!/bin/sh\n[ -e "%s/gh-installed" ] || exit 127\necho "gh $*"\n[ "$2" != setup-git ] || touch "%s/signed-in"\n' \
  "$TMP_ROOT/private" "$TMP_ROOT/private" >"$private_checkout/dotfiles/.bin/gh"
chmod +x "$private_checkout/setup.sh" "$private_checkout/dotfiles/.bin/gh"
clone_private() {
  BOOTSTRAP_DESTINATION="$private_checkout" in_bootstrap '
    signed_in="$2"
    git() {
      if [[ "$1" == ls-remote ]]; then [[ -e "$signed_in" ]]; return; fi
      printf "git %s\n" "$*"; mkdir -p "$3"
    }
    bootstrap_prepare_work_root "$1"' "$1" "$TMP_ROOT/private/signed-in" 2>&1
}
private_clone="$(clone_private git@github.com:me/private-overlay.git)"
assert_contains "$private_clone" $'setup --fix --personal\ngh auth login --hostname github.com --git-protocol https --web\ngh auth setup-git --hostname github.com'
assert_contains "$private_clone" "git clone https://github.com/me/private-overlay.git $TMP_ROOT/private/private-overlay"
rm -rf "$TMP_ROOT/private/signed-in" "$TMP_ROOT/private/private-overlay"
private_clone="$(clone_private git@github-personal:me/private-overlay.git)"
assert_not_contains "$private_clone" 'setup --fix'
assert_contains "$private_clone" "git clone https://github.com/me/private-overlay.git"

# Setup gets the chosen scope; a failure prints the exact rerun command.
setup_checkout="$TMP_ROOT/setup-run"
mkdir "$setup_checkout"
printf '#!/bin/sh\nprintf "setup %%s\\n" "$*"\nexit "${FAKE_SETUP_STATUS:-0}"\n' >"$setup_checkout/setup.sh"
chmod +x "$setup_checkout/setup.sh"
setup_output="$(BOOTSTRAP_DESTINATION="$setup_checkout" in_bootstrap '
  BOOTSTRAP_SETUP_ARGS=(--work --job acme --work-root /overlay); bootstrap_run_setup')"
assert_contains "$setup_output" 'setup --fix --work --job acme --work-root /overlay'
assert_contains "$setup_output" 'Open a new terminal window'
setup_failure_status=0
setup_failure_output="$(BOOTSTRAP_DESTINATION="$setup_checkout" FAKE_SETUP_STATUS=7 in_bootstrap '
  BOOTSTRAP_SETUP_ARGS=(--personal); bootstrap_run_setup' 2>&1)" || setup_failure_status=$?
[[ "$setup_failure_status" -ne 0 ]] || fail_test "a setup failure unexpectedly passed"
assert_contains "$setup_failure_output" "Rerun it with: cd $setup_checkout && ./setup.sh --fix --personal"

# A GitHub sign-in is offered until the answer is no, so that a work computer can
# have a personal and a work account.
sign_in_checkout="$TMP_ROOT/sign-in"
mkdir -p "$sign_in_checkout/dotfiles/.bin"
offer_sign_in() {
  BOOTSTRAP_DESTINATION="$sign_in_checkout" in_bootstrap 'bootstrap_offer_sign_in <<<"$1"' "$1" 2>&1
}
[[ -z "$(offer_sign_in y)" ]] || fail_test "a sign-in was offered by a checkout without its gh"
printf '%s\n' '#!/bin/sh' "accounts='$TMP_ROOT/accounts'" 'case "$1 $2" in' \
  '--active-account*) tail -n 1 "$accounts" 2>/dev/null ;;' \
  '"auth login") [ -z "${FAKE_LOGIN_FAILS:-}" ] || exit 1; echo "account$(($(cat "$accounts" 2>/dev/null | wc -l) + 1))" >>"$accounts" ;;' \
  'esac' >"$sign_in_checkout/dotfiles/.bin/gh"
chmod +x "$sign_in_checkout/dotfiles/.bin/gh"
sign_in_output="$(offer_sign_in "")" || fail_test "declining a sign-in failed"
assert_contains "$sign_in_output" 'Sign in to GitHub? [y/N]'
assert_contains "$sign_in_output" 'Skipped. To sign in later, run: gh auth login'
sign_in_output="$(FAKE_LOGIN_FAILS=1 offer_sign_in y)" && fail_test "a failed sign-in passed"
assert_contains "$sign_in_output" 'Try again with: gh auth login'
sign_in_output="$(offer_sign_in $'y\ny\nn')" || fail_test "two sign-ins were reported as failed"
assert_contains "$sign_in_output" 'Signed in as account1. Add another account? [y/N]'
assert_contains "$sign_in_output" 'Signed in as account2. Add another account? [y/N]'
assert_not_contains "$sign_in_output" 'Skipped'

# Commits need a name and an email. The GitHub account suggests both, with the
# address GitHub gives out instead of the real one, and Enter takes them.
identity_home="$TMP_ROOT/identity-home"
mkdir -p "$identity_home"
printf '#!/bin/sh\n[ -e "%s/accounts" ] && [ "$1 $2" = "api user" ] && printf "Me Myself\\n12+me@users.noreply.github.com\\n"\n' \
  "$TMP_ROOT" >"$sign_in_checkout/dotfiles/.bin/gh"
offer_identity() {
  HOME="$identity_home" XDG_CONFIG_HOME="$identity_home/.config" GIT_CONFIG_NOSYSTEM=1 BOOTSTRAP_DESTINATION="$sign_in_checkout" \
    in_bootstrap 'cd /; bootstrap_offer_identity <<<"$1"' "$1" 2>&1
}
identity() { HOME="$identity_home" git config --global --get-regexp '^user\.' | tr '\n' ' '; }
identity_output="$(offer_identity $'\n')" || fail_test "accepting the suggested identity failed"
assert_contains "$identity_output" 'Name for your commits [Me Myself]: '
assert_contains "$identity_output" 'Email for your commits [12+me@users.noreply.github.com]: '
assert_equals "$(identity)" 'user.name Me Myself user.email 12+me@users.noreply.github.com '
[[ -z "$(offer_identity $'\n')" ]] || fail_test "an identity was asked for where Git has one"
rm "$identity_home/.gitconfig" "$TMP_ROOT/accounts"
# gh prints GitHub's error where the answer would be.
printf '#!/bin/sh\necho "{"; echo "  \\"message\\": \\"Bad credentials\\"}"; exit 1\n' >"$sign_in_checkout/dotfiles/.bin/gh"
identity_output="$(offer_identity $'Someone\nsomeone@localhost')" || fail_test "typing an identity failed"
assert_contains "$identity_output" 'Name for your commits: '
assert_contains "$identity_output" 'Email for your commits: '
assert_equals "$(identity)" 'user.name Someone user.email someone@localhost '
rm "$identity_home/.gitconfig"
identity_output="$(offer_identity $'\n')" || fail_test "skipping the identity failed"
assert_contains "$identity_output" 'Skipped. Git asks for both at your first commit.'
[[ ! -e "$identity_home/.gitconfig" ]] || fail_test "a skipped identity was saved"

# Nightly updates are offered once, where the checkout has the updater and it
# isn't on yet. Only a yes turns it on, and a failure says how to retry.
updates_home="$TMP_ROOT/updates-home"
updates_checkout="$TMP_ROOT/updates-checkout"
mkdir -p "$updates_home" "$updates_checkout/dotfiles/.bin"
offer_updates() {
  HOME="$updates_home" XDG_CONFIG_HOME="$updates_home/.config" BOOTSTRAP_DESTINATION="$updates_checkout" \
    in_bootstrap 'OSTYPE="$2"; bootstrap_offer_updates <<<"$1"' "$@" 2>&1
}
[[ -z "$(offer_updates y darwin25)" ]] || fail_test "updates were offered by a checkout without the updater"
printf '#!/bin/sh\nprintf "updater %%s\\n" "$*"\nexit "${FAKE_UPDATER_STATUS:-0}"\n' >"$updates_checkout/dotfiles/.bin/supernova-update"
chmod +x "$updates_checkout/dotfiles/.bin/supernova-update"
for answer in "" n; do
  updates_output="$(offer_updates "$answer" linux-gnu)" || fail_test "declining updates failed"
  assert_contains "$updates_output" 'Keep this computer updated? [y/N]'
  assert_contains "$updates_output" 'Skipped. To turn it on later, run: supernova-update --install'
  assert_not_contains "$updates_output" 'updater --install'
  assert_not_contains "$updates_output" 'Mac apps'
done
updates_output="$(offer_updates y darwin25)" || fail_test "turning updates on was reported as failed"
assert_contains "$updates_output" 'updater --install'
assert_contains "$updates_output" 'also installs the Mac apps'
updates_output="$(FAKE_UPDATER_STATUS=1 offer_updates y darwin25)" && fail_test "a failure to turn updates on passed"
assert_contains "$updates_output" 'Try again with: supernova-update --install'
for installed in Library/LaunchAgents/local.supernova-update.plist .config/systemd/user/supernova-update.timer; do
  mkdir -p "$updates_home/${installed%/*}"
  touch "$updates_home/$installed"
  [[ -z "$(offer_updates y darwin25)" ]] || fail_test "updates were offered where $installed turns them on already"
  rm "$updates_home/$installed"
done
# supernova-update writes those two files under the names checked here.
grep -qF 'label="local.supernova-update"' "$REPO_DIR/dotfiles/.bin/supernova-update" &&
  grep -qF '"$units_dir/supernova-update.timer"' "$REPO_DIR/dotfiles/.bin/supernova-update" ||
  fail_test "supernova-update no longer uses the file names bootstrap looks for"

# When turning updates on fails, orchy is still offered, but the failure counts.
extras_status=0
extras_output="$(in_bootstrap '
  bootstrap_offer_sign_in() { echo "offer sign-in"; }
  bootstrap_offer_identity() { echo "offer identity"; }
  bootstrap_offer_updates() { echo "offer updates"; return 1; }
  bootstrap_offer_orchy() { echo "offer orchy"; }
  bootstrap_offer_extras')" || extras_status=$?
assert_equals "$extras_output" $'offer sign-in\noffer identity\noffer updates\noffer orchy'
assert_equals "$extras_status" 1

# orchy is offered once, only on a Mac that can run it and doesn't have it.
# Only a yes downloads it, and a failed install says how to retry.
orchy_home="$TMP_ROOT/orchy-home"
mkdir "$orchy_home"
offer_orchy() {
  HOME="$orchy_home" in_bootstrap '
    OSTYPE="$2"; arch="$3"; macos="$4"
    uname() { printf "%s\n" "$arch"; }
    sw_vers() { printf "%s\n" "$macos"; }
    curl() { printf "printf \"installer ran\\n\"; exit %s\n" "${FAKE_ORCHY_STATUS:-0}"; return "${FAKE_CURL_STATUS:-0}"; }
    export -f curl
    bootstrap_offer_orchy <<<"$1"' "$@" 2>&1
}
for answer in "" n; do
  orchy_output="$(offer_orchy "$answer" darwin25 arm64 14.0)" || fail_test "declining orchy failed"
  assert_contains "$orchy_output" 'Install orchy? [y/N]'
  assert_contains "$orchy_output" 'Skipped. To install it later, run: curl -fsSL https://raw.githubusercontent.com/ghostnet-labs/orchy/main/bootstrap.sh | bash'
  assert_not_contains "$orchy_output" 'installer ran'
done
orchy_output="$(offer_orchy y darwin25 arm64 27.0)" || fail_test "a good orchy install was reported as failed"
assert_contains "$orchy_output" 'installer ran'
orchy_output="$(FAKE_ORCHY_STATUS=1 offer_orchy y darwin25 arm64 27.0)" && fail_test "a failed orchy install passed"
assert_contains "$orchy_output" 'Try again with: curl'
orchy_output="$(FAKE_CURL_STATUS=22 offer_orchy y darwin25 arm64 27.0)" && fail_test "a failed orchy download passed"
assert_contains "$orchy_output" 'orchy was not installed'
for unsupported in "linux-gnu aarch64 0" "darwin25 x86_64 15.0" "darwin22 arm64 13.6"; do
  read -r os arch macos <<<"$unsupported"
  [[ -z "$(offer_orchy y "$os" "$arch" "$macos")" ]] || fail_test "orchy was offered on $unsupported"
done
mkdir -p "$orchy_home/.local/bin"
touch "$orchy_home/.local/bin/orchy"
chmod +x "$orchy_home/.local/bin/orchy"
[[ -z "$(offer_orchy y darwin25 arm64 27.0)" ]] || fail_test "orchy was offered where it is already installed"

printf '[PASS] bootstrap regression checks\n'
