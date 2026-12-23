#!/usr/bin/env bash
# setup-test: GitHub sign-in
# When setup/github-sign-in.sh asks, and the gh it downloads. tests/setup/test_guide.py
# covers its screens.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
source "$root/setup/github-sign-in.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

one=account1 two=$'account1\naccount2' declined="$tmp/declined"
printf 'WORK_ENV=false\n' >"$tmp/personal"
printf 'export WORK_ENV=true\n' >"$tmp/work"
# asks MACHINE ACCOUNTS
asks() { sign_in_is_missing "$2" "$tmp/$1" "$declined"; }

# A personal machine needs one account and a work machine two.
asks personal "" || fail_test "a personal machine without an account wasn't asked"
! asks personal "$one" || fail_test "a second account was offered on a personal machine"
asks work "$one" || fail_test "a second account wasn't offered on a work machine"
! asks work "$two" || fail_test "a third account was offered on a work machine"

# After a no it doesn't ask again until the accounts change.
printf '\n' >"$declined"
! asks work "" || fail_test "it asked again after a no"
asks work "$one" || fail_test "it didn't ask after the accounts changed"
printf '%s\n' "$one" >"$declined"
! asks work "$one" || fail_test "it asked again after a second no"

# A download is used only when it is the known one.
name="$(setup_gh_download_name)"
folder="${name%.zip}" folder="${folder%.tar.gz}"
mkdir -p "$tmp/$folder/bin" "$tmp/bin" "$tmp/good" "$tmp/bad"
printf '#!/bin/sh\n' >"$tmp/$folder/bin/gh"
tar -czf "$tmp/download" -C "$tmp" "$folder"
# shellcheck disable=SC2016
printf '%s\n' '#!/bin/sh' 'while [ "$1" != -o ]; do shift; done' "cp '$tmp/download' \"\$2\"" >"$tmp/bin/curl"
chmod +x "$tmp/bin/curl"
PATH="$tmp/bin:$PATH"
! download_gh "$name" "$tmp/bad" || fail_test "a download with another checksum was used"
[[ ! -e "$tmp/bad/gh" ]] || fail_test "a download with another checksum was unpacked"
setup_gh_download_sha256() { setup_file_sha256 "$tmp/download"; }
download_gh "$name" "$tmp/good" || fail_test "the known download was refused"
[[ -e "$tmp/good/gh" ]] || fail_test "the known download was not unpacked"

printf '[PASS] GitHub sign-in checks\n'
