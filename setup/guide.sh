#!/usr/bin/env bash
# The guided setup: every question first, one list to approve, and then it installs
# by itself. bootstrap.sh starts it on a new computer, from a downloaded copy, and
# `supernova setup` starts it later, from the checkout.
set -u -o pipefail

guide_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
source "$guide_dir/setup/nightly_job.sh"
source "$guide_dir/setup/github-sign-in.sh"

owner="${BOOTSTRAP_OWNER:-ghostnet-labs}"
repository="${BOOTSTRAP_REPOSITORY:-supernova}"
destination="${BOOTSTRAP_DESTINATION:-$HOME/dev/$repository}"
[[ ! -e "$guide_dir/.git" ]] || destination="$guide_dir"
# The screens have characters that are longer than a byte.
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
  *UTF-8* | *utf8*) ;;
  *) if [[ "${OSTYPE:-}" == darwin* ]]; then export LC_ALL=en_US.UTF-8; else export LC_ALL=C.UTF-8; fi ;;
esac
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/supernova"
log="$state_dir/setup.log"
progress="$state_dir/progress"
platform="$(setup_detect_platform)"
# How long it takes, from earlier runs: on a Mac mostly Apple's developer tools.
if [[ "$platform" == macos ]]; then noun=Mac minutes=15; else noun=computer minutes=5; fi
step="" worker="" started=0

# The answers. They are saved until setup is done, so that it can go on later.
answers=(a_purpose a_work a_job a_name a_email a_personal_email a_look a_updates a_claude a_orchy a_skip)
a_purpose="" a_work="" a_job="" a_name="" a_email="" a_personal_email=""
a_look=yes a_updates=yes a_claude=no a_orchy=no a_skip=""

is_mac() { [[ "$platform" == macos ]]; }
is_work() { [[ "$a_purpose" == work ]]; }
is_set_up() { [[ -r "$destination/.local/.env.zsh" ]]; }

save_answers() {
  local name
  mkdir -p "$state_dir"
  for name in "${answers[@]}"; do printf '%s=%q\n' "$name" "${!name}"; done >"$state_dir/answers"
}

# What this computer is set up as now, to change it.
load_current() {
  local WORK_ENV="" JOB="" WORK_ROOT=""
  # shellcheck disable=SC1091
  source "$destination/.local/.env.zsh"
  a_purpose=personal
  [[ "$WORK_ENV" != true ]] || a_purpose=work a_work="$WORK_ROOT" a_job="$JOB"
  a_name="$(git -C / config user.name)" || a_name=""
  a_email="$(git -C / config user.email)" || a_email=""
  a_personal_email="$(git config --file "$HOME/.gitconfig-personal" user.email 2>/dev/null)" || a_personal_email=""
  a_look=no
  a_updates=no
  ! updates_are_on || a_updates=yes
  a_claude="$(git -C "$destination" config --local --type=bool supernova.claude)" || a_claude=false
  if [[ "$a_claude" == true ]]; then a_claude=yes; else a_claude=no; fi
  a_skip="$(git -C "$destination" config --local supernova.skip)" || a_skip=""
}

updates_are_on() {
  [[ -e "$HOME/Library/LaunchAgents/local.supernova-update.plist" ||
    -e "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/supernova-update.timer" ]]
}

# =====[ Questions ]============================================================
# Each ask_ function fails when the user goes back.

questions() {
  ids=(purpose github)
  ! is_work || ids+=(work)
  ids+=(commits)
  ! is_mac || ids+=(look)
  ids+=(updates)
  if is_mac && is_work; then ids+=(claude); fi
}

# Ask from question number $1 on.
ask_questions() {
  local i="$1" ids
  questions
  while ((i < ${#ids[@]})); do
    # Until the first answer, a personal computer is the likely one.
    step="Question $((i + 1)) of ${#ids[@]}"
    if "ask_${ids[i]}"; then i=$((i + 1)); elif ((i > $1)); then i=$((i - 1)); else return 1; fi
    questions
  done
}

ask_purpose() {
  ui_screen "What is this $noun for?" "$step"
  ui_list "${a_purpose:-personal}" "personal|Personal|your apps, settings and repositories" \
    "work|Work|the same, plus your work tools" || return 1
  a_purpose="$UI_ANSWER"
}

ask_github() {
  local accounts status start
  while :; do
    accounts="$(github_accounts)"
    if [[ -n "$accounts" ]]; then
      ui_screen "Sign in to GitHub" "$step"
      ui_add "${UI_GREEN}✓$UI_END  Signed in as $UI_BOLD${accounts//$'\n'/ and }$UI_END" ""
      start=next
      if is_work && [[ "$accounts" != *$'\n'* ]]; then
        start=add
        ui_add "A work computer usually has two accounts: your own, and the one for" \
          "work. Each repository then gets the right one by itself." ""
      fi
      ui_list "$start" "next|Continue|" "add|Add another account|" || return 1
      [[ "$UI_ANSWER" == add ]] || return 0
    fi
    status=0
    sign_in_screen "$step" || status=$?
    if [[ -z "$accounts" ]]; then
      ((status != 2)) || return 1
      if ((status == 1)) || ! is_work; then return 0; fi
    fi
  done
}

token_of() { "$SIGN_IN_GH" auth token --hostname github.com --user "$1" 2>/dev/null; }

# Print "OWNER/NAME JOB..." for each repository with work tools. The answers have
# them in JOB/bin-JOB, and a job named in .archived-jobs is an old one. $1 is a
# repository to look at, or empty for those of every account.
work_tools_on_github() {
  local account query from filter found everyone='[OWNER, COLLABORATOR, ORGANIZATION_MEMBER]'
  # shellcheck disable=SC2016
  local entries='nameWithOwner old: object(expression: "HEAD:.archived-jobs") { ... on Blob { text } }
    top: object(expression: "HEAD:") { ... on Tree { entries { name object { ... on Tree { entries { name } } } } } }'
  if [[ -n "$1" ]]; then
    query="{ repository(owner: \"${1%%/*}\", name: \"${1#*/}\") { $entries } }" from=.data.repository
  else
    query="{ viewer { repositories(first: 50, isArchived: false, affiliations: $everyone, ownerAffiliations: $everyone,
      orderBy: { field: PUSHED_AT, direction: DESC }) { nodes { $entries } } } }"
    from='.data.viewer.repositories.nodes[]'
  fi
  # shellcheck disable=SC2016
  filter="$from"' | select(. != null)
    | ((.old.text // "") | split("\n")) as $old
    | [.nameWithOwner] + [.top.entries[]? | .name as $job
        | select(any(.object.entries[]?; .name == "bin-" + $job)) | $job
        | select(. as $job | $old | index($job) | not)]
    | select(length > 1 or '"$([[ -n "$1" ]] && printf true || printf false)"') | join(" ")'
  for account in $(github_accounts); do
    found="$(GH_TOKEN="$(token_of "$account")" "$SIGN_IN_GH" api graphql -f query="$query" --jq "$filter" 2>/dev/null)" || true
    # When one organization refuses the account, gh prints the whole answer, unfiltered.
    [[ "$found" != "{"* ]] || found="$(jq -r "$filter" 2>/dev/null <<<"$found")" || found=""
    [[ -z "$found" ]] || printf '%s\n' "$found"
  done | awk '!seen[$0]++'
}

# The jobs in the work checkout at $1: each JOB/bin-JOB directory that isn't archived.
work_jobs_in() {
  local bin_dir job
  for bin_dir in "$1"/*/bin-*; do
    job="${bin_dir%/bin-*}" job="${job##*/}"
    [[ -d "$bin_dir" && "${bin_dir##*/}" == "bin-$job" ]] || continue
    ! grep -qxF -- "$job" "$1/.archived-jobs" 2>/dev/null || continue
    printf '%s\n' "$job"
  done
}

github_name() {
  local name="${1#*github*[:/]}"
  [[ "$1" == *github*[:/]*/* ]] || return 1
  name="${name%/}"
  printf '%s\n' "${name%.git}"
}

ask_work() {
  local found line name jobs options start
  while :; do
    ui_screen "Which work tools?" "$step"
    ui_add "Looking through your repositories on GitHub…"
    ui_show
    found=""
    [[ -z "$(github_accounts)" ]] || { find_gh && found="$(work_tools_on_github "")"; }
    options=() start=address
    if [[ -n "$a_work" && -d "$a_work" ]]; then
      options+=("$a_work|$(basename "$a_work")|already on this $noun, in ${a_work/#$HOME/~}")
      start="$a_work"
    fi
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      name="${line%% *}"
      [[ "$(basename "$name")" != "$(basename "${a_work:-/}")" || ! -d "$a_work" ]] || continue
      jobs="${line#"$name"}"
      # shellcheck disable=SC2086
      options+=("https://github.com/$name.git|$name|for $(some_of 3 $jobs)")
      [[ "$start" != address ]] || start="https://github.com/$name.git"
    done <<<"$found"
    ui_screen "Which work tools?" "$step"
    if [[ -n "$found" ]]; then
      ui_add "Found in your repositories on GitHub:" ""
    else
      ui_add "Work tools are a repository of your own, with a folder for each job." ""
    fi
    options+=("address|Another one|give its address, or a folder on this $noun" "none|None yet|start with an empty folder, and add yours later")
    ui_list "$start" "${options[@]}" || return 1
    case "$UI_ANSWER" in
      address) ask_work_address || continue ;;
      none) a_work="" a_job=work; return 0 ;;
      *)
        a_work="$UI_ANSWER"
        if [[ -d "$a_work" ]]; then jobs="$(work_jobs_in "$a_work")"; else
          jobs="$(awk -v name="$(github_name "$a_work")" '$1 == name { for (i = 2; i <= NF; i++) print $i }' <<<"$found")"
        fi
        ask_job "$jobs" || continue
        ;;
    esac
    return 0
  done
}

ask_work_address() {
  local problem="" value="" name line jobs
  while :; do
    ui_screen "Where are your work tools?" "$step"
    ui_add "The address of a Git repository, or a folder on this $noun."
    if [[ -n "$problem" ]]; then ui_add "$UI_RED$problem$UI_END" ""; else ui_add ""; fi
    ui_field "Address" "$value" || return 1
    value="$UI_ANSWER" jobs=""
    if [[ -z "$value" ]]; then
      problem="Paste the address, or press Escape to go back."
      continue
    elif [[ -d "${value/#\~/$HOME}" ]]; then
      value="$(cd -- "${value/#\~/$HOME}" && pwd)"
      jobs="$(work_jobs_in "$value")"
    elif name="$(github_name "$value")"; then
      find_gh && line="$(work_tools_on_github "$name" | head -n 1)" || line=""
      if [[ -z "$line" ]]; then
        problem="None of your GitHub accounts can read $name."
        continue
      fi
      jobs="$(tr ' ' '\n' <<<"${line#"${line%% *}"}" | grep .)" || jobs=""
      value="https://github.com/$name.git"
    elif [[ "$value" != *://* && "$value" != *@*:* ]]; then
      problem="There is no such folder."
      continue
    fi
    a_work="$value"
    ask_job "$jobs" || continue
    return 0
  done
}

# Choose from the jobs in $1. A repository that can't be read yet has none.
ask_job() {
  local options=() job problem=""
  if [[ -n "$1" && "$1" != *$'\n'* ]]; then a_job="$1"; return 0; fi
  if [[ -n "$1" ]]; then
    while IFS= read -r job; do options+=("$job|$job|"); done <<<"$1"
    ui_screen "Which job?" "$step"
    ui_list "$a_job" "${options[@]}" || return 1
    a_job="$UI_ANSWER"
    return 0
  fi
  while :; do
    ui_screen "Which job?" "$step"
    ui_add "The name of its folder, such as acme." "$UI_RED$problem$UI_END"
    ui_field "Job" "$a_job" || return 1
    a_job="$UI_ANSWER"
    [[ ! "$a_job" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 0
    problem="Use letters, numbers, dots, underscores and hyphens."
  done
}

# Set hub_name and hub_email from the account that is yours: the one that can write
# to supernova when there are two.
suggest_identity() {
  local account mine="" accounts token found
  hub_name="" hub_email=""
  accounts="$(github_accounts)"
  [[ -n "$accounts" ]] && find_gh || return 0
  ui_screen "Your commits" "$step"
  ui_add "Asking GitHub for your name…"
  ui_show
  for account in $accounts; do
    token="$(token_of "$account")"
    [[ -n "$mine" ]] || mine="$token"
    [[ "$(GH_TOKEN="$token" "$SIGN_IN_GH" api "repos/$owner/$repository" --jq .permissions.push 2>/dev/null)" != true ]] ||
      { mine="$token"; break; }
  done
  found="$(GH_TOKEN="$mine" "$SIGN_IN_GH" api user --jq '.name // .login, "\(.id)+\(.login)@users.noreply.github.com"' 2>/dev/null)" || return 0
  hub_name="${found%%$'\n'*}" hub_email="${found##*$'\n'}"
}

ask_commits() {
  local options=() hub_name hub_email
  suggest_identity
  if is_work; then
    ask_identity "${a_name:-$hub_name}" "$a_email" "${a_personal_email:-$hub_email}"
    return
  fi
  while :; do
    ui_screen "Your commits" "$step"
    ui_add "Everyone who can read a repository sees this name and email." ""
    options=()
    if [[ -n "$a_name" && -n "$a_email" && "$a_email" != "$hub_email" ]]; then
      options+=("keep|$a_name|$(short_email "$a_email")")
    fi
    [[ -z "$hub_name" ]] || options+=("github|$hub_name|with your hidden GitHub email")
    options+=("other|Something else|type a name and an email" "later|Decide later|and set it with: git identity")
    ui_list "" "${options[@]}" || return 1
    case "$UI_ANSWER" in
      github) a_name="$hub_name" a_email="$hub_email" ;;
      other) ask_identity "${a_name:-$hub_name}" "${a_email:-$hub_email}" "" || continue ;;
      later) a_name="" a_email="" ;;
    esac
    return 0
  done
}

# Ask for the name and one email, or on a work computer two.
ask_identity() {
  local values=("$1" "$2" "$3") i=0 count=2 problem="" label
  ! is_work || count=3
  while ((i < count)); do
    ui_screen "Your commits" "$step"
    case "$i" in
      0) label="Name"; ui_add "Everyone who can read a repository sees this name and your email." ;;
      1) label="Email"; if is_work; then ui_add "The ${UI_BOLD}work email$UI_END, for the repositories of your employer."; else ui_add "The email for your commits."; fi ;;
      2) label="Email"; ui_add "The ${UI_BOLD}personal email$UI_END, for your own repositories." ;;
    esac
    ui_add "$UI_RED$problem$UI_END"
    problem=""
    if ! ui_field "$label" "${values[i]}"; then
      ((i > 0)) || return 1
      i=$((i - 1))
      continue
    fi
    values[i]="$UI_ANSWER"
    if [[ -z "$UI_ANSWER" ]]; then
      problem="Type something here, or press Escape to go back."
    elif ((i > 0)) && [[ ! "$UI_ANSWER" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]]; then
      problem="That is not an email address."
    else
      i=$((i + 1))
    fi
  done
  a_name="${values[0]}" a_email="${values[1]}" a_personal_email="${values[2]}"
}

short_email() { if [[ "$1" == *@users.noreply.github.com ]]; then printf 'with your hidden GitHub email'; else printf '%s' "$1"; fi; }

ask_look() {
  ui_screen "How should this Mac look?" "$step"
  ui_list "$a_look" "yes|Dark and fast|dark mode, fast key repeat, a Dock at the right that hides" \
    "no|As it is now|nothing changes" || return 1
  a_look="$UI_ANSWER"
}

ask_updates() {
  ui_screen "Keep this $noun up to date?" "$step"
  ui_add "At 5:00 and 17:00 it installs the newest release, and the tools" "and apps tested with it. A release that breaks something here is" "undone, and you get a message." ""
  ui_list "$a_updates" "yes|Twice a day|" "no|When I ask|with: supernova update" || return 1
  a_updates="$UI_ANSWER"
}

ask_claude() {
  ui_screen "Is Claude allowed on this Mac?" "$step"
  ui_add "Some employers have rules about AI tools." ""
  ui_list "$a_claude" "no|Leave it out|" "yes|Install it|the Claude app and Claude Code" || return 1
  a_claude="$UI_ANSWER"
}

ask_apps() {
  local item skip=""
  collect_what
  ui_screen "Apps and tools" "$step"
  ui_add "Those with a ✓ are installed and kept up to date here. One that you leave" \
    "out isn't removed: a copy that is already here stays, for you to uninstall." ""
  ui_checks " $a_skip " "${offered[@]}" || return 1
  # Only what is still on offer.
  for item in "${offered[@]}"; do [[ "$UI_ANSWER" != *" ${item%%|*} "* ]] || skip+=" ${item%%|*}"; done
  a_skip="${skip# }"
}

ask_orchy() {
  ui_screen "Install orchy?" ""
  ui_add "orchy runs crews of AI agents that work with you in rooms. It runs in the" \
    "background and needs an Anthropic API key, which is billed separately." ""
  ui_list "$a_orchy" "no|Leave it out|" "yes|Install it|" || return 1
  a_orchy="$UI_ANSWER"
}

can_run_orchy() {
  is_mac && [[ "$(uname -m)" == arm64 && ! -x "$HOME/.local/bin/orchy" ]] &&
    (($(sw_vers -productVersion | cut -d. -f1) >= 14))
}

# =====[ The list to approve ]==================================================

# Set what_ variables: what gets installed, by name, without what the user left out.
# offered has everything to choose from, "NAME|LABEL|KIND" each. What the work tools
# add is only known once they are here.
collect_what() {
  local app name root="" apps=("${SETUP_MACOS_APPS[@]}") SETUP_SKIP="$a_skip"
  what_commands=() what_apps=() what_own=() offered=()
  ! is_work || root="$(work_root)"
  if is_mac; then
    if ! is_work || [[ "$a_claude" == yes ]]; then apps+=("${SETUP_CLAUDE_APPS[@]}"); fi
    for app in "${apps[@]}"; do
      name="$(app_name "$app")"
      offered+=("$app|$name|$([[ "$app" == font-* ]] && printf 'for the prompt' || printf app)")
      [[ "$app" == font-* ]] || setup_is_skipped "$app" || what_apps+=("$name")
    done
    for app in "$guide_dir"/apps/*/Info.plist ${root:+"$root"/apps/*/Info.plist}; do
      # This one shows what is left of Codex, and isn't installed without it.
      [[ "$app" != */codex-bal-bar/* ]] || command -v codex >/dev/null 2>&1 || continue
      name="$(plutil -extract CFBundleName raw "$app" 2>/dev/null)" || continue
      app="${app%/Info.plist}" app="${app##*/}"
      offered+=("$app|$name|supernova app")
      setup_is_skipped "$app" || what_own+=("$name")
    done
  fi
  setup_collect_dependencies "$platform" "$(is_work && printf true || printf false)" "$a_job" "$root"
  for app in "${SETUP_BREW_PACKAGES[@]}"; do
    if setup_is_skipped "$app"; then offered+=("$app|$app|command"); continue; fi
    what_commands+=("$app")
    setup_array_contains "$app" "${SETUP_ESSENTIAL[@]}" || offered+=("$app|$app|command")
  done
}

# What the user left out, by name, from offered.
left_out() {
  local item names=()
  for item in "${offered[@]}"; do
    [[ " $a_skip " != *" ${item%%|*} "* ]] || { item="${item#*|}"; names+=("${item%|*}"); }
  done
  some_of 3 ${names[@]+"${names[@]}"}
}

app_name() {
  case "$1" in
    chatgpt) printf ChatGPT ;; ghostty) printf Ghostty ;; obsidian) printf Obsidian ;; rectangle) printf Rectangle ;;
    claude) printf Claude ;; claude-code) printf 'Claude Code' ;; font-symbols*) printf 'Icon font' ;; *) printf '%s' "$1" ;;
  esac
}

# The first $1 of the names after it, "and N more".
some_of() {
  local count="$1" text
  shift
  text="$(printf '%s, ' "${@:1:count}")" text="${text%, }"
  (($# <= count)) || text+=" and $(($# - count)) more"
  printf '%s' "$text"
}

row() { ui_add "$(ui_pad "$1" 12)$UI_BOLD$2$UI_END${3:-}"; }
count_row() { (($1 == 0)) || ui_add "$UI_GOLD$(printf '%2s' "$1")$UI_END  $(ui_pad "$2" 17) $3"; }

answer_rows() {
  local accounts purpose="This Mac"
  is_mac || purpose="Computer"
  accounts="$(github_accounts)"
  if ! is_work; then row "$purpose" "Personal"
  elif [[ -z "$a_work" ]]; then row "$purpose" "Work" ", starting with an empty folder"
  else row "$purpose" "Work, $a_job" ", from $(github_name "$a_work" || printf '%s' "${a_work/#$HOME/~}")"; fi
  accounts="${accounts//$'\n'/ and }"
  row "GitHub" "${accounts:-Not signed in}"
  if [[ -z "$a_email" ]]; then row "Commits" "Not set yet"
  else row "Commits" "$a_name" ", $(short_email "$a_email")"; fi
  ! is_mac || row "Look" "$([[ "$a_look" == yes ]] && printf 'Dark, fast key repeat, Dock on the right' || printf 'As it is now')"
  if [[ "$a_updates" == yes ]]; then row "Updates" "Every day at 5:00 and 17:00" ", undone if one breaks something"
  else row "Updates" "When you ask"; fi
  [[ "$a_orchy" != yes ]] || row "Extras" "orchy"
  [[ -z "$a_skip" ]] || row "Left out" "$(left_out)"
}

review() {
  local go="$1" title="$2" note="$3" ids id options label
  while :; do
    collect_what
    ui_screen "$title" "$note"
    answer_rows
    ui_add "" "You get"
    count_row "${#what_apps[@]}" apps "$(some_of 4 ${what_apps[@]+"${what_apps[@]}"})"
    count_row "${#what_own[@]}" "supernova apps" "$(some_of 3 ${what_own[@]+"${what_own[@]}"})"
    count_row "${#what_commands[@]}" commands "$(some_of 5 "${what_commands[@]}")"
    count_row "$((${#SETUP_HOME_LINKS[@]} + ${#SETUP_CONFIG_LINKS[@]}))" "settings files" "linked into your home folder"
    ui_add ""
    ui_buttons go "go|$go" "change|Change an answer" "everything|Show everything" "quit|Quit" || continue
    case "$UI_ANSWER" in
      go) return 0 ;;
      quit) return 1 ;;
      everything) show_everything ;;
      change)
        questions
        ids+=(apps)
        ! can_run_orchy || ids+=(orchy)
        options=()
        for id in "${ids[@]}"; do
          case "$id" in
            purpose) label="What it is for" ;; github) label="GitHub accounts" ;; work) label="Work tools" ;; commits) label="Commits" ;;
            look) label="Look" ;; updates) label="Updates" ;; claude) label="Claude" ;;
            apps) label="Apps and tools" ;; orchy) label="Extras" ;;
          esac
          options+=("$id|$label|")
        done
        ui_screen "Change an answer"
        UI_BACK=true
        if ui_list "" "${options[@]}"; then
          step=""
          id="$UI_ANSWER"
          label="$a_purpose"
          # Another purpose has other questions.
          if "ask_$id" && [[ "$a_purpose" != "$label" ]]; then ask_questions 1 || a_purpose="$label"; fi
        fi
        UI_BACK=false
        ;;
    esac
  done
}

show_everything() {
  ui_screen "Everything you get"
  if is_mac; then
    ui_add "${UI_BOLD}Apps$UI_END"
    ui_add_wrapped "$(some_of 99 ${what_apps[@]+"${what_apps[@]}"})$(
      [[ " $a_skip " == *" font-"* ]] || printf ', and an icon font for the prompt')"
    ui_add "" "${UI_BOLD}supernova's apps$UI_END"
    ui_add_wrapped "$(some_of 99 ${what_own[@]+"${what_own[@]}"})"
    ui_add ""
  fi
  ui_add "${UI_BOLD}Commands$UI_END, through Homebrew"
  ui_add_wrapped "$(some_of 99 "${what_commands[@]}")"
  ui_add "" "${UI_BOLD}Settings files$UI_END. A file you already have moves to ~/.dotfiles-backup"
  ui_add_wrapped "$(some_of 99 "${SETUP_HOME_LINKS[@]}" "${SETUP_CONFIG_LINKS[@]/#/.config/}")"
  ! is_work || [[ -d "$(work_root)" ]] || ui_add "" "Your work tools can add more commands and apps of their own."
  ui_add ""
  ui_buttons back "back|Back"
}

# =====[ Installing, in the background ]========================================
# Everything here writes to the log, and tells the screen what it does with
# setup_progress. Each step can run again and then does only what is missing.

steps=(tools setup apps finish)

work_from() {
  local name reached=false
  # Setup and the tools it starts must never wait for an answer that nobody sees.
  exec </dev/null >>"$log" 2>&1
  export SETUP_PROGRESS_FILE="$progress" SETUP_LOG_FILE="$log" NO_COLOR=1
  [[ -z "$SIGN_IN_GH" ]] || PATH="$PATH:${SIGN_IN_GH%/*}"
  for name in "${steps[@]}"; do
    [[ "$name" != "$1" ]] || reached=true
    [[ "$reached" == true ]] || continue
    setup_progress step "$name"
    "do_$name" || return 1
  done
}

failed() { setup_progress fail "$1" "${2:-}"; return 1; }

do_tools() {
  setup_progress begin tools
  if is_mac; then
    # /usr/bin/git exists without these tools, but only opens their installer.
    xcode-select -p >/dev/null 2>&1 || install_apple_tools || { failed "Apple's developer tools"; return 1; }
  else
    command -v git >/dev/null 2>&1 || install_git || { failed "Git"; return 1; }
  fi
  get_supernova || { failed "supernova's files"; return 1; }
  if [[ -n "$(github_accounts)" ]]; then
    "$destination/dotfiles/.bin/gh" auth setup-git --hostname github.com || { failed "The GitHub sign-in for Git"; return 1; }
  fi
  ! is_work || get_work_tools || { failed "Your work tools"; return 1; }
}

# softwareupdate lists the tools only while the marker file exists.
install_apple_tools() {
  setup_progress now "Asking Apple which version this Mac needs"
  # shellcheck disable=SC2016
  sudo -n /bin/bash -c '
    marker=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    trap "rm -f $marker" EXIT
    touch "$marker"
    label="$(softwareupdate --list 2>&1 | sed -n "s/.*Label: \(Command Line Tools.*\)/\1/p" | sort -V | tail -n 1)"
    [[ -n "$label" ]] || { echo "Apple does not offer its developer tools right now"; exit 1; }
    softwareupdate --install "$label"' && xcode-select -p >/dev/null 2>&1
}

install_git() {
  if command -v apt-get >/dev/null 2>&1; then
    sudo -n apt-get update && sudo -n apt-get install -y git
  else
    sudo -n dnf install -y git
  fi
}

# A checkout that is already there is used as it is. A new one starts on the release
# this guide is from, because main can have changes that were never rehearsed.
get_supernova() {
  local ref
  [[ ! -e "$destination/.git" ]] || return 0
  setup_progress now "Downloading supernova"
  mkdir -p "$(dirname "$destination")" &&
    git clone "https://github.com/$owner/$repository.git" "$destination" || return 1
  [[ -n "${BOOTSTRAP_REF:-}" ]] || return 0
  ref="$(git -C "$destination" rev-parse -q --verify "refs/tags/$BOOTSTRAP_REF^{commit}" ||
    git -C "$destination" rev-parse -q --verify "refs/remotes/origin/$BOOTSTRAP_REF")" &&
    git -C "$destination" reset --hard "$ref"
}

work_root() {
  local name
  if [[ -z "$a_work" ]]; then printf '%s/work\n' "$(dirname "$destination")"
  elif [[ -d "$a_work" ]]; then printf '%s\n' "$a_work"
  else name="${a_work%/}"; printf '%s/%s\n' "$(dirname "$destination")" "$(basename "${name%.git}")"; fi
}

get_work_tools() {
  local root
  root="$(work_root)"
  setup_progress now "Downloading your work tools"
  if [[ -z "$a_work" ]]; then mkdir -p "$root"; elif [[ ! -d "$root" ]]; then git clone "$a_work" "$root"; fi
}

do_setup() {
  local scope=(--personal) building status=0
  if is_work; then
    scope=(--work --job "$a_job" --work-root "$(work_root)")
    git -C "$destination" config --local supernova.claude "$([[ "$a_claude" == yes ]] && printf true || printf false)"
  else
    git -C "$destination" config --local --unset supernova.claude || true
  fi
  git -C "$destination" config --local supernova.skip "$a_skip"
  # The settings are in place when setup begins with the apps, which are mostly
  # downloads. That leaves this computer time to build supernova's own.
  (until grep -q '^begin.apps' "$progress"; do sleep 0.3; done; build_apps) &
  building=$!
  SETUP_OFFERS=false "$destination/setup.sh" --fix --unattended "${scope[@]}" || status=$?
  grep -q '^begin.apps' "$progress" || kill "$building"
  # do_apps builds what failed here once more, and says so if it fails again.
  wait "$building" || true
  ((status != 0)) || return 0
  # When every repair worked and only its last check found something, the final
  # check here says so.
  grep -q '^begin.settings' "$progress" && ! grep -q '^fail' "$progress"
}

add_homebrew_to_path() {
  local prefix
  for prefix in /home/linuxbrew/.linuxbrew /usr/local /opt/homebrew; do PATH="$prefix/bin:$prefix/sbin:$PATH"; done
  PATH="$destination/dotfiles/.bin:$HOME/.local/bin:$PATH"
}

build_apps() {
  is_mac || return 0
  add_homebrew_to_path
  if is_work; then export JOB="$a_job" WORK_ROOT; WORK_ROOT="$(work_root)"; fi
  "$destination/dotfiles/.bin/reinstall-apps" --stale
}

do_apps() {
  is_mac || return 0
  setup_progress begin own
  setup_progress now "Building them on this Mac, all at the same time"
  build_apps || failed "supernova's apps"
}

do_finish() {
  local line
  setup_progress begin finish
  setup_progress now "Applying your answers"
  add_homebrew_to_path
  # What a repair compares with, so that it doesn't ask for the sign-in again.
  printf '%s\n' "$(github_accounts)" >"$destination/.local/github-sign-in-declined"
  if [[ -n "$a_email" ]]; then
    "$destination/dotfiles/.bin/git-identity" --set "$a_name" "$a_email" "$a_personal_email" ||
      { failed "The name and email for your commits"; return 1; }
  fi
  if is_mac && [[ "$a_look" == yes ]]; then
    "$destination/setup/mac-settings.sh" || { failed "The look of this Mac"; return 1; }
  fi
  if [[ "$a_updates" == yes ]]; then
    updates_are_on || "$destination/dotfiles/.bin/supernova" update --install || { failed "Nightly updates"; return 1; }
  elif updates_are_on; then
    "$destination/dotfiles/.bin/supernova" update --uninstall || { failed "Nightly updates"; return 1; }
  fi
  setup_progress now "Checking that everything works"
  while IFS= read -r line; do setup_progress problem "$line"; done < <(
    "$destination/setup.sh" --check 2>&1 | tee -a "$log" | awk '/^✗/ { bad = 1; next } /^[^ ]/ { bad = 0 } bad && /^   / { print substr($0, 4) }')
}

# =====[ Installing, on the screen ]============================================

stage_label() {
  case "$1" in
    tools) if is_mac; then printf "Apple's developer tools"; else printf Git; fi ;;
    homebrew) printf Homebrew ;; commands) printf Commands ;; settings) printf 'Settings files' ;;
    apps) if is_mac; then printf Apps; else printf Fonts; fi ;;
    own) printf "supernova's apps" ;; finish) printf 'Final check' ;;
  esac
}

# How many seconds each stage takes, from earlier runs.
stage_seconds() {
  case "$1" in
    tools) if is_mac; then echo 300; else echo 10; fi ;;
    apps) if is_mac; then echo 180; else echo 10; fi ;;
    homebrew | commands) echo 120 ;; own) echo 5 ;; *) echo 30 ;;
  esac
}

took() { if (($1 < 60)); then printf '%s s' "$1"; else printf '%s min' "$((($1 + 30) / 60))"; fi; }

# Read what is new in the progress file, open as 3.
read_progress() {
  local event one two i
  while IFS=$'\t' read -r -u 3 event one two; do
    case "$event" in
      step) at_step="$one" ;;
      begin)
        for i in "${!stages[@]}"; do
          if [[ "${stages[i]}" == "$one" ]]; then
            at_stage=$i stage_started=$SECONDS want=() have=0 downloading=false size="" size_before="" now="" recent=()
          elif ((i == at_stage)); then
            times[i]="$(took $((SECONDS - stage_started)))"
          fi
        done
        ;;
      now) now="${one%%:*}" ;;
      want) read -ra want <<<"$two"; downloading=true ;;
      fail) fail_names+=("$one") fail_outputs+=("$two") ;;
      problem) problems+=("$one") ;;
    esac
  done
}

just_done() { recent=("$1" ${recent[@]+"${recent[@]:0:2}"}); }

# Read what is new in the log, open as 4, into now and recent, in plain words.
read_log() {
  local line name wanted=""
  ((${#want[@]} == 0)) || wanted=" ${want[*]} "
  # A line that isn't finished yet waits in log_rest.
  while IFS= read -r -u 4 line || { log_rest+="$line"; false; }; do
    line="$log_rest$line" log_rest=""
    case "$line" in
      *" Bottle Manifest "*) ;;
      ✔*" Bottle "*" ("* | ✔*" Cask "*" ("*)
        name="${line#* Bottle }" name="${name#* Cask }" name="${name%% *}"
        # Homebrew calls python by its full name, python@3.15.
        [[ "$wanted" == *" $name "* ]] || name="${name%%@*}"
        # Apps are named twice: when they are fetched, and when they are installed.
        [[ "$downloaded" != *" $name "* ]] || continue
        downloaded+="$name "
        [[ "$wanted" != *" $name "* ]] || just_done "$(app_name "$name") downloaded"
        ;;
      "==> Fetching downloads for: "*) downloading=true ;;
      "==> Installing Cask "*) downloading=false now="Installing $(app_name "${line##* }")" ;;
      "==> Installing "*" dependency: "*)
        name="${line#*dependency: }" line="${line#==> Installing }"
        downloading=false now="Installing ${name%% *}, which ${line%% *} needs"
        ;;
      "==> Pouring "*)
        name="${line#==> Pouring }" name="${name%%--*}"
        [[ "$wanted" == *" $name "* ]] || name="${name%%@*}"
        [[ "$wanted" != *" $name "* ]] || downloading=false now="Installing $name"
        ;;
      */Cellar/*" files, "*)
        name="${line#*/Cellar/}" name="${name%%/*}"
        [[ "$wanted" == *" $name "* ]] || name="${name%%@*}"
        [[ "$wanted" != *" $name "* ]] || just_done "$name installed"
        ;;
      *" was successfully installed"[.!])
        name="${line% was successfully*}"
        just_done "$(app_name "${name##* }") installed"
        ;;
      "==> Downloading and installing Homebrew...") downloading=true now="Downloading and installing Homebrew" ;;
      "==> Updating Homebrew...") downloading=false now="Updating Homebrew" ;;
      "Downloading Command Line Tools"* | "Installing Command Line Tools"*) now="$line" ;;
      "✓  "*" ("*"s)")
        name="${line#✓  }" name="${name%% *}"
        just_done "$(plutil -extract CFBundleName raw "$guide_dir/apps/$name/Info.plist" 2>/dev/null || printf '%s' "$name") installed"
        ;;
      "✓  "*) [[ "${stages[at_stage]}" != finish ]] || just_done "${line#✓  }" ;;
    esac
  done
}

# Set size to how much Homebrew downloaded in this stage, such as "612 MB".
count_downloads() {
  local cache="${XDG_CACHE_HOME:-$HOME/.cache}/Homebrew" there now_there
  ! is_mac || cache="$HOME/Library/Caches/Homebrew"
  there=("${HOMEBREW_CACHE:-$cache}/downloads")
  # Homebrew itself comes as a Git repository.
  [[ "${stages[at_stage]}" != homebrew ]] || there=(/opt/homebrew/.git /usr/local/Homebrew/.git /home/linuxbrew/.linuxbrew/Homebrew/.git)
  now_there="$(du -scm "${there[@]}" 2>/dev/null | tail -n 1)" now_there="${now_there%%[!0-9]*}"
  : "${size_before:=${now_there:-0}}"
  size=$((${now_there:-0} - size_before))
  if ((size < 1)); then size=""; elif ((size < 1000)); then size+=" MB"; else printf -v size '%d.%02d GB' $((size / 1000)) $((size % 1000 / 10)); fi
}

# Set got to how many of the wanted packages are downloaded, and now to the others,
# as many by name as fit.
name_downloads() {
  local names=() name count
  for name in "${want[@]}"; do
    [[ "$downloaded" != *" $name "* ]] || continue
    # Only the first three are shown.
    if ((${#names[@]} < 3)); then names+=("$(app_name "$name")"); else names+=("$name"); fi
  done
  got=$((${#want[@]} - ${#names[@]}))
  if ((got == ${#want[@]})); then now="Downloading what they need"; else
    for count in 3 2 1; do
      now="Downloading $(some_of "$count" "${names[@]}")"
      ((${#now} > UI_WIDTH - 26)) || break
    done
  fi
}

# Set have to how many of the wanted packages are there.
count_have() {
  local item prefix folder=opt
  have=0
  [[ "${stages[at_stage]}" != apps ]] || folder=Caskroom
  for prefix in /opt/homebrew /usr/local /home/linuxbrew/.linuxbrew; do [[ ! -x "$prefix/bin/brew" ]] || break; done
  for item in "${want[@]}"; do [[ ! -e "$prefix/$folder/$item" ]] || have=$((have + 1)); done
}

draw_progress() {
  local i left=0 frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' bar text spent label latest got share
  tick=$((tick + 1))
  for i in "${!stages[@]}"; do ((i < at_stage)) || left=$((left + $(stage_seconds "${stages[i]}"))); done
  spent=$((SECONDS - stage_started)) i=$(stage_seconds "${stages[at_stage]}")
  left=$((left - (spent < i ? spent : i)))
  ui_screen "Setting up this $noun" "$(took $((SECONDS - started))) so far, about $((left / 60 + 1)) min left"
  for i in "${!stages[@]}"; do
    label="$(ui_pad "$(stage_label "${stages[i]}")" 26)"
    if ((i < at_stage)); then
      ui_add "${UI_GREEN}✓$UI_END  $label $UI_DIM${times[i]:-}$UI_END"
    elif ((i > at_stage)); then
      ui_add "${UI_DIM}·  $label$UI_END"
    else
      text=""
      [[ "$downloading" == false ]] || ((tick % 5 != 1)) || count_downloads
      if ((${#want[@]} > 0)); then
        ((tick % 5 != 1)) || count_have
        got=${#want[@]}
        [[ "$downloading" == false ]] || name_downloads
        # Downloads take half the time of the commands, and nearly all of that of the apps.
        if [[ "${stages[at_stage]}" == apps ]]; then share=9; else share=5; fi
        bar=$((2 * (got * share + have * (10 - share)) / ${#want[@]}))
        text="$UI_PINK$(printf '%*s' "$bar" '' | sed 's/ /━/g')$UI_END$UI_DIM$(printf '%*s' $((20 - bar)) '' | sed 's/ /━/g')$UI_END  "
        if [[ "$downloading" == true ]]; then
          text+="$got of ${#want[@]} downloaded"
        else
          text+="$have of ${#want[@]} installed"
        fi
      fi
      ui_add "$UI_PINK${frames:$((tick % 10)):1}$UI_END  $UI_BOLD$label$UI_END $text"
      if [[ "$details" == false ]]; then
        latest="$now"
        [[ "$downloading" == false || -z "$size" ]] || latest+=", $size so far"
        [[ -z "$latest" ]] || ui_add "     ${latest:0:UI_WIDTH - 7}"
        for latest in ${recent[@]+"${recent[@]}"}; do ui_add "     ${UI_DIM}✓ ${latest:0:UI_WIDTH - 9}$UI_END"; done
      fi
    fi
  done
  ui_add "" "Nothing needs you now. $(is_mac && printf "You'll get a notification when it's done.")" ""
  if [[ "$details" == true ]]; then
    ui_add "${UI_DIM}d hides the full output$UI_END" ""
    while IFS= read -r latest; do ui_add "$UI_DIM${latest:0:UI_WIDTH}$UI_END"; done < <(
      tail -c 3000 "$log" | LC_ALL=C tr '\r' '\n' | LC_ALL=C sed -e $'s/\033\\[[0-9;?]*[A-Za-z]//g' -e '/^[[:space:]]*$/d' | tail -n 6)
  else
    ui_add "${UI_DIM}d shows the full output$UI_END"
  fi
  ui_show
}

# Run the steps from $1 on and show how they go. Fails with what failed in fail_names.
install_from() {
  local at_step="$1" at_stage=0 stage_started=$SECONDS tick=0 have=0 status=0 want=() i
  local now="" recent=() downloaded=" " downloading=false size="" size_before=""
  fail_names=() fail_outputs=() problems=()
  : >"$progress"
  exec 3<"$progress"
  # Its own shell, so that its exit isn't this one's.
  (trap - EXIT; work_from "$1") &
  worker=$!
  # Stages before this step were done earlier.
  case "$1" in setup) at_stage=1 ;; apps) at_stage=$((${#stages[@]} - 2)) ;; finish) at_stage=$((${#stages[@]} - 1)) ;; esac
  while kill -0 "$worker" 2>/dev/null; do
    read_log
    read_progress
    draw_progress
    ui_key poll
    if [[ "$UI_KEY" == d ]]; then if [[ "$details" == true ]]; then details=false; else details=true; fi; fi
  done
  wait "$worker" || status=$?
  worker=""
  read_progress
  exec 3<&-
  failed_step="$at_step" failed_stage="${stages[at_stage]}"
  times[at_stage]="$(took $((SECONDS - stage_started)))"
  return "$status"
}

# sudo keeps the password for a few minutes, and this asks it to again and again.
get_password() {
  local problem=""
  ! sudo -n true 2>/dev/null || { keep_password; return 0; }
  # With these there, nothing usually needs it.
  if [[ "$password_missing" != true ]] && setup_resolve_brew; then
    if is_mac; then xcode-select -p; else command -v git; fi >/dev/null 2>&1 && return 0
  fi
  while :; do
    ui_screen "One password, then it runs by itself"
    ui_add "Type the password you log in to this $noun with, and press Enter." \
      "Nothing shows while you type. It goes to $(is_mac && printf 'macOS' || printf Linux), and supernova never sees it." \
      "$UI_RED$problem$UI_END"
    ui_show
    if ui_run sudo -v -p "  Password: "; then keep_password; return 0; fi
    ui_screen "That didn't work"
    ui_add "The password was wrong, or this account isn't allowed to install software." ""
    ui_list again "again|Try again|" "stop|Stop here|your answers are kept" || return 1
    [[ "$UI_ANSWER" == again ]] || return 1
  done
}

keep_password() {
  [[ -z "${password_keeper:-}" ]] || return 0
  (trap - EXIT; while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null; sleep 50; done) >/dev/null 2>&1 &
  password_keeper=$!
}

password_reason="It needs your password again."

# Why something failed, in plain words, from its output.
why_failed() {
  case "$1" in
    *"No space left"*) printf 'The disk is full. Free some space, then try again.' ;;
    *"already an App at"*) printf "There is a copy that wasn't installed by Homebrew. Move it to the Trash, then try again." ;;
    *"password is required"* | *"needs your password"* | *"terminal is required"* | *"Insufficient permissions"*)
      printf '%s' "$password_reason" ;;
    *"Could not resolve"* | *"ailed to connect"* | *"timed out"* | *"onnection reset"* | *"onnection refused"* | *"curl: ("* | *"unable to access"*)
      printf "The download stopped, because of the internet connection or the server it comes from." ;;
    *"checksum"* | *"SHA-256"*) printf 'The download was damaged. This often works a few minutes later.' ;;
    *) printf 'It says: %s' "$(tail -c 400 <<<"$1" | sed 's/  */ /g; s/^ //')" ;;
  esac
}

# Ask what to do after a failure. Sets next_step to go on, or fails to stop.
failure_screen() {
  local count=${#fail_names[@]} name output i can_skip=true packages=""
  if ((count == 0)); then
    fail_names=("$(stage_label "$failed_stage")") fail_outputs=("") count=1
  fi
  if ((count == 1)); then ui_screen "One thing didn't work"; else ui_screen "$count things didn't work"; fi
  for i in "${!fail_names[@]}"; do
    name="${fail_names[i]}" output="${fail_outputs[i]}"
    [[ -n "${output// /}" ]] || output="$(tail -n 25 "$log" | tr '\n' ' ')"
    if [[ "$name" == *" installation failed"* && "$name" != Homebrew* ]]; then
      packages+=" ${name%% *}"
      name="$(app_name "${name%% *}")"
    fi
    ((i < 4)) || continue
    ui_add "${UI_RED}✗$UI_END  $UI_BOLD$name$UI_END"
    output="$(why_failed "$output")"
    [[ "$output" != "$password_reason" ]] || password_missing=true
    while IFS= read -r output; do ui_add "   $output"; done < <(printf '%s\n' "$output" | fold -s -w $((UI_WIDTH - 6)) | head -n 3)
    ui_add ""
  done
  # Nothing works without these, and what comes next needs them.
  if [[ "$failed_step" == tools || "$failed_stage" == homebrew ]] || { [[ "$failed_step" == setup && -z "$packages" ]]; }; then
    can_skip=false
  fi
  ui_add "Everything before this is done and stays." ""
  while :; do
    i="$UI_TEXT"
    if [[ "$can_skip" == true ]]; then
      ui_buttons again "again|Try again" "skip|Skip it" "log|Show the log" "stop|Stop here"
    else
      ui_buttons again "again|Try again" "log|Show the log" "stop|Stop here"
    fi
    case "$UI_ANSWER" in
      log)
        ui_run less -R +G "$log"
        printf '\033[2J'
        UI_TEXT="$i"
        ;;
      again) next_step="$failed_step"; return 0 ;;
      skip)
        next_step="$failed_step"
        if [[ -n "$packages" ]]; then a_skip+="$packages" a_skip="${a_skip# }"; save_answers; return 0; fi
        for i in "${!steps[@]}"; do [[ "${steps[i]}" != "$failed_step" ]] || next_step="${steps[i + 1]:-}"; done
        return 0
        ;;
      stop) return 1 ;;
    esac
  done
}

install_everything() {
  local next_step=tools details=false password_missing=false times=() stages failed_step failed_stage log_rest=""
  stages=(tools homebrew commands settings apps own finish)
  is_mac || stages=(tools homebrew commands settings apps finish)
  mkdir -p "$state_dir"
  : >"$log"
  exec 4<"$log"
  save_answers
  started=$SECONDS
  # A Mac that falls asleep stops installing.
  ! is_mac || caffeinate -i -w $$ >/dev/null 2>&1 &
  while [[ -n "$next_step" ]]; do
    get_password || return 1
    ! install_from "$next_step" || return 0
    ring "Setup needs you: something didn't work"
    failure_screen || return 1
  done
}

ring() {
  printf '\a'
  ! is_mac || notify supernova "$1"
}

# =====[ The end ]==============================================================

finish() {
  local accounts at i title todo=() pages=()
  accounts="$(github_accounts)"
  collect_what
  rm -f -- "$state_dir/answers"
  # The next new shell shows this once.
  : >"$state_dir/tour"
  ring "This $noun is ready"
  if is_mac; then
    for i in Rectangle ChatGPT Claude; do
      setup_array_contains "$i" ${what_apps[@]+"${what_apps[@]}"} || continue
      if [[ "$i" == Rectangle ]]; then todo+=("Let Rectangle move your windows|opens it"); else todo+=("Sign in to $i|opens it"); fi
      pages+=("/Applications/$i.app")
    done
  fi
  ui_screen "This $noun is ready" "took $(took $((SECONDS - started)))"
  if is_mac; then
    ui_add "${UI_GREEN}✓$UI_END  ${#what_commands[@]} commands, ${#what_apps[@]} apps, ${#what_own[@]} supernova apps and your settings"
  else
    ui_add "${UI_GREEN}✓$UI_END  ${#what_commands[@]} commands and your settings"
  fi
  [[ -z "$accounts" ]] || ui_add "${UI_GREEN}✓$UI_END  Signed in to GitHub as ${accounts//$'\n'/ and }"
  [[ "$a_updates" != yes ]] || ui_add "${UI_GREEN}✓$UI_END  Updates every day at 5:00 and 17:00"
  [[ -z "$a_skip" ]] || ui_add "${UI_GOLD}!$UI_END  Left out: $(left_out)" "   To change that: supernova setup"
  if ((${#problems[@]} > 0)); then
    ui_add "${UI_GOLD}!$UI_END  ${problems[0]:0:66}" "   To repair it: supernova fix"
  fi
  if ((${#todo[@]} > 0)); then
    case "${#todo[@]}" in 1) title="One thing" ;; 2) title="Two things" ;; *) title="Three things" ;; esac
    ui_add "" "$UI_BOLD$title only you can do$UI_END"
    for i in "${!todo[@]}"; do
      ui_add "${UI_GOLD}→$UI_END  $(ui_pad "${todo[i]%%|*}" 34) $UI_DIM$((i + 1)) ${todo[i]#*|}$UI_END"
    done
  fi
  ui_add "" "${UI_BOLD}Try these first$UI_END" "   toolbox      finds any command or tool you have" \
    "   Control-R    finds anything you typed before" "   supernova    shows how your computers are doing" ""
  at="$UI_TEXT" UI_SHORTCUTS="123"
  while :; do
    UI_TEXT="$at"
    if ! is_mac; then ui_buttons terminal "terminal|Start the new shell" "close|Close"
    elif [[ " $a_skip " == *" ghostty "* ]]; then ui_buttons close "close|Close"
    else ui_buttons terminal "terminal|Open Ghostty" "close|Close"; fi
    [[ "$UI_ANSWER" == [123] ]] || break
    i=$((UI_ANSWER - 1))
    [[ -z "${pages[i]:-}" ]] || open "${pages[i]}" 2>/dev/null || true
  done
  UI_SHORTCUTS=""
  ui_close
  # What stays in this window.
  printf '%s' "$at"
}

install_orchy() {
  local install='curl -fsSL https://raw.githubusercontent.com/ghostnet-labs/orchy/main/bootstrap.sh | bash'
  PATH="$HOME/.local/bin:$PATH" /bin/bash -o pipefail -c "$install" ||
    printf '✗  orchy was not installed. To try again, run: %s\n' "$install"
}

# =====[ The start ]============================================================

welcome() {
  UI_BACK=false
  while :; do
    ui_screen "Let's set up this $noun"
    ui_add "${UI_GOLD}1$UI_END  Questions       about 2 minutes, all at the start" \
      "${UI_GOLD}2$UI_END  Installing      about $minutes minutes; you can walk away" \
      "${UI_GOLD}3$UI_END  A quick tour    in your new terminal" "" \
      "You need this ${noun}'s password once, and your GitHub account." \
      "Nothing is installed until you've seen the list and said yes." ""
    ui_buttons start "start|Start" "quit|Quit"
    [[ "$UI_ANSWER" == start ]] || return 1
    UI_BACK=true
    if ask_questions 0; then UI_BACK=false; return 0; fi
    UI_BACK=false
  done
}

go_on() {
  # shellcheck disable=SC1091
  source "$state_dir/answers"
  ui_screen "Setup isn't finished yet"
  ui_add "Your answers are still here, and what is installed stays." ""
  ui_list go "go|Go on|with what is missing" "answers|Check the answers|and change them" "quit|Not now|"
  [[ "$UI_ANSWER" != quit ]] || return 1
  [[ "$UI_ANSWER" == go ]] || review Install "Ready to install" ""
}

already_set_up() {
  local version problem warnings when
  load_current
  version="$(git -C "$destination" describe --tags --always)"
  ui_screen "This $noun is already set up" "$version, $(is_work && printf 'Work' || printf Personal)"
  ui_add "Checking that everything works…"
  ui_show
  read -r problem warnings <<<"$(add_homebrew_to_path; "$destination/setup.sh" --check 2>/dev/null |
    sed -n 's/^\[SUMMARY\] \([0-9]*\) failure(s), \([0-9]*\) warning(s).*/\1 \2/p')" || true
  ui_screen "This $noun is already set up" "$version, $(is_work && printf 'Work' || printf Personal)"
  IFS=$'\t' read -r _ _ _ when _ <"$destination/.local/update/last" 2>/dev/null || when=""
  if [[ "$problem" == 0 && "$warnings" != 0 ]]; then
    ui_add "${UI_GOLD}!$UI_END  The checks have $warnings warning$( ((warnings == 1)) || printf s). To see all of it: supernova check" ""
    problem=done
  elif [[ "$problem" == 0 ]]; then
    ui_add "${UI_GREEN}✓$UI_END  Everything works.${when:+ Last updated $(days_ago "$when").}" ""
    problem=done
  else
    ui_add "${UI_GOLD}!$UI_END  ${problem:-Some} of the checks found something to repair." ""
    problem=repair
  fi
  ui_list "$problem" "done|Done|nothing to do" "update|Update|look for a newer release now" \
    "answers|Answers|change work or personal, sign-ins, look or updates" "apps|Apps and tools|choose what this $noun has" \
    "repair|Repair|check everything and fix what is broken"
  case "$UI_ANSWER" in
    done) return 1 ;;
    update) ui_close; exec "$destination/dotfiles/.bin/supernova" update ;;
    apps) ask_apps ;;
    repair) ui_close; exec "$destination/setup.sh" --fix ;;
  esac
  review Apply "Your answers" ""
}

clean_up() {
  local status=$? child
  trap - EXIT
  ui_close
  if [[ -n "$worker" ]]; then
    for child in $(process_tree "$worker"); do kill "$child" 2>/dev/null || true; done
    setup_status_info "Setup stopped. To go on where it was, $(how_to_go_on)"
  fi
  [[ -z "${password_keeper:-}" ]] || kill "$password_keeper" 2>/dev/null || true
  sign_in_clean_up
  exit "$status"
}

process_tree() {
  local child
  printf '%s\n' "$1"
  for child in $(pgrep -P "$1" 2>/dev/null); do process_tree "$child"; done
}

how_to_go_on() {
  if [[ -L "$HOME/.zshrc" ]]; then printf 'run: supernova setup'; else printf 'run the same command again.'; fi
}

guide() {
  [[ -t 0 && -t 1 ]] || { setup_status_fail "The guided setup needs a terminal." >&2; return 2; }
  setup_platform_supported "$platform" ||
    { setup_status_fail "supernova supports macOS, Ubuntu, Rocky and RHEL." >&2; return 1; }
  ui_colors
  trap clean_up EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  ui_open
  # The first question doesn't need gh yet, so a new computer can download it meanwhile.
  prefetch_gh
  if [[ -r "$state_dir/answers" ]]; then
    go_on || return 0
  elif is_set_up; then
    already_set_up || return 0
  else
    welcome || return 0
    review Install "Ready to install" "about $minutes minutes" || return 0
  fi
  if ! install_everything; then
    ui_close
    setup_status_info "Your answers are kept. To go on, $(how_to_go_on)"
    return 1
  fi
  finish
  [[ "$a_orchy" != yes ]] || install_orchy
  [[ "$UI_ANSWER" == terminal ]] || return 0
  if is_mac; then open -a Ghostty; return; fi
  kill "${password_keeper:-}" 2>/dev/null || true
  sign_in_clean_up
  exec "$(setup_account_login_shell "$platform")" -l
}

if [[ "${GUIDE_SOURCE_ONLY:-false}" != true ]]; then
  guide "$@"
  exit
fi
