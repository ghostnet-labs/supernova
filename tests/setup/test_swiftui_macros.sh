#!/usr/bin/env bash
# setup-test: SwiftUIMacros plugin check
# --check warns when the macOS 27+ SDK lacks the SwiftUIMacros compiler plugin
# (Command Line Tools only), stays quiet otherwise, and --fix plans nothing for
# it. Fake xcode-select, xcrun and Swift tools keep it off the real toolchain.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/setup-swiftui-macros-test.XXXXXX")"
cleanup() { rm -rf -- "$TMP_ROOT"; }
trap cleanup EXIT INT TERM
source "$REPO_DIR/tests/lib/assert.sh"

stub_dir="$TMP_ROOT/bin"
call_log="$TMP_ROOT/calls.log"
mkdir -p "$stub_dir"
: >"$call_log"
printf '%s\n' '#!/bin/sh' \
  'printf "xcode-select %s\n" "$*" >>"$FAKE_CALL_LOG"' \
  '[ "$1" = -p ] && [ -n "${FAKE_DEVELOPER_DIR:-}" ] || exit 2' \
  'printf "%s\n" "$FAKE_DEVELOPER_DIR"' >"$stub_dir/xcode-select"
printf '%s\n' '#!/bin/sh' \
  'printf "xcrun %s\n" "$*" >>"$FAKE_CALL_LOG"' \
  'for arg in "$@"; do' \
  '  case "$arg" in' \
  '    --show-sdk-version) printf "%s\n" "$FAKE_SDK_VERSION"; exit 0 ;;' \
  '    --show-sdk-path) printf "%s\n" "$FAKE_SDK_PATH"; exit 0 ;;' \
  '    --find) printf "%s\n" "$FAKE_SWIFT"; exit 0 ;;' \
  '  esac' \
  'done' \
  'exit 1' >"$stub_dir/xcrun"
for tool in swift swiftc swift-frontend; do
  printf '%s\n' '#!/bin/sh' 'printf "COMPILE %s\n" "$*" >>"$FAKE_CALL_LOG"' >"$stub_dir/$tool"
done
chmod +x "$stub_dir"/*

# Command Line Tools layout: toolchain and SDK under one developer directory.
clt="$TMP_ROOT/CommandLineTools"
mkdir -p "$clt/usr/lib/swift/host/plugins" "$clt/SDKs/MacOSX.sdk"
# Xcode layout: the SDK sits in the platform, the toolchain in Toolchains.
xcode="$TMP_ROOT/Xcode.app/Contents/Developer"
xcode_platform="$xcode/Platforms/MacOSX.platform/Developer"
mkdir -p "$xcode_platform/usr/lib/swift/host/plugins" "$xcode_platform/SDKs/MacOSX.sdk" \
  "$xcode/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins"

use_clt() {
  export FAKE_DEVELOPER_DIR="$clt" FAKE_SDK_PATH="$clt/SDKs/MacOSX.sdk" FAKE_SWIFT="$clt/usr/bin/swift"
}
use_xcode() {
  export FAKE_DEVELOPER_DIR="$xcode" FAKE_SDK_PATH="$xcode_platform/SDKs/MacOSX.sdk"
  export FAKE_SWIFT="$xcode/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"
}
export FAKE_CALL_LOG="$call_log"

# Prints each finding as severity|repair id|message, then the counters.
run_check() (
  PATH="$stub_dir:/usr/bin:/bin"
  hash -r
  source "$REPO_DIR/setup/state.sh"
  setup_state_reset
  SETUP_STATE_AREA=Dependencies
  SETUP_STATE_ACTION=dependencies
  check_swiftui_macros "$1"
  for index in "${!SETUP_FINDING_IDS[@]}"; do
    printf '%s|%s|%s\n' "${SETUP_FINDING_SEVERITIES[$index]}" "${SETUP_FINDING_REPAIR_IDS[$index]}" "${SETUP_FINDING_MESSAGES[$index]}"
  done
  printf 'FAILURES=%s WARNINGS=%s\n' "$FAILURES" "$WARNINGS"
)

quiet='FAILURES=0 WARNINGS=0'

# SDK 27 with only Command Line Tools: one warning that says what and what to do.
use_clt
export FAKE_SDK_VERSION=27.0
output="$(run_check macos)"
assert_contains "$output" "warning||SwiftUI @State macro plugin SwiftUIMacros is missing from macOS SDK 27.0 tools at $clt"
assert_contains "$output" "plugin for module 'SwiftUIMacros' not found"
assert_contains "$output" "install Xcode and select it with 'sudo xcode-select -s /Applications/Xcode.app'"
assert_contains "$output" 'or keep or reinstall Command Line Tools 26'
assert_contains "$output" 'FAILURES=0 WARNINGS=1'

# Detection only queries the tools; it never compiles anything.
assert_not_contains "$(cat "$call_log")" COMPILE

# SDK 26 (and anything unparsable) is quiet and stops after the version query.
for FAKE_SDK_VERSION in 26.5 26 garbage ""; do
  : >"$call_log"
  assert_equals "$(run_check macos)" "$quiet"
  assert_not_contains "$(cat "$call_log")" '--show-sdk-path'
done
export FAKE_SDK_VERSION=27.1

# The plugin in the Command Line Tools toolchain's host plugins is enough.
touch "$clt/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
assert_equals "$(run_check macos)" "$quiet"
rm "$clt/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"

# Xcode keeps it in the SDK platform's host plugins.
use_xcode
assert_contains "$(run_check macos)" "missing from macOS SDK 27.1 tools at $xcode"
touch "$xcode_platform/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
assert_equals "$(run_check macos)" "$quiet"

# Not macOS, or no active developer directory: quiet without asking xcrun.
use_clt
for platform in linux ubuntu rocky; do
  : >"$call_log"
  assert_equals "$(run_check "$platform")" "$quiet"
  assert_equals "$(cat "$call_log")" ""
done
: >"$call_log"
assert_equals "$(FAKE_DEVELOPER_DIR="" run_check macos)" "$quiet"
assert_not_contains "$(cat "$call_log")" xcrun

# --fix and --fix --dry-run name the warning but plan and run no repair.
env_file="$TMP_ROOT/env.zsh"
printf '%s\n' 'WORK_ENV=false' >"$env_file"
for fix_args in "--fix --personal --dry-run" "--fix --personal"; do
  fix_status=0
  # shellcheck disable=SC2086
  fix_output="$(PATH="$stub_dir:/usr/bin:/bin" SETUP_LOCAL_ENV_FILE="$env_file" /bin/bash -c '
    SETUP_SOURCE_ONLY=true
    source "$1"
    shift
    setup_state_scan() {
      setup_state_reset
      setup_state_enter_area Dependencies
      SETUP_STATE_ACTION=dependencies
      check_swiftui_macros macos
      (( FAILURES == 0 && WARNINGS == 0 ))
    }
    setup_repair_apply() { printf "REPAIR_RAN\n"; }
    main "$@"
  ' _ "$REPO_DIR/setup.sh" $fix_args </dev/null 2>&1)" || fix_status=$?
  [[ "$fix_status" -eq 1 ]] || fail_test "$fix_args returned $fix_status"
  assert_contains "$fix_output" 'SwiftUI @State macro plugin SwiftUIMacros is missing'
  assert_contains "$fix_output" 'No managed repairs are available; manual action is required.'
  assert_not_contains "$fix_output" 'Repair plan'
  assert_not_contains "$fix_output" 'REPAIR_RAN'
done
