# Set REPLY to the shell code a command prints, such as "fzf --zsh", from a copy
# in ~/.cache, since starting each of those commands slows every new shell.
#   _setup_cached_init NAME FILE... -- COMMAND [ARG...]
# The copy is made again when a FILE that shapes the output, or the command line,
# changes. Homebrew keeps build dates, so a new version can look older than the
# copy; compare exact paths and times. Returns 1 when the command prints nothing.
_setup_cached_init() {
  emulate -L zsh
  local cache="$HOME/.cache/$1-init.zsh" stamp='' first
  local -i split=${argv[(i)--]}
  local -a files=("${(@)argv[2,split-1]:A}") command_line=("${(@)argv[split+1,-1]}") times
  zmodload -F zsh/stat b:zstat 2>/dev/null &&
    zstat -A times +mtime -- "${files[@]}" 2>/dev/null &&
    stamp="# $files $times $command_line"
  if [[ -n "$stamp" && -r "$cache" ]] && IFS= read -r first < "$cache" && [[ "$first" == "$stamp" ]]; then
    REPLY="$(<"$cache")"
    return 0
  fi
  REPLY="$("${command_line[@]}" 2>/dev/null)" && [[ -n "$REPLY" ]] || return 1
  # Without a usable cache the code still loads, only slower.
  if [[ -n "$stamp" ]]; then
    { command mkdir -p -- "${cache:h}" && print -r -- "$stamp"$'\n'"$REPLY" >| "$cache.$$" &&
      command mv -f -- "$cache.$$" "$cache" } 2>/dev/null
  fi
  return 0
}
