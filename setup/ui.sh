#!/usr/bin/env bash
# Full-screen questions for setup/guide.sh: arrow keys, Enter and a way back.
# Compatible with the Bash 3.2 of macOS.
#
# A screen is text in UI_TEXT: ui_screen starts it, ui_add adds to it, and
# ui_list, ui_checks, ui_buttons or ui_field shows it and waits for the answer.

UI_OPEN=false
UI_TEXT=""
UI_KEY="" UI_KEYS="" UI_POLLING=false
UI_ANSWER=""
# Whether b and Escape go back from this screen.
UI_BACK=false
# Other keys that end ui_list and ui_buttons, with the key itself as the answer.
UI_SHORTCUTS=""
UI_WIDTH=74
# How many options of a long list show at once, in a window of 24 lines.
UI_ROWS=12

# Mid-tones, which can be read on a light and on a dark background.
UI_BOLD=$'\033[1m' UI_DIM=$'\033[2m' UI_END=$'\033[0m'
UI_PINK="" UI_GOLD="" UI_GREEN="" UI_RED="" UI_BUTTON=$'\033[7;1m'
ui_colors() {
  [[ -t 1 ]] || { UI_BOLD="" UI_DIM="" UI_END="" UI_BUTTON=""; return 0; }
  [[ -z "${NO_COLOR+x}" ]] || return 0
  if (($(tput colors 2>/dev/null || printf 8) >= 256)); then
    UI_PINK=$'\033[38;5;204m' UI_GOLD=$'\033[38;5;172m' UI_GREEN=$'\033[38;5;35m' UI_RED=$'\033[38;5;167m'
    UI_BUTTON=$'\033[1;38;5;16;48;5;204m'
  else
    UI_PINK=$'\033[35m' UI_GOLD=$'\033[33m' UI_GREEN=$'\033[32m' UI_RED=$'\033[31m'
  fi
}

# Take over the terminal, and give it back as it was.
ui_open() {
  [[ "$UI_OPEN" == false ]] || return 0
  UI_STTY="$(stty -g)"
  ui_raw
  # Another screen, no cursor, and long lines cut off instead of wrapped.
  printf '\033[?1049h\033[?25l\033[?7l'
  UI_OPEN=true
}

ui_raw() {
  stty -echo -icanon -icrnl min 1 time 0
  UI_POLLING=false UI_KEYS=""
}

# Run a command that asks for something itself, such as sudo, on this screen.
ui_run() {
  local status=0
  stty "$UI_STTY"
  printf '\033[?25h'
  "$@" || status=$?
  printf '\033[?25l'
  ui_raw
  return "$status"
}

ui_close() {
  [[ "$UI_OPEN" == true ]] || return 0
  printf '\033[?7h\033[?25h\033[?1049l'
  stty "$UI_STTY"
  UI_OPEN=false
}

# Wait for a key, or with "poll" for a tenth of a second, and put it in UI_KEY: up,
# down, left, right, enter, escape, delete, or the character. Empty means none.
ui_key() {
  local polling=false
  [[ "${1:-}" != poll ]] || polling=true
  UI_KEY=""
  if [[ -z "$UI_KEYS" ]]; then
    ui_polling "$polling"
    # The x keeps a line break at the end.
    UI_KEYS="$(dd bs=64 count=1 2>/dev/null; printf x)"
    UI_KEYS="${UI_KEYS%x}"
    if [[ "$UI_KEYS" == $'\033' ]]; then
      # An arrow key can arrive in two parts.
      ui_polling true
      UI_KEYS+="$(dd bs=64 count=1 2>/dev/null)"
    fi
    if [[ -z "$UI_KEYS" ]]; then
      # The terminal is gone.
      [[ "$polling" == true ]] || exit 1
      return 0
    fi
  fi
  case "$UI_KEYS" in
    $'\033['[A-D]* | $'\033O'[A-D]*)
      case "${UI_KEYS:2:1}" in A) UI_KEY=up ;; B) UI_KEY=down ;; C) UI_KEY=right ;; D) UI_KEY=left ;; esac
      UI_KEYS="${UI_KEYS:3}"
      ;;
    $'\033['*) UI_KEYS="${UI_KEYS:2}"; UI_KEYS="${UI_KEYS#*[a-zA-Z~]}" ;;
    $'\033'*) UI_KEY=escape UI_KEYS="${UI_KEYS:1}" ;;
    $'\r'* | $'\n'*) UI_KEY=enter UI_KEYS="${UI_KEYS:1}" ;;
    $'\177'* | $'\b'*) UI_KEY=delete UI_KEYS="${UI_KEYS:1}" ;;
    *) UI_KEY="${UI_KEYS:0:1}" UI_KEYS="${UI_KEYS:1}" ;;
  esac
}

ui_polling() {
  [[ "$1" != "$UI_POLLING" ]] || return 0
  if [[ "$1" == true ]]; then stty min 0 time 1; else stty min 1 time 0; fi
  UI_POLLING="$1"
}

# Print TEXT and spaces up to WIDTH characters; printf would count bytes.
ui_pad() {
  local spaces="                                                                              "
  printf '%s%s' "$1" "${spaces:0:$(($2 > ${#1} ? $2 - ${#1} : 0))}"
}

# Start a screen with a title and, at the right, a note.
ui_screen() {
  local title="$1" note="${2:-}"
  UI_TEXT=$'\n'"  ${UI_PINK}✦$UI_END $UI_BOLD$(ui_pad "$title" $((UI_WIDTH - 4 - ${#note})))$UI_END$UI_DIM$note$UI_END"$'\n\n'
}

ui_add() {
  local line
  for line in "$@"; do UI_TEXT+="${line:+  $line}"$'\n'; done
}

# Add a long text, broken between words.
ui_add_wrapped() {
  local line
  while IFS= read -r line; do ui_add "$line"; done < <(fold -s -w "$((UI_WIDTH - 2))" <<<"$1")
}

ui_show() {
  printf '\033[H%s\033[J' "${UI_TEXT//$'\n'/$'\033[K\n'}"
}

# Let the user pick one of the options, "value|label|text" each, and put its value
# in UI_ANSWER. $1 is the value to start on. Fails when they go back.
ui_list() { ui_choose list "$@"; }
ui_buttons() { ui_choose buttons "$@"; }
# Let the user turn options on and off. $1 has the values of those that are off, with
# a space around each, and UI_ANSWER gets them in the same way.
ui_checks() { ui_choose checks "$@"; }

# The last line of a screen with a choice: the keys that work, $1 for the choice.
ui_add_keys() {
  local keys="${1:-Enter to choose}, arrow keys to move"
  [[ "$UI_BACK" == false ]] || keys+=", b to go back"
  ui_add "" "$UI_DIM$keys$UI_END"
}

ui_choose() {
  local kind="$1" start="$2" base="$UI_TEXT" option label text i at=0 width=12 first more mark keys=""
  shift 2
  [[ "$kind" != checks ]] || keys="Space to change, Enter when done"
  for ((i = 1; i <= $#; i++)); do
    option="${!i}"
    [[ "${option%%|*}" != "$start" ]] || at=$((i - 1))
    label="${option#*|}" label="${label%%|*}"
    ((${#label} < width)) || width=$((${#label} + 1))
  done
  while :; do
    UI_TEXT="$base"
    [[ "$kind" != buttons ]] || UI_TEXT+="  "
    # A long list shows the part around the choice.
    first=$((at - UI_ROWS / 2)) more=$(($# - UI_ROWS))
    ((first < more)) || first=$more
    ((first > 0)) || first=0
    ((more <= 0)) || ui_add "$UI_DIM  $( ((first == 0)) || printf '↑ %s more' "$first")$UI_END"
    for ((i = first + 1; i <= $# && i <= first + UI_ROWS; i++)); do
      option="${!i}" label="${option#*|}" mark=""
      text="${label#*|}" label="${label%%|*}"
      if [[ "$kind" == checks ]]; then
        mark="${UI_GREEN}✓$UI_END "
        [[ "$start" != *" ${option%%|*} "* ]] || mark="· "
      fi
      if [[ "$kind" == buttons ]]; then
        if ((i - 1 == at)); then UI_TEXT+="$UI_BUTTON $label $UI_END "; else UI_TEXT+=" $label  "; fi
      elif ((i - 1 == at)); then
        ui_add "${UI_PINK}❯$UI_END $mark$UI_BOLD$(ui_pad "$label" "$width")$UI_END $text"
      else
        ui_add "  $mark$(ui_pad "$label" "$width") $UI_DIM$text$UI_END"
      fi
    done
    ((more <= 0)) || ui_add "$UI_DIM  $( ((first == more)) || printf '↓ %s more' "$((more - first))")$UI_END"
    [[ "$kind" != buttons ]] || UI_TEXT+=$'\n'
    ui_add_keys "$keys"
    ui_show
    ui_key
    case "$UI_KEY" in
      up | left) at=$(((at + $# - 1) % $#)) ;;
      down | right) at=$(((at + 1) % $#)) ;;
      enter)
        option="$((at + 1))" option="${!option}"
        if [[ "$kind" == checks ]]; then UI_ANSWER="$start"; else UI_ANSWER="${option%%|*}"; fi
        return 0
        ;;
      " ")
        [[ "$kind" == checks ]] || continue
        option="$((at + 1))" option="${!option}" option="${option%%|*}"
        if [[ "$start" == *" $option "* ]]; then start="${start/ $option / }"; else start+="$option "; fi
        ;;
      b | escape) [[ "$UI_BACK" == false ]] || return 1 ;;
      ?) [[ "$UI_SHORTCUTS" != *"$UI_KEY"* ]] || { UI_ANSWER="$UI_KEY"; return 0; } ;;
    esac
  done
}

# Let the user edit $2, shown after the label $1, and put it in UI_ANSWER. Fails
# when they go back, with Escape.
ui_field() {
  local label="$1" value="$2" base="$UI_TEXT" shown
  while :; do
    shown="$value"
    ((${#shown} <= UI_WIDTH - ${#label} - 6)) || shown="…${shown:$((${#shown} - UI_WIDTH + ${#label} + 7))}"
    UI_TEXT="$base"
    ui_add "$label  $UI_BOLD$shown$UI_END${UI_PINK}▏$UI_END" "" "${UI_DIM}Enter to continue, Escape to go back$UI_END"
    ui_show
    ui_key
    case "$UI_KEY" in
      enter) UI_ANSWER="$value"; return 0 ;;
      escape) return 1 ;;
      delete) value="${value%?}" ;;
      up | down | left | right | '') ;;
      $'\025') value="" ;;
      [[:cntrl:]]) ;;
      *) value+="$UI_KEY" ;;
    esac
  done
}
