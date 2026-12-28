#!/usr/bin/env bash
# Publish what is on main as the next release, once everything says it is good.
set -euo pipefail

usage() {
  setup_status_help 'Usage:
  .github/scripts/publish-release.sh ACTION

Description:
  Publish main as the next vX.Y.Z release, which every machine with
  supernova update installs at 5 AM or 5 PM. The message of its tag lists the
  versions of the tools and apps that it was tested with, which the machines
  update to. Nothing is published unless:
    - main has a change that reaches a machine, so not only docs, tests or CI,
      or the last release is a week old, so that new versions of the tools go
      out
    - all its checks passed on GitHub
    - the last update of this Mac went well
    - rehearse-release.sh passes with it, which takes about 20 minutes

  A rehearsal that fails is done once more. One that could not start, such as
  for lack of disk space, is only worth a notification the second time.

  maintain-release.py then has Claude Code fix what failed in a rehearsal or
  on GitHub, up to three times a day. It merges a fix that passes a rehearsal
  and all checks, and asks you about one that changes a test, a setting or a
  rule. Once a week it also updates the versions that supernova pins itself.

  After a release that broke this Mac, the one that fixes it is made by hand,
  with gh release create.

  The result shows as a notification when a release was published or stopped,
  and as the newest release in supernova on every machine that shares its
  results.

Options:
  --start      Do that now, in the background, and show how far it is, as
               supernova release does. Needs --install.
  --now        Do that now, in this terminal.
  --dry-run    Check all of that, and publish and record nothing.
  --install    Publish by itself at 4 AM and 4 PM, an hour before the updates.
  --uninstall  Stop that.
  -h, --help   Show this help.

Examples:
  .github/scripts/publish-release.sh --dry-run
  .github/scripts/publish-release.sh --install'
}

repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly repo_dir
# From a linked worktree too, the results and the nightly job belong to the main checkout.
main_dir="$(git -C "$repo_dir" worktree list --porcelain | sed -n '1s/^worktree //p')"
readonly main_dir
readonly state_dir="$main_dir/.local/update"
readonly publish_job=local.supernova-publish
readonly agent_plist="$HOME/Library/LaunchAgents/$publish_job.plist"
source "$repo_dir/setup/status_output.sh"
source "$repo_dir/setup/nightly_job.sh"

# launchd starts this without the shell's PATH.
export PATH="$repo_dir/dotfiles/.bin:$HOME/.local/bin:/opt/homebrew/bin:$PATH"

dry_run=false
reported=false

# Record the result under the newest release. Waiting isn't worth a notification, and
# neither is a failure that is being fixed.
report() {
  local result="$1" version="$2" message="$3" line remote quiet=false
  reported=true
  [[ "$result" != fixing ]] || result=failed quiet=true
  if [[ "$result" == ok ]]; then setup_status_pass "$message"; else setup_status_fail "$message"; fi
  [[ "$dry_run" == false ]] || return 0
  line="$(printf 'releases\t%s\t%s\t%s\t%s' "$result" "$version" "$(date '+%Y-%m-%d %H:%M')" "$message")"
  printf '%s\n' "$line" >"$state_dir/last-release"
  if [[ "$quiet" == false && ("$result" != ok || "$message" =~ ^(Published|Fixed)) ]]; then notify "supernova releases" "$message"; fi
  ! remote="$(git -C "$main_dir" config --local supernova.reportRemote)" ||
    send_result "$state_dir/reports.git" "$remote" releases "$line"
}

# Right after waking, the Mac may not be online yet.
fetch() {
  local delay
  for delay in 5 15 60 0; do
    git -C "$repo_dir" fetch -q --tags origin main && return 0
    sleep "$delay"
  done
  return 1
}

# Whether only files that no machine uses changed between $1 and $2, and $1 is not
# a week old yet.
nothing_new() {
  local published
  published="$(git -C "$repo_dir" for-each-ref --format='%(creatordate:unix)' "refs/tags/$1")"
  (($(date +%s) - published < 7 * 86400)) && git -C "$repo_dir" diff --quiet "$1" "$2" -- . ':!.github' ':!docs' ':!infra' ':!tests' ':(exclude,glob)*.md'
}

# The process of the job of --install, while it runs.
running() { launchctl print "gui/$(id -u)/$publish_job" 2>/dev/null | awk '$1 == "pid" && !found++ { print $3 }' || true; }

# Have the job of --install make a release now, and follow it. It goes on without this
# terminal.
start() {
  local pid minutes stage shown="" result message
  if [[ ! -e "$agent_plist" ]]; then
    setup_status_fail "This computer doesn't make releases"
    setup_status_detail "Run supernova release on the Mac that does. To make them here: .github/scripts/publish-release.sh --install"
    return 1
  fi
  setup_status_title "A new release"
  if [[ -n "$(running)" ]]; then
    setup_status_info "One is being made already"
  else
    launchctl kickstart "gui/$(id -u)/$publish_job"
  fi
  trap 'setup_status_clear; printf "\n"; setup_status_info "The release goes on without this window. To see how it went: supernova"; exit 130' INT
  while pid="$(running)" && [[ -n "$pid" ]]; do
    # It can end at any moment.
    minutes="$(ps -o etime= -p "$pid" | awk -F '[-:]' '{ print $(NF - 1) + (NF > 2 ? 60 * $(NF - 2) : 0) }')" || break
    # Its newest line, without the mark.
    stage="$(setup_status_latest_line "$state_dir/publish.log")" || true
    stage="${stage#*  }"
    [[ "$stage" != "── "* ]] || stage="Looking at what is on main"
    if [[ "$minutes min · $stage" != "$shown" ]]; then
      shown="$minutes min · $stage"
      setup_status_start "$shown"
    fi
    sleep 1
  done
  trap - INT
  IFS=$'\t' read -r _ result _ _ message <"$state_dir/last-release"
  case "$result:$message" in
    ok:Published*) setup_status_pass "$message"; setup_status_detail "To get it on a computer now, run there: supernova update" ;;
    ok:"Nothing new"*) setup_status_info "$message" ;;
    *) setup_status_fail "$message"; setup_status_detail "To try again: supernova release"; return 1 ;;
  esac
}

# Rehearse release $1 of commit $2, with that commit's own rehearsal: the one installed
# here can be what is wrong. A failure counts once it happened twice.
rehearse() {
  local status _ tree="$state_dir/worktrees/rehearsal"
  setup_status_info "Testing $1 on a new virtual Mac, which takes about 20 minutes"
  rm -f -- "$state_dir/versions"
  # --force twice also replaces one that was cut off.
  git -C "$repo_dir" worktree remove --force "$tree" 2>/dev/null || true
  git -C "$repo_dir" worktree add --quiet --force --force --detach "$tree" "$2" >"$state_dir/rehearsal.log" 2>&1 || return 75
  for _ in 1 2; do
    status=0
    REHEARSAL_VERSIONS="$state_dir/versions" "$tree/.github/scripts/rehearse-release.sh" "$1" "$2" \
      >"$state_dir/rehearsal.log" 2>&1 || status=$?
    ((status != 0 && status != 75)) || break
  done
  git -C "$repo_dir" worktree remove --force "$tree"
  return "$status"
}

# Make the page of release $1, with the file that the README's download button gets.
make_page() {
  git -C "$repo_dir" show "$1:bootstrap.sh" >"$state_dir/supernova.sh"
  (cd "$repo_dir" && gh release create "$1" --verify-tag --title "$1" --generate-notes "$state_dir/supernova.sh")
}

# Tag commit $2 as release $1, which is what the machines look for.
tag() {
  { printf 'supernova %s\n\nTested with:\n' "$1"; cat "$state_dir/versions"; } |
    git -C "$repo_dir" tag -a "$1" "$2" -F - || return 1
  git -C "$repo_dir" push -q origin "refs/tags/$1" || { git -C "$repo_dir" tag -d "$1"; return 1; }
}

maintain() { "$repo_dir/.github/scripts/maintain-release.py" "$@" | tail -n 1; }

# Whether the last run ended with message $1 too.
again() { [[ "$previous" == *"$1"* ]]; }

# Release $1 of commit $2 can't go out because of $3. Have that fixed, and say how it
# went. The fix goes out with the next run.
repair() {
  local message
  if [[ "$dry_run" == true ]]; then report failed "$last" "Not published: $3"; return 1; fi
  report fixing "$last" "Not published, and being fixed: $3"
  message="$(maintain fix "$1" "$2" "$3")"
  case "$message" in
    Fixed:*) report ok "$last" "$message" ;;
    Retry:*) if again Retry:; then report failed "$last" "$message"; else report ok "$last" "$message"; fi ;;
    *) report failed "$last" "${message:-Not published: $3}"; return 1 ;;
  esac
}

# Once a week, after a release, so that it doesn't have to wait for these.
update_pins() {
  local message
  [[ -z "$(find "$state_dir/pins" -mtime -7 2>/dev/null)" ]] || return 0
  touch "$state_dir/pins"
  message="$(maintain pins)"
  setup_status_info "$message"
  case "$message" in
    Retry:*) rm "$state_dir/pins" ;;
    "Needs you:"*) notify "supernova releases" "$message" ;;
  esac
}

publish() {
  local last sha next result message runs failed url status previous i
  mkdir -p "$state_dir"
  previous="$(cat "$state_dir/last-release" 2>/dev/null)" || true
  setup_status_section "publish-release $(date '+%Y-%m-%d %H:%M')"
  fetch || { report failed - "Not published: GitHub could not be reached"; return 1; }
  sha="$(git -C "$repo_dir" rev-parse origin/main)"
  last="$(git -C "$repo_dir" tag --list 'v[0-9]*' --merged "$sha" --sort=-v:refname | awk '!/-/ && !found++')"
  next="${last%.*}.$((${last##*.} + 1))"
  # An earlier run can have stopped between the tag and the page.
  [[ "$dry_run" == true ]] || (cd "$repo_dir" && gh release view "$last") >/dev/null 2>&1 || make_page "$last" || true
  if nothing_new "$last" "$sha"; then report ok "$last" "Nothing new since $last"; return; fi

  IFS=$'\t' read -r _ result _ _ message <"$state_dir/last" ||
    { report failed "$last" "Not published: this Mac has never updated itself"; return 1; }
  if [[ "$result" != ok ]]; then
    report failed "$last" "Not published: the last update of this machine failed: $message"
    return 1
  fi

  # Right after a merge they still run, for a few minutes.
  for ((i = 0; ; i++)); do
    runs="$(cd "$repo_dir" && gh run list --commit "$sha" --limit 100 --json workflowName,status,conclusion,createdAt \
      --jq 'group_by(.workflowName)[] | max_by(.createdAt) | [.workflowName, .status, .conclusion] | @tsv')" ||
      { report failed "$last" "Not published: GitHub did not say whether the checks passed"; return 1; }
    failed="$(awk -F '\t' '$2 == "completed" && $3 !~ /^(success|skipped|neutral)$/ && !found++ { print $1 }' <<<"$runs")"
    if [[ -n "$failed" ]]; then
      repair "$next" "$sha" "$failed did not pass on GitHub"
      return
    fi
    if grep -qx $'CI\tcompleted\tsuccess' <<<"$runs" && ! grep -qv $'\tcompleted\t' <<<"$runs"; then break; fi
    ((i < 30)) || { report ok "$last" "CI is not done on GitHub; the next run tries again"; return; }
    ((i > 0)) || setup_status_info "Waiting for the checks on GitHub"
    sleep 30
  done

  status=0
  rehearse "$next" "$sha" || status=$?
  if ((status == 75)); then
    if again 'could not be rehearsed'; then result=failed; else result=ok; fi
    report "$result" "$last" "$next could not be rehearsed, and the next run tries again: $(tail -n 1 "$state_dir/rehearsal.log")"
    return
  elif ((status != 0)); then
    message="$(sed -n '/── Result/,$p' "$state_dir/rehearsal.log" | sed -n 's/^.*✗  *//p' | paste -s -d ';' - | sed 's/;/; /g')"
    repair "$next" "$sha" "$next failed its rehearsal: ${message:-$(tail -n 1 "$state_dir/rehearsal.log")}"
    return
  fi
  if [[ "$dry_run" == true ]]; then report ok "$last" "$next is ready"; return; fi
  tag "$next" "$sha" || { report failed "$last" "Not published: GitHub refused $next"; return 1; }
  url="$(make_page "$next")" || url="its page on GitHub follows with the next run"
  report ok "$next" "Published $next: $url"
}

on_exit() {
  [[ "$reported" == true ]] || report failed - "Not published: it stopped early; see $state_dir/publish.log" || true
}

install() {
  local argument i=0
  mkdir -p "${agent_plist%/*}" "$state_dir"
  rm -f -- "$agent_plist"
  plutil -create xml1 "$agent_plist"
  plutil -insert Label -string "$publish_job" "$agent_plist"
  plutil -insert ProgramArguments -array "$agent_plist"
  for argument in /bin/bash "$main_dir/.github/scripts/publish-release.sh" --now; do
    plutil -insert "ProgramArguments.$((i++))" -string "$argument" "$agent_plist"
  done
  plutil -insert StartCalendarInterval -json '[{"Hour": 4, "Minute": 0}, {"Hour": 16, "Minute": 0}]' "$agent_plist"
  plutil -insert StandardOutPath -string "$state_dir/publish.log" "$agent_plist"
  plutil -insert StandardErrorPath -string "$state_dir/publish.log" "$agent_plist"
  unload_agent "$publish_job"
  launchctl bootstrap "gui/$(id -u)" "$agent_plist"
  setup_status_pass "This Mac publishes what is ready every day at 4 AM and 4 PM"
}

uninstall() {
  unload_agent "$publish_job"
  rm -f -- "$agent_plist"
  setup_status_pass "This Mac no longer publishes by itself"
}

main() {
  case "$#:${1:-}" in
    1:-h | 1:--help) usage ;;
    1:--dry-run) dry_run=true; trap on_exit EXIT; publish ;;
    1:--start) start ;;
    1:--now) trap on_exit EXIT; publish; update_pins ;;
    1:--install) install ;;
    1:--uninstall) uninstall ;;
    *) usage >&2; return 2 ;;
  esac
}

main "$@"
exit
