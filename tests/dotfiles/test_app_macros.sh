#!/usr/bin/env bash
# setup-test: Apps build without Xcode
# A new Mac has only the Command Line Tools, which can't expand SwiftUI's macros
# from the macOS 27 SDK on. Continuous integration has Xcode, so only this
# notices an app that uses one.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
macros="$(grep -rnE '^[^/]*(@State\b|#Preview|@Entry\b)' "$root/apps" --include='*.swift' || true)"
[[ -z "$macros" ]] || fail_test "these need Xcode; use the ViewState alias the other views have: $macros"
printf 'PASS: Apps build without Xcode\n'
