#!/usr/bin/env bash
# Rehearse a release on a new, throwaway Mac before publishing it.
set -euo pipefail

usage() {
  printf '%s\n' 'Usage:
  .github/scripts/rehearse-release.sh VERSION [REF]

Description:
  Show what a release will do before any machine gets it. In a new virtual Mac,
  this runs bootstrap.sh at the last release, installs the apps, closes one of
  them, and then updates to REF as VERSION, unattended and without a password,
  as supernova-update does at night. It fails when the update goes back, when
  ./setup.sh --check has a new failure, or when an app that was open is closed
  or the other way around. Nothing is published, and the virtual Mac is deleted.

  Needs Tart and 20 GB of free disk space. macOS runs two virtual Macs at most.

Arguments:
  VERSION  The version to be released, such as v0.3.0.
  REF      What to release (default: origin/main).

Options:
  -h, --help  Show this help message and exit.

Examples:
  .github/scripts/rehearse-release.sh v0.3.0
  .github/scripts/rehearse-release.sh v0.3.0 my-branch

Environment:
  REHEARSAL_IMAGE  Tart image of a new Mac (default: Cirrus Labs'\'' macOS 27).'
}

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo_dir
source "$repo_dir/setup/status_output.sh"
readonly image="${REHEARSAL_IMAGE:-ghcr.io/cirruslabs/macos-golden-gate-vanilla:27.0}"
readonly vm="supernova-rehearsal-$$"
tmp="" address=""

clean_up() {
  tart stop "$vm" --timeout 5 >/dev/null 2>&1 || true
  tart delete "$vm" >/dev/null 2>&1 || true
  rm -rf -- "$tmp"
}

# The image can only be entered with a password, so the key goes in through its disk.
add_key() {
  local attached disk container volume=""
  attached="$(diskutil image attach --noMount --mountOptions owners "$HOME/.tart/vms/$vm/disk.img")"
  disk="$(awk '/GUID_partition_scheme/ { print $1 }' <<<"$attached")"
  for container in $(awk '/Apple_APFS_Container/ { print $1 }' <<<"$attached"); do
    volume+="$(diskutil list "$container" | awk '$3 == "Volume" && $4 == "Data" { print $NF }')"
  done
  mkdir "$tmp/data"
  diskutil mount -mountPoint "$tmp/data" "$volume" >/dev/null
  (umask 077 && mkdir -p "$tmp/data/Users/admin/.ssh" && cp "$tmp/key.pub" "$tmp/data/Users/admin/.ssh/authorized_keys")
  diskutil unmount "$volume" >/dev/null
  diskutil eject "$disk" >/dev/null
}

# Run a function of this script on the virtual Mac.
on_mac() {
  ssh -i "$tmp/key" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o ServerAliveInterval=15 \
    "admin@$address" "exec /bin/bash -c $(printf '%q' "$(declare -f mac_env "$1"); set -e; mac_env; $*")"
}

# Everything on the virtual Mac gets supernova from the copy in its home folder.
mac_env() {
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$HOME/supernova.git.insteadOf"
  export GIT_CONFIG_VALUE_0=https://github.com/ghostnet-labs/supernova.git
  updater="$HOME/dev/supernova/dotfiles/.bin/supernova-update"
}

mac_receive() { tar -xf - -C "$HOME"; }

# Personal scope and the repairs; Enter skips every other question.
mac_bootstrap() {
  expect -c '
    set timeout 1800
    spawn -noecho /bin/bash $env(HOME)/bootstrap.sh
    expect {
      -ex {[2] Work: } { send "1\r"; exp_continue }
      -ex {managed repairs? [y/N] } { send "y\r"; exp_continue }
      -re {\[y/N\] $} { send "\r"; exp_continue }
      -re {for your [^\n]*: $} { send "\r"; exp_continue }
      timeout { puts "\nbootstrap asked something new, or took over 30 minutes"; exit 1 }
      eof
    }
    exit [lindex [wait] 3]'
}

# The first run finds nothing newer and installs the apps. From then on sudo asks
# for a password, as on any other Mac.
mac_install_apps() {
  git -C "$HOME/dev/supernova" config supernova.updateFirst true
  "$updater" --now </dev/null
  sudo sh -c 'grep -rl NOPASSWD /etc/sudoers.d | xargs rm -f'
  ! sudo -kn true 2>/dev/null
}

mac_open_apps() { ps -axo comm= | sed -nE 's|^(/Users/[^/]*)?/Applications/([^/]*)\.app/Contents/MacOS/.*|\2|p' | sort -u; }
mac_failures() { cd "$HOME/dev/supernova" && ./setup.sh --check 2>&1 | sed -n 's/^.*✗  *//p' | sort -u; }

# Quit an app as its Quit menu does. launchd starts one that was killed again.
mac_quit() {
  osascript -l JavaScript -e 'ObjC.import("AppKit"); $.NSWorkspace.sharedWorkspace.runningApplications.js
    .filter(app => app.localizedName.js === "'"$1"'").forEach(app => app.terminate)' >/dev/null
  for _ in {1..20}; do pgrep -qf "/Applications/$1.app/Contents/MacOS/" || return 0; sleep 1; done
  return 1
}

mac_update() {
  git -C "$HOME/supernova.git" update-ref refs/heads/main candidate
  git -C "$HOME/supernova.git" tag "$1" candidate
  "$updater" --now </dev/null
}

mac_version() { git -C "$HOME/dev/supernova" describe --tags; }

rehearse() {
  local version="$1" ref="$2" last free app line problems=()
  [[ "$version" =~ ^v[0-9]+(\.[0-9]+)+$ ]] || { setup_status_fail "Not a version: $version"; return 2; }
  command -v tart >/dev/null || { setup_status_fail "Tart is missing: brew install cirruslabs/cli/tart"; return 1; }
  free="$(df -g "$HOME" | awk 'NR == 2 { print $4 }')"
  ((free >= 20)) || { setup_status_fail "Needs 20 GB of free disk space, and there is $free GB"; return 1; }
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

  ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
  tart clone "$image" "$vm"
  add_key
  tart run --no-graphics "$vm" >"$tmp/vm.log" 2>&1 &
  address="$(tart ip "$vm" --wait 120)" || { cat "$tmp/vm.log"; return 1; }
  for _ in {1..30}; do on_mac true 2>/dev/null && break; sleep 2; done
  tar -C "$tmp" -cf - supernova.git bootstrap.sh | on_mac mac_receive

  on_mac mac_bootstrap || { setup_status_fail "bootstrap.sh of $last failed on a new Mac"; return 1; }
  on_mac mac_install_apps
  app="$(on_mac mac_open_apps | head -n 1)"
  [[ -z "$app" ]] || on_mac mac_quit "'$app'"
  on_mac mac_open_apps >"$tmp/open-before"
  on_mac mac_failures >"$tmp/failures-before"

  setup_status_section "Updating to $version"
  on_mac mac_update "$version" || problems+=("the update failed")
  on_mac mac_open_apps >"$tmp/open-after"
  on_mac mac_failures >"$tmp/failures-after"

  setup_status_section "Result"
  [[ "$(on_mac mac_version)" == "$version" ]] || problems+=("the Mac is on $(on_mac mac_version)")
  while IFS= read -r line; do problems+=("new failure: $line"); done < <(comm -13 "$tmp/failures-before" "$tmp/failures-after")
  while IFS= read -r line; do problems+=("$line was closed and is open now"); done < <(comm -13 "$tmp/open-before" "$tmp/open-after")
  while IFS= read -r line; do problems+=("$line was open and is closed now"); done < <(comm -23 "$tmp/open-before" "$tmp/open-after")
  setup_status_info "Quit before the update: ${app:-none}. Open after it: $(paste -s -d , "$tmp/open-after" | sed 's/,/, /g')"
  if ((${#problems[@]} > 0)); then
    for line in "${problems[@]}"; do setup_status_fail "$line"; done
    return 1
  fi
  setup_status_pass "$last updates to $version on its own, with nothing new broken"
}

case "$#:${1:-}" in
  1:-h | 1:--help) usage ;;
  1:v* | 2:v*) rehearse "$1" "${2:-origin/main}" ;;
  *) usage >&2; exit 2 ;;
esac
