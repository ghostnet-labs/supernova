# Set UTF-8 locale (the prompt's icons need it on Linux)
if [[ -z "$LANG" || "$LANG" == "C" || "$LANG" == "POSIX" ]]; then
    export LANG=en_US.UTF-8
fi

# Only fill in terminal details that are missing. TERM=dumb is a deliberate
# "no color" signal, and Apple Terminal before macOS 26 has no truecolor.
if [[ -z "$TERM" || "$TERM" == "xterm" ]]; then
    export TERM=xterm-256color
fi
if [[ -z "$COLORTERM" && "$TERM" != "dumb" && "${TERM_PROGRAM:-}" != "Apple_Terminal" ]]; then
    export COLORTERM=truecolor
fi

# Initialize Homebrew from the supported macOS or Linux locations.
source "${${(%):-%x}:A:h}/functions/cached_init.zsh"
for brew_command in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
    if [[ -x "$brew_command" ]]; then
        _setup_cached_init brew "${brew_command:A:h:h}/Library/Homebrew/cmd/shellenv.sh" -- "$brew_command" shellenv &&
            eval "$REPLY"
        break
    fi
done
unset brew_command REPLY

# Codex starts its hooks with "zsh -lc", which skips .zshrc, so they need this to
# find our scripts. Last on PATH, so it changes no other command; .zshrc puts them
# first in terminals.
typeset -gU path PATH
path+=("${${${:-$HOME/.zprofile}:A}:h}/.bin")

# Work overlay login setup: WORK_ROOT/JOB/zprofile.zsh, when the local setup
# environment enables a work overlay. A missing file is skipped.
() {
    local env_file="${SETUP_LOCAL_ENV_FILE:-${${${:-$HOME/.zprofile}:A}:h:h}/.local/.env.zsh}"
    local WORK_ENV JOB WORK_ROOT
    [[ -r "$env_file" ]] && source "$env_file"
    [[ "${WORK_ENV:-}" == true && -n "${JOB:-}" && -n "${WORK_ROOT:-}" ]] || return 0
    if [[ -r "$WORK_ROOT/$JOB/zprofile.zsh" ]]; then
        source "$WORK_ROOT/$JOB/zprofile.zsh"
    fi
}
