#!/usr/bin/env bash
# setup-help: none (run by bootstrap.sh)
# Offers dark mode, fast key repeat and a hidden Dock on the right. setup.sh --fix
# leaves these alone, so changing one in System Settings later sticks.
set -euo pipefail

# Domain, key, type and value. 15 and 2 are the shortest delay and the fastest
# repeat that System Settings offers.
settings=(
  'NSGlobalDomain|AppleInterfaceStyle|string|Dark'
  'NSGlobalDomain|InitialKeyRepeat|int|15'
  'NSGlobalDomain|KeyRepeat|int|2'
  'com.apple.dock|orientation|string|right'
  'com.apple.dock|autohide|bool|true'
)

[[ "${OSTYPE:-}" == darwin* ]] || exit 0

printf '\n•  Optional: dark mode, the fastest key repeat, and a Dock on the right that hides itself.\n'
printf 'Use these Mac settings? [y/N] '
IFS= read -r response || response=""
case "$response" in
  y|Y|yes|Yes|YES) ;;
  *) printf '•  Skipped. To use them later, run: %s\n' "$(cd -- "$(dirname -- "$0")" && pwd)/${0##*/}"; exit 0 ;;
esac

for setting in "${settings[@]}"; do
  IFS='|' read -r domain key value_type value <<<"$setting"
  defaults write "$domain" "$key" "-$value_type" "$value" ||
    { printf '✗  %s could not be set\n' "$key" >&2; exit 1; }
done

# Those count from the next login. These apply them now, as System Settings does.
# hidutil takes nanoseconds, where the settings above are in sixtieths of a second.
applied=true
hidutil property --set '{"HIDInitialKeyRepeat":250000000,"HIDKeyRepeat":33333333}' >/dev/null || applied=false
# macOS has no command for dark mode, and scripting System Events asks for a permission.
osascript -l JavaScript -e '
  $.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/SkyLight.framework").load
  ObjC.bindFunction("SLSSetAppearanceThemeLegacy", ["void", ["bool"]])
  $.SLSSetAppearanceThemeLegacy(true)' >/dev/null 2>&1 || applied=false
# The Dock reads its settings when it starts, and macOS starts it again by itself.
killall Dock 2>/dev/null || true
if [[ "$applied" == true ]]; then
  printf '✓  Mac settings applied\n'
else
  printf '✓  Mac settings saved. Log out and back in to use all of them.\n'
fi
