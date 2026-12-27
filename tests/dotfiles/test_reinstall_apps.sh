#!/usr/bin/env bash
# setup-test: Reinstall apps
# setup-test-order: first

set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
cmd="$root/dotfiles/.bin/reinstall-apps"

assert_contains "$("$cmd" --help)" "Usage:"

# reinstall-apps relies on every installer replacing a running copy: launch
# agent apps stop their agent, the others quit the app before opening it.
for plist in "$root"/apps/*/Info.plist; do
  name="${plist%/Info.plist}"
  name="${name##*/}"
  installer="$root/dotfiles/.bin/$name-app"
  [[ -x "$installer" ]] || installer="$root/dotfiles/.bin/$name"
  [[ -x "$installer" ]] || fail_test "no installer for apps/$name"
  grep -qE 'stop_agent$|quit_app "\$app_path/Contents/MacOS/\$executable"' "$installer" ||
    fail_test "$name --install does not stop the running app"
  # --stale finds the shared code of an app by these paths.
  ! grep -E '/lib/' "$installer" | grep -qvF '/../lib/' || fail_test "$name uses apps/lib without naming it as ../lib/"
done

if [[ "$(uname -s)" != Darwin ]]; then
  printf 'PASS: Reinstall apps (macOS run skipped)\n'
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/dotfiles/.bin" "$tmp/apps/alpha" "$tmp/apps/beta" "$tmp/apps/gamma" "$tmp/apps/plugin"
mkdir -p "$tmp/setup" && cp "$root/setup/status_output.sh" "$tmp/setup"
cp "$cmd" "$tmp/dotfiles/.bin/reinstall-apps"
touch "$tmp/apps/alpha/Info.plist" "$tmp/apps/beta/Info.plist" "$tmp/apps/gamma/Info.plist" "$tmp/apps/plugin/Cargo.toml"
export CALLS="$tmp/calls"
for stub in alpha beta beta-app; do
  printf '#!/usr/bin/env bash\necho "%s $*" >>"$CALLS"\n' "$stub" >"$tmp/dotfiles/.bin/$stub"
done
printf '#!/usr/bin/env bash\necho "error: gamma build broke"\nexit 1\n' >"$tmp/dotfiles/.bin/gamma"
chmod +x "$tmp/dotfiles/.bin/"*
run="$tmp/dotfiles/.bin/reinstall-apps"

status=0
output="$("$run")" || status=$?
assert_equals "$status" 1
assert_contains "$output" "→  Rebuilding 3 app(s) in parallel"
assert_contains "$output" "✓  alpha ("
assert_contains "$output" "✓  beta ("
assert_contains "$output" "✗  gamma ("
assert_contains "$output" "error: gamma build broke"
assert_contains "$output" "✗  1 of 3 apps failed: gamma"
assert_not_contains "$output" $'\e['
assert_equals "$(sort "$CALLS")" $'alpha --install\nbeta-app --install'

: >"$CALLS"
output="$("$run" beta alpha)"
assert_contains "$output" "✓  Reinstalled 2 app(s) in"
assert_equals "$(sort "$CALLS")" $'alpha --install\nbeta-app --install'

status=0
"$run" plugin >/dev/null 2>&1 || status=$?
assert_equals "$status" 2
status=0
"$run" --bogus >/dev/null 2>&1 || status=$?
assert_equals "$status" 2

# --stale rebuilds only apps whose committed source changed since their last
# successful install; outside Git every app counts as stale.
assert_equals "$("$run" --stale --list alpha | cut -f1)" alpha
git -C "$tmp" init -q
git -C "$tmp" add -A
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qm "test: fixture"
: >"$CALLS"
output="$("$run" --stale alpha beta)"
assert_contains "$output" "✓  Reinstalled 2 app(s) in"
assert_equals "$(sort "$CALLS")" $'alpha --install\nbeta-app --install'
[[ -s "$tmp/.local/app-builds/alpha" && -s "$tmp/.local/app-builds/beta" ]] || fail_test "installs were not recorded"

: >"$CALLS"
assert_equals "$("$run" --stale alpha beta)" "✓  All 2 apps match their source"
assert_equals "$("$run" --stale --list alpha beta)" ""
assert_equals "$(cat "$CALLS")" ""

# Only committed source counts: an uncommitted file changes nothing until it lands.
touch "$tmp/apps/alpha/main.swift"
assert_equals "$("$run" --stale --list alpha beta)" ""
# A build from those uncommitted edits drops the record, so the app stays stale.
"$run" alpha >/dev/null
[[ ! -e "$tmp/.local/app-builds/alpha" ]] || fail_test "a build from a dirty tree was recorded"
assert_equals "$("$run" --stale --list alpha | cut -f1)" alpha
git -C "$tmp" add -A
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qm "feat: change alpha"
assert_equals "$("$run" --stale --list alpha beta | cut -f1)" "alpha"
mkdir -p "$tmp/apps/lib"
touch "$tmp/apps/lib/shared.swift"
git -C "$tmp" add -A
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qm "feat: change shared code"
assert_equals "$("$run" --stale --list alpha beta | cut -f1)" $'alpha\nbeta'

# An installer that names shared files as ../lib/ is only stale when one of those changes.
"$run" beta >/dev/null
echo '# "$source_dir/../lib/used"/*.swift' >>"$tmp/dotfiles/.bin/alpha"
mkdir "$tmp/apps/lib/used"
touch "$tmp/apps/lib/used/one.swift"
git -C "$tmp" add -A
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qm "feat: share code"
"$run" alpha beta >/dev/null
echo change >"$tmp/apps/lib/shared.swift"
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qam "feat: change what alpha doesn't use"
assert_equals "$("$run" --stale --list alpha beta | cut -f1)" beta
echo change >"$tmp/apps/lib/used/one.swift"
"$run" alpha >/dev/null
[[ ! -e "$tmp/.local/app-builds/alpha" ]] || fail_test "a build from dirty shared code was recorded"
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qam "feat: change what alpha uses"
"$run" alpha >/dev/null
assert_equals "$("$run" --stale --list alpha)" ""
echo again >"$tmp/apps/lib/used/one.swift"
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qam "feat: change it again"
assert_equals "$("$run" --stale --list alpha | cut -f1)" alpha
rm "$tmp/.local/app-builds/alpha"

# A failed build records nothing, so the app stays stale.
status=0
"$run" --stale gamma >/dev/null || status=$?
assert_equals "$status" 1
[[ ! -e "$tmp/.local/app-builds/gamma" ]] || fail_test "a failed install was recorded"
assert_equals "$("$run" --stale --list gamma | cut -f1)" "gamma"

# An app that waits for a tool, such as Codex on a new Mac, is skipped by --stale
# and stays stale. Asked for by name, it fails.
rm -f "$tmp/dotfiles/.bin/alpha"
printf '#!/usr/bin/env bash\necho "error: codex not found" >&2\nexit 3\n' >"$tmp/dotfiles/.bin/alpha"
chmod +x "$tmp/dotfiles/.bin/alpha"
output="$("$run" --stale alpha beta)" || fail_test "an app waiting for a tool failed --stale"
assert_contains "$output" '•  alpha skipped: codex not found'
assert_contains "$output" '✓  Reinstalled 1 app(s) in'
[[ ! -e "$tmp/.local/app-builds/alpha" ]] || fail_test "a skipped app was recorded"
status=0
"$run" alpha >/dev/null || status=$?
assert_equals "$status" 1
printf '#!/usr/bin/env bash\necho "alpha $*" >>"$CALLS"\n' >"$tmp/dotfiles/.bin/alpha"
rm "$tmp/.local/app-builds/beta"

# The post-merge hook names stale apps after a pull and never fails it.
mkdir -p "$tmp/.githooks"
cp "$root/.githooks/post-merge" "$tmp/.githooks/post-merge"
output="$("$tmp/.githooks/post-merge" 2>&1)"
assert_contains "$output" "Apps built from older source: alpha beta gamma"
assert_contains "$output" "reinstall-apps --stale"
"$run" alpha beta >/dev/null
rm -f "$tmp/dotfiles/.bin/gamma"
printf '#!/usr/bin/env bash\necho "gamma $*" >>"$CALLS"\n' >"$tmp/dotfiles/.bin/gamma"
chmod +x "$tmp/dotfiles/.bin/gamma"
git -C "$tmp" add -A
git -C "$tmp" -c user.name=test -c user.email=test@example.com commit -qm "fix: repair gamma"
"$run" >/dev/null
assert_equals "$("$tmp/.githooks/post-merge" 2>&1)" ""

# An app that this Mac does without is only built when asked for by name. Once it is
# wanted again it is installed again, as the user can have removed it.
unset SETUP_SKIP
git -C "$tmp" config supernova.skip "alpha other"
assert_equals "$("$run" --list | cut -f1)" $'beta\ngamma'
[[ -e "$tmp/.local/app-builds/alpha" ]] || fail_test "--list dropped the record of an app"
assert_equals "$("$run" --stale)" "✓  All 2 apps match their source"
assert_equals "$("$run" --list alpha | cut -f1)" alpha
git -C "$tmp" config supernova.skip "alpha beta gamma"
assert_equals "$("$run")" "•  Every app is left out on this Mac"
git -C "$tmp" config --unset supernova.skip
: >"$CALLS"
"$run" --stale >/dev/null
assert_equals "$(sort "$CALLS")" $'alpha --install\nbeta-app --install\ngamma --install'

# Hardware Planner was dropped: --stale removes a copy this command installed,
# keeps its data, and leaves any other copy alone.
cp "$root/apps/lib/quit-app.sh" "$tmp/apps/lib/"
export HOME="$tmp/home"
planner="$HOME/Applications/Hardware Planner.app"
data="$HOME/Library/Application Support/Hardware Planner"
mkdir -p "$planner/Contents/MacOS" "$data"
"$run" --stale >/dev/null
[[ -e "$planner" ]] || fail_test "--stale removed an app it had not installed"
echo old >"$tmp/.local/app-builds/hardware-planner"
"$run" --stale --list >/dev/null
[[ -e "$planner" ]] || fail_test "--list removed an app"
assert_contains "$("$run" --stale)" '✓  Removed Hardware Planner'
[[ ! -e "$planner" && ! -e "$tmp/.local/app-builds/hardware-planner" ]] || fail_test "a dropped app was not removed"
[[ -d "$data" ]] || fail_test "removing a dropped app removed its data"
assert_not_contains "$("$run" --stale)" 'Removed'

printf 'PASS: Reinstall apps\n'
