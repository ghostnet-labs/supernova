#!/usr/bin/env bash
# Bring Homebrew's tools and apps, and Neovim's plugins, to the versions that this
# release was tested with. supernova update runs this after every update.
#
# The message of a release's tag has a line "formula NAME VERSION" or "cask NAME
# VERSION" for each of them. Homebrew only offers its newest version, so one that
# has moved on since then waits for the next release. Tools that supernova doesn't
# manage stay as they are, and so do those that this computer does without
# (setup_is_skipped) and one that is pinned: brew pin NAME.
#
# What it did goes to standard output, one line each: "updated NAME VERSION",
# "open NAME" for what waits until it is closed, and "problem MESSAGE".
set -euo pipefail

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly repo_dir
readonly state_dir="$repo_dir/.local/update"
readonly plugins="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/lazy"
source "$repo_dir/setup/dependencies.sh"
source "$repo_dir/setup/nightly_job.sh"
source "$repo_dir/setup/retired.sh"
exec 3>&1 >&2
# What Homebrew must not touch while it updates the others. The file has their names,
# so that the next run unpins them if this one is cut off.
pinned=()
readonly pins="$state_dir/pinned"

# Old versions stay until nothing uses them. Without the rest, Homebrew asks.
export HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ASK=1 HOMEBREW_NO_ENV_HINTS=1 HOMEBREW_NO_AUTO_UPDATE=1 NONINTERACTIVE=1

tell() { local IFS=$'\t'; printf '%s\n' "$*" >&3; }

tested_versions() {
  local line name
  tested_with | while IFS= read -r line; do
    name="${line#* }"
    setup_is_skipped "${name% *}" || printf '%s\n' "$line"
  done
}

# "KIND NAME VERSION" for everything that Homebrew installed.
installed_versions() {
  "$SETUP_BREW_BIN" info --json=v2 --installed </dev/null |
    jq -r '(.formulae[] | "formula \(.name) \(.linked_keg // .installed[-1].version)"), (.casks[] | "cask \(.token) \(.installed)")'
}

# "KIND NAME VERSION PINNED" for everything that Homebrew has a newer version of.
available_versions() {
  "$SETUP_BREW_BIN" outdated --json=v2 --greedy </dev/null |
    jq -r '(.formulae[] | "formula \(.name) \(.current_version) \(.pinned)"), (.casks[] | "cask \(.name) \(.current_version) \(.pinned // false)")'
}

app_of() {
  "$SETUP_BREW_BIN" info --json=v2 --cask "$1" </dev/null | jq -r '"/Applications/" + (.casks[0].artifacts[] | .app? // empty | .[0])' | head -n 1
}

# Whether app $1 updated itself to version $2 or a newer one. Homebrew's own record
# still has the version that it installed.
updated_itself() {
  local version
  version="$(defaults read "$1/Contents/Info" CFBundleShortVersionString 2>/dev/null)" || return 1
  [[ "$(printf '%s\n' "$version" "${2%%,*}" | sort -V | tail -n 1)" == "$version" ]]
}

unpin() {
  local names=()
  [[ -s "$pins" ]] || return 0
  read -ra names <"$pins"
  "$SETUP_BREW_BIN" unpin "${names[@]}" || true
  rm -f -- "$pins"
}

update_packages() {
  local tested installed behind="" available running kind name version app program before after newest formulas=() casks=() restart=()
  tested="$(tested_versions)"
  installed="$(installed_versions)"
  # Updating Homebrew takes most of the time of a run that has nothing else to do. So
  # leave out what Homebrew didn't install here, and the apps that updated themselves.
  while read -r kind name version; do
    grep -qF "$kind $name " <<<"$installed" || continue
    app=""
    [[ "$kind" == formula ]] || app="$(app_of "$name")"
    if [[ -n "$app" ]] && updated_itself "$app" "$version"; then continue; fi
    behind+="$kind $name $version $app"$'\n'
  done < <(grep -Fvx "$installed" <<<"$tested")
  [[ -n "$behind" ]] || return 0

  "$SETUP_BREW_BIN" update --quiet || { tell problem "Homebrew could not be updated"; return 0; }
  available="$(available_versions)"
  running="$(setup_running_files)"
  while read -r kind name version app; do
    newest="$(awk -v kind="$kind" -v name="$name" '$1 == kind && $2 == name { print $3, $4 }' <<<"$available")"
    [[ -n "$newest" && "$newest" != *" true" ]] || continue
    if [[ "$newest" != "$version false" ]]; then
      [[ "$kind" == cask ]] || pinned+=("$name")
      continue
    fi
    if [[ "$kind" == formula ]]; then
      # A new client can't talk to the sessions of the old version.
      if [[ "$name" == tmux || "$name" == herdr ]] && pgrep -u "$(id -u)" -x "$name" >/dev/null; then
        pinned+=("$name")
        tell open "$name"
      else
        formulas+=("$name")
      fi
      continue
    fi
    if [[ -n "$app" ]]; then program="$app/Contents/MacOS/"; else program="/Caskroom/$name/"; fi
    if ! grep -qF "$program" <<<"$running"; then
      casks+=("$name")
    elif [[ "$name" == rectangle ]]; then
      casks+=("$name")
      restart+=("$app")
    else
      tell open "$name"
    fi
  done <<<"${behind%$'\n'}"
  ((${#formulas[@]} + ${#casks[@]} > 0)) || return 0

  before="$(count_failures "$state_dir/tools-before")"
  # Homebrew also updates what uses an updated tool.
  if ((${#pinned[@]} > 0)); then
    trap unpin EXIT
    printf '%s\n' "${pinned[*]}" >"$pins"
    "$SETUP_BREW_BIN" pin "${pinned[@]}"
  fi
  ((${#formulas[@]} == 0)) || "$SETUP_BREW_BIN" upgrade --formula "${formulas[@]}" </dev/null || true
  if ((${#casks[@]} > 0)); then
    ((${#restart[@]} == 0)) || pkill -x Rectangle || true
    "$SETUP_BREW_BIN" upgrade --cask --greedy "${casks[@]}" </dev/null || true
    ((${#restart[@]} == 0)) || open "${restart[0]}" || true
  fi
  unpin

  installed="$(installed_versions)"
  for name in "${formulas[@]+"${formulas[@]}"}" "${casks[@]+"${casks[@]}"}"; do
    version="$(awk -v name="$name" '$2 == name { print $3 }' <<<"$tested")"
    if grep -qx "[a-z]* $name $version" <<<"$installed"; then tell updated "$name" "$version"
    else tell problem "$name could not be updated to $version"; fi
  done

  after="$(count_failures "$state_dir/tools-after")"
  if ((after > before)); then
    "$repo_dir/setup.sh" --fix --unattended </dev/null || true
    after="$(count_failures "$state_dir/tools-after")"
    ((after <= before)) || tell problem "since the tools were updated: $(new_failure "$state_dir/tools-before" "$state_dir/tools-after")"
  fi
}

# Neovim installs its plugins at the versions in lazy-lock.json, but doesn't follow
# that file later.
update_plugins() {
  local lock="$repo_dir/dotfiles/nvim/lazy-lock.json" name commit before
  [[ -d "$plugins" ]] && ! setup_is_skipped neovim || return 0
  while read -r name commit; do
    [[ -d "$plugins/$name" ]] || continue
    [[ "$(git -C "$plugins/$name" rev-parse HEAD)" != "$commit" ]] || continue
    before="$(<"$lock")"
    nvim --headless '+Lazy! restore' +qa </dev/null
    # Neovim writes what it has now to that file, and a changed file holds up updates.
    [[ "$(<"$lock")" == "$before" ]] || printf '%s\n' "$before" >"$lock"
    if [[ "$(git -C "$plugins/$name" rev-parse HEAD)" == "$commit" ]]; then tell updated "Neovim's plugins" ""
    else tell problem "Neovim's plugin $name could not be updated"; fi
    return
  done < <(jq -r 'to_entries[] | "\(.key) \(.value.commit)"' "$lock")
}

# The tested tools, and what Homebrew installed because they need it.
managed_formulas() {
  local names
  names="$(tested_versions | awk '$1 == "formula" { print $2 }')"
  [[ -n "$names" ]] || return 0
  printf '%s\n' "$names"
  # shellcheck disable=SC2086
  "$SETUP_BREW_BIN" deps --union --formula $names
}

# Remove the installers of the apps, up to 750 MB each, and the old versions that
# nothing uses anymore.
clean_up() {
  local several running installed kind name versions version old=() installers=() cache
  # A rehearsal of a release keeps them for the next one.
  if [[ -z "${SUPERNOVA_KEEP_DOWNLOADS:-}" ]]; then
    cache="$("$SETUP_BREW_BIN" --cache)"
    while read -r kind name version; do
      [[ "$kind" == cask ]] && compgen -G "$cache/Cask/$name--*" >/dev/null || continue
      installers+=("$name")
    done < <(tested_versions)
    ((${#installers[@]} == 0)) || "$SETUP_BREW_BIN" cleanup --prune=all "${installers[@]}"
  fi
  several="$("$SETUP_BREW_BIN" list --formula --versions --multiple |
    awk 'NR == FNR { managed[$1]; next } $1 in managed' <(managed_formulas) -)"
  [[ -n "$several" ]] || return 0
  running="$(setup_running_files)"
  installed="$(installed_versions)"
  while read -r name versions; do
    for version in $versions; do
      ! grep -qFx "formula $name $version" <<<"$installed" || continue
      ! grep -qF "/Cellar/$name/$version/" <<<"$running" || continue 2
    done
    old+=("$name")
  done <<<"$several"
  ((${#old[@]} == 0)) || "$SETUP_BREW_BIN" cleanup "${old[@]}"
}

setup_resolve_brew || exit 0
[[ -n "$(tested_versions)" ]] || exit 0
unpin
update_packages
update_plugins
clean_up
