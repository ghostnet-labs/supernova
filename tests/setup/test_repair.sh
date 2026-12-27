#!/usr/bin/env bash
# setup-test: Repair module
# setup-test-scope: work
# Regression checks for the internal repair module; no live repairs.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
REPAIR="$REPO_DIR/setup/repair.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/setup-repair-test.XXXXXX")"

cleanup_test() {
  rm -rf -- "$TMP_ROOT"
}
trap cleanup_test EXIT INT TERM

source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/assert.sh"

file_mode() {
  if [[ "$(uname -s)" == Darwin ]]; then
    stat -f '%Lp' "$1"
  else
    stat -c '%a' "$1"
  fi
}

assert_in_order() {
  [[ "$1" == *"$2"*"$3"* ]] || fail_test "expected '$2' before '$3'"
}

# Internal modules do not parse arguments or produce standalone reports.
direct_output="$(/bin/bash "$REPAIR" --help --dependencies-only --upgrade)"
[[ -z "$direct_output" ]] || fail_test "repair module produced standalone output"
if grep -Eq -- '--dependencies-only|--upgrade|show_help\(\)|parse_args\(\)' "$REPAIR"; then
  fail_test "obsolete repair CLI remains in the module"
fi

sudo_output="$(DRY_RUN=false /bin/bash -c '
  source "$1"
  DRY_RUN=false
  setup_status_clear() { printf "clear\n"; }
  sudo() { printf "sudo %s\n" "$*"; }
  run_spinner() { printf "spinner %s\n" "$1"; }
  run_sudo_spinner "msg" true
' _ "$REPAIR")"
assert_in_order "$sudo_output" clear "sudo -v"

# Homebrew's installer can't ask for the password, so setup asks right before it,
# and without one says so instead of starting it.
homebrew_install() {
  FAKE_SUDO="$1" /bin/bash -c '
    source "$1"
    DRY_RUN=false
    PLATFORM=macos
    activate_brew() { [[ -n "${installed:-}" ]]; }
    setup_status_clear() { :; }
    sudo() { printf "sudo %s\n" "$*"; return "$FAKE_SUDO"; }
    run_spinner() { installed=1; printf "spinner %s\n" "$1"; }
    install_package_manager
  ' _ "$REPAIR" 2>&1
}
assert_in_order "$(homebrew_install 0)" 'sudo -v' 'spinner Installing Homebrew'
no_password_output="$(homebrew_install 1)" && fail_test "Homebrew counted as installed without a password"
assert_contains "$no_password_output" 'Homebrew needs your password'
assert_not_contains "$no_password_output" 'spinner Installing Homebrew'

# sudo forgets the password after five minutes, and Apple's tools can take longer, so
# it is asked to keep it for as long as the installer runs. This one waits to see that.
mkdir -p "$TMP_ROOT/slow"
printf '%s\n' '#!/bin/bash' "echo \"\$*\" >>'$TMP_ROOT/slow/log'" >"$TMP_ROOT/slow/sudo"
printf '%s\n' '#!/bin/bash' 'exec /bin/sleep 0.05' >"$TMP_ROOT/slow/sleep"
printf '%s\n' '#!/bin/bash' "printf '%s\n' 'for _ in {1..100}; do [[ \$(grep -c -e \"-n -v\" \"$TMP_ROOT/slow/log\") -lt 3 ]] || exit 0; /bin/sleep 0.05; done; exit 1'" >"$TMP_ROOT/slow/curl"
chmod +x "$TMP_ROOT/slow/"*
PATH="$TMP_ROOT/slow:$PATH" /bin/bash -c '
  source "$1"
  DRY_RUN=false
  PLATFORM=macos
  tried=""
  activate_brew() { [[ -n "$tried" ]] || { tried=1; return 1; }; }
  install_package_manager
' _ "$REPAIR" >"$TMP_ROOT/slow/output" 2>&1 || fail_test "the password was not kept: $(<"$TMP_ROOT/slow/output")"

# With nobody there to type a password, sudo and chsh must fail, not wait.
unattended_output="$(HOME="$TMP_ROOT" SETUP_REPAIR_UNATTENDED=true /bin/bash -c '
  source "$1"
  DRY_RUN=false
  PLATFORM=macos
  sudo() { printf "sudo %s\n" "$*"; [[ "$1" != -n ]]; }
  chsh() { printf "unexpected chsh\n"; }
  setup_account_login_shell() { printf "/bin/other\n"; }
  grep() { return 0; }
  run_sudo_spinner "msg" true || printf "sudo refused: %s\n" "$LAST_SPINNER_FAILURE_OUTPUT"
  configure_zsh_shell
' _ "$REPAIR" 2>&1)"
assert_contains "$unattended_output" $'sudo -n -v\nsudo refused: sudo needs your password'
assert_contains "$unattended_output" 'Changing the login shell needs your password'
assert_not_contains "$unattended_output" 'unexpected chsh'

dispatch_output="$(HOME="$TMP_ROOT" SETUP_LOCAL_ENV_FILE="$TMP_ROOT/env.zsh" /bin/bash -c '
  source "$1"
  detect_platform() { PLATFORM=ubuntu; }
  initialize_configuration() { :; }
  validate_repo_sources() { :; }
  acquire_install_lock() { :; }
  cleanup() { trap - EXIT INT TERM; }
  setup_status_start() { :; }
  verify_dependencies() { printf "verify\n"; }
  prepare_codex_yq() { printf "yq\n"; }
  sync_codex_config() { printf "codex\n"; }
  create_work_dir() { printf "work\n"; }
  ensure_managed_path_dirs() { printf "paths\n"; }
  write_local_env_config() { printf "metadata\n"; }
  symlink_setup() { printf "home-links\n"; }
  install_configs() { printf "config-links\n"; }
  remove_leftover_links() { printf "leftover-links\n"; }
  configure_git_hooks() { printf "hooks\n"; }
  configure_zsh_shell() { printf "shell\n"; }
  install_fzf_tab() { printf "fzf\n"; }
  install_apps() { printf "apps\n"; }
  configure_rectangle() { printf "rectangle\n"; }
  install_fonts_linux() { printf "fonts\n"; }
  setup_repair_apply true acme codex metadata links hooks work paths shell fzf platform
' _ "$REPAIR")"
assert_in_order "$dispatch_output" verify yq
assert_in_order "$dispatch_output" yq codex
assert_in_order "$dispatch_output" codex work
assert_in_order "$dispatch_output" work paths
assert_in_order "$dispatch_output" paths metadata
assert_in_order "$dispatch_output" metadata home-links
assert_in_order "$dispatch_output" home-links config-links
assert_in_order "$dispatch_output" config-links leftover-links
assert_in_order "$dispatch_output" leftover-links hooks
assert_in_order "$dispatch_output" hooks shell
assert_in_order "$dispatch_output" shell fzf
assert_in_order "$dispatch_output" fzf apps
assert_in_order "$dispatch_output" apps rectangle
assert_in_order "$dispatch_output" rectangle fonts

# An installed formula whose command lacks what the shell needs is upgraded,
# not left in place: fzf without --zsh, Atuin without --disable-ai.
upgrade_root="$TMP_ROOT/upgrade"
mkdir -p "$upgrade_root/prefix/bin"
printf '%s\n' '#!/bin/sh' 'case "$1" in' \
  "list) printf 'fzf\\natuin\\njq\\n' ;;" \
  "--prefix) printf '%s\\n' \"\$UPGRADE_PREFIX\" ;;" \
  "upgrade) printf '%s\\n' \"\$2\" >>\"\$UPGRADE_PREFIX/upgraded\"; printf '#!/bin/sh\\nexit 0\\n' >\"\$UPGRADE_PREFIX/bin/\$2\" ;;" \
  'esac' >"$upgrade_root/brew"
printf '#!/bin/sh\n[ "$1" = --version ] && echo "0.44.1 (debian)" && exit 0\n[ "$1" = --zsh ] && echo "unknown option: --zsh" >&2 && exit 2\nexit 0\n' >"$upgrade_root/prefix/bin/fzf"
printf '#!/bin/sh\n[ "$1" = --version ] && echo "atuin 18.2.0" && exit 0\nfor a; do [ "$a" = --disable-ai ] && exit 2; done\nexit 0\n' >"$upgrade_root/prefix/bin/atuin"
printf '#!/bin/sh\nexit 0\n' >"$upgrade_root/prefix/bin/jq"
chmod +x "$upgrade_root/brew" "$upgrade_root"/prefix/bin/*
upgrade_output="$(UPGRADE_PREFIX="$upgrade_root/prefix" PATH="$upgrade_root/prefix/bin:/usr/bin:/bin" /bin/bash -c '
  source "$1"
  test_brew="$2"
  activate_brew() { BREW_BIN="$test_brew"; SETUP_BREW_BIN="$test_brew"; }
  setup_resolve_brew() { SETUP_BREW_BIN="$test_brew"; }
  run_spinner() { printf "%s\n" "$1"; shift; "$@"; }
  pass() { printf "PASS %s\n" "$1"; }
  SETUP_BREW_PACKAGES=(fzf atuin jq)
  install_packages
' _ "$REPAIR" "$upgrade_root/brew" 2>&1)" || fail_test "package stage failed: $upgrade_output"
assert_contains "$upgrade_output" "Upgrading fzf: fzf 0.44.1 is too old; the shell's key bindings need fzf --zsh (0.48.0 or newer)"
assert_contains "$upgrade_output" "Upgrading atuin: atuin 18.2.0 is too old; the shell's history search needs atuin init zsh --disable-ai"
assert_contains "$upgrade_output" "fzf upgraded"
assert_contains "$upgrade_output" "atuin upgraded"
[[ "$(cat "$upgrade_root/prefix/upgraded")" == $'fzf\natuin' ]] || fail_test "expected only fzf and atuin to be upgraded"

# A formula that links a missing library is reinstalled, and built from source
# when its Homebrew bottle still links the old library.
relink_root="$TMP_ROOT/relink"
mkdir -p "$relink_root"
printf '%s\n' '#!/bin/sh' 'case "$1" in' \
  "list) printf 'eza\\njq\\n' ;;" \
  "--prefix) printf '%s\\n' \"\$RELINK_ROOT\" ;;" \
  "linkage) for f in eza jq; do printf '==> Checking %s linkage\\n' \"\$f\"; [ -e \"\$RELINK_ROOT/fixed-\$f\" ] || printf 'Missing libraries:\\n  /opt/homebrew/opt/llhttp/lib/libllhttp.9.4.dylib\\n'; done ;;" \
  "reinstall) printf '%s\\n' \"\$*\" >>\"\$RELINK_ROOT/log\"; if [ \"\$2\" = --build-from-source ]; then touch \"\$RELINK_ROOT/fixed-\$3\"; elif [ \"\$2\" = jq ]; then touch \"\$RELINK_ROOT/fixed-jq\"; fi ;;" \
  'esac' >"$relink_root/brew"
chmod +x "$relink_root/brew"
relink_output="$(RELINK_ROOT="$relink_root" PATH="/usr/bin:/bin" /bin/bash -c '
  source "$1"
  test_brew="$2"
  activate_brew() { BREW_BIN="$test_brew"; SETUP_BREW_BIN="$test_brew"; }
  setup_resolve_brew() { SETUP_BREW_BIN="$test_brew"; }
  run_spinner() { printf "%s\n" "$1"; shift; "$@"; }
  pass() { printf "PASS %s\n" "$1"; }
  SETUP_BREW_PACKAGES=(eza jq)
  install_packages
' _ "$REPAIR" "$relink_root/brew" 2>&1)" || fail_test "relink stage failed: $relink_output"
assert_contains "$relink_output" "PASS eza built from source"
assert_contains "$relink_output" "PASS jq reinstalled"
[[ "$(cat "$relink_root/log")" == $'reinstall eza\nreinstall --build-from-source eza\nreinstall jq' ]] ||
  fail_test "unexpected reinstalls: $(cat "$relink_root/log")"

# The hooks repair sets core.hooksPath in the checkout, previews in dry-run
# mode, and is a no-op once configured.
hooks_repo="$TMP_ROOT/hooks-repo"
mkdir -p "$hooks_repo/setup"
cp "$REPO_DIR"/setup/*.sh "$hooks_repo/setup/"
git -C "$hooks_repo" init -q
hooks_output="$(/bin/bash -c '
  source "$1"
  SETUP_REPAIR_COMPACT=false
  DRY_RUN=true
  configure_git_hooks
  DRY_RUN=false
  configure_git_hooks
  configure_git_hooks
' _ "$hooks_repo/setup/repair.sh" 2>&1)" || fail_test "Git hooks repair failed: $hooks_output"
[[ "$(git -C "$hooks_repo" config --local --get core.hooksPath)" == .githooks ]] ||
  fail_test "Git hooks repair did not set core.hooksPath"
assert_contains "$hooks_output" "Would: Set core.hooksPath to .githooks"
assert_contains "$hooks_output" "Git hooks already use .githooks"

# A missing ~/.gitconfig is created; an existing one is left untouched.
gitconfig_home="$TMP_ROOT/gitconfig-home"
mkdir -p "$gitconfig_home"
HOME="$gitconfig_home" /bin/bash -c 'source "$1"; ensure_local_gitconfig' _ "$REPAIR" >/dev/null 2>&1 ||
  fail_test "ensure_local_gitconfig failed"
[[ -f "$gitconfig_home/.gitconfig" ]] || fail_test "ensure_local_gitconfig did not create ~/.gitconfig"
printf '[user]\n\tname = kept\n' >"$gitconfig_home/.gitconfig"
HOME="$gitconfig_home" /bin/bash -c 'source "$1"; ensure_local_gitconfig' _ "$REPAIR" >/dev/null 2>&1 ||
  fail_test "ensure_local_gitconfig failed on an existing file"
[[ "$(<"$gitconfig_home/.gitconfig")" == *"name = kept"* ]] || fail_test "ensure_local_gitconfig replaced ~/.gitconfig"

dependency_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  detect_platform() { PLATFORM=ubuntu; }
  initialize_configuration() { :; }
  validate_repo_sources() { :; }
  acquire_install_lock() { :; }
  cleanup() { trap - EXIT INT TERM; }
  setup_status_start() { :; }
  run_dependency_stages() { printf "provision\nverify\n"; }
  verify_dependencies() { printf "unexpected standalone verification\n"; return 1; }
  setup_repair_apply false "" dependencies
' _ "$REPAIR")"
assert_contains "$dependency_output" $'provision\nverify'
assert_not_contains "$dependency_output" "unexpected standalone verification"

macos_shells="$TMP_ROOT/macos-shells"
printf '/bin/zsh\n' >"$macos_shells"
macos_shell_output="$(HOME="$TMP_ROOT" SETUP_SHELLS_FILE="$macos_shells" \
  SETUP_ACCOUNT_SHELL_OVERRIDE=/bin/zsh /bin/bash -c '
  source "$1"
  PLATFORM=macos
  DRY_RUN=false
  activate_brew() { printf "unexpected brew activation\n"; return 1; }
  run_sudo_spinner() { printf "unexpected sudo\n"; return 1; }
  header() { :; }
  info() { printf "info: %s\n" "$1"; }
  configure_zsh_shell
' _ "$REPAIR")"
assert_contains "$macos_shell_output" "info: zsh is already the default shell"
assert_not_contains "$macos_shell_output" "unexpected brew activation"
assert_not_contains "$macos_shell_output" "unexpected sudo"

macos_chsh_output="$(HOME="$TMP_ROOT" SETUP_SHELLS_FILE="$macos_shells" \
  SETUP_ACCOUNT_SHELL_OVERRIDE=/opt/homebrew/bin/zsh /bin/bash -c '
  source "$1"
  PLATFORM=macos
  DRY_RUN=false
  setup_status_action() { printf "action: %s\n" "$1"; }
  chsh() { printf "foreground chsh: %s\n" "$*"; }
  header() { :; }
  pass() { printf "pass: %s\n" "$1"; }
  fail() { printf "failure: %s\n" "$1"; FAILED_TASKS+=("$1"); }
  configure_zsh_shell
' _ "$REPAIR")"
assert_contains "$macos_chsh_output" "action: Change default shell to /bin/zsh"
assert_contains "$macos_chsh_output" "typed characters will not be displayed"
assert_contains "$macos_chsh_output" "foreground chsh: -s /bin/zsh"

linuxbrew_prefix="$TMP_ROOT/linuxbrew"
linux_shells="$TMP_ROOT/linux-shells"
mkdir -p "$linuxbrew_prefix/bin"
printf '#!/bin/sh\nexit 0\n' >"$linuxbrew_prefix/bin/zsh"
chmod +x "$linuxbrew_prefix/bin/zsh"
: >"$linux_shells"
linux_shell_output="$(HOME="$TMP_ROOT" TEST_BREW_PREFIX="$linuxbrew_prefix" \
  SETUP_SHELLS_FILE="$linux_shells" SETUP_ACCOUNT_SHELL_OVERRIDE="$linuxbrew_prefix/bin/zsh" /bin/bash -c '
  source "$1"
  PLATFORM=ubuntu
  DRY_RUN=false
  activate_brew() { BREW_BIN=brew_fixture; }
  brew_fixture() { [[ "$1" == --prefix ]] && printf "%s\n" "$TEST_BREW_PREFIX"; }
  run_sudo_spinner() { printf "sudo: %s\n" "$1"; }
  header() { :; }
  info() { printf "info: %s\n" "$1"; }
  pass() { printf "pass: %s\n" "$1"; }
  fail() { printf "failure: %s\n" "$1"; FAILED_TASKS+=("$1"); }
  configure_zsh_shell
' _ "$REPAIR")"
assert_contains "$linux_shell_output" "sudo: Adding $linuxbrew_prefix/bin/zsh to allowed shells"
assert_contains "$linux_shell_output" "pass: Shell added to $linux_shells"
assert_contains "$linux_shell_output" "info: zsh is already the default shell"

yq_upgrade_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  SETUP_CODEX_CONFIG_SOURCE=dotfiles/codex/config.toml
  SETUP_DIR=/managed/setup
  BREW_BIN=/managed/brew
  activate_brew() { :; }
  setup_reset_dependency_cache() { :; }
  setup_brew_package_installed() { [[ "$1" == yq ]]; }
  run_spinner() { shift; printf "command: %s\n" "$*"; }
  setup_codex_yq_supports_managed_toml() { printf "capability: %s\n" "$1"; }
  header() { :; }
  pass() { printf "pass: %s\n" "$1"; }
  warn() { printf "warning: %s\n" "$1"; }
  fail() { printf "failure: %s\n" "$1"; return 1; }
  prepare_codex_yq
' _ "$REPAIR")"
assert_contains "$yq_upgrade_output" "command: /managed/brew upgrade yq"
assert_contains "$yq_upgrade_output" "capability: /managed/setup/dotfiles/codex/config.toml"
assert_contains "$yq_upgrade_output" "pass: yq is ready for managed Codex TOML"
assert_not_contains "$yq_upgrade_output" "brew upgrade --"

yq_install_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  SETUP_CODEX_CONFIG_SOURCE=dotfiles/codex/config.toml
  SETUP_DIR=/managed/setup
  BREW_BIN=/managed/brew
  activate_brew() { :; }
  setup_reset_dependency_cache() { :; }
  setup_brew_package_installed() { return 1; }
  run_spinner() { shift; printf "command: %s\n" "$*"; }
  setup_codex_yq_supports_managed_toml() { :; }
  header() { :; }
  pass() { :; }
  warn() { :; }
  fail() { return 1; }
  prepare_codex_yq
' _ "$REPAIR")"
assert_contains "$yq_install_output" "command: /managed/brew install yq"

yq_offline_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  SETUP_CODEX_CONFIG_SOURCE=dotfiles/codex/config.toml
  SETUP_DIR=/managed/setup
  BREW_BIN=/managed/brew
  activate_brew() { :; }
  setup_reset_dependency_cache() { :; }
  setup_brew_package_installed() { :; }
  run_spinner() { return 1; }
  setup_codex_yq_supports_managed_toml() { :; }
  header() { :; }
  pass() { :; }
  warn() { printf "warning: %s\n" "$1"; }
  fail() { printf "failure: %s\n" "$1"; return 1; }
  prepare_codex_yq
' _ "$REPAIR")"
assert_contains "$yq_offline_output" "Homebrew could not upgrade yq"
assert_contains "$yq_offline_output" "active yq passed the managed Codex TOML check"
assert_not_contains "$yq_offline_output" "failure:"

rectangle_app="$TMP_ROOT/Rectangle.app"
mkdir -p "$rectangle_app"

run_rectangle_install() {
  TEST_RECTANGLE_BUNDLE_ID="$1" SETUP_RECTANGLE_APP_PATH="$rectangle_app" HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  PLATFORM=macos
  BREW_BIN=brew_fixture
  SETUP_PLUTIL_BIN=plutil_fixture
  SETUP_MACOS_APPS=(rectangle)
  brew_fixture() { [[ "$1 $2" == "list --cask" ]]; }
  plutil_fixture() { printf "%s\n" "$TEST_RECTANGLE_BUNDLE_ID"; }
  run_spinner() { shift; printf "command:"; printf " %s" "$@"; printf "\n"; }
  header() { :; }
  info() { :; }
  pass() { printf "pass: %s\n" "$1"; }
  warn() { :; }
  fail() { printf "failure: %s\n" "$1"; FAILED_TASKS+=("$1"); }
  install_apps
' _ "$REPAIR"
}

rectangle_takeover_output="$(run_rectangle_install com.knollsoft.Rectangle)"
assert_contains "$rectangle_takeover_output" "command: brew_fixture install --cask --force rectangle"
assert_contains "$rectangle_takeover_output" "pass: rectangle replaced with the Homebrew-managed app"

assert_not_contains "$(SETUP_SKIP=rectangle run_rectangle_install com.knollsoft.Rectangle)" "rectangle"

rectangle_refusal_status=0
rectangle_refusal_output="$(run_rectangle_install com.example.Impostor)" || rectangle_refusal_status=$?
[[ "$rectangle_refusal_status" -eq 1 ]] || fail_test "unexpected Rectangle identity returned $rectangle_refusal_status"
assert_contains "$rectangle_refusal_output" "not the expected Rectangle app (bundle com.example.Impostor)"
assert_contains "$rectangle_refusal_output" "refusing to overwrite it"
assert_not_contains "$rectangle_refusal_output" "install --cask --force rectangle"

# Apps get the approval through their downloads, before Homebrew installs them.
approve_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  BREW_BIN=brew_fixture
  brew_fixture() {
    printf "brew: %s\n" "$*" >&3
    case "$1" in fetch) return 1 ;; --cache) printf "%s\n" /cache/ghostty.dmg /cache/missing.dmg ;; esac
  }
  xattr() {
    if [[ "$1" == -w ]]; then printf "marked: %s %s\n" "$3" "$4" >&3; return 0; fi
    [[ "$3" != *missing* ]] && printf "0081;6a960fd3;Homebrew;ID\n"
  }
  install_approved_apps ghostty missing
' _ "$REPAIR" 3>&1)"
assert_equals "$approve_output" 'brew: fetch --cask ghostty missing
brew: --cache --cask ghostty missing
marked: 00c1;6a960fd3;Homebrew;ID /cache/ghostty.dmg
brew: install --cask ghostty missing'

# The apps that aren't there download while the commands install, without updating
# Homebrew next to them. Installing them waits for that, and an early end stops it.
mkdir "$TMP_ROOT/early"
printf '%s\n' '#!/bin/sh' 'case "$1" in' 'list) echo rectangle ;;' 'install) echo "$*" >>"$CALLS" ;;' \
  'fetch) echo "$*, no update: ${HOMEBREW_NO_AUTO_UPDATE:-0}" >>"$CALLS"' \
  '  [ -z "$HOMEBREW_NO_AUTO_UPDATE" ] || { echo $$ >"$CALLS.pid"; sleep "$DOWNLOADING"; }; echo downloaded >>"$CALLS" ;;' \
  'esac' >"$TMP_ROOT/early/brew"
chmod +x "$TMP_ROOT/early/brew"
early_downloads() {
  : >"$TMP_ROOT/early/calls"
  # A stand-in that is a file, or activate_brew looks for the real one.
  CALLS="$TMP_ROOT/early/calls" DOWNLOADING="$1" BREW="$TMP_ROOT/early/brew" SETUP_SKIP=obsidian \
    SETUP_INSTALL_LOCK_DIR="$TMP_ROOT/early/lock" HOME="$TMP_ROOT" /bin/bash -c '
    source "$1"
    PLATFORM=macos DRY_RUN=false WORK_ENV=true BREW_BIN="$BREW" SETUP_BREW_BIN="$BREW"
    SETUP_MACOS_APPS=(ghostty obsidian rectangle)
    unset HOMEBREW_NO_AUTO_UPDATE # GitHub sets it.
    trap cleanup EXIT
    start_app_downloads
    [[ "$BREW_BIN" == "$BREW" ]] || exit 1
    if ((DOWNLOADING > 9)); then sleep 1; else run_spinner "Installing" install_approved_apps ghostty; fi
  ' _ "$REPAIR" >/dev/null
  cat "$TMP_ROOT/early/calls"
}
assert_equals "$(early_downloads 1)" 'fetch --cask ghostty, no update: 1
downloaded
fetch --cask ghostty, no update: 0
downloaded
install --cask ghostty'
assert_equals "$(early_downloads 20)" 'fetch --cask ghostty, no update: 1'
! kill -0 "$(<"$TMP_ROOT/early/calls.pid")" 2>/dev/null || fail_test "a download outlived setup"

# An app that Apple hasn't checked loses the approval again, but not one whose
# answer from Apple comes late.
mkdir -p "$TMP_ROOT"/brew/Caskroom/{ghostty,obsidian}/1.0
for app in ghostty obsidian; do ln -s "/Applications/$app.app" "$TMP_ROOT/brew/Caskroom/$app/1.0/$app.app"; done
unapprove_output="$(TEST_BREW="$TMP_ROOT/brew" HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  BREW_BIN=brew_fixture
  brew_fixture() { printf "%s\n" "$TEST_BREW"; }
  asked=0
  codesign() { [[ "$*" != *obsidian* ]] && ((++asked > 1)); }
  sleep() { :; }
  xattr() {
    case "$1 $3" in -w*) printf "marked: %s %s\n" "$3" "${4##*/}" ;; *[*]*) return 1 ;; *) printf "01c1;6a960fd3;Homebrew;ID\n" ;; esac
  }
  warn() { printf "warning: %s\n" "$1"; }
  unapprove_unchecked_apps ghostty obsidian font-meslo
' _ "$REPAIR")"
assert_equals "$unapprove_output" "marked: 0181;6a960fd3;Homebrew;ID obsidian.app
warning: Apple didn't confirm that it checked obsidian, so macOS asks before it opens"

run_rectangle_configure() {
  TEST_PLATFORM="$1" TEST_RECTANGLE_RUNNING="$2" TEST_DEFAULTS_STATUS="$3" TEST_OPEN_STATUS="$4" HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  PLATFORM="$TEST_PLATFORM"
  defaults() { printf "defaults:"; printf " %s" "$@"; printf "\n"; return "$TEST_DEFAULTS_STATUS"; }
  pgrep() { [[ "$TEST_RECTANGLE_RUNNING" == true ]]; }
  open() { printf "open:"; printf " %s" "$@"; printf "\n"; return "$TEST_OPEN_STATUS"; }
  run_spinner() { shift; "$@"; }
  info() { printf "info: %s\n" "$1"; }
  pass() { printf "pass: %s\n" "$1"; }
  warn() { printf "warning: %s\n" "$1"; }
  fail() { printf "failure: %s\n" "$1"; FAILED_TASKS+=("$1"); }
  configure_rectangle
' _ "$REPAIR"
}

rectangle_configure_output="$(run_rectangle_configure macos false 0 0)"
assert_contains "$rectangle_configure_output" "defaults: write com.knollsoft.Rectangle alternateDefaultShortcuts -bool true"
assert_contains "$rectangle_configure_output" "defaults: write com.knollsoft.Rectangle launchOnLogin -bool true"
assert_contains "$rectangle_configure_output" "defaults: write com.knollsoft.Rectangle subsequentExecutionMode -int 1"
assert_contains "$rectangle_configure_output" "defaults: write com.knollsoft.Rectangle windowSnapping -int 2"
# macOS can't find a just-installed app by its name yet.
assert_contains "$rectangle_configure_output" "open: /Applications/Rectangle.app"
assert_contains "$rectangle_configure_output" "allow it under Accessibility"

assert_equals "$(SETUP_SKIP=rectangle run_rectangle_configure macos false 0 0)" ""

rectangle_running_output="$(run_rectangle_configure macos true 0 0)"
assert_contains "$rectangle_running_output" "Restart Rectangle to use its new settings"
assert_not_contains "$rectangle_running_output" "open:"

rectangle_guided_output="$(SETUP_PROGRESS_FILE=/dev/null run_rectangle_configure macos false 0 0)"
assert_not_contains "$rectangle_guided_output" "open:"

rectangle_open_failure_output="$(run_rectangle_configure macos false 0 1)"
assert_contains "$rectangle_open_failure_output" "warning: Rectangle could not be started"

rectangle_write_status=0
rectangle_write_output="$(run_rectangle_configure macos false 1 0)" || rectangle_write_status=$?
[[ "$rectangle_write_status" -eq 1 ]] || fail_test "failed Rectangle settings returned $rectangle_write_status"
assert_contains "$rectangle_write_output" "failure: Rectangle settings could not be applied"
assert_not_contains "$rectangle_write_output" "open:"

rectangle_linux_output="$(run_rectangle_configure linux false 0 0)"
assert_not_contains "$rectangle_linux_output" "defaults:"

warning_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  SETUP_SELECTED_DEPENDENCIES=("base|all|brew|jq|command|jq")
  activate_brew() { :; }
  setup_status_start() { :; }
  setup_check_dependency() {
    SETUP_DEPENDENCY_SEVERITY=warning
    SETUP_DEPENDENCY_FAILURE="command jq resolves outside Homebrew"
    return 1
  }
  warn() { printf "warning: %s\n" "$1"; }
  verify_dependencies
  [[ ${#FAILED_TASKS[@]} -eq 0 ]]
' _ "$REPAIR")"
assert_contains "$warning_output" "warning: command jq resolves outside Homebrew"

template_work="$TMP_ROOT/template-work"
mkdir -p "$template_work/bin-template"
printf 'export TOKEN=""\n' >"$template_work/env.zsh.example"
template_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  WORK_ENV=true
  JOB=template
  WORK_DIR="$2"
  WORK_BIN="$2/bin-template"
  DRY_RUN=false
  header() { :; }
  info() { :; }
  pass() { :; }
  fail() { printf "FAIL:%s\\n" "$1"; return 1; }
  create_work_dir
' _ "$REPAIR" "$template_work")"
[[ -z "$template_output" ]] || fail_test "template work scaffolding failed: $template_output"
cmp "$template_work/env.zsh.example" "$template_work/.env.zsh" >/dev/null || fail_test "work environment template was not copied"
[[ "$(file_mode "$template_work/.env.zsh")" == 600 ]] || fail_test "work environment file mode is not 600"
printf 'preserve me\n' >"$template_work/.env.zsh"
HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  WORK_ENV=true; JOB=template; WORK_DIR="$2"; WORK_BIN="$2/bin-template"; DRY_RUN=false
  header() { :; }; info() { :; }; pass() { :; }; fail() { return 1; }
  create_work_dir
' _ "$REPAIR" "$template_work"
[[ "$(cat "$template_work/.env.zsh")" == "preserve me" ]] || fail_test "existing work environment file was replaced"

custom_work="$TMP_ROOT/custom-work"
mkdir -p "$custom_work/bin-custom"
HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  WORK_ENV=true; JOB=custom; WORK_DIR="$2"; WORK_BIN="$2/bin-custom"; DRY_RUN=false
  header() { :; }; info() { :; }; pass() { :; }; fail() { return 1; }
  create_work_dir
' _ "$REPAIR" "$custom_work"
[[ -f "$custom_work/.env.zsh" && ! -s "$custom_work/.env.zsh" ]] || fail_test "custom work environment file is not empty"
[[ "$(file_mode "$custom_work/.env.zsh")" == 600 ]] || fail_test "custom work environment file mode is not 600"

guard_status=0
guard_output="$(HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  detect_platform() { PLATFORM=ubuntu; }
  initialize_configuration() { :; }
  validate_repo_sources() { :; }
  acquire_install_lock() { :; }
  cleanup() { trap - EXIT INT TERM; }
  setup_status_start() { :; }
  verify_dependencies() { printf "guard\n"; FAILED_TASKS+=("missing dependency"); return 1; }
  write_local_env_config() { printf "mutation\n"; }
  setup_repair_apply false "" metadata
' _ "$REPAIR" 2>&1)" || guard_status=$?
[[ "$guard_status" -eq 1 ]] || fail_test "failed dependency guard returned $guard_status"
assert_contains "$guard_output" guard
assert_not_contains "$guard_output" mutation

lock_dir="$TMP_ROOT/repair.lock"
HOME="$TMP_ROOT" SETUP_INSTALL_LOCK_DIR="$lock_dir" /bin/bash -c '
  source "$1"
  acquire_install_lock
  [[ -r "$INSTALL_LOCK_DIR/pid" ]]
  release_install_lock
  [[ ! -e "$INSTALL_LOCK_DIR" ]]
' _ "$REPAIR" || fail_test "repair lock lifecycle failed"

active_lock="$TMP_ROOT/active.lock"
mkdir "$active_lock"
printf '%s\n' "$$" >"$active_lock/pid"
lock_status=0
lock_output="$(HOME="$TMP_ROOT" SETUP_INSTALL_LOCK_DIR="$active_lock" /bin/bash -c 'source "$1"; acquire_install_lock' _ "$REPAIR" 2>&1)" || lock_status=$?
[[ "$lock_status" -eq 3 ]] || fail_test "active repair lock returned $lock_status"
assert_contains "$lock_output" "Another setup repair is already running"

cleanup_dir="$TMP_ROOT/cleanup.lock"
cleanup_child_file="$TMP_ROOT/cleanup-child"
HOME="$TMP_ROOT" SETUP_INSTALL_LOCK_DIR="$cleanup_dir" /bin/bash -c '
  source "$1"
  acquire_install_lock
  sleep 30 &
  ACTIVE_TASK_PID=$!
  printf "%s\n" "$ACTIVE_TASK_PID" >"$2"
  cleanup
  ! kill -0 "$(sed -n "1p" "$2")" 2>/dev/null
  [[ ! -e "$INSTALL_LOCK_DIR" ]]
' _ "$REPAIR" "$cleanup_child_file" || fail_test "repair cleanup left a child or lock behind"

cleanup_grandchild_file="$TMP_ROOT/cleanup-grandchild"
: >"$cleanup_grandchild_file"
HOME="$TMP_ROOT" /bin/bash -c '
  source "$1"
  /bin/bash -c "sleep 30 & printf \"%s\n\" \$! >\"\$1\"; wait" _ "$2" &
  ACTIVE_TASK_PID=$!
  for _ in $(seq 50); do [[ -s "$2" ]] && break; sleep 0.1; done
  grandchild="$(sed -n "1p" "$2")"
  [[ -n "$grandchild" ]] || exit 1
  cleanup
  for _ in $(seq 20); do kill -0 "$grandchild" 2>/dev/null || exit 0; sleep 0.1; done
  kill -KILL "$grandchild" 2>/dev/null
  exit 1
' _ "$REPAIR" "$cleanup_grandchild_file" || fail_test "repair cleanup left a grandchild behind"

# ~/.claude doesn't exist on a new machine until Claude Code first runs.
fresh_home="$TMP_ROOT/fresh-home"
mkdir "$fresh_home"
HOME="$fresh_home" /bin/bash -c '
  source "$1"
  symlink_setup >/dev/null
  [[ "$(readlink "$HOME/.claude/CLAUDE.md")" == "$DOTFILE_DIR/.claude/CLAUDE.md" ]]
' _ "$REPAIR" || fail_test "symlink_setup did not link into a missing ~/.claude"

# --fix removes its own link to a file the repository dropped, and no other.
HOME="$fresh_home" /bin/bash -c '
  source "$1"
  ln -s "$DOTFILE_DIR/.removed-config" "$HOME/.removed-config"
  ln -s "$HOME/no-such-file" "$HOME/.dangling"
  DRY_RUN=true remove_leftover_links >/dev/null
  [[ -L "$HOME/.removed-config" ]] || exit 1
  DRY_RUN=false remove_leftover_links >/dev/null
  [[ ! -L "$HOME/.removed-config" && -L "$HOME/.dangling" && -L "$HOME/.zshrc" ]]
' _ "$REPAIR" || fail_test "--fix did not remove only its own leftover link"

printf '[PASS] repair module checks\n'
