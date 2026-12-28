#!/usr/bin/env bash
# Rehearse a release on a new, throwaway Mac before publishing it.
set -euo pipefail

usage() {
  setup_status_help 'Usage:
  .github/scripts/rehearse-release.sh VERSION [REF]

Description:
  Show what a release will do before any machine gets it. In a new virtual Mac,
  this runs bootstrap.sh at the last release, installs the apps, closes one of
  them, and then updates to REF as VERSION, unattended and without a password,
  as supernova update does. It fails when the update goes back, when
  ./setup.sh --check has a new failure, or when an app that was open is closed
  or the other way around. Then it runs ./setup.sh --test and
  tests/compatibility.py there, with the newest version of every tool and app.
  Nothing is published, and the virtual Mac is deleted.

  Needs Tart and 25 GB of free disk space. The first run downloads a new Mac
  of 31 GB and keeps it as supernova-rehearsal-base; to get a newer macOS,
  delete that one. macOS runs two virtual Macs at most, so it waits up to an
  hour for a place. It ends with 75 when it could not start, which says
  nothing about the release.

  One that passes keeps the 2 GB that Homebrew downloaded for the next one, in
  .local/update/rehearsal-downloads. They go when it needs the space.

Arguments:
  VERSION  The version to be released, such as v0.3.0.
  REF      What to release (default: origin/main).

Options:
  -h, --help  Show this help.

Examples:
  .github/scripts/rehearse-release.sh v0.3.0
  .github/scripts/rehearse-release.sh v0.3.0 my-branch

Environment:
  REHEARSAL_IMAGE     Tart image to download (default: Cirrus Labs'\'' macOS 27).
  REHEARSAL_VERSIONS  Absolute path for the versions of the tools and apps
                      that passed.'
}

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo_dir
source "$repo_dir/setup/status_output.sh"
readonly image="${REHEARSAL_IMAGE:-ghcr.io/cirruslabs/macos-golden-gate-vanilla:27.0}"
readonly base=supernova-rehearsal-base
readonly vm="supernova-rehearsal-$$"
tmp=""
downloads=""

clean_up() {
  tart stop "$vm" --timeout 5 >/dev/null 2>&1 || true
  tart delete "$vm" >/dev/null 2>&1 || true
  rm -rf -- "$tmp"
}

# Run a command while the disk of the virtual Mac, which must be off, is mounted at
# $tmp/data. Files go in and out this way, because a job of launchd can lose its
# network connection to a virtual Mac.
with_disk() {
  local attached disk container volume="" status=0
  attached="$(diskutil image attach --noMount "$HOME/.tart/vms/$vm/disk.img")"
  disk="$(awk '/GUID_partition_scheme/ { print $1 }' <<<"$attached")"
  for container in $(awk '/Apple_APFS_Container/ { print $1 }' <<<"$attached"); do
    volume+="$(diskutil list "$container" | awk '$3 == "Volume" && $4 == "Data" { print $NF }')"
  done
  mkdir -p "$tmp/data"
  # Without owners, what goes in belongs to nobody there, and launchd ignores it.
  diskutil mount -mountOptions owners -mountPoint "$tmp/data" "$volume" >/dev/null
  "$@" || status=$?
  diskutil unmount "$volume" >/dev/null
  diskutil eject "$disk" >/dev/null
  # macOS can hold on to the disk for a moment, and the virtual Mac doesn't start then.
  lockf -k -s -t 60 "$HOME/.tart/vms/$vm/disk.img" true || true
  return "$status"
}

# A login agent starts the rehearsal when the virtual Mac logs in by itself.
put_in() {
  local home="$tmp/data/Users/admin" plist argument i=0
  plist="$home/Library/LaunchAgents/local.rehearsal.plist"
  mkdir -p "$home/rehearsal" "${plist%/*}"
  cp -R "$tmp/supernova.git" "$tmp/bootstrap.sh" "$tmp/run.sh" "$home/rehearsal/"
  echo 'the virtual Mac did not start the rehearsal' >"$home/rehearsal/stopped"
  : >"$home/rehearsal/log"
  if [[ -d "$downloads" ]]; then
    use_downloads "$home/Library/Caches/Homebrew" ||
      setup_status_info "The downloads of the last rehearsal could not be used"
    # Only a rehearsal that passes leaves them again. The next try after a failure
    # goes without, in case they were the reason.
    rm -rf -- "$downloads"
  fi
  plutil -create xml1 "$plist"
  plutil -insert Label -string local.rehearsal "$plist"
  plutil -insert ProgramArguments -array "$plist"
  for argument in /bin/bash /Users/admin/rehearsal/run.sh; do
    plutil -insert "ProgramArguments.$((i++))" -string "$argument" "$plist"
  done
  plutil -insert RunAtLoad -bool true "$plist"
  plutil -insert StandardOutPath -string /Users/admin/rehearsal/log "$plist"
  plutil -insert StandardErrorPath -string /Users/admin/rehearsal/log "$plist"
}

take_out() {
  rm -rf -- "$tmp/data/Users/admin/rehearsal/supernova.git"
  cp -R "$tmp/data/Users/admin/rehearsal" "$tmp/result"
}

# Copy a folder of Homebrew's downloads, whole or not at all. Homebrew checks each
# against its checksum, and downloads one that is wrong again.
copy_downloads() {
  rm -rf -- "$2"
  mkdir -p "${2%/*}" && cp -Rp "$1" "$2" && diff -rq "$1" "$2" >/dev/null && return 0
  rm -rf -- "$2"
  return 1
}

# After it installed something, Homebrew removes every download that nothing links to.
use_downloads() {
  local file
  copy_downloads "$downloads" "$1/downloads" || return 1
  for file in "$downloads/"*; do ln -s "downloads/${file##*/}" "$1/rehearsal--${file##*/}"; done
}

keep_downloads() {
  local cache="$tmp/data/Users/admin/Library/Caches/Homebrew" file
  # Homebrew made a link of its own to each one that it used. The others are old versions.
  find "$cache" -maxdepth 2 -type l ! -name 'rehearsal--*' -lname '*downloads/*' -exec readlink {} + | sed 's|.*/||' >"$tmp/used"
  for file in "$cache/downloads/"*; do
    grep -qxF -- "${file##*/}" "$tmp/used" || rm -rf -- "$file"
  done
  copy_downloads "$cache/downloads" "$downloads.new" && rm -rf -- "$downloads" && mv "$downloads.new" "$downloads"
}

# The functions named mac_ run on the virtual Mac, in ~/rehearsal.
mac_rehearse() {
  local app _
  cd "$HOME/rehearsal"
  # This ends the rehearsal by turning the virtual Mac off. Started first, because
  # sudo asks for a password later.
  sudo sh -c "while [ ! -e '$PWD/done' ]; do sleep 1; done; shutdown -h now" &
  trap 'touch "$HOME/rehearsal/done"; sleep 600' EXIT
  # Everything here gets supernova from the copy in this folder.
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$PWD/supernova.git.insteadOf"
  export GIT_CONFIG_VALUE_0=https://github.com/ghostnet-labs/supernova.git
  # The next rehearsal uses them again (keep_downloads).
  export SUPERNOVA_KEEP_DOWNLOADS=true
  supernova="$HOME/dev/supernova/dotfiles/.bin/supernova"

  echo 'bootstrap.sh of the last release failed' >stopped
  # A login agent can start before the network is up.
  for _ in {1..30}; do ! curl -sI -m 5 https://github.com >/dev/null || break; sleep 2; done
  mac_bootstrap
  echo 'the last release did not install its apps' >stopped
  mac_install_apps
  echo 'an app could not be quit' >stopped
  app="$(mac_open_apps | head -n 1)"
  [[ -z "$app" ]] || mac_quit "$app"
  printf '%s\n' "$app" >quit
  mac_open_apps >open-before
  mac_failures >failures-before
  echo 'the update never ended' >stopped
  printf '\n── Updating to %s\n' "$1"
  mac_update "$1" || touch update-failed
  mac_open_apps >open-after
  mac_failures >failures-after
  git -C "$HOME/dev/supernova" describe --tags >version
  echo 'the tests never ended' >stopped
  mac_try_tools >tools-log 2>&1 || true
  cat tools-log
  rm stopped
}

# A personal Mac, without a sign-in, a name for commits or nightly updates.
mac_bootstrap() {
  expect -c '
    set timeout 60
    set env(TERM) xterm-256color
    set stty_init "rows 24 columns 80"
    proc answer {title keys} {
      expect -ex $title {} timeout { puts "\nThe guided setup did not ask: $title"; exit 1 } eof { exit 1 }
      send $keys
    }
    set down "\033\[B"
    spawn -noecho /bin/bash bootstrap.sh
    answer "set up this Mac" "\r"
    answer "What is this Mac for?" "\r"
    answer "Skip for now" "$down\r"
    answer "Your commits" "$down\r"
    answer "How should this Mac look?" "\r"
    answer "Keep this Mac up to date?" "$down\r"
    answer "Ready to install" "\r"
    set timeout 1800
    answer "This Mac is ready" "\033\[C\r"
    expect eof
    exit [lindex [wait] 3]'
}

# The first run finds nothing newer and installs the apps. From then on sudo asks
# for a password, as on any other Mac.
mac_install_apps() {
  "$supernova" update </dev/null
  sudo sh -c 'grep -rl NOPASSWD /etc/sudoers.d | xargs rm -f'
  ! sudo -kn true 2>/dev/null
}

mac_open_apps() { ps -axo comm= | sed -nE 's|^(/Users/[^/]*)?/Applications/([^/]*)\.app/Contents/MacOS/.*|\2|p' | sort -u; }
# What setup.sh --check finds, without the lines that only count.
mac_failures() {
  { PATH="/opt/homebrew/bin:$PATH" "$HOME/dev/supernova/setup.sh" --check 2>&1 || true; } |
    sed -n '/ failure(s), /!s/^.*✗  *//p' | sort -u
}

# Quit an app as its Quit menu does. launchd starts one that was killed again.
mac_quit() {
  local _
  osascript -l JavaScript -e 'ObjC.import("AppKit"); $.NSWorkspace.sharedWorkspace.runningApplications.js
    .filter(app => app.localizedName.js === "'"$1"'").forEach(app => app.terminate)' >/dev/null
  for _ in {1..20}; do pgrep -qf "/Applications/$1.app/Contents/MacOS/" || return 0; sleep 1; done
  return 1
}

# Homebrew installs the newest version of everything on a new Mac.
mac_try_tools() {
  local PATH="$HOME/dev/supernova/dotfiles/.bin:/opt/homebrew/bin:$PATH"
  printf '\n── Compatibility\n'
  python3 "$HOME/dev/supernova/tests/compatibility.py" --apps --versions "$PWD/versions"
  printf '\n── Tests\n'
  "$HOME/dev/supernova/setup.sh" --test
}

mac_update() {
  git -C supernova.git update-ref refs/heads/main candidate
  # As publish-release.sh does it: git names a commit after its newest tag like this.
  git -C supernova.git -c user.name=rehearsal -c user.email=rehearsal@localhost tag -a -m "$1" "$1" candidate
  # The last release does the update, and this one the run after it.
  "$supernova" update </dev/null && "$supernova" update </dev/null
}

free_space() { df -g "$HOME" | awk 'NR == 2 { print $4 }'; }

need_space() {
  local free
  free="$(free_space)"
  ((free >= $1)) || { setup_status_fail "Needs $1 GB of free disk space, and there is $free GB"; return 1; }
}

# Start the virtual Mac, and leave its process in pid.
start() {
  local _
  for _ in {1..60}; do
    tart run --no-graphics "$vm" >"$tmp/vm.log" 2>&1 &
    pid=$!
    sleep 10
    ! kill -0 "$pid" 2>/dev/null || return 0
    grep -q 'exceeds the system limit' "$tmp/vm.log" || break
    sleep 50
  done
  cat "$tmp/vm.log"
  setup_status_fail "The virtual Mac did not start: $(tail -n 1 "$tmp/vm.log")"
  return 1
}

rehearse() {
  local version="$1" ref="$2" last pid line _ problems=()
  [[ "$version" =~ ^v[0-9]+(\.[0-9]+)+$ ]] || { setup_status_fail "Not a version: $version"; return 2; }
  command -v tart >/dev/null || { setup_status_fail "Tart is missing: brew install cirruslabs/cli/tart"; return 75; }
  if ! tart list --source local --quiet | grep -qx "$base"; then
    # The download, a Mac made from it, and what a rehearsal needs.
    need_space 90 || return 75
    tart clone "$image" "$base" || { setup_status_fail "$image could not be downloaded"; return 75; }
  fi
  downloads="$(git -C "$repo_dir" worktree list --porcelain | sed -n '1s/^worktree //p')/.local/update/rehearsal-downloads"
  # They only save time, so they never take the space that a rehearsal needs.
  (($(free_space) >= 25)) || rm -rf -- "$downloads" "$downloads.new"
  need_space 25 || return 75
  [[ "$ref" != origin/main ]] || git -C "$repo_dir" fetch -q --tags origin main
  last="$(git -C "$repo_dir" tag --list 'v[0-9]*' --merged "$ref" --sort=-v:refname | awk '!/-/ && !found++')"

  setup_status_section "Rehearsing $version ($(git -C "$repo_dir" rev-parse --short "$ref")) on a new Mac with $last"
  tmp="$(cd -- "$(mktemp -d)" && pwd -P)"
  trap clean_up EXIT
  git init -q --bare "$tmp/supernova.git"
  git -C "$tmp/supernova.git" fetch -q "$repo_dir" "refs/tags/$last:refs/tags/$last" \
    "$(git -C "$repo_dir" rev-parse "$ref^{commit}"):refs/heads/candidate"
  git -C "$tmp/supernova.git" update-ref refs/heads/main "$last^{commit}"
  git -C "$tmp/supernova.git" symbolic-ref HEAD refs/heads/main
  git -C "$repo_dir" show "$last:bootstrap.sh" >"$tmp/bootstrap.sh"

  # shellcheck disable=SC2046
  printf '%s\nset -eo pipefail\nmac_rehearse %s\n' \
    "$(declare -f $(compgen -A function mac_))" "$version" >"$tmp/run.sh"

  tart clone "$base" "$vm"
  with_disk put_in
  start || return 75
  for _ in {1..720}; do
    kill -0 "$pid" 2>/dev/null || break
    # A full disk would also break the other virtual machines on this Mac.
    (($(free_space) >= 5)) || { setup_status_fail "Stopped: only $(free_space) GB of disk space is left"; return 75; }
    sleep 5
  done
  if kill -0 "$pid" 2>/dev/null; then tart stop "$vm" --timeout 60; fi
  wait "$pid" || true
  with_disk take_out || { cat "$tmp/vm.log"; setup_status_fail "The virtual Mac left no result"; return 75; }
  cat "$tmp/result/log"

  setup_status_section "Result"
  cd "$tmp/result"
  if [[ -e stopped ]]; then setup_status_fail "$(<stopped)"; return 1; fi
  [[ ! -e update-failed ]] || problems+=("the update failed")
  [[ "$(<version)" == "$version" ]] || problems+=("the Mac is on $(<version)")
  while IFS= read -r line; do problems+=("new failure: $line"); done < <(comm -13 failures-before failures-after)
  while IFS= read -r line; do problems+=("$line was closed and is open now"); done < <(comm -13 open-before open-after)
  while IFS= read -r line; do problems+=("$line was open and is closed now"); done < <(comm -23 open-before open-after)
  [[ -s versions ]] || problems+=("the compatibility checks did not finish")
  grep -qF 'All repository tests passed' tools-log || problems+=("./setup.sh --test failed")
  while IFS= read -r line; do problems+=("$line"); done < <(sed -n 's/^✗  *//p' tools-log)
  setup_status_info "Quit before the update: $(<quit). Open after it: $(paste -s -d , open-after | sed 's/,/, /g')"
  if ((${#problems[@]} > 0)); then
    for line in "${problems[@]}"; do setup_status_fail "$line"; done
    return 1
  fi
  [[ -z "${REHEARSAL_VERSIONS:-}" ]] || cp versions "$REHEARSAL_VERSIONS"
  setup_status_pass "$last updates to $version on its own, and everything works together"
  # The virtual Mac still takes its space here, and gives it back in a moment.
  if (($(free_space) < 10)); then
    setup_status_info "Homebrew's downloads are not kept, because less than 10 GB of disk space is free"
  elif with_disk keep_downloads; then
    setup_status_info "Kept Homebrew's downloads for the next rehearsal: $(du -sh "$downloads" | awk '{ print $1 }')"
  else
    setup_status_info "Homebrew's downloads could not be kept"
  fi
}

case "$#:${1:-}" in
  1:-h | 1:--help) usage ;;
  1:v* | 2:v*) rehearse "$1" "${2:-origin/main}" ;;
  *) usage >&2; exit 2 ;;
esac
