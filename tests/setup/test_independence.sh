#!/usr/bin/env bash
# setup-test: Overlay independence
# This repository reads a work overlay only through WORK_ROOT and WORK_DIR, so
# no tracked file may name a particular overlay checkout or its old home. With a
# list of private terms, every tracked file is also checked against it.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$REPO_DIR/tests/lib/assert.sh"
cd -- "$REPO_DIR"

# Fixed overlay names and paths. The acme fixture under tests/fixtures/overlay
# is the one overlay the tests use, through WORK_ROOT like any other.
# -w because \b means nothing to git grep on macOS.
pattern='nova|(dev|git)/(nova|setup)'
if hits="$(git grep -n -I -i -w -E "$pattern" -- . ':!tests/setup/test_independence.sh')"; then
  fail_test "fixed overlay references:"$'\n'"$hits"
fi

[[ -z "$(git ls-files .local | grep denylist)" ]] || fail_test "a denylist must stay untracked"
output="$(.githooks/check-denylist --tree 2>&1)" || fail_test "$output"
[[ -z "$output" ]] || printf 'SKIP: %s\n' "$output"

printf 'PASS: overlay independence\n'
