#!/usr/bin/env bash
# The look of everything that prints here: one line for each result, with a marker in
# front. Compatible with the Bash 3.2 of macOS, and with zsh for dotfiles/functions.
#
# In a terminal it is for a person. Redirected output is plain and has every number,
# because Setup Doctor, supernova-update and the release scripts read it.

# Closing a window sends SIGHUP twice, and the second one can stop a script before its
# EXIT trap has removed its temporary files. So the first one ends it as usual.
[[ -z "${BASH_VERSION:-}" ]] || trap 'trap "" HUP; exit 129' HUP

SETUP_STATUS_ACTIVE=false
SETUP_STATUS_LABEL=""
SETUP_STATUS_SPINNER_PID=""
SETUP_STATUS_INTERVAL="${SETUP_STATUS_INTERVAL:-0.08}"
SETUP_STATUS_WIDTH=""
SETUP_STATUS_WRAPPED=""
SETUP_STATUS_WORDS=""
SETUP_STATUS_BOLDED=""
# Mid-tones, which can be read on a light and on a dark background.
SETUP_STATUS_BOLD=$'\033[1m' SETUP_STATUS_DIM=$'\033[2m' SETUP_STATUS_END=$'\033[0m'
case "${COLORTERM:-} ${TERM:-}" in
  truecolor* | 24bit* | *256color* | *-direct | *ghostty* | *kitty*)
    SETUP_STATUS_PINK=$'\033[38;5;204m' SETUP_STATUS_GOLD=$'\033[38;5;172m'
    SETUP_STATUS_GREEN=$'\033[38;5;35m' SETUP_STATUS_RED=$'\033[38;5;167m'
    ;;
  *)
    SETUP_STATUS_PINK=$'\033[35m' SETUP_STATUS_GOLD=$'\033[33m'
    SETUP_STATUS_GREEN=$'\033[32m' SETUP_STATUS_RED=$'\033[31m'
    ;;
esac

# Tell setup/guide.sh, which shows the progress, what happens here: an event and
# its values, one line each.
setup_progress() {
  local IFS=$'\t'
  [[ -z "${SETUP_PROGRESS_FILE:-}" ]] || printf '%s\n' "$*" >>"$SETUP_PROGRESS_FILE"
}

setup_status_is_interactive() {
  [[ "${TERM:-}" != dumb ]] &&
    [[ "${SETUP_STATUS_FORCE_TTY:-false}" == true || -t 1 ]]
}

setup_status_color_enabled() {
  setup_status_is_interactive && [[ -z "${NO_COLOR+x}" ]]
}

# Set SETUP_STATUS_WIDTH to the terminal's columns, read once; a live line longer
# than this would wrap and defeat the carriage return that redraws it. Printing
# the width instead would lose it with the caller's $(), and read it every time.
setup_status_read_width() {
  [[ -z "$SETUP_STATUS_WIDTH" ]] || return 0
  SETUP_STATUS_WIDTH="${COLUMNS:-}"
  if [[ ! "$SETUP_STATUS_WIDTH" =~ ^[0-9]+$ ]]; then
    # tput needs its output or errors on the terminal; without either it says 80.
    { SETUP_STATUS_WIDTH="$(stty size <&3 2>/dev/null)" || true; } 3>&1
    SETUP_STATUS_WIDTH="${SETUP_STATUS_WIDTH#* }"
  fi
  [[ "$SETUP_STATUS_WIDTH" =~ ^[1-9][0-9]*$ ]] || SETUP_STATUS_WIDTH=80
}

# The last non-empty line a command wrote to FILE, without terminal escapes;
# progress bars that redraw with \r count as separate lines. LC_ALL=C because the
# first character can be cut in half.
setup_status_latest_line() {
  tail -c 400 "$1" 2>/dev/null | LC_ALL=C tr '\r' '\n' |
    LC_ALL=C sed -e $'s/\033\\[[0-9;?]*[A-Za-z]//g' -e 's/^==> //' -e '/^[[:space:]]*$/d' | tail -n 1
}

# One transient line naming the current step; the next status line replaces it.
setup_status_progress() {
  local text="$1"

  setup_status_is_interactive || return 0
  setup_status_stop_animation
  setup_status_read_width
  text="${text:0:$((SETUP_STATUS_WIDTH - 4))}"
  printf '\r\033[K'
  setup_status_line '⠿' "$SETUP_STATUS_PINK" "$text"
  SETUP_STATUS_ACTIVE=true
}

setup_status_stop_animation() {
  [[ -n "$SETUP_STATUS_SPINNER_PID" ]] || return 0
  kill -TERM "$SETUP_STATUS_SPINNER_PID" 2>/dev/null || true
  wait "$SETUP_STATUS_SPINNER_PID" 2>/dev/null || true
  SETUP_STATUS_SPINNER_PID=""
}

setup_status_clear() {
  setup_status_stop_animation
  if [[ "$SETUP_STATUS_ACTIVE" == true ]] && setup_status_is_interactive; then
    printf '\r\033[K'
  fi
  SETUP_STATUS_ACTIVE=false
  SETUP_STATUS_LABEL=""
}

# Animate LABEL until the next status line. With OUTPUT_FILE, also show the
# latest line the running command wrote there.
setup_status_start() {
  local label="$1"
  local output_file="${2:-}"

  setup_status_clear
  SETUP_STATUS_ACTIVE=true
  SETUP_STATUS_LABEL="$label"
  setup_status_is_interactive || return 0
  setup_status_read_width

  (
    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local index=0
    local timer_pid=""
    local latest=""
    local line
    # An interactive zsh saves its history when this ends, too.
    unset HISTFILE
    trap '[[ -n "$timer_pid" ]] && kill -TERM "$timer_pid" 2>/dev/null; exit 0' INT TERM
    while true; do
      # Re-read the command's output every fifth frame.
      if [[ -n "$output_file" ]] && (( index % 5 == 0 )); then
        latest="$(setup_status_latest_line "$output_file")"
        # sudo asks on the terminal with the echo off, and this line hides the question.
        [[ "$({ stty -a </dev/tty; } 2>/dev/null)" != *" -echo "* ]] || latest="enter your password"
      fi
      line="$label${latest:+ · $latest}"
      line="${line:0:$((SETUP_STATUS_WIDTH - 4))}"
      printf '\r\033[K'
      # zsh counts from 1, except in a slice.
      setup_status_line "${frames[@]:$index:1}" "$SETUP_STATUS_PINK" "$line"
      index=$(((index + 1) % ${#frames[@]}))
      sleep "$SETUP_STATUS_INTERVAL" &
      timer_pid=$!
      wait "$timer_pid" 2>/dev/null || true
      timer_pid=""
    done
  ) &
  SETUP_STATUS_SPINNER_PID=$!
}

# Set SETUP_STATUS_WRAPPED to message $1, broken between words where the terminal
# would break it anywhere, and lined up behind its marker. Not printed: inside a
# $() there is no terminal to ask.
setup_status_wrap() {
  local line gap=$'\n   '
  setup_status_count_in_words "$1"
  SETUP_STATUS_WRAPPED="$SETUP_STATUS_WORDS"
  setup_status_is_interactive || return 0
  setup_status_read_width
  ((${#SETUP_STATUS_WORDS} + 3 > SETUP_STATUS_WIDTH && SETUP_STATUS_WIDTH >= 20)) || return 0
  SETUP_STATUS_WRAPPED=""
  while IFS= read -r line; do
    SETUP_STATUS_WRAPPED+="${SETUP_STATUS_WRAPPED:+$gap}${line% }"
  done < <(fold -s -w "$((SETUP_STATUS_WIDTH - 4))" <<<"$SETUP_STATUS_WORDS")
}

# Set SETUP_STATUS_WORDS to message $1. For a person, "1 failure(s), 0 warning(s), 2
# manual follow-up(s)" is "1 failure, 2 manual follow-ups".
setup_status_count_in_words() {
  SETUP_STATUS_WORDS="$1"
  [[ "$1" == *"(s)"* ]] && setup_status_is_interactive || return 0
  SETUP_STATUS_WORDS="$(sed -E -e ':zero' -e 's/(^|[^0-9])0 [a-z -]+\(s\)(, )?/\1/' -e 't zero' -e 's/, $//' \
    -e 's/(^|[^0-9])1 ([a-z -]+)\(s\)/\11 \2/g' -e 's/\(s\)/s/g' <<<"$1")"
}

# Print marker $1 in color $2, and text $3 behind it, without a line break.
setup_status_line() {
  if setup_status_color_enabled; then
    printf '%s%s%s  %s' "$2" "$1" "$SETUP_STATUS_END" "$3"
  else
    printf '%s  %s' "$1" "$3"
  fi
}

# Print a result in place of the live line.
setup_status_finish() {
  setup_status_wrap "$3"
  setup_status_clear
  setup_status_line "$1" "$2" "$SETUP_STATUS_WRAPPED"
  printf '\n'
}

setup_status_pass() { setup_status_finish '✓' "$SETUP_STATUS_GREEN" "$1"; }
setup_status_info() { setup_status_finish '•' "$SETUP_STATUS_DIM" "$1"; }
setup_status_warning() { setup_status_finish '!' "$SETUP_STATUS_GOLD" "$1"; }
setup_status_fail() { setup_status_finish '✗' "$SETUP_STATUS_RED" "$1"; }
setup_status_action() { setup_status_finish '→' "$SETUP_STATUS_PINK" "$1"; }

# More about the line above it.
setup_status_detail() {
  setup_status_clear
  setup_status_wrap "$1"
  printf '   %s\n' "$SETUP_STATUS_WRAPPED"
}

# Say on stderr that command $1 was called wrongly, and why. Fails with exit code 2.
setup_status_usage_error() {
  setup_status_fail "$1: $2" >&2
  setup_status_detail "Run '$1 --help' for usage." >&2
  return 2
}

setup_status_prompt() {
  setup_status_clear
  printf '\n'
  setup_status_line '→' "$SETUP_STATUS_PINK" "$1"
}

# Set SETUP_STATUS_BOLDED to text $1, in bold in a terminal. Printing it instead would
# need the caller's $(), where the output is never a terminal.
setup_status_bold() {
  SETUP_STATUS_BOLDED="$1"
  ! setup_status_color_enabled || SETUP_STATUS_BOLDED="$SETUP_STATUS_BOLD$1$SETUP_STATUS_END"
}

# Show help text $1, or else stdin: sections "Usage:", "Description:" and so on, as in
# AGENTS.md. A person gets the sections and names highlighted; programs get the text.
setup_status_help() {
  local pink='' bold='' dim='' end='' text="${1:-}"
  # Not with cat, because help also has to work when PATH is broken.
  (($#)) || IFS= read -r -d '' text || true
  text="${text%$'\n'}"
  if ! setup_status_is_interactive; then
    printf '%s\n' "$text"
    return
  fi
  if setup_status_color_enabled; then
    pink="$SETUP_STATUS_PINK" bold="$SETUP_STATUS_BOLD" dim="$SETUP_STATUS_DIM" end="$SETUP_STATUS_END"
  fi
  printf '\n%s\n\n' "$text" | awk -v pink="$pink" -v bold="$bold" -v dim="$dim" -v end="$end" '
    /^[A-Z][a-z]+:$/ {
      section = substr($0, 1, length($0) - 1)
      print pink "──" end " " bold section end
      next
    }
    section !~ /^(Usage|Description|Examples)$/ && /^  [^ ]/ {
      rest = substr($0, 3)
      name = match(rest, /  +/) ? substr(rest, 1, RSTART - 1) : rest
      $0 = "  " bold name end substr(rest, length(name) + 1)
    }
    { gsub(/\(default[^)]*\)/, dim "&" end); print }
  '
}

# What a command is about to do or show, and a note.
setup_status_title() {
  setup_status_clear
  printf '\n'
  setup_status_bold "$1"
  setup_status_line '✦' "$SETUP_STATUS_PINK" "$SETUP_STATUS_BOLDED"
  if setup_status_color_enabled; then
    printf '%s\n' "${2:+  $SETUP_STATUS_DIM$2$SETUP_STATUS_END}"
  else
    printf '%s\n' "${2:+  $2}"
  fi
}

setup_status_section() {
  setup_status_clear
  if setup_status_color_enabled; then
    printf '\n%s──%s %s%s%s\n' "$SETUP_STATUS_PINK" "$SETUP_STATUS_END" "$SETUP_STATUS_BOLD" "$1" "$SETUP_STATUS_END"
  else
    printf '\n── %s\n' "$1"
  fi
}

# How it ended. $1 is what programs read. A person gets $3, or else $1, behind the
# marker of kind $2: pass, info, warning or fail.
setup_status_summary() {
  setup_status_clear
  printf '\n'
  if setup_status_is_interactive; then
    setup_status_count_in_words "${3:-$1}"
    setup_status_bold "$SETUP_STATUS_WORDS"
    "setup_status_${2:-pass}" "$SETUP_STATUS_BOLDED"
  else
    printf '[SUMMARY] %s\n' "$1"
  fi
}
