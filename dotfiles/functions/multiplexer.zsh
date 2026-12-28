#!/usr/bin/env zsh
# Herdr and tmux: tmux_all_panes, tw, and tkill.
# .zshrc sources every file in dotfiles/functions/.

_tmux_all_panes_help() {
  _say help <<'EOF'
Usage:
  tmux_all_panes COMMAND

Description:
  Send one command followed by Enter to every pane in the current tmux
  session.

Options:
  -h, --help  Show this help.

Examples:
  tmux_all_panes 'git status -sb'
  tmux_all_panes 'source ~/.zshrc'
  tmux_all_panes 'cd ~/dev && git status --short'
EOF
}

# Run a command in all panes of a tmux session.
# toolbox: multiplexer tmux | Send one command to every tmux pane.
# toolbox-args: COMMAND
# toolbox-example: tmux_all_panes 'git status -sb'
# toolbox-example: tmux_all_panes 'source ~/.zshrc'
tmux_all_panes() {
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _tmux_all_panes_help
    return 0
  fi

  local cmd="$*"
  if [ -z "$cmd" ]; then
    _say usage tmux_all_panes "no command provided"
    return 1
  fi

  for pane in $(tmux list-panes -F '#P'); do
    tmux send-keys -t "$pane" "$cmd" C-m
  done
}

_tw_help() {
  _say help <<'EOF'
Usage:
  tw [OPTIONS] [NAME]
  tw [OPTIONS] (-p | --projects | projects)
  tw [OPTIONS] (-k | --kill) [NAME | --all]
  tw [OPTIONS] -ls

Description:
  Open Herdr, or one of its workspaces by name, browse local Git projects, or
  do the same with tmux sessions. Inside a multiplexer, tw uses that one.

  To switch between them, detach with Ctrl-a d and run tw with the other
  option.

Options:
  -p, --projects  Pick a project and open it.
  -k, --kill      Pick what to kill, or kill NAME. The same as tkill.
  -ls             List Herdr workspaces or tmux sessions.
  -H, --herdr     Use Herdr for this invocation.
  -t, --tmux      Use tmux for this invocation.
  -h, --help      Show this help.

Examples:
  tw
  tw -p
  tw validation
  tw -k
  tw -k validation
  tw -ls
  tw -t
  tw -t validation

Environment:
  TW_BACKEND       Default outside a multiplexer: herdr (default) or tmux.
  TW_PROJECT_ROOT  Directory containing projects (default: ~/dev).
EOF
}

# Print the multiplexer this shell runs in, or nothing outside one.
_tw_current() {
  if [[ -n "${TMUX:-}" ]]; then
    print -r -- tmux
  elif [[ "${HERDR_ENV:-}" == 1 ]]; then
    print -r -- herdr
  fi
}

_tw_select_backend() {
  local requested="${1:-${2:-${TW_BACKEND:-herdr}}}"

  case "$requested" in
    tmux|herdr) print -r -- "$requested" ;;
    zellij) print -r -- herdr ;; # A TW_BACKEND from before Herdr replaced it.
    *)
      _say usage tw "TW_BACKEND must be 'herdr' or 'tmux' (got: $requested)"
      return 2
      ;;
  esac
}

_tw_tmux() {
  local navigator="${DOTFILE_DIR:-${SETUP_DIR:-$HOME/dev/supernova}/dotfiles}/.bin/tmux-fzf"
  if [[ "${1:-}" == "-p" || "${1:-}" == "--projects" || "${1:-}" == "projects" ]]; then
    if [[ ! -x "$navigator" ]]; then
      _say error "tw: tmux project launcher is unavailable: $navigator"
      return 1
    fi
    "$navigator" projects
    return
  fi

  local change
  [[ -n "${TMUX:-}" ]] && change="switch-client" || change="attach-session"

  if [[ "${1:-}" == "-ls" ]]; then
    tmux list-sessions
    return
  fi

  if [[ -n "${1:-}" ]]; then
    # Between = and :, tmux takes the exact name, also one with a dot, and not the start
    # of another name.
    if ! tmux has-session -t "=$1:" 2>/dev/null; then
      _say action "Creating new session: $1"
      if [[ -n "${TMUX:-}" ]]; then
        # Inside tmux: create detached, then switch
        tmux new-session -d -s "$1" -n "$1" && tmux switch-client -t "=$1:"
      else
        # Outside tmux: create and attach in one step
        tmux new-session -s "$1" -n "$1"
      fi
    else
      tmux $change -t "=$1:"
    fi
    return
  fi

  if ! tmux list-sessions &>/dev/null; then
    _say info "No tmux sessions running. Create one with: tw <session-name>"
    return 1
  fi

  if [[ ! -x "$navigator" ]]; then
    _say error "tw: tmux navigator is unavailable: $navigator"
    return 1
  fi
  "$navigator" navigate
}

# Run herdr without the variables of a tmux that this shell was started from.
_tw_herdr_run() {
  env -u TMUX -u TMUX_PANE herdr "$@"
}

# Start Herdr's server in the background when it isn't running yet.
_tw_herdr_start() {
  _tw_herdr_run workspace list &>/dev/null && return
  _tw_herdr_run server </dev/null &>/dev/null &!
  local attempt
  for attempt in {1..50}; do
    _tw_herdr_run workspace list &>/dev/null && return
    sleep 0.1
  done
  _say error "tw: Herdr did not start; see ~/.config/herdr/herdr-server.log"
  return 1
}

# Focus the workspace called NAME, or create it in DIRECTORY.
_tw_herdr_open() {
  local name="$1" directory="$2" workspaces id
  _tw_herdr_start || return
  workspaces="$(_tw_herdr_run workspace list)" || return
  id="$(jq -r --arg name "$name" \
    'first(.result.workspaces[] | select(.label == $name) | .workspace_id) // empty' <<<"$workspaces")" || return
  if [[ -n "$id" ]]; then
    _tw_herdr_run workspace focus "$id" >/dev/null || return
  else
    _tw_herdr_run workspace create --cwd "$directory" --label "$name" --focus >/dev/null || return
  fi
  [[ "${HERDR_ENV:-}" == 1 ]] || _tw_herdr_run
}

_tw_herdr() {
  if ! command -v herdr >/dev/null; then
    _say error "tw: herdr is not installed; run: supernova fix"
    return 1
  fi

  case "${1:-}" in
    "")
      if [[ "${HERDR_ENV:-}" == 1 ]]; then
        _say info "Already in Herdr. Press Ctrl-a w to search panes, or run: tw -p"
      else
        _tw_herdr_run
      fi
      ;;
    -ls)
      local workspaces
      if ! workspaces="$(_tw_herdr_run workspace list 2>/dev/null)"; then
        _say info "Herdr is not running. Start it with: tw"
        return 1
      fi
      jq -r '.result.workspaces[].label' <<<"$workspaces"
      ;;
    -p|--projects|projects)
      local root="${TW_PROJECT_ROOT:-$HOME/dev}" project
      local -a projects
      projects=("$root"/*/.git(N:h:t))
      if (( ! ${#projects} )); then
        _say error "tw: no Git projects in $root"
        return 1
      fi
      project="$(print -rl -- "${projects[@]}" | fzf --prompt='project > ')" || return 0
      _tw_herdr_open "$project" "$root/$project"
      ;;
    -*)
      _say usage tw "unknown option: $1"
      return 2
      ;;
    *) _tw_herdr_open "$1" "$PWD" ;;
  esac
}

# toolbox: multiplexer herdr tmux | Navigate projects and multiplexer sessions.
# toolbox-args: [--herdr | --tmux] [SESSION | --projects | --kill [SESSION | --all] | -ls]
# toolbox-example: tw
# toolbox-example: tw -p
# toolbox-example: tw -k
# toolbox-example: tw -t
# toolbox-example: tw -ls
# toolbox-example: tw validation
tw () {
  local requested_backend=""
  case "${1:-}" in
    -t|--tmux) requested_backend="tmux"; shift ;;
    -H|--herdr) requested_backend="herdr"; shift ;;
  esac

  if (( ${argv[(I)(-h|--help)]} )); then
    _tw_help
    return 0
  fi
  if [[ "${1:-}" == "-k" || "${1:-}" == "--kill" ]]; then
    tkill ${requested_backend:+--$requested_backend} "${@:2}"
    return
  fi
  if (( $# > 1 )); then
    _say usage tw "wrong number of arguments"
    return 2
  fi

  local backend current="$(_tw_current)"
  backend="$(_tw_select_backend "$requested_backend" "$current")" || return
  # Both use Ctrl-a, so one inside the other would never see its keys.
  if [[ -n "$current" && "$backend" != "$current" && "${1:-}" != "-ls" ]]; then
    _say error "tw: this shell is inside $current; detach with Ctrl-a d, then run: tw --$backend"
    return 1
  fi
  "_tw_$backend" "$@"
}

_tkill_help() {
  _say help <<'EOF'
Usage:
  tkill [OPTIONS] [NAME]

Description:
  Kill Herdr workspaces or tmux sessions, with everything that runs in them.
  Without NAME, pick them from a list: Tab marks one, and Enter kills the
  marked ones. Inside a multiplexer, tkill uses that one.

Options:
  --all        Kill all of them, after a confirmation.
  -H, --herdr  Use Herdr for this invocation.
  -t, --tmux   Use tmux for this invocation.
  -h, --help   Show this help.

Examples:
  tkill
  tkill validation
  tkill --all
  tkill -t

Environment:
  TW_BACKEND  Default outside a multiplexer: herdr (default) or tmux.
EOF
}

# Print the ID, name and contents of each Herdr workspace or tmux session, between tabs.
_tkill_list() {
  if [[ "$1" == tmux ]]; then
    # tmux can print a tab as _, but its names have no colons.
    tmux list-sessions -F '#{session_id}:#S:#{session_windows} win#{?session_attached, (attached),}' \
      2>/dev/null | tr : '\t'
    return
  fi
  # Herdr closes a repository's workspace only after those of its worktrees.
  _tw_herdr_run workspace list 2>/dev/null | jq -r '
    def count(word): "\(.) \(word)\(if . == 1 then "" else "s" end)";
    .result.workspaces | sort_by(.worktree.is_linked_worktree != true)[] |
    [.workspace_id, .label, (.tab_count | count("tab")) + ", " + (.pane_count | count("pane")) +
      if .agent_status == "unknown" then "" else ", agent \(.agent_status)" end] | @tsv'
}

# Kill the Herdr workspace or tmux session with ID.
_tkill_one() {
  if [[ "$1" == tmux ]]; then
    tmux kill-session -t "$2"
    return
  fi
  local reply
  reply="$(_tw_herdr_run workspace close "$2" 2>&1)" && return
  jq -r 'if .error.code == "workspace_group_close_required"
    then "its worktrees are still open; kill those too" else .error.message end' <<<"$reply" 2>/dev/null ||
    print -r -- "$reply"
  return 1
}

# toolbox: multiplexer herdr tmux | Kill Herdr workspaces or tmux sessions.
# toolbox-args: [--herdr | --tmux] [SESSION | --all]
# toolbox-example: tkill
# toolbox-example: tkill validation
# toolbox-example: tkill --all
# toolbox-example: tkill -t
tkill () {
  local requested_backend=""
  case "${1:-}" in
    -t|--tmux) requested_backend="tmux"; shift ;;
    -H|--herdr) requested_backend="herdr"; shift ;;
  esac

  if (( ${argv[(I)(-h|--help)]} )); then
    _tkill_help
    return 0
  fi
  if (( $# > 1 )); then
    _say usage tkill "wrong number of arguments"
    return 2
  fi
  if [[ "${1:-}" == -* && "$1" != "--all" ]]; then
    _say usage tkill "unknown option: $1"
    return 2
  fi

  local backend here="" things="Herdr workspaces" tab=$'\t'
  backend="$(_tw_select_backend "$requested_backend" "$(_tw_current)")" || return
  if [[ "$backend" == tmux ]]; then
    things="tmux sessions"
    [[ -z "${TMUX:-}" ]] || here="$(tmux display-message -p '#{session_id}')"
  elif [[ "${HERDR_ENV:-}" == 1 ]]; then
    here="${HERDR_WORKSPACE_ID:-}"
  fi

  local -a items
  items=("${(@f)$(_tkill_list "$backend")}")
  items=("${(@)items:#}")
  if (( ! ${#items} )); then
    _say info "There are no $things to kill."
    return 1
  fi

  if [[ "${1:-}" == "--all" ]]; then
    _say prompt "Kill all ${#items} $things? [y/N] " >&2
    read -q || {
      print
      _say info "Aborted."
      return 1
    }
    print
  else
    if [[ -n "${1:-}" ]]; then
      items=("${(@M)items:#*$tab$1$tab*}")
      if (( ! ${#items} )); then
        _say error "tkill: no $things are called $1"
        return 1
      fi
    fi
    # Herdr can have several workspaces with one name.
    if [[ -z "${1:-}" ]] || (( ${#items} > 1 )); then
      items=("${(@f)$(print -rl -- "${items[@]}" |
        fzf --multi --prompt='kill > ' --header='Tab: mark several' \
          --delimiter="$tab" --with-nth=2.. --tabstop=24 \
          --bind='tab:toggle+down,shift-tab:toggle+up')}") || return
    fi
  fi

  # Killing the one that this shell is in ends this function, so it goes last.
  [[ -z "$here" ]] || items=("${(@)items:#$here$tab*}" "${(@M)items:#$here$tab*}")

  local item name reply
  local -i failed=0
  for item in "${items[@]}"; do
    name="${${item#*$tab}%$tab*}"
    if reply="$(_tkill_one "$backend" "${item%%$tab*}")"; then
      _say pass "Killed $name"
    else
      _say error "tkill: $name: ${reply:-not killed}"
      failed=1
    fi
  done
  return $failed
}
