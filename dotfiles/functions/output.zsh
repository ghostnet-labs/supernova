#!/usr/bin/env zsh
# What the functions here print, in the look of setup/status_output.sh.
# .zshrc sources every file in dotfiles/functions/.

# _say reads the library when it is first needed, so that new shells don't wait for it.
_say_library="${${(%):-%x}:A:h:h:h}/setup/status_output.sh"

# Print TEXT behind the marker of KIND.
#   _say pass|info|warning|fail|action|detail|title|section|prompt|summary TEXT
#   _say error "NAME: TEXT"   the same as fail, on stderr
#   _say usage NAME TEXT      NAME was called wrongly; returns 2
#   _say head FORMAT TEXT...  the first row of a table, like printf
#   _say table TEXT           a table whose first row has the names of the columns; a
#                             terminal gets no more of each row than fits
#   _say help [TEXT]          a help screen, from TEXT or stdin
#   _say start TEXT [FILE]    a spinner, until the next result or "_say clear"
_say() {
  # The library must not get the user's aliases, and its spinner is no job of theirs.
  emulate -L zsh -o no_aliases -o no_monitor
  # Read the width again each time, because the window can change.
  local kind="$1" SETUP_STATUS_WIDTH=''
  shift
  [[ -z "$_say_library" ]] || { source "$_say_library" && _say_library=''; }
  case "$kind" in
    error) setup_status_fail "$1" >&2 ;;
    usage) setup_status_usage_error "$@" ;;
    head)
      setup_status_color_enabled && argv[1]="$SETUP_STATUS_DIM${1%\\n}$SETUP_STATUS_END\n"
      printf "$@"
      ;;
    table)
      local -a rows=("${(@f)1}")
      if setup_status_is_interactive; then
        setup_status_read_width
        local -i row
        for (( row = 1; row <= ${#rows}; row++ )); do
          (( ${(m)#rows[row]} <= SETUP_STATUS_WIDTH )) ||
            rows[row]="${(mr:SETUP_STATUS_WIDTH - 1:)rows[row]}…"
        done
      fi
      _say head '%s\n' "${rows[1]}"
      (( ${#rows} == 1 )) || print -rl -- "${(@)rows[2,-1]}"
      ;;
    *) "setup_status_$kind" "$@" ;;
  esac
}
