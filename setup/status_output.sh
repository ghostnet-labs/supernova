#!/usr/bin/env bash
# Shared one-row terminal status output. Compatible with macOS Bash 3.2.

SETUP_STATUS_ACTIVE=false
SETUP_STATUS_LABEL=""
SETUP_STATUS_SPINNER_PID=""
SETUP_STATUS_INTERVAL="${SETUP_STATUS_INTERVAL:-0.08}"
SETUP_STATUS_WIDTH=""
SETUP_STATUS_COLOR_RESET=$'\033[0m'
SETUP_STATUS_COLOR_GREEN=$'\033[32m'
SETUP_STATUS_COLOR_CYAN=$'\033[36m'
SETUP_STATUS_COLOR_YELLOW=$'\033[33m'
SETUP_STATUS_COLOR_RED=$'\033[31m'
SETUP_STATUS_COLOR_BLUE=$'\033[34m'
SETUP_STATUS_COLOR_BOLD=$'\033[1m'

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

# Terminal columns, read once; a live line longer than this would wrap and
# defeat the carriage return that redraws it.
setup_status_width() {
  if [[ -z "$SETUP_STATUS_WIDTH" ]]; then
    SETUP_STATUS_WIDTH="${COLUMNS:-}"
    [[ "$SETUP_STATUS_WIDTH" =~ ^[0-9]+$ ]] || SETUP_STATUS_WIDTH="$(tput cols 2>/dev/null)" || true
    [[ "$SETUP_STATUS_WIDTH" =~ ^[0-9]+$ ]] || SETUP_STATUS_WIDTH=80
  fi
  printf '%s\n' "$SETUP_STATUS_WIDTH"
}

# The last non-empty line a command wrote to FILE, without terminal escapes;
# progress bars that redraw with \r count as separate lines. LC_ALL=C because the
# first character can be cut in half.
setup_status_latest_line() {
  tail -c 400 "$1" 2>/dev/null | LC_ALL=C tr '\r' '\n' |
    LC_ALL=C sed -e $'s/\033\\[[0-9;?]*[A-Za-z]//g' -e '/^[[:space:]]*$/d' | tail -n 1
}

# One transient line naming the current step; the next status line replaces it.
setup_status_progress() {
  local text="$1"
  local width

  setup_status_is_interactive || return 0
  setup_status_stop_animation
  width="$(setup_status_width)"
  text="${text:0:$((width - 4))}"
  if setup_status_color_enabled; then
    printf '\r\033[K%s⠿%s  %s' "$SETUP_STATUS_COLOR_CYAN" "$SETUP_STATUS_COLOR_RESET" "$text"
  else
    printf '\r\033[K⠿  %s' "$text"
  fi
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
  local width

  setup_status_clear
  SETUP_STATUS_ACTIVE=true
  SETUP_STATUS_LABEL="$label"
  setup_status_is_interactive || return 0
  width="$(setup_status_width)"

  (
    local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local index=0
    local timer_pid=""
    local latest=""
    local line
    trap '[[ -n "$timer_pid" ]] && kill -TERM "$timer_pid" 2>/dev/null; exit 0' INT TERM
    while true; do
      # Re-read the command's output every fifth frame.
      if [[ -n "$output_file" ]] && (( index % 5 == 0 )); then
        latest="$(setup_status_latest_line "$output_file")"
      fi
      line="$label${latest:+ · $latest}"
      line="${line:0:$((width - 4))}"
      if setup_status_color_enabled; then
        printf '\r\033[K%s%s%s  %s' "$SETUP_STATUS_COLOR_CYAN" "${frames[$index]}" "$SETUP_STATUS_COLOR_RESET" "$line"
      else
        printf '\r\033[K%s  %s' "${frames[$index]}" "$line"
      fi
      index=$(((index + 1) % ${#frames[@]}))
      sleep "$SETUP_STATUS_INTERVAL" &
      timer_pid=$!
      wait "$timer_pid" 2>/dev/null || true
      timer_pid=""
    done
  ) &
  SETUP_STATUS_SPINNER_PID=$!
}

# Break a message between words where the terminal would break it anywhere, and
# line it up behind its marker.
setup_status_wrap() {
  local width line first=true
  width="$(setup_status_width)"
  if ! setup_status_is_interactive || ((${#1} + 3 <= width || width < 20)); then
    printf '%s\n' "$1"
    return
  fi
  while IFS= read -r line; do
    [[ "$first" == true ]] || printf '   '
    first=false
    printf '%s\n' "${line% }"
  done < <(fold -s -w "$((width - 4))" <<<"$1")
}

setup_status_finish() {
  local glyph="$1"
  local message
  local color="$3"
  message="$(setup_status_wrap "$2")"

  setup_status_stop_animation
  if [[ "$SETUP_STATUS_ACTIVE" == true ]] && setup_status_is_interactive; then
    printf '\r\033[K'
  fi
  if setup_status_color_enabled; then
    printf '%s%s%s  %s\n' "$color" "$glyph" "$SETUP_STATUS_COLOR_RESET" "$message"
  else
    printf '%s  %s\n' "$glyph" "$message"
  fi
  SETUP_STATUS_ACTIVE=false
  SETUP_STATUS_LABEL=""
}

setup_status_pass() {
  setup_status_finish '✓' "$1" "$SETUP_STATUS_COLOR_GREEN"
}

setup_status_info() {
  setup_status_finish '•' "$1" "$SETUP_STATUS_COLOR_CYAN"
}

setup_status_warning() {
  setup_status_finish '!' "$1" "$SETUP_STATUS_COLOR_YELLOW"
}

setup_status_fail() {
  setup_status_finish '✗' "$1" "$SETUP_STATUS_COLOR_RED"
}

setup_status_action() {
  setup_status_clear
  if setup_status_color_enabled; then
    printf '%s→%s  %s\n' "$SETUP_STATUS_COLOR_CYAN" "$SETUP_STATUS_COLOR_RESET" "$1"
  else
    printf '→  %s\n' "$1"
  fi
}

setup_status_detail() {
  setup_status_clear
  # Details intentionally carry no semantic marker or color of their own.
  printf '   %s\n' "$(setup_status_wrap "$1")"
}

setup_status_prompt() {
  setup_status_clear
  if setup_status_color_enabled; then
    printf '\n%s→%s  %s' "$SETUP_STATUS_COLOR_CYAN" "$SETUP_STATUS_COLOR_RESET" "$1"
  else
    printf '\n→  %s' "$1"
  fi
}

setup_status_section() {
  setup_status_clear
  if setup_status_color_enabled; then
    printf '\n%s──%s %s\n' "$SETUP_STATUS_COLOR_BLUE" "$SETUP_STATUS_COLOR_RESET" "$1"
  else
    printf '\n── %s\n' "$1"
  fi
}

setup_status_summary() {
  setup_status_clear
  if setup_status_color_enabled; then
    printf '\n%s[SUMMARY]%s %s\n' "$SETUP_STATUS_COLOR_BOLD" "$SETUP_STATUS_COLOR_RESET" "$1"
  else
    printf '\n[SUMMARY] %s\n' "$1"
  fi
}
