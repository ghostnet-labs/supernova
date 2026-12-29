#!/usr/bin/env bash
# setup-test: One layout for every help screen
# Runs --help of every command and shell function here, as programs see it, and checks
# its sections, their order and its width. A command without options is left out, with
# the header that setup.sh reads. Everything in toolbox has examples, and they are the
# ones of its help screen.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
cd "$root"
export LC_ALL=C PYTHONDONTWRITEBYTECODE=1
status=0
help_dir="$(mktemp -d "${TMPDIR:-/tmp}/help-layout.XXXXXX")"
export help_dir
trap 'rm -rf -- "$help_dir"' EXIT

check() { tee "$help_dir/$1" | awk -v name="$1" -f tests/lib/help_layout.awk || status=1; }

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
    $name --help </dev/null 2>&1 | tee $help_dir/$name | awk -v name=$name -f tests/lib/help_layout.awk || failed=1
  done
  exit $failed
' || status=1
((status == 0)) || fail_test "a help screen is not in the layout of AGENTS.md"

WORK_ENV=false SETUP_DIR="$root" GIT_CONFIG_GLOBAL="$root/dotfiles/git/config" PATH="$root/dotfiles/.bin:$PATH" zsh -f -c '
  for file in dotfiles/functions/*.zsh dotfiles/.aliases; do source $file; done
  toolbox --json' >"$help_dir/toolbox.json"
python3 -IS -c '
import json, re, sys
from pathlib import Path
folder, failed = Path(sys.argv[1]), False
for tool in json.loads((folder / "toolbox.json").read_text())["commands"]:
    wrong = []
    if not tool["categories"] or not re.fullmatch(r"[A-Z].*\.", tool["description"]):
        wrong.append("no categories, or a description that is no sentence")
    if not tool["examples"]:
        wrong.append("no example")
    if re.search(r"\][^] ]|\||<", re.sub(r" \| |on\|off", " ", tool["argument_hint"])):
        wrong.append("arguments that are not like [--one | --two VALUE]")
    screen = folder / tool["name"]
    lines = [line.strip() for line in screen.read_text().splitlines()] if screen.exists() else tool["examples"]
    wrong += [f"an example that its --help does not have: {example}"
              for example in tool["examples"] if example not in lines]
    for what in wrong:
        failed = True
        print("FAIL: {} in toolbox has {}".format(tool["name"], what))
sys.exit(failed)' "$help_dir" || fail_test "see the toolbox rules in AGENTS.md"

# A terminal gets the same text with its sections and names highlighted.
shown="$(TERM=xterm-256color SETUP_STATUS_FORCE_TTY=true bash -c '
  unset NO_COLOR
  source setup/status_output.sh
  setup_status_help "$1"' _ "$(dotfiles/.bin/awake --help)")"
assert_contains "$shown" $'\033[1mUsage\033[0m'
assert_contains "$shown" $'  \033[1m--open\033[0m '
