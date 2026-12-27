#!/usr/bin/env bash
# setup-test: Agent app window lifecycle
# setup-test-order: first
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
# CI runs as the person logged in to the Mac Studio, so no window test may show a
# window there or take focus: every fixture that orders a window front makes it
# invisible first, and every fixture that builds the app delegate stubs presentWindow.
for fixture in "$root"/tests/dotfiles/fixtures/*.swift; do
  name="${fixture##*/}"
  if grep -qE 'orderFront|makeKeyAndOrderFront' "$fixture"; then
    grep -q 'alphaValue = 0' "$fixture" || fail_test "$name shows a window without alphaValue = 0"
  fi
  if grep -q 'AppDelegate(' "$fixture"; then
    grep -q 'AppDelegate.presentWindow = ' "$fixture" || fail_test "$name does not replace AppDelegate.presentWindow"
  fi
done
if [[ "$(uname -s)" != Darwin ]] || ! command -v swiftc >/dev/null 2>&1; then
  printf 'SKIP: Agent window lifecycle checks require macOS and Swift\n'
  exit 0
fi
scratch="$(mktemp -d "${TMPDIR:-/tmp}/agent-window-tests.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$scratch/module-cache}"
swiftc -j4 -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  "$root/apps/lib/agents/"*.swift "$root/apps/lib/"{BranchRef,GitStatus,GhosttyLaunch,SessionPresentation,TextLine}.swift \
  "$root/apps/lib/octicons/Octicons.swift" "$root/tests/dotfiles/fixtures/agent_window_lifecycle.swift" -o "$scratch/check-agent-window-lifecycle"
# Each mode mostly waits for its windows to settle, so they run side by side.
check_modes() {
  local mode
  for mode in "$@"; do
    "$scratch/check-agent-window-lifecycle" "$mode" "AgentWorkspace.WindowTests.${scratch##*/}.$1" "$scratch/frame.txt" > "$scratch/$mode.log" 2>&1 || { cat "$scratch/$mode.log"; exit 1; }
    cat "$scratch/$mode.log"
    assert_contains "$(cat "$scratch/$mode.log")" "PASS: $mode window lifecycle"
  done
}
pids=()
for modes in early-open workspace legacy 'save-frame restore-frame'; do
  # shellcheck disable=SC2086 # one word for each mode
  check_modes $modes & pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
