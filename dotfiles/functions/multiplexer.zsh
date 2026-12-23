#!/usr/bin/env zsh
# Herdr and tmux: tmux_all_panes, tw, and tkill.
# .zshrc sources every file in dotfiles/functions/.

_tmux_all_panes_help() {
  cat <<'EOF'
Usage:
  tmux_all_panes <command>

Description:
  Send one command followed by Enter to every pane in the current tmux session.

Options:
  -h, --help    Show this help menu.

Examples:
  tmux_all_panes 'git status -sb'
  tmux_all_panes 'source ~/.zshrc'
  tmux_all_panes 'cd ~/dev && git status --short'
EOF
}

# Run a command in all panes of a tmux session.
# toolbox: multiplexer tmux | Send one command to every tmux pane.
# toolbox-args: COMMAND
# toolbox-example: tmux_all_panes 'pwd'
# toolbox-example: tmux_all_panes 'git status --short'
tmux_all_panes() {
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _tmux_all_panes_help
    return 0
  fi

  local cmd="$*"
  if [ -z "$cmd" ]; then
    echo "❌ No command provided."
    echo "Run 'tmux_all_panes --help' for usage." >&2
    return 1
  fi

  for pane in $(tmux list-panes -F '#P'); do
    tmux send-keys -t "$pane" "$cmd" C-m
  done
}

_tw_help() {
  cat <<'EOF'
Usage:
  tw [options] [name]
  tw [options] (-p | --projects | projects)
  tw [options] -ls

Description:
  Open Herdr, or one of its workspaces by name, browse local Git projects, or
  do the same with tmux sessions. Inside a multiplexer, tw uses that one.

  To switch between them, detach with Ctrl-a d and run tw with the other option.

Options:
  -h, --help       Show this help menu.
  -p, --projects   Pick a project and open it.
  -ls              List Herdr workspaces or tmux sessions.
  -H, --herdr      Use Herdr for this invocation.
  -t, --tmux       Use tmux for this invocation.

Examples:
  tw
  tw -p
  tw validation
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
      print -u2 -r -- "tw: TW_BACKEND must be 'herdr' or 'tmux' (got: $requested)"
      return 2
      ;;
  esac
}

_tw_tmux() {
  local navigator="${DOTFILE_DIR:-${SETUP_DIR:-$HOME/dev/supernova}/dotfiles}/.bin/tmux-fzf"
  if [[ "${1:-}" == "-p" || "${1:-}" == "--projects" || "${1:-}" == "projects" ]]; then
    if [[ ! -x "$navigator" ]]; then
      echo "tmux project launcher is unavailable: $navigator" >&2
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
    if ! tmux has-session -t "$1" 2>/dev/null; then
      echo "🆕 Creating new session: $1"
      if [[ -n "${TMUX:-}" ]]; then
        # Inside tmux: create detached, then switch
        tmux new-session -d -s "$1" -n "$1" 2>/dev/null
        tmux switch-client -t "$1"
      else
        # Outside tmux: create and attach in one step
        tmux new-session -s "$1" -n "$1" 2>/dev/null
      fi
    else
      tmux $change -t "$1"
    fi
    return
  fi

  if ! tmux list-sessions &>/dev/null; then
    echo "No tmux sessions running. Create one with: tw <session-name>"
    return 1
  fi

  if [[ ! -x "$navigator" ]]; then
    echo "tmux navigator is unavailable: $navigator" >&2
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
  print -u2 -r -- "tw: Herdr did not start; see ~/.config/herdr/herdr-server.log"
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
    print -u2 -r -- "tw: herdr is not installed; run: supernova fix"
    return 1
  fi

  case "${1:-}" in
    "")
      if [[ "${HERDR_ENV:-}" == 1 ]]; then
        print -r -- "Already in Herdr. Press Ctrl-a w to search panes, or run: tw -p"
      else
        _tw_herdr_run
      fi
      ;;
    -ls)
      local workspaces
      if ! workspaces="$(_tw_herdr_run workspace list 2>/dev/null)"; then
        print -r -- "Herdr is not running. Start it with: tw"
        return 1
      fi
      jq -r '.result.workspaces[].label' <<<"$workspaces"
      ;;
    -p|--projects|projects)
      local root="${TW_PROJECT_ROOT:-$HOME/dev}" project
      local -a projects
      projects=("$root"/*/.git(N:h:t))
      if (( ! ${#projects} )); then
        print -u2 -r -- "tw: no Git projects in $root"
        return 1
      fi
      project="$(print -rl -- "${projects[@]}" | fzf --prompt='project > ')" || return 0
      _tw_herdr_open "$project" "$root/$project"
      ;;
    -*)
      print -u2 -r -- "tw: unknown option: $1"
      return 2
      ;;
    *) _tw_herdr_open "$1" "$PWD" ;;
  esac
}

# toolbox: multiplexer herdr tmux | Navigate projects and multiplexer sessions.
# toolbox-args: [--herdr | --tmux] [SESSION | --projects | -ls]
# toolbox-example: tw
# toolbox-example: tw -p
# toolbox-example: tw -t
# toolbox-example: tw -ls
# toolbox-example: tw validation
tw () {
  local requested_backend=""
  case "${1:-}" in
    -t|--tmux) requested_backend="tmux"; shift ;;
    -H|--herdr) requested_backend="herdr"; shift ;;
  esac

  if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    _tw_help
    return 0
  fi

  local backend current="$(_tw_current)"
  backend="$(_tw_select_backend "$requested_backend" "$current")" || return
  # Both use Ctrl-a, so one inside the other would never see its keys.
  if [[ -n "$current" && "$backend" != "$current" && "${1:-}" != "-ls" ]]; then
    print -u2 -r -- "tw: this shell is inside $current; detach with Ctrl-a d, then run: tw --$backend"
    return 1
  fi
  "_tw_$backend" "$@"
}

_tkill_help() {
  cat <<'EOF'
Usage:
  tkill [--all]

Description:
  Interactively choose one or more tmux sessions to kill. --all asks for a
  confirmation before killing every tmux session.

Options:
  -h, --help    Show this help menu.
  --all         Prompt to kill every tmux session.

Examples:
  tkill
  tkill --all
  tmux ls
EOF
}

# toolbox: multiplexer tmux | Interactively stop tmux sessions.
# toolbox-args: [--all]
# toolbox-example: tkill
# toolbox-example: tkill --all
tkill () {
	if [[ "$1" == "-h" || "$1" == "--help" ]]; then
		_tkill_help
		return 0
	fi

	if [[ "$1" == "--all" ]]; then
		read -q "REPLY?⚠️  Kill ALL tmux sessions? [y/N] " || {
			echo "\n❌ Aborted."
			return 1
		}
		echo "\n🔪 Killing all tmux sessions..."
		tmux list-sessions -F '#S' | while read -r session; do
			tmux kill-session -t "$session"
			echo "☠️  Killed $session"
		done
		return
	fi

	local sessions
	sessions="$(tmux ls | fzf --exit-0 --multi)" || return $?

	local i
	for i in "${(f@)sessions}"; do
		[[ $i =~ '([^:]*):.*' ]] && {
			echo "Killing $match[1]"
			tmux kill-session -t "$match[1]"
		}
	done
}
