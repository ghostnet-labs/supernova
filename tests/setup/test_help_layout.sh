#!/usr/bin/env bash
# setup-test: One layout for every help screen
# Runs --help of every command and shell function here, as programs see it, and checks
# its sections, their order and its width. A command without options is left out, with
# the header that setup.sh reads.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
cd "$root"
export LC_ALL=C PYTHONDONTWRITEBYTECODE=1
status=0

check() { awk -v name="$1" -f tests/lib/help_layout.awk || status=1; }

for file in dotfiles/.bin/* ./setup.sh ./bootstrap.sh setup/update.sh setup/live.sh .github/scripts/*.sh \
  infra/runner-platform/macos/guest-runner.sh; do
  [[ -f "$file" && -x "$file" ]] || continue
  ! head -n 20 "$file" | grep -q '^# setup-help: none' || continue
  output="$("$file" --help </dev/null 2>&1)" || output="exit code $?: $output"
  check "${file##*/}" <<<"$output"
done

zsh -f -c '
  for file in dotfiles/functions/*.zsh; do source $file || exit 1; done
  failed=0
  # What toolbox lists has a help screen. Without one, --help would run the command.
  listed=(${(f)"$(awk "/^# toolbox:/ {listed = 1} listed && /^[a-z0-9_]+ *\\(\\)/ {sub(/ *\\(.*/, \"\"); print; listed = 0}" dotfiles/functions/*.zsh)"})
  for name in ${(ok)functions}; do
    [[ $name != _* ]] || continue
    if (( ! $+functions[_${name}_help] )); then
      (( ! ${listed[(Ie)$name]} )) || { print "FAIL: $name is in toolbox but has no _${name}_help"; failed=1; }
      continue
    fi
    $name --help </dev/null 2>&1 | awk -v name=$name -f tests/lib/help_layout.awk || failed=1
  done
  exit $failed
' || status=1
((status == 0)) || fail_test "a help screen is not in the layout of AGENTS.md"

# A terminal gets the same text with its sections and names highlighted.
shown="$(TERM=xterm-256color SETUP_STATUS_FORCE_TTY=true bash -c '
  unset NO_COLOR
  source setup/status_output.sh
  setup_status_help "$1"' _ "$(dotfiles/.bin/awake --help)")"
assert_contains "$shown" $'\033[1mUsage\033[0m'
assert_contains "$shown" $'  \033[1m--open\033[0m '
