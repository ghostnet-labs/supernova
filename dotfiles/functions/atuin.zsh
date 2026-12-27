# Local command history. The shell's selected scope, never its cwd, owns the DB.
_setup_atuin_disable() {
  emulate -L zsh
  local keymap binding
  # A reload may occur inside the command being recorded. Cancel that unfinished
  # recording before changing paths; never complete its ID in another scope.
  export ATUIN_HISTORY_ID=''
  [[ -z "${_SETUP_ATUIN_SAVING:-}" ]] || exec {_SETUP_ATUIN_SAVING}<&-
  [[ -z "${_SETUP_ATUIN_SAVED:-}" ]] || exec {_SETUP_ATUIN_SAVED}<&-
  typeset -g _SETUP_ATUIN_SAVING='' _SETUP_ATUIN_SAVED=''
  preexec_functions=(${preexec_functions:#_atuin_preexec})
  precmd_functions=(${precmd_functions:#(_atuin_precmd|_setup_atuin_saved)})
  zshaddhistory_functions=(${zshaddhistory_functions:#_atuin_zshaddhistory})
  for keymap in emacs viins vicmd; do
    binding="$(bindkey -M "$keymap" '^R' 2>/dev/null)"
    if [[ "$binding" == *' atuin-search'* && -n "${_SETUP_ATUIN_CTRL_R[$keymap]-}" ]]; then
      bindkey -M "$keymap" '^R' "${_SETUP_ATUIN_CTRL_R[$keymap]}"
    fi
  done
  typeset -g _SETUP_ATUIN_ACTIVE=''
}

# Give a new shell its session ID, a UUIDv7 like the one Atuin's setup code would
# start "atuin uuid" for: the time in milliseconds, then random digits.
_setup_atuin_session() {
  emulate -L zsh
  unsetopt multibyte
  local bytes byte digits=''
  zmodload zsh/datetime && IFS= read -rk 10 -u 0 bytes </dev/urandom || return 0
  for byte in "${(@s::)bytes}"; do
    printf -v byte '%02x' $(( #byte ))
    digits+="$byte"
  done
  printf -v ATUIN_SESSION '%012x7%s%x%s' $(( EPOCHREALTIME * 1000 )) \
    "$digits[1,3]" $(( 8 + 0x$digits[4] % 4 )) "$digits[5,19]"
  export ATUIN_SESSION ATUIN_SHLVL="$SHLVL"
}

# Atuin's preexec hook keeps every command waiting until it has saved it and
# knows its ID. Run that hook while the command runs instead. When the command has
# ended, a second process waits for the ID and saves the exit code and the time.
# Only what needs the command in the history waits: the next command and Ctrl+R.
_setup_atuin_save_meanwhile() {
  # Keep Atuin's hooks as they are when an update has changed what these do, and
  # in its terminal proxy, whose marks need the ID before the command starts.
  # The first of each pair of names is Atuin 18.23's, the second 18.29's.
  [[ "${__atuin_pty_proxy_owns_tty:-0}" != 1 && "$1" == *'
__atuin_'(osc133_command_executed'() {
    [[ "${__atuin_pty_proxy_owns_tty:-0}" = 1 ]] || return'|mark_output_start'() {
    [[ ${__atuin_pty_proxy_owns_tty-} = 1 ]] || return 0')'
'*'
_atuin_preexec() {
    local id
    id=$(ATUIN_SHELL=zsh atuin history start --hook -- "$1" 2>/dev/null)
    export ATUIN_HISTORY_ID="$id"
    __atuin_'(osc133_command_executed|mark_output_start)'
    __atuin_preexec_time=${EPOCHREALTIME-}
}
'* ]] && zmodload zsh/datetime zsh/system || return 0
  functions[_setup_atuin_save]="${functions[_atuin_preexec]}"
  _atuin_preexec() {
    # A command such as "exit" can end the terminal session at once. That must not
    # stop the saving, so let the process below start with this signal ignored.
    setopt localoptions localtraps posixtraps
    trap '' HUP
    # Unlike "exec {fd}<", this keeps the pipe out of the programs people start.
    sysopen -r -o cloexec -u _SETUP_ATUIN_SAVING \
      <(_setup_atuin_save "$1"; print -rn -- "$ATUIN_HISTORY_ID" 2>/dev/null)
    __atuin_preexec_time=$EPOCHREALTIME
  }
  # Atuin's own hook does nothing then, because it gets no ID.
  precmd_functions[(i)_atuin_precmd]=(_setup_atuin_saved _atuin_precmd)
  local waits
  for waits in _atuin_preexec _atuin_zshaddhistory _atuin_search; do
    (( ! $+functions[$waits] )) || functions[$waits]="_setup_atuin_wait; $functions[$waits]"
  done
}

_setup_atuin_saved() {
  local code=$? ended=$EPOCHREALTIME id duration
  [[ -n "$_SETUP_ATUIN_SAVING" ]] || return 0
  printf -v duration %.0f $(( ended > __atuin_preexec_time ? (ended - __atuin_preexec_time) * 1000000000 : 0 ))
  # The terminal can also be closed now.
  setopt localoptions localtraps posixtraps
  trap '' HUP
  sysopen -r -o cloexec -u _SETUP_ATUIN_SAVED <(
    IFS= read -rd '' -u $_SETUP_ATUIN_SAVING id
    exec >/dev/null 2>&1  # _setup_atuin_wait goes on here.
    [[ -z "$id" ]] || atuin history end --hook --exit $code --duration=$duration -- $id
  )
  exec {_SETUP_ATUIN_SAVING}<&-
  _SETUP_ATUIN_SAVING=''
}

_setup_atuin_wait() {
  [[ -n "$_SETUP_ATUIN_SAVED" ]] || return 0
  local REPLY
  read -rd '' -u $_SETUP_ATUIN_SAVED
  exec {_SETUP_ATUIN_SAVED}<&-
  _SETUP_ATUIN_SAVED=''
}

_setup_atuin_init() {
  [[ -o interactive ]] || return 0
  emulate -L zsh
  typeset -gA _SETUP_ATUIN_CTRL_R
  unsetopt bgnice
  _setup_atuin_disable
  [[ "${SETUP_ATUIN_ENABLED:-true}" == true ]] || return 0
  (( ${+commands[atuin]} )) || return 0

  local scope=personal
  if [[ "${WORK_ENV:-false}" == true ]]; then
    # Match setup.sh's job identifiers. Invalid Work scope must not use Personal.
    [[ "${JOB:-}" =~ '^[A-Za-z0-9][A-Za-z0-9._-]*$' ]] || return 0
    scope="work-$JOB"
  fi
  local config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/atuin/scopes/$scope"
  local data_dir="${XDG_DATA_HOME:-$HOME/.local/share}/atuin/scopes/$scope"
  local template="${functions_source[_setup_atuin_init]:A:h:h}/atuin/config.toml"
  [[ -r "$template" ]] || return 0
  [[ -d "$config_dir" && -d "$data_dir" ]] ||
    (umask 077; command mkdir -p -- "$config_dir" "$data_dir") || return 0
  local marker
  if [[ -e "$config_dir/config.toml" ]]; then
    IFS= read -r marker < "$config_dir/config.toml"
    if [[ "$marker" != '# Managed by setup: local Atuin history.' ]]; then
      _say warning "Atuin disabled: $config_dir/config.toml is not setup-managed; move it aside to enable scoped history." >&2
      return 0
    fi
  fi
  if [[ ! -e "$config_dir/config.toml" || "$(<"$template")" != "$(<"$config_dir/config.toml")" ]]; then
    (umask 077; command cp -- "$template" "$config_dir/.config.$$.tmp" &&
      command mv -f -- "$config_dir/.config.$$.tmp" "$config_dir/config.toml") || return 0
  fi

  # Atuin expands these supported variables in the managed config. Do not rely
  # on environment overrides beating config-file values: version 18.23 does not.
  export ATUIN_CONFIG_DIR="$config_dir" ATUIN_DATA_DIR="$data_dir"
  export ATUIN_DB_PATH="$data_dir/history.db" ATUIN_RECORD_STORE_PATH="$data_dir/records.db"
  export ATUIN_KEY_PATH="$data_dir/key"
  export ATUIN_AUTO_SYNC=false ATUIN_UPDATE_CHECK=false ATUIN_ENTER_ACCEPT=false
  export ATUIN_DAEMON__ENABLED=false ATUIN_DAEMON__AUTOSTART=false ATUIN_PTY_PROXY__ENABLED=false
  if [[ "${_SETUP_ATUIN_SCOPE:-}" != "$config_dir" ]]; then
    unset ATUIN_SESSION ATUIN_SHLVL
  fi
  typeset -g _SETUP_ATUIN_SCOPE="$config_dir"

  local keymap binding REPLY
  local -a old_strategy=("${ZSH_AUTOSUGGEST_STRATEGY[@]}")
  local strategy_was_set=${+ZSH_AUTOSUGGEST_STRATEGY}
  for keymap in emacs viins vicmd; do
    binding="$(bindkey -M "$keymap" '^R')"
    _SETUP_ATUIN_CTRL_R[$keymap]="${${(z)binding}[2]}"
  done
  # Let Atuin own its hooks and widgets, but choose only Ctrl+R ourselves. This
  # preserves Up, vi-command '/', fzf file search, and existing autosuggestions.
  _setup_cached_init atuin "${commands[atuin]}" "$config_dir/config.toml" -- \
    atuin init zsh --disable-up-arrow --disable-ctrl-r --disable-ai || return 0
  if [[ "$REPLY" == *'export ATUIN_SESSION=$(atuin uuid)'* &&
        ( -z "${ATUIN_SESSION:-}" || "${ATUIN_SHLVL:-}" != "$SHLVL" ) ]]; then
    _setup_atuin_session
  fi
  eval "$REPLY"
  _setup_atuin_save_meanwhile "$REPLY"
  if (( strategy_was_set )); then
    ZSH_AUTOSUGGEST_STRATEGY=("${old_strategy[@]}")
  else
    unset ZSH_AUTOSUGGEST_STRATEGY
  fi
  bindkey -M emacs '^R' atuin-search
  bindkey -M viins '^R' atuin-search-viins
  bindkey -M vicmd '^R' atuin-search-vicmd
  typeset -g _SETUP_ATUIN_ACTIVE="$scope"
}
