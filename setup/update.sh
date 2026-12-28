#!/usr/bin/env bash
# What supernova update and supernova undo run. Move this checkout to the newest
# release, apply it, and go back if it breaks.
set -euo pipefail

usage() {
  setup_status_help 'Usage:
  supernova update [OPTION]

Description:
  Keep this machine on the newest supernova release: the newest vX.Y.Z tag on
  main, or main itself in a checkout with no such tags. An update moves the
  checkout there, runs ./setup.sh --fix, and compares ./setup.sh --check with
  the result from before. If more checks fail, it goes back to the previous
  version; otherwise it rebuilds the macOS apps whose source changed and
  installs those this Mac does not have yet. A work overlay is updated the
  same way.

  Then it brings the Homebrew tools and apps that supernova manages, and the
  plugins of Neovim, to the versions that the release was tested with. An app
  that is open, and tmux or Herdr with a session, waits until it is closed.
  Leave one alone on this machine with: brew pin NAME

  It never moves a checkout backwards, and leaves one alone that has
  uncommitted changes, is on another branch, or has commits of its own. That
  counts as a failure once a newer version has waited three days. Codex and
  Claude settings changed on this machine stay, unless the release changes
  those files. A file that an app rewrites by itself (btop.conf) is put back,
  after a copy to ~/.dotfiles-backup.

Options:
  --status      Show this machine'\''s last update, or every machine'\''s with a
                report repository. supernova shows that too.
  --now         Update now (default). In a terminal, setup asks before it
                repairs and can ask for your password; otherwise it runs
                unattended, and a release that needs your password is not kept.
  --undo        Go back to the release before this one, as supernova undo does.
                Updates by itself then stay there until there is a newer release
                than the undone one.
  --asked       Do what another computer asked of this one in the report
                repository, if anything: update, or go back one release.
  --install     Update every day at 5 AM and 5 PM, or once the machine is
                awake again. Results also go to a private GitHub repository
                named machines with the same owner as supernova, if this
                machine can write to it. It then runs --asked every five
                minutes too. A work machine keeps its results to itself, and
                takes no requests.
  --report URL  With --install, record results in this Git repository instead,
                as a machines/NAME branch. Use a private one: results name the
                machine, what is installed on it, and what failed.
  --uninstall   Stop updating by itself.
  --tools off   Leave Homebrew'\''s tools and apps on this machine alone; --tools
                on updates them again.
  -h, --help    Show this help.

Examples:
  supernova update
  supernova update --install
  supernova update --install --report git@github.com:you/machines.git

Environment:
  SETUP_LOCAL_ENV_FILE  Override the saved local setup configuration.'
}

repo_dir="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd)"
readonly repo_dir
readonly state_dir="$repo_dir/.local/update"
readonly pending="$state_dir/pending"
readonly waiting_since="$state_dir/waiting-since"
# The release that --undo went back from.
readonly undone="$state_dir/undone"
# That release, and the commit to repair, while --undo isn't done.
readonly undoing="$state_dir/undoing"
readonly offline_since="$state_dir/offline-since"
readonly reports="$state_dir/reports.git"
readonly agents_dir="$HOME/Library/LaunchAgents"
readonly units_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
readonly env_file="${SETUP_LOCAL_ENV_FILE:-$repo_dir/.local/.env.zsh}"
# Files that an app rewrites without being asked, so that a change in one is nobody's
# work. btop writes all of its settings when it quits, unless they say not to.
readonly app_files=(dotfiles/btop/btop.conf)
source "$repo_dir/setup/status_output.sh"
source "$repo_dir/setup/nightly_job.sh"

# launchd, systemd and setup/guide.sh start this without the shell's PATH.
for prefix in /home/linuxbrew/.linuxbrew /usr/local /opt/homebrew; do PATH="$prefix/bin:$prefix/sbin:$PATH"; done
export PATH="$repo_dir/dotfiles/.bin:$HOME/.local/bin:$PATH"

machine="$(scutil --get LocalHostName 2>/dev/null || uname -n)"
machine="${machine%%.*}"
readonly machine

# Checkouts with a newer version, and the version each one goes to.
dirs=() targets=()
# What went wrong, and which work in progress kept a checkout from a newer version.
problems=() waiting=()
# What could not be reached because there was no connection.
offline=()
# The app_files that were put back.
rewritten=()
# The tools that were updated, and those that wait until they are closed.
tools=() open=()
rebuild_apps=false
reported=false
asked=false

is_macos() { [[ "$(uname -s)" == Darwin ]]; }
version_of() { git -C "$1" describe --tags --always; }
# Where a personal machine's results go: the repository named machines beside
# supernova's. A checkout cloned over HTTPS can be on a machine whose SSH key can
# write there.
machines_repositories() {
  local url name
  url="$(git -C "$repo_dir" config remote.origin.url)" || return 0
  url="${url%/*}/machines.git"
  name="${url%/*}"
  name="${name##*[:/]}/machines"
  printf '%s\n' "$url" "git@github-personal:$name.git" "git@github.com:$name.git"
}
# A machine that was a personal one before keeps that address, but doesn't use it.
report_remote() {
  local remote
  remote="$(git -C "$repo_dir" config --local supernova.reportRemote)" || return 1
  ! is_work_machine || ! grep -qxF -- "$remote" <<<"$(machines_repositories)" || return 1
  printf '%s\n' "$remote"
}
# The checkout that the schedule here updates, if there is one.
scheduled_checkout() {
  cat "$agents_dir/local.supernova-update.plist" "$units_dir/supernova-update.service" 2>/dev/null |
    sed -n -e 's|^ExecStart="\(.*\)/dotfiles/\.bin/.*|\1|p' -e 's|^.*<string>\(/.*\)/dotfiles/\.bin/.*|\1|p' |
    sed -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g' || true
}
updates_by_itself() { [[ "$(scheduled_checkout)" == "$repo_dir" ]]; }
# Requests come through the report repository, and never to a work machine.
takes_requests() { report_remote >/dev/null && ! is_work_machine; }
# Git that fails instead of asking for a password, which a scheduled run can't type.
unattended_git() {
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=8" git "$@"
}
join() { local text; text="$(printf '%s; ' "$@")"; printf '%s' "${text%; }"; }

# Right after waking, a machine may not be online yet, unless somebody is at it.
# Without --force, a release published again under the same tag would make every
# later fetch fail.
fetch() {
  local delay delays=(5 15 60 0)
  [[ ! -t 1 ]] || delays=(1 0)
  for delay in "${delays[@]}"; do
    ! LC_ALL=C git -C "$1" fetch -q --tags --force origin main 2>"$state_dir/fetch" || return 0
    sleep "$delay"
  done
  no_connection || cat "$state_dir/fetch" >&2
  return 1
}

# Whether the last fetch failed for want of a connection, and not at the other end.
no_connection() {
  grep -qE 'Could not resolve host|Failed to connect|Couldn.t connect|onnection (refused|timed out)|peration timed out|Network is (down|unreachable)|No route to host|name resolution' "$state_dir/fetch"
}

# Print the days since file $1 was made, which is now when it isn't there.
days_since() {
  [[ -e "$1" ]] || date +%s >"$1"
  printf '%s\n' "$((($(date +%s) - $(<"$1")) / 86400))"
}

# Tags aren't protected the way main is, so only a tag on main counts.
newest_version() {
  local tag
  tag="$(git -C "$1" tag --list 'v[0-9]*' --merged origin/main --sort=-v:refname | awk '!/-/ && !found++')"
  printf '%s\n' "${tag:-origin/main}"
}

# Whether --undo went back from version $1, so that the scheduled run leaves it out.
# A later release can have the same commit, with only newer tools.
is_undone() {
  [[ -e "$undone" ]] &&
    [[ "$(git -C "$repo_dir" rev-parse "$1^{commit}")" == "$(git -C "$repo_dir" rev-parse "$(<"$undone")^{commit}")" ]]
}

# The first change in checkout $1 that isn't an app's.
work_in() {
  git -C "$1" status --porcelain --untracked-files=no |
    { grep -vxF "$(printf ' M %s\n' "${app_files[@]}")" || true; } | head -n 1
}

# Put back what apps rewrote in checkout $1, after keeping a copy of it.
put_back() {
  local file copy
  for file in "${app_files[@]}"; do
    ! git -C "$1" diff --quiet -- "$file" || continue
    copy="$HOME/.dotfiles-backup/${file#dotfiles/}.$(date +%Y%m%d%H%M%S)"
    mkdir -p -- "${copy%/*}" && cp -p -- "$1/$file" "$copy" && git -C "$1" checkout -q -- "$file" || return 1
    rewritten+=("An app had rewritten ${file##*/}; its version is in ~/${copy#"$HOME"/}")
  done
}

# Queue a checkout that has a newer version, or note in waiting that work in
# progress holds it up. Fails for one whose files aren't a clean main.
plan_checkout() {
  local dir="$1" name="${1##*/}" branch changed target busy=""
  branch="$(git -C "$dir" branch --show-current)"
  changed="$(work_in "$dir")"
  if [[ "$branch" != main ]]; then
    busy="$name is on ${branch:-no branch}, not main"
  elif [[ -n "$changed" ]]; then
    busy="$name has uncommitted changes (${changed:3})"
  fi
  if ! fetch "$dir"; then
    if ! no_connection; then problems+=("$name could not be fetched")
    elif [[ "$dir" == "$repo_dir" ]]; then offline+=("GitHub")
    else offline+=("$name"); fi
    return 1
  fi

  target="$(newest_version "$dir")"
  # Asking for the update in a terminal takes it after all.
  if [[ "$dir" == "$repo_dir" && ! -t 1 ]] && is_undone "$target"; then
    target=HEAD
  fi
  if ! git -C "$dir" merge-base --is-ancestor "$target" HEAD; then
    [[ -n "$busy" ]] || git -C "$dir" merge-base --is-ancestor HEAD "$target" ||
      busy="$name has commits that are not in $target"
    [[ -n "$busy" ]] || put_back "$dir" || busy="$name has a file from an app that could not be put back"
    if [[ -n "$busy" ]]; then waiting+=("$busy"); else dirs+=("$dir") targets+=("$target"); fi
  fi
  [[ -z "$busy" ]]
}

# Return each checkout an unfinished update moved to where it was, unless it has
# moved again since. $pending lists them, so this also works after a shutdown.
go_back() {
  local dir old new
  [[ -f "$pending" ]] || return 0
  while IFS=$'\t' read -r dir old new; do
    [[ "$(git -C "$dir" rev-parse HEAD)" == "$new" ]] || continue
    git -C "$dir" reset -q --keep "$old" ||
      { report failed "${dir##*/} could not go back to $(git -C "$dir" describe --tags --always "$old")"; exit 1; }
  done <"$pending"
  rm -f -- "$pending"
}

# Print the settings repairs to skip: a release that leaves the tracked file as
# it was has nothing to add, and the repair would only undo changes made in the app.
unchanged_settings() {
  local base
  base="$(awk -F '\t' -v dir="$repo_dir" '$1 == dir { print $2 }' "$pending")"
  git -C "$repo_dir" diff --quiet "${base:-HEAD}" HEAD -- dotfiles/codex/config.toml && printf 'codex '
  git -C "$repo_dir" diff --quiet "${base:-HEAD}" HEAD -- dotfiles/.claude/settings.managed.json && printf 'claude '
  return 0
}

# What this machine has, one "NAME<tab>VALUE" a line, for who reads its results. A
# fact that can't be read is left out.
facts() {
  local tested kind name version app own
  if is_macos; then version="$(sw_vers -productVersion)"; else version="$(source /etc/os-release && printf '%s' "$PRETTY_NAME")"; fi
  [[ -z "$version" ]] || printf 'os\t%s\n' "$version"
  df -Pk "$HOME" | awk 'NR == 2 { printf "disk\t%.0f\t%.0f\n", $4 / 1048576, $2 / 1048576 }'
  ! updates_by_itself || ! takes_requests || printf 'asks\tyes\n'
  tested="$(tested_with)"
  [[ -n "$tested" ]] || return 0
  while IFS=$'\t' read -r kind name version app; do
    [[ $'\n'"$tested" == *$'\n'"$kind $name "* ]] || continue
    # An app that updates itself leaves Homebrew's record of it behind.
    [[ -z "$app" ]] || ! own="$(defaults read "/Applications/$app/Contents/Info" CFBundleShortVersionString)" || version="$own"
    printf 'tool\t%s\t%s\n' "$name" "$version"
  done < <(HOMEBREW_NO_AUTO_UPDATE=1 brew info --json=v2 --installed </dev/null |
    jq -r '(.formulae[] | ["formula", .name, .linked_keg // .installed[-1].version]),
      (.casks[] | ["cask", .token, .installed, ([.artifacts[]?.app? // empty | .[0]] | first)]) | @tsv')
}

# Keep the last result here, and in the report repository when there is one.
report() {
  local result="$1" message="$2" remote line
  reported=true
  ((${#rewritten[@]} == 0)) || message+=". $(join "${rewritten[@]}")"
  line="$(printf '%s\t%s\t%s\t%s\t%s' "$machine" "$result" "$(version_of "$repo_dir")" "$(date '+%Y-%m-%d %H:%M')" "$message")"
  printf '%s\n' "$line" >"$state_dir/last"
  show_result "$result" "$message"
  if [[ "$result" != ok && ! -t 1 ]] && is_macos; then notify supernova "$message"; fi
  [[ "${offline[0]:-}" != GitHub ]] || return 0
  ! remote="$(report_remote)" || send_result "$reports" "$remote" "$machine" "$line" "$(facts 2>/dev/null || true)"
}

# The tools follow the release. A problem with one is no reason to go back.
update_tools() {
  local what name version log="$state_dir/tools.log" before=${#problems[@]}
  [[ -x "$repo_dir/setup/update-tools.sh" ]] || return 0
  [[ "$(git -C "$repo_dir" config --local --default true --get supernova.updateTools)" == true ]] || return 0
  # In a terminal, one line follows what Homebrew says. The log of a scheduled run has it all.
  if [[ -t 1 ]]; then
    exec 4>"$log"
    setup_status_start "Looking for tools and apps to update" "$log"
  else
    exec 4>&2
  fi
  while IFS=$'\t' read -r what name version; do
    case "$what" in
      updated) tools+=("$name${version:+ $version}") ;;
      open) open+=("$name") ;;
      problem) problems+=("$name") ;;
    esac
  done < <("$repo_dir/setup/update-tools.sh" 2>&4 || printf 'problem\tthe tools could not be updated\n')
  exec 4>&-
  setup_status_clear
  if [[ -t 1 ]] && ((${#problems[@]} > before)); then tail -n 20 "$log"; fi
  ((${#tools[@]} == 0)) || printf '%s\t%s\n' "$(date '+%Y-%m-%d %H:%M')" "$(join "${tools[@]}")" >"$state_dir/tools"
}

# Rebuild apps last, so an update that goes back never touched them. A failed
# build leaves the old copy running, and the next run tries again.
finish() {
  local message="$1" result=ok days
  # Homebrew would only fail as well.
  [[ "${offline[0]:-}" == GitHub ]] || update_tools
  if [[ "$rebuild_apps" == true ]] && is_macos; then
    "$repo_dir/dotfiles/.bin/reinstall-apps" --stale || problems+=("an app did not rebuild (reinstall-apps --stale)")
  fi
  ((${#tools[@]} == 0)) || message+=", with $(join "${tools[@]}")"
  if ((${#problems[@]} > 0)); then
    result=failed
    message+=", but $(join "${problems[@]}")"
  fi
  if ((${#waiting[@]} > 0)); then
    # Work in progress is normal; work that was forgotten needs a reminder.
    days="$(days_since "$waiting_since")"
    ((days < 3)) || result=failed
    message+=". Waiting for your work$( ((days < 3)) || printf ' for %s days' "$days"): $(join "${waiting[@]}")"
  else
    rm -f -- "$waiting_since"
  fi
  if ((${#offline[@]} > 0)); then
    # So is a laptop without internet, for a scheduled run.
    days="$(days_since "$offline_since")"
    ((days < 3)) && [[ ! -t 1 ]] || result=failed
    message+=". No connection to ${offline[0]}$( ((days < 3)) || printf ' for %s days' "$days")"
    ! updates_by_itself || message+="; it tries again $(next_run)"
  else
    rm -f -- "$offline_since"
  fi
  ((${#open[@]} == 0)) || message+=". Updated once you close it: $(join "${open[@]}")"
  report "$result" "$message"
  [[ "$result" == ok ]]
}

# When the schedule runs next.
next_run() {
  local hour
  hour="$(date +%k)"
  if ((hour < 5)); then printf 'at 5 AM'; elif ((hour < 17)); then printf 'at 5 PM'; else printf 'tomorrow at 5 AM'; fi
}

update() {
  local i before after skip reason retry versions=()

  if ((${#dirs[@]} == 0 && ${#problems[@]} > 0)); then
    report failed "Not updated: $(join "${problems[@]}")"
    return 1
  elif ((${#dirs[@]} == 0)); then
    if ((${#waiting[@]} + ${#offline[@]} > 0)); then finish "Not updated"
    elif is_undone "$(newest_version "$repo_dir")"; then finish "Nothing newer than $(<"$undone"), which was undone here"
    else finish "Nothing newer"; fi
    return
  fi

  setup_status_start "Checking this computer first"
  before="$(count_failures "$state_dir/check-before")"
  for i in "${!dirs[@]}"; do
    printf '%s\t%s\t%s\n' "${dirs[i]}" "$(git -C "${dirs[i]}" rev-parse HEAD)" \
      "$(git -C "${dirs[i]}" rev-parse "${targets[i]}^{commit}")"
  done >"$pending"
  for i in "${!dirs[@]}"; do
    # .githooks/post-merge would ask to rebuild the apps, which comes later here.
    if ! SUPERNOVA_UPDATING=true git -C "${dirs[i]}" merge -q --ff-only "${targets[i]}"; then
      go_back
      report failed "Not updated: ${dirs[i]##*/} could not move to ${targets[i]}"
      return 1
    fi
    versions+=("${dirs[i]##*/} $(version_of "${dirs[i]}")")
  done

  skip="$(unchanged_settings)"
  : >"$state_dir/fix"
  setup_status_clear
  if [[ -t 0 && -t 1 ]]; then
    SETUP_FIX_SKIP="$skip" "$repo_dir/setup.sh" --fix || true
  else
    SETUP_FIX_SKIP="$skip" "$repo_dir/setup.sh" --fix --unattended 2>&1 | tee "$state_dir/fix" || true
  fi
  setup_status_start "Checking that everything still works"
  after="$(count_failures "$state_dir/check-after")"
  setup_status_clear
  if ((after > before)); then
    reason="$(new_failure "$state_dir/check-before" "$state_dir/check-after")"
    retry="To retry, run"
    # The first is setup's own wording, the others what sudo says to an installer.
    ! grep -qiE 'needs your password|a password is required|a terminal is required' "$state_dir/fix" ||
      retry="A repair needs your password: run"
    go_back
    SETUP_FIX_SKIP="$skip" "$repo_dir/setup.sh" --fix --unattended || true
    report failed "Went back from $(join "${versions[@]}"): $reason. $retry supernova update in a terminal"
    return 1
  fi
  rm -f -- "$pending" "$undone"
  finish "Updated to $(join "${versions[@]}")"
}

# Say why nothing can be undone. Who asked for it from elsewhere only sees results.
not_undone() {
  if [[ "$asked" == true ]]; then report failed "Not undone: $1"; else setup_status_fail "$1"; fi
}

# Go back to the release before the one this checkout is on.
undo() {
  local tag old="" name="${repo_dir##*/}" from
  from="$(version_of "$repo_dir")"
  # Until it changes something, there is nothing to report.
  reported=true
  if [[ "$(git -C "$repo_dir" branch --show-current)" != main ]] ||
    [[ -n "$(work_in "$repo_dir")" ]] ||
    ! git -C "$repo_dir" merge-base --is-ancestor HEAD origin/main; then
    not_undone "$name has work of your own in it. Commit it to a branch, and go back to main first"
    return 1
  fi
  while IFS= read -r tag; do
    [[ "$(git -C "$repo_dir" rev-parse "$tag^{commit}")" != "$(git -C "$repo_dir" rev-parse HEAD)" ]] || continue
    old="$tag"
    break
  done < <(git -C "$repo_dir" tag --list 'v[0-9]*' --merged HEAD --sort=-v:refname | grep -v -- -)
  [[ -n "$old" ]] || { not_undone "There is no release before $from"; return 1; }
  reported=false
  put_back "$repo_dir"
  git -C "$repo_dir" reset -q --keep "$old"
  printf '%s\t%s\n' "$from" "$(git -C "$repo_dir" rev-parse HEAD)" >"$undoing"
  # After a second undo, the first one is still the newest release to leave out.
  [[ -e "$undone" ]] || printf '%s\n' "$from" >"$undone"
  finish_undo "$from"
}

# Repair what the release that --undo left had changed.
finish_undo() {
  if [[ -t 0 && -t 1 ]]; then "$repo_dir/setup.sh" --fix || true; else "$repo_dir/setup.sh" --fix --unattended || true; fi
  rm -f -- "$undoing"
  rebuild_apps=true
  finish "Went back from $1 to $(version_of "$repo_dir")"
}

on_exit() {
  # A signal during a read leaves the separator of that read.
  local IFS=$' \t\n'
  local next="The update stopped early; the next run undoes it and tries again"
  [[ ! -e "$undoing" ]] || next="Going back stopped early; the next run finishes it"
  [[ "$reported" == true ]] || report failed "$next" || true
  refresh_schedule || true
  rm -rf -- "$state_dir/lock"
}

# Only one update or undo can run at once. Fails when another one is running.
take_lock() {
  mkdir -p "$state_dir"
  if ! mkdir "$state_dir/lock" 2>/dev/null && kill -0 "$(cat "$state_dir/lock/pid" 2>/dev/null)" 2>/dev/null; then
    return 1
  fi
  printf '%s\n' "$$" >"$state_dir/lock/pid"
}

# Do what another computer asked for: the commit on requests/NAME in the report
# repository has "update" or "undo", a tab and the time as its subject. This looks
# every five minutes, so it says nothing until there is something to do.
take_request() {
  local remote ref="refs/heads/requests/$machine" request commit
  takes_requests || return 0
  remote="$(report_remote)"
  git init -q --bare "$reports"
  unattended_git -C "$reports" fetch -q "$remote" "+$ref:$ref" 2>/dev/null || return 0
  request="$(git -C "$reports" for-each-ref --format='%(contents:subject)' "$ref")"
  commit="$(git -C "$reports" rev-parse "$ref")"
  take_lock || return 0
  # It goes first, so that it is taken once however the update ends.
  if unattended_git -C "$reports" push -q --force-with-lease="$ref:$commit" "$remote" ":$ref" 2>/dev/null &&
    [[ "$request" =~ ^(update|undo)$'\t'[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}$ ]]; then
    asked=true
    run "${BASH_REMATCH[1]}"
  else
    rm -rf -- "$state_dir/lock"
  fi
}

# Run update or undo.
run() {
  local from commit log
  [[ "$asked" == true ]] || take_lock || { setup_status_fail "Another update is running"; return 1; }
  trap on_exit EXIT
  if [[ ! -t 1 ]]; then
    # launchd only ever adds to the log, about 100 lines a run.
    log="$(tail -n 5000 "$state_dir/update.log" 2>/dev/null)" && printf '%s\n' "$log" >"$state_dir/update.log"
    # mission-control finds the runs in the log by this name.
    setup_status_section "supernova-update $(date '+%Y-%m-%d %H:%M')"
  fi

  # launchd and systemd start this without the shell's work overlay.
  unset WORK_ENV JOB WORK_ROOT
  # shellcheck disable=SC1090
  [[ ! -r "$env_file" ]] || source "$env_file"
  export JOB WORK_ROOT

  go_back
  if [[ -e "$undoing" ]]; then
    IFS=$'\t' read -r from commit <"$undoing"
    # Asking for the update in a terminal goes to the newest release instead.
    if [[ "$(git -C "$repo_dir" rev-parse HEAD)" == "$commit" ]] && [[ "$1" == undo || ! -t 1 ]]; then
      finish_undo "$from"
      return
    fi
    rm -f -- "$undoing"
  fi
  if [[ "$1" == undo ]]; then undo; return; fi
  setup_status_start "Looking for a newer release"
  plan_checkout "$repo_dir" && rebuild_apps=true
  # Without WORK_ROOT, reinstall-apps leaves the overlay's apps alone too.
  [[ "${WORK_ENV:-false}" == true ]] || unset WORK_ROOT
  if [[ -n "${WORK_ROOT:-}" ]]; then
    if [[ -d "$WORK_ROOT" ]] && ! git -C "$WORK_ROOT" remote get-url origin >/dev/null 2>&1; then
      # Setup makes an empty folder for a machine that has no work tools yet.
      setup_status_info "${WORK_ROOT##*/} didn't come from a Git repository, so it stays as it is"
      unset WORK_ROOT
    elif ((${#offline[@]} > 0)) || ! plan_checkout "$WORK_ROOT"; then
      unset WORK_ROOT
    fi
  fi
  setup_status_clear
  update
}

# Print result MESSAGE, which report() gets as one line, with each part on its own line:
# what happened to supernova, "with" the tools, "but" each problem, and what waits.
parts_of() {
  sed -E 's/(, |\. )(with |but |Waiting for |No connection to |Updated once |An app had |To retry, |A repair needs )/\
\2/g' <<<"$1" | awk '
    /^but / { gsub(/; /, "\nbut ") }
    /^Updated once / { sub(/^Updated/, "Gets updated"); gsub(/; /, ", ") }
    { print }'
}

# Say which tools LIST, "NAME VERSION; NAME VERSION", has, or how many when it is long.
tools_in_short() {
  local semicolons="${1//[!;]/}"
  if ((${#semicolons} > 2)); then printf '%s tools and apps' "$((${#semicolons} + 1))"
  else printf '%s' "${1//; /, }"; fi
}

# Show all tools in LIST, in as many columns as fit.
show_tools() {
  local dim="" end=""
  setup_status_read_width
  ! setup_status_color_enabled || dim="$SETUP_STATUS_DIM" end="$SETUP_STATUS_END"
  awk -v list="$1" -v width="$SETUP_STATUS_WIDTH" -v dim="$dim" -v end="$end" 'BEGIN {
    count = split(list, tool, "; ")
    for (columns = count; columns > 0; columns--) {
      rows = int((count + columns - 1) / columns)
      total = 0
      for (c = 1; c <= columns; c++) {
        wide[c] = 0
        for (i = (c - 1) * rows + 1; i <= c * rows && i <= count; i++) if (length(tool[i]) > wide[c]) wide[c] = length(tool[i])
        total += wide[c] + 3
      }
      if (total <= width) break
    }
    if (!columns) { columns = 1; rows = count }
    for (r = 1; r <= rows; r++) {
      line = ""
      for (c = 1; (i = (c - 1) * rows + r) <= count && c <= columns; c++) {
        text = tool[i]
        if (match(text, / [0-9][^ ]*$/)) text = substr(text, 1, RSTART) dim substr(text, RSTART + 1) end
        line = line "   " text (i + rows <= count ? sprintf("%*s", wide[c] - length(tool[i]), "") : "")
      }
      print line
    }
  }'
}

# Show how this run went.
show_result() {
  local result="$1" message="$2" part short
  if ! setup_status_is_interactive; then
    if [[ "$result" == ok ]]; then setup_status_pass "$message"; else setup_status_fail "$message"; fi
    return
  fi
  while IFS= read -r part; do
    case "$part" in
      "Nothing newer") setup_status_pass "Already on the newest version, $(version_of "$repo_dir")" ;;
      "with "*)
        short="$(tools_in_short "${part#with }")"
        setup_status_pass "Updated $short"
        [[ "$short" != *" tools and apps" ]] || show_tools "${part#with }"
        ;;
      "but "*) setup_status_fail "${part#but }" ;;
      "Gets updated once "* | "An app had "*) setup_status_info "$part" ;;
      "Waiting for "* | "No connection to "* | "To retry, "* | "A repair needs "*)
        # Only what has waited for days is a problem.
        if [[ "$part" == *" days: "* && "$message" != "Not updated"* ]]; then setup_status_fail "$part"; else setup_status_detail "$part"; fi
        ;;
      "Not updated") if [[ "$result" == ok ]]; then setup_status_info "$part"; else setup_status_fail "$part"; fi ;;
      *) if [[ "$result" == ok || "$message" == *", but "* || "$part" == "Updated to "* ]]; then setup_status_pass "$part"; else setup_status_fail "$part"; fi ;;
    esac
  done < <(parts_of "$message")
}

# Whether version $1 is older than release $2.
is_behind() {
  [[ "$2" == v[0-9]* && "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$2" ]]
}

show_status() {
  local remote lines="" stale="" name result version when message seen state newest part i widths=(0 0 0)
  local marks=() names=() states=() versions=() times=() messages=() release=() other
  if remote="$(report_remote)"; then
    # Git makes objects last, so a repository that has it is whole.
    [[ -d "$reports/objects" ]] || git init -q --bare "$reports"
    git -C "$reports" fetch -q --prune "$remote" '+refs/heads/machines/*:refs/heads/machines/*' || stale=true
    lines="$(git -C "$reports" for-each-ref --format='%(contents:subject)' refs/heads/machines)"
  fi
  [[ -n "$lines" || ! -r "$state_dir/last" ]] || lines="$(cat "$state_dir/last")"
  # A new release shows up in its result first.
  newest="$(awk -F '\t' '$1 == "releases" && $3 ~ /^v/ { print $3 }' <<<"$lines")"
  newest="${newest:-$(newest_version "$repo_dir")}"
  while IFS=$'\t' read -r name result version when message; do
    [[ -n "$name" ]] || continue
    seen="$(days_ago "$when")"
    if [[ "$name" == releases ]]; then release=("$result" "$version" "$seen" "$message"); continue; fi
    state="pass up to date"
    if [[ "$result" != ok ]]; then state="fail has a problem"
    # Each computer sends its result every day, so a silent one is off or broken.
    elif [[ "$seen" == *"days ago" ]] && ((${seen%% *} > 2)); then state="warning may be off"
    elif [[ "$message" == *"Waiting for your work"* ]]; then state="info waits for you"
    elif [[ "$message" == *"undone here"* ]]; then state="info stays on this"
    elif is_behind "$version" "$newest"; then state="info gets $newest next"; fi
    [[ "$name" != "$machine" ]] || name+=" (this one)"
    marks+=("${state%% *}") names+=("$name") states+=("${state#* }") versions+=("$version") times+=("$seen") messages+=("$message")
    ((${#name} <= widths[0])) || widths[0]=${#name}
    state="${state#* }"
    ((${#state} <= widths[1])) || widths[1]=${#state}
    ((${#version} <= widths[2])) || widths[2]=${#version}
  done <<<"$lines"

  ((${#names[@]} == 0)) || setup_status_section "Your computers"
  [[ -z "$stale" ]] || setup_status_warning "$remote could not be read; these results may be old"
  for ((i = 0; i < ${#names[@]}; i++)); do
    "setup_status_${marks[i]}" "$(printf '%-*s   %-*s   %-*s   checked %s' "${widths[0]}" "${names[i]}" \
      "${widths[1]}" "${states[i]}" "${widths[2]}" "${versions[i]}" "${times[i]}")"
    while IFS= read -r part; do
      case "$part" in
        "Nothing newer" | "Not updated" | "Updated to "*) ;;
        # This computer's are below.
        "with "*) [[ "${names[i]}" == *" (this one)" ]] || setup_status_detail "Updated $(tools_in_short "${part#with }")" ;;
        *) setup_status_detail "${part#but }" ;;
      esac
    done < <(parts_of "${messages[i]}")
  done
  if ((${#release[@]} > 0)); then
    result="${release[0]}" version="${release[1]}" seen="${release[2]}" message="${release[3]}"
    if [[ "$result" != ok ]]; then setup_status_fail "Newest release: $newest. The next one failed $seen"
    elif [[ "$seen" == *"days ago" ]] && ((${seen%% *} > 2)); then setup_status_warning "Newest release: $version. Nothing has looked for a newer one since, $seen"
    elif [[ "$message" == Published* ]]; then setup_status_info "Newest release: $version, published $seen"
    else setup_status_info "Newest release: $version, checked for a newer one $seen"; fi
    [[ "$message" == Published* || "$message" == "Nothing new since"* ]] || setup_status_detail "$message"
  fi

  setup_status_section "This computer"
  other="$(scheduled_checkout)"
  if updates_by_itself; then
    setup_status_info "Next update $(next_run), then every day at 5 AM and 5 PM"
  elif [[ -n "$other" ]]; then
    setup_status_warning "This copy of supernova doesn't update. The updates here are for the one in $other"
    setup_status_detail "To update this one instead: supernova update --install"
  else
    setup_status_info "It doesn't update by itself. To turn that on: supernova setup"
  fi
  if [[ -r "$state_dir/tools" ]]; then
    IFS=$'\t' read -r when message <"$state_dir/tools"
    setup_status_info "Tools and apps updated $(days_ago "$when"):"
    show_tools "$message"
  fi
}

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"; }

# The LaunchAgent of job $1: update, or asked.
agent() {
  local asked='
		<string>--asked</string>' schedule='	<key>StartInterval</key>
	<integer>300</integer>'
  [[ "$1" == asked ]] || asked="" schedule='	<key>StartCalendarInterval</key>
	<array>
		<dict>
			<key>Hour</key>
			<integer>5</integer>
			<key>Minute</key>
			<integer>0</integer>
		</dict>
		<dict>
			<key>Hour</key>
			<integer>17</integer>
			<key>Minute</key>
			<integer>0</integer>
		</dict>
	</array>
	<key>RunAtLoad</key>
	<true/>'
  printf '%s\n' "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
	<key>Label</key>
	<string>local.supernova-$1</string>
	<key>ProgramArguments</key>
	<array>
		<string>$(xml_escape "$repo_dir/dotfiles/.bin/supernova")</string>
		<string>update</string>$asked
	</array>
$schedule
	<key>StandardOutPath</key>
	<string>$(xml_escape "$state_dir/update.log")</string>
	<key>StandardErrorPath</key>
	<string>$(xml_escape "$state_dir/update.log")</string>
</dict>
</plist>"
}

install_agent() {
  local plist="$agents_dir/local.supernova-$1.plist"
  mkdir -p "$agents_dir"
  agent "$1" >"$plist"
  plutil -lint "$plist" >/dev/null
  unload_agent "local.supernova-$1"
  launchctl bootstrap "gui/$(id -u)" "$plist"
}

# The systemd timer of job $1: update, or asked.
timer() {
  if [[ "$1" == asked ]]; then
    printf '%s\n' '[Unit]' 'Description=Look for a request to update supernova' '' '[Timer]' 'OnCalendar=*:0/5'
  else
    printf '%s\n' '[Unit]' 'Description=Update supernova every day' '' \
      '[Timer]' 'OnCalendar=*-*-* 05,17:00' 'Persistent=true'
  fi
  printf '%s\n' '' '[Install]' 'WantedBy=timers.target'
}

service() {
  local asked=""
  [[ "$1" != asked ]] || asked=" --asked"
  printf '%s\n' '[Unit]' 'Description=Update supernova to its newest release' '' \
    '[Service]' 'Type=oneshot' "ExecStart=\"$repo_dir/dotfiles/.bin/supernova\" update$asked"
}

install_timer() {
  mkdir -p "$units_dir"
  service "$1" >"$units_dir/supernova-$1.service"
  timer "$1" >"$units_dir/supernova-$1.timer"
  systemctl --user daemon-reload
  systemctl --user enable --now "supernova-$1.timer"
  [[ -e "/var/lib/systemd/linger/$(id -un)" ]] || loginctl enable-linger 2>/dev/null ||
    setup_status_warning "Updates run only while you're logged in; to change that, run: sudo loginctl enable-linger $(id -un)"
}

# The jobs that a machine which updates by itself has.
scheduled() { printf 'update\n'; ! takes_requests || printf 'asked\n'; }

# Take over the schedule of a release that changed it, on a machine that updates by
# itself. launchd ends a job that it unloads, so that waits until the running update is
# over, in a process group of its own. That update can have gone back to a release
# without this file, which keeps its schedule. A copy of the checkout, such as one that
# runs the tests, leaves the schedule of the real one alone, unless that is gone.
refresh_schedule() {
  local job run checkout
  checkout="$(scheduled_checkout)"
  [[ "$checkout" == "$repo_dir" || (-n "$checkout" && ! -d "$checkout") ]] || return 0
  run="$(cat "$state_dir/lock/pid" 2>/dev/null)" || run=""
  for job in $(scheduled); do
    if is_macos; then
      ! agent "$job" | cmp -s - "$agents_dir/local.supernova-$job.plist" || continue
      set -m
      { while [[ -n "$run" ]] && kill -0 "$run" 2>/dev/null; do sleep 1; done
        [[ ! -e "$repo_dir/setup/update.sh" ]] || install_agent "$job"; } </dev/null >/dev/null 2>&1 &
      set +m
    else
      { service "$job"; timer "$job"; } | cmp -s - <(cat "$units_dir/supernova-$job.service" "$units_dir/supernova-$job.timer") ||
        install_timer "$job"
    fi
  done
}

is_work_machine() (
  unset WORK_ENV
  # shellcheck disable=SC1090
  [[ ! -r "$env_file" ]] || source "$env_file"
  [[ "${WORK_ENV:-false}" == true ]]
)

# Whether this machine can record results in repository $1, without asking for a
# password: the scheduled run can't type one. Nothing is sent.
can_send() {
  unattended_git -C "$repo_dir" -c core.hooksPath=/dev/null push -q --dry-run --force "$1" "HEAD:refs/heads/machines/$machine"
}

# Without --report, a personal machine's results go to the private repository
# named machines beside supernova's, if there is one.
connect() {
  local name candidate
  if report_remote >/dev/null; then return 0; fi
  if is_work_machine; then
    setup_status_info "This is a work machine, so its results stay on it; they could name work tools"
    return 0
  fi
  name="$(machines_repositories | tail -n 1)"
  [[ -n "$name" ]] || return 0
  name="${name#*:}"
  name="${name%.git}"
  if GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false git -c credential.helper= ls-remote "https://github.com/$name.git" >/dev/null 2>&1; then
    setup_status_warning "$name is public, so results stay on this machine"
    return 0
  fi
  while IFS= read -r candidate; do
    if can_send "$candidate" </dev/null 2>/dev/null; then
      git -C "$repo_dir" config --local supernova.reportRemote "$candidate"
      setup_status_pass "Results go to $name"
      return 0
    fi
  done < <(machines_repositories)
  setup_status_info "Results stay on this machine: it can't write to $name. Sign in to GitHub with supernova setup, then run supernova update --install"
}

install() {
  local job
  if [[ -n "$1" ]]; then
    can_send "$1" || { setup_status_fail "Can't write to the report repository $1"; return 1; }
    git -C "$repo_dir" config --local supernova.reportRemote "$1"
  else
    connect
  fi
  mkdir -p "$state_dir"
  for job in $(scheduled); do
    if is_macos; then install_agent "$job"; else install_timer "$job"; fi
  done
  setup_status_pass "This machine updates every day at 5 AM and 5 PM"
}

uninstall() {
  local job
  for job in update asked; do
    if is_macos; then
      unload_agent "local.supernova-$job"
      rm -f -- "$agents_dir/local.supernova-$job.plist"
    else
      systemctl --user disable --now "supernova-$job.timer" 2>/dev/null || true
      rm -f -- "$units_dir/supernova-$job.timer" "$units_dir/supernova-$job.service"
      systemctl --user daemon-reload
    fi
  done
  setup_status_pass "This machine no longer updates by itself"
}

set_tools() {
  git -C "$repo_dir" config --local supernova.updateTools "$1"
  if [[ "$1" == true ]]; then setup_status_pass "Updates bring this machine's tools and apps to the versions that the release was tested with"
  else setup_status_pass "Updates leave this machine's tools and apps alone"; fi
}

# One function, read whole before it runs: an update replaces this file.
main() {
  local action="${1:---status}" report_url=""
  if [[ "$action" == --install && $# -eq 3 && "$2" == --report && -n "$3" ]]; then
    report_url="$3"
  elif [[ "$action" == --tools && $# -eq 2 && "$2" == on ]]; then
    set_tools true
    return
  elif [[ "$action" == --tools && $# -eq 2 && "$2" == off ]]; then
    set_tools false
    return
  elif (($# > 1)); then
    setup_status_usage_error "supernova update" "wrong number of arguments" || return
  fi
  case "$action" in
    -h | --help) usage ;;
    --status) show_status ;;
    --now) run update ;;
    --undo) run undo ;;
    --asked) take_request ;;
    --install) install "$report_url" ;;
    --uninstall) uninstall ;;
    # For setup.sh --fix, which every update runs from the new release.
    --refresh) refresh_schedule ;;
    *) setup_status_usage_error "supernova update" "unknown option: $action" ;;
  esac
}

main "$@"
exit
