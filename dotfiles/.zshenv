# Zsh reads this file in every shell, scripts included, so keep it this small.
# Codex can start its hooks with "zsh -c", which reads no other file, so they need
# this to find our scripts. Last on PATH, so it changes no other command; .zshrc
# puts them first in terminals.
typeset -gU path PATH
path+=("${${${:-$HOME/.zshenv}:A}:h}/.bin")
