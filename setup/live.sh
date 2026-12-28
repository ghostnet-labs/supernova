#!/usr/bin/env bash
# What supernova live runs. Send what this Mac does right now to a page of its owner.
set -euo pipefail

usage() {
  setup_status_help 'Usage:
  supernova live [OPTION]

Description:
  Let a page of your own, such as a dashboard on another computer, show what
  this Mac does right now: how busy its processor and graphics are, its memory,
  disk, network and battery, its model and version of macOS, and since when it
  is on. Without an option, show whether that is on, and what it sends.

  The Mac sends a reading every second while somebody looks at the page, with
  the names of the programs that keep it busy. Otherwise it sends about one a
  minute, without names. Nobody can connect to this Mac for it.

  It is off until you turn it on. The address stays on this computer. A work
  computer sends nothing.

Options:
  --install URL  Turn it on, now and at each login. URL is the address of the
                 page, and starts with https. It can be left out the next time.
  --uninstall    Turn it off.
  -h, --help     Show this help.

Examples:
  supernova live
  supernova live --install https://dashboard.example.com
  supernova live --uninstall

Environment:
  SETUP_LOCAL_ENV_FILE  Override the saved local setup configuration.'
}

repo_dir="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/.." && pwd)"
readonly repo_dir
readonly state_dir="$repo_dir/.local/live"
readonly env_file="${SETUP_LOCAL_ENV_FILE:-$repo_dir/.local/.env.zsh}"
readonly live_job=local.supernova-live
readonly plist="$HOME/Library/LaunchAgents/$live_job.plist"
source "$repo_dir/setup/status_output.sh"
source "$repo_dir/setup/nightly_job.sh"

# macOS has this Python, and Homebrew never replaces it under a running program.
live() { /usr/bin/python3 -I "$repo_dir/setup/live.py" "$@"; }
address() { git -C "$repo_dir" config --local supernova.liveURL; }
# The page without https:// and what follows its name.
page() { local url="${1#*://}"; printf '%s' "${url%%[:/]*}"; }

agent() {
  printf '%s\n' "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\">
<dict>
	<key>Label</key>
	<string>$live_job</string>
	<key>ProgramArguments</key>
	<array>
		<string>$(xml_escape "$repo_dir/dotfiles/.bin/supernova")</string>
		<string>live</string>
		<string>--run</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>30</integer>
	<key>StandardErrorPath</key>
	<string>$(xml_escape "$state_dir/errors.log")</string>
</dict>
</plist>"
}

install() {
  local url="${1:-$(address || true)}" problem
  [[ -n "$url" ]] || setup_status_usage_error "supernova live" "--install needs the address of the page" || return
  # Readings leave this computer, so they go encrypted. Only a page on this computer can do without.
  [[ "$url" =~ ^(https://[A-Za-z0-9.-]+|http://(localhost|127\.0\.0\.1))(:[0-9]+)?/?$ ]] ||
    setup_status_usage_error "supernova live" "not an address such as https://dashboard.example.com: $url" || return
  if is_work_machine; then
    setup_status_fail "This is a work computer, so it sends nothing"
    return 1
  fi
  setup_status_start "Sending a first reading"
  if ! problem="$(live once "$url" 2>&1)"; then
    setup_status_fail "Not turned on. $(page "$url") didn't take a reading: ${problem##*$'\n'}"
    return 1
  fi
  setup_status_clear
  git -C "$repo_dir" config --local supernova.liveURL "$url"
  mkdir -p "$state_dir" "${plist%/*}"
  rm -f -- "$state_dir/last" "$state_dir/errors.log"
  agent >"$plist"
  plutil -lint "$plist" >/dev/null
  unload_agent "$live_job"
  launchctl bootstrap "gui/$(id -u)" "$plist"
  setup_status_pass "$(page "$url") now shows what this Mac does"
  setup_status_detail "To see what it sends: supernova live. To turn it off: supernova live --uninstall"
}

uninstall() {
  unload_agent "$live_job"
  rm -f -- "$plist"
  rm -rf -- "$state_dir"
  setup_status_pass "This Mac no longer sends what it does"
}

status() {
  local word="" when="" text=""
  setup_status_section "What this Mac does right now"
  live show | while IFS= read -r text; do setup_status_info "$text"; done
  setup_status_section "Who sees it"
  if [[ ! -e "$plist" ]]; then
    setup_status_info "Nobody. To show it on a page of your own: supernova live --install URL"
    return
  fi
  [[ ! -r "$state_dir/last" ]] || IFS=$'\t' read -r word when text <"$state_dir/last"
  if is_work_machine; then setup_status_info "Nobody, because this is a work computer now. To turn it off: supernova live --uninstall"
  elif [[ "$word" == ok ]] && (($(date +%s) - when < 180)); then setup_status_pass "$(page "$(address)"), which got a reading at $(clock_time "$(date -r "$when" +%H:%M)")"
  elif [[ "$word" == failed ]]; then setup_status_warning "$(page "$(address)") doesn't get readings right now. $text"
  else setup_status_warning "$(page "$(address)") should, but the last reading was a while ago. To start it again: supernova live --install"; fi
}

main() {
  local action="${1:-}"
  [[ "$(uname -s)" == Darwin || "$action" =~ ^(-h|--help)$ ]] || { setup_status_fail "supernova live only works on a Mac so far"; return 1; }
  (($# <= 1)) || [[ "$action" == --install && $# -eq 2 ]] || setup_status_usage_error "supernova live" "wrong number of arguments" || return
  case "$action" in
    -h | --help) usage ;;
    "") status ;;
    --install) install "${2:-}" ;;
    --uninstall) uninstall ;;
    # For the job. A computer that became a work computer stays quiet until it is turned off or changes back.
    --run)
      while is_work_machine; do sleep 3600; done
      exec /usr/bin/python3 -I "$repo_dir/setup/live.py" run "$(address)" "$state_dir/last"
      ;;
    *) setup_status_usage_error "supernova live" "unknown option: $action" ;;
  esac
}

main "$@"
