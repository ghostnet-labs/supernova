#!/usr/bin/env bash
# setup-test: Status output
# Regression checks for the shared one-row status renderer.
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
STATUS_OUTPUT="$REPO_DIR/setup/status_output.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/setup-status-output-test.XXXXXX")"

cleanup() {
  rm -rf -- "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/assert.sh"

static_output="$(/bin/bash -c '
  source "$1"
  setup_status_start "Checking static output"
  setup_status_progress "Checking redirected progress"
  setup_status_pass "Static output passed"
  setup_status_info "Informational result"
  setup_status_warning "Warning result"
  setup_status_fail "Failure result"
  setup_status_action "Proposed action"
  setup_status_detail "Supporting detail"
  setup_status_section "Section title"
  setup_status_summary "Run complete."
' _ "$STATUS_OUTPUT")"

expected_static="$(printf '%s\n' \
  '✓  Static output passed' \
  '•  Informational result' \
  '!  Warning result' \
  '✗  Failure result' \
  '→  Proposed action' \
  '   Supporting detail' \
  '' \
  '── Section title' \
  '' \
  '[SUMMARY] Run complete.')"
[[ "$static_output" == "$expected_static" ]] || fail_test "redirected status output changed"
[[ "$static_output" != *$'\033'* && "$static_output" != *$'\r'* ]] ||
  fail_test "redirected status output contains terminal control sequences"

prompt_output="$(/bin/bash -c '
  source "$1"
  setup_status_prompt "Continue? "
  printf "yes\n"
' _ "$STATUS_OUTPUT")"
[[ "$prompt_output" == $'\n→  Continue? yes' ]] || fail_test "redirected prompt output changed"

tty_output="$TMP_ROOT/tty-output"
TERM=xterm-256color SETUP_STATUS_FORCE_TTY=true SETUP_STATUS_INTERVAL=0.01 /bin/bash -c '
  unset NO_COLOR
  source "$1"
  setup_status_start "Animated check"
  for _ in {1..200}; do ! grep -q "Animated check" "$2" || break; sleep 0.05; done
  setup_status_pass "Animated check"
  [[ -z "$SETUP_STATUS_SPINNER_PID" ]]
' _ "$STATUS_OUTPUT" "$tty_output" >"$tty_output"

tty_text="$(<"$tty_output")"
[[ "$tty_text" == *$'\033[38;5;204m⠋\033[0m  Animated check'* ]] || fail_test "colored spinner frame was not rendered"
[[ "$tty_text" == *$'\033[38;5;35m✓\033[0m  Animated check'* ]] || fail_test "spinner row did not finish as a colored pass"
[[ "$(wc -l <"$tty_output" | tr -d ' ')" -eq 1 ]] || fail_test "spinner emitted more than one terminal row"
[[ "$tty_text" != *'[CHECK]'* && "$tty_text" != *'[PASS]'* ]] || fail_test "legacy status labels remain"

color_output="$(TERM=xterm-256color SETUP_STATUS_FORCE_TTY=true /bin/bash -c '
  unset NO_COLOR
  source "$1"
  setup_status_info "Information"
  setup_status_warning "Warning"
  setup_status_fail "Failure"
  setup_status_action "Action"
  setup_status_section "Section"
  setup_status_summary "Summary"
' _ "$STATUS_OUTPUT")"
[[ "$color_output" == *$'\033[2m•\033[0m  Information'* ]] || fail_test "information marker is not dim"
[[ "$color_output" == *$'\033[38;5;172m!\033[0m  Warning'* ]] || fail_test "warning marker is not gold"
[[ "$color_output" == *$'\033[38;5;167m✗\033[0m  Failure'* ]] || fail_test "failure marker is not red"
[[ "$color_output" == *$'\033[38;5;204m→\033[0m  Action'* ]] || fail_test "action marker is not pink"
[[ "$color_output" == *$'\033[38;5;204m──\033[0m \033[1mSection\033[0m'* ]] || fail_test "section is not pink and bold"
[[ "$color_output" == *$'\n\n\033[38;5;35m✓\033[0m  \033[1mSummary\033[0m' ]] || fail_test "summary is not a bold result"

# A person gets counts in words and a title; a program gets what it always read, from
# zsh too, which the terminal functions run in.
for shell in /bin/bash zsh; do
  for terminal in true false; do
    counts="$(TERM=xterm-256color NO_COLOR=1 SETUP_STATUS_FORCE_TTY=$terminal COLUMNS=90 "$shell" -c '
      source "$1"
      setup_status_title "Checking" "now"
      setup_status_fail "Tools — 1 failure(s), 0 warning(s), 12 manual follow-up(s)"
      setup_status_warning "10 warning(s), 0 manual follow-up(s)"
      setup_status_summary "0 failure(s), 0 warning(s)" pass "All good"
    ' _ "$STATUS_OUTPUT")"
    if [[ $terminal == true ]]; then
      [[ "$counts" == $'\n✦  Checking  now\n✗  Tools — 1 failure, 12 manual follow-ups\n!  10 warnings\n\n✓  All good' ]]
    else
      [[ "$counts" == $'\n✦  Checking  now\n✗  Tools — 1 failure(s), 0 warning(s), 12 manual follow-up(s)\n!  10 warning(s), 0 manual follow-up(s)\n\n[SUMMARY] 0 failure(s), 0 warning(s)' ]]
    fi || fail_test "$shell printed counts in another way (terminal: $terminal): $counts"
  done
done

color_prompt_output="$(TERM=xterm-256color SETUP_STATUS_FORCE_TTY=true /bin/bash -c '
  unset NO_COLOR
  source "$1"
  setup_status_prompt "Continue? "
  printf "yes\n"
' _ "$STATUS_OUTPUT")"
[[ "$color_prompt_output" == *$'\033[38;5;204m→\033[0m  Continue? yes'* ]] || fail_test "prompt marker is not pink"

no_color_output="$(TERM=xterm-256color NO_COLOR=1 SETUP_STATUS_FORCE_TTY=true /bin/bash -c '
  source "$1"
  setup_status_pass "Color disabled"
  setup_status_prompt "Continue? "
  printf "no\n"
' _ "$STATUS_OUTPUT")"
[[ "$no_color_output" == $'✓  Color disabled\n\n→  Continue? no' ]] || fail_test "NO_COLOR output is not plain"

dumb_output="$(TERM=dumb SETUP_STATUS_FORCE_TTY=true /bin/bash -c '
  unset NO_COLOR
  source "$1"
  setup_status_pass "Dumb terminal"
  setup_status_prompt "Continue? "
  printf "no\n"
' _ "$STATUS_OUTPUT")"
[[ "$dumb_output" == $'✓  Dumb terminal\n\n→  Continue? no' ]] || fail_test "TERM=dumb output is not plain"

# The progress line is cut to the terminal width so its carriage return can
# redraw it, and the next status line replaces it.
progress_output="$(TERM=xterm-256color NO_COLOR=1 SETUP_STATUS_FORCE_TTY=true COLUMNS=20 /bin/bash -c '
  source "$1"
  setup_status_progress "Checking a very long label"
  setup_status_pass "Done"
' _ "$STATUS_OUTPUT")"
[[ "$progress_output" == $'\r\033[K⠿  Checking a very \r\033[K✓  Done' ]] ||
  fail_test "progress line was not cut to the width and replaced: $(printf '%q' "$progress_output")"

# On a real terminal of 40 columns, a long message breaks between words, and titles
# and results are bold.
on_terminal() { # on_terminal SCRIPT [ARGUMENT...]
  python3 -c '
import fcntl, os, pty, struct, sys, termios
pid, terminal = pty.fork()
if pid == 0:
    fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 40, 0, 0))
    os.environ.pop("COLUMNS", None)
    os.environ["TERM"] = "xterm-256color"
    os.execv("/bin/bash", ["bash", "-c", *sys.argv[1:]])
output = b""
try:
    while chunk := os.read(terminal, 4096):
        output += chunk
except OSError:
    pass  # Linux reports the end of a terminal as an error.
os.waitpid(pid, 0)
print(output.decode().replace("\r", ""))
' "$@"
}
terminal_output="$(NO_COLOR=1 on_terminal 'source "$1"; setup_status_pass "$2"; setup_status_detail "$2"' _ \
  "$STATUS_OUTPUT" "Everything this computer needs is installed")"
[[ "$terminal_output" == $'✓  Everything this computer needs is\n   installed\n   Everything this computer needs is\n   installed' ]] ||
  fail_test "a message did not break at the terminal's width: $(printf '%q' "$terminal_output")"
terminal_output="$(unset NO_COLOR; on_terminal 'source "$1"; setup_status_title Title; setup_status_summary x pass Result' _ "$STATUS_OUTPUT")"
[[ "$terminal_output" == *$'\033[1mTitle\033[0m'*$'\033[1mResult\033[0m'* ]] ||
  fail_test "title and result are not bold: $(printf '%q' "$terminal_output")"

# The spinner shows the running command's latest output line, with \r-redrawn
# progress and color escapes reduced to plain text.
command_output="$TMP_ROOT/command-output"
printf 'Downloading\r50%%\r\033[32m100%%\033[0m\n\n' >"$command_output"
TERM=xterm-256color NO_COLOR=1 SETUP_STATUS_FORCE_TTY=true SETUP_STATUS_INTERVAL=0.01 /bin/bash -c '
  source "$1"
  setup_status_start "Installing eza" "$2"
  for _ in {1..200}; do ! grep -q "100%" "$3" || break; sleep 0.05; done
  setup_status_pass "eza installed"
' _ "$STATUS_OUTPUT" "$command_output" "$TMP_ROOT/spinner" >"$TMP_ROOT/spinner"
spinner_tail="$(<"$TMP_ROOT/spinner")"
[[ "$spinner_tail" == *'⠋  Installing eza · 100%'* ]] ||
  fail_test "spinner did not show the command's latest output: $(printf '%q' "$spinner_tail")"

# Only the end of the output is read, which can start in the middle of a character.
printf '✓%.0s' {1..200} >"$command_output"
printf '\nPouring gh' >>"$command_output"
utf8="$(locale -a | awk 'tolower($0) ~ /utf-?8/ { name = $0 } END { print name }')"
latest_line="$(LC_ALL="$utf8" /bin/bash -c 'source "$1"; setup_status_latest_line "$2"' _ "$STATUS_OUTPUT" "$command_output" 2>&1)" || true
[[ "$latest_line" == 'Pouring gh' ]] || fail_test "a cut character broke the latest output: $latest_line"

printf '[PASS] shared status output checks\n'
