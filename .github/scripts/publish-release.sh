#!/usr/bin/env bash
# Publish what is on main as the next release, once everything says it is good.
set -euo pipefail

usage() {
  printf '%s\n' 'Usage:
  .github/scripts/publish-release.sh ACTION

Description:
  Publish main as the next vX.Y.Z release, which every machine with
  supernova-update installs at 5:00. Nothing is published unless:
    - main has a change that reaches a machine, so not only docs, tests or CI
    - all its checks passed on GitHub
    - the last update of this Mac went well
    - rehearse-release.sh passes with it, which takes about 11 minutes

  After a release that broke this Mac, the one that fixes it is made by hand, with
  gh release create.

  The result shows as a notification when a release was published or stopped, and
  as "releases" in supernova-update on every machine that shares its results.

Options:
  --now        Publish now, if all of that holds.
  --dry-run    Check all of that, and publish and record nothing.
  --install    Publish by itself every night at 4:00, an hour before the update.
  --uninstall  Stop that.
  -h, --help   Show this help message and exit.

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
readonly label=local.supernova-publish
readonly agent_plist="$HOME/Library/LaunchAgents/$label.plist"
source "$repo_dir/setup/status_output.sh"
source "$repo_dir/setup/nightly_job.sh"

# launchd starts this without the shell's PATH.
export PATH="$repo_dir/dotfiles/.bin:$HOME/.local/bin:/opt/homebrew/bin:$PATH"

dry_run=false
reported=false

# Record the result under the newest release. Waiting isn't worth a notification.
report() {
  local result="$1" version="$2" message="$3" line remote
  reported=true
  if [[ "$result" == ok ]]; then setup_status_pass "$message"; else setup_status_fail "$message"; fi
  [[ "$dry_run" == false ]] || return 0
  line="$(printf 'releases\t%s\t%s\t%s\t%s' "$result" "$version" "$(date '+%Y-%m-%d %H:%M')" "$message")"
  printf '%s\n' "$line" >"$state_dir/last-release"
  if [[ "$result" != ok || "$message" == Published* ]]; then notify "supernova releases" "$message"; fi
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

# Whether only files that no machine uses changed between $1 and $2.
nothing_new() {
  git -C "$repo_dir" diff --quiet "$1" "$2" -- . ':!.github' ':!docs' ':!infra' ':!tests' ':(exclude,glob)*.md'
}

publish() {
  local last sha next result message runs failed url
  mkdir -p "$state_dir"
  setup_status_section "publish-release $(date '+%Y-%m-%d %H:%M')"
  fetch || { report failed "" "Not published: GitHub could not be reached"; return 1; }
  sha="$(git -C "$repo_dir" rev-parse origin/main)"
  last="$(git -C "$repo_dir" tag --list 'v[0-9]*' --merged "$sha" --sort=-v:refname | awk '!/-/ && !found++')"
  next="${last%.*}.$((${last##*.} + 1))"
  if nothing_new "$last" "$sha"; then report ok "$last" "Nothing new since $last"; return; fi

  IFS=$'\t' read -r _ result _ _ message <"$state_dir/last" ||
    { report failed "$last" "Not published: supernova-update has never run here"; return 1; }
  if [[ "$result" != ok ]]; then
    report failed "$last" "Not published: the last update of this machine failed: $message"
    return 1
  fi

  runs="$(cd "$repo_dir" && gh run list --commit "$sha" --json workflowName,status,conclusion \
    --jq '.[] | [.workflowName, .status, .conclusion] | @tsv')" ||
    { report failed "$last" "Not published: GitHub did not say whether the checks passed"; return 1; }
  failed="$(awk -F '\t' '$2 == "completed" && $3 !~ /^(success|skipped|neutral)$/ && !found++ { print $1 }' <<<"$runs")"
  if [[ -n "$failed" ]]; then
    report failed "$last" "Not published: $failed did not pass on GitHub"
    return 1
  elif ! grep -qx $'CI\tcompleted\tsuccess' <<<"$runs" || grep -qv $'\tcompleted\t' <<<"$runs"; then
    report ok "$last" "CI is not done on GitHub; the next run tries again"
    return
  fi

  if ! "$repo_dir/.github/scripts/rehearse-release.sh" "$next" "$sha" >"$state_dir/rehearsal.log" 2>&1; then
    message="$(sed -n '/── Result/,$p' "$state_dir/rehearsal.log" | sed -n 's/^.*✗  *//p' | paste -s -d ';' - | sed 's/;/; /g')"
    report failed "$last" "Not published: $next failed its rehearsal: ${message:-$(tail -n 1 "$state_dir/rehearsal.log")}"
    return 1
  fi
  if [[ "$dry_run" == true ]]; then report ok "$last" "$next is ready"; return; fi
  # The file that the README's download button gets.
  git -C "$repo_dir" show "$sha:bootstrap.sh" >"$state_dir/supernova.sh"
  url="$(cd "$repo_dir" && gh release create "$next" --target "$sha" --title "$next" --generate-notes "$state_dir/supernova.sh")" ||
    { report failed "$last" "Not published: GitHub refused $next"; return 1; }
  report ok "$next" "Published $next: $url"
}

on_exit() {
  [[ "$reported" == true ]] || report failed "" "Not published: it stopped early; see $state_dir/publish.log" || true
}

install() {
  local argument i=0
  mkdir -p "${agent_plist%/*}" "$state_dir"
  rm -f -- "$agent_plist"
  plutil -create xml1 "$agent_plist"
  plutil -insert Label -string "$label" "$agent_plist"
  plutil -insert ProgramArguments -array "$agent_plist"
  for argument in /bin/bash "$main_dir/.github/scripts/publish-release.sh" --now; do
    plutil -insert "ProgramArguments.$((i++))" -string "$argument" "$agent_plist"
  done
  plutil -insert StartCalendarInterval -json '{"Hour": 4, "Minute": 0}' "$agent_plist"
  plutil -insert StandardOutPath -string "$state_dir/publish.log" "$agent_plist"
  plutil -insert StandardErrorPath -string "$state_dir/publish.log" "$agent_plist"
  unload_agent "$label"
  launchctl bootstrap "gui/$(id -u)" "$agent_plist"
  setup_status_pass "This Mac publishes what is ready every night at 4:00"
}

uninstall() {
  unload_agent "$label"
  rm -f -- "$agent_plist"
  setup_status_pass "This Mac no longer publishes by itself"
}

main() {
  case "$#:${1:-}" in
    1:-h | 1:--help) usage ;;
    1:--dry-run) dry_run=true; trap on_exit EXIT; publish ;;
    1:--now) trap on_exit EXIT; publish ;;
    1:--install) install ;;
    1:--uninstall) uninstall ;;
    *) usage >&2; return 2 ;;
  esac
}

main "$@"
exit
