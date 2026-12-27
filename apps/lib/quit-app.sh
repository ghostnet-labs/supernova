#!/usr/bin/env bash
# Sourced by the commands of the apps: their messages, and what installing needs
# after a successful build, before replacing the bundle.
source "$(dirname -- "${BASH_SOURCE[0]}")/../../setup/status_output.sh"

# Show whether the app at $1 is installed; $2 is its command. With the file of its
# login agent as $3, also whether it starts at login and runs.
show_app() {
  if [[ -d "$1" ]]; then setup_status_pass "Installed: $1"; else setup_status_info "Not installed. To install it: $2 --install"; fi
  [[ -n "${3:-}" ]] || return 0
  if [[ -f "$3" ]]; then setup_status_pass "Starts at login: $3"; else setup_status_info "Doesn't start at login"; fi
  if launchctl print "$domain/$agent_label" 2>/dev/null | grep -q 'state = running'; then
    setup_status_pass "Running"
  else
    setup_status_info "Not running"
  fi
}

# pgrep/pkill take a regex: install paths may contain dots, brackets, or other metacharacters.
running_pattern() { printf '^%s([[:space:]]|$)' "$(printf '%s' "$1" | sed 's/[][\\.^$*+?{}()|]/\\&/g')"; }

# An app that a login agent starts: check this before stopping the agent, and
# start it again only if this failed.
app_is_closed() { [[ -e "${1%/Contents/MacOS/*}" ]] && ! pgrep -qf "$(running_pattern "$1")"; }

quit_app() {
  local executable_path="$1" running status=0 _
  app_was_closed=false
  running="$(running_pattern "$executable_path")"
  pkill -f "$running" || status=$?
  case "$status" in
    0) ;;
    1) [[ ! -e "${executable_path%/Contents/MacOS/*}" ]] || app_was_closed=true; return 0 ;; # No running copy.
    *) setup_status_fail "Could not stop $executable_path" >&2; return "$status" ;;
  esac
  for _ in {1..50}; do
    status=0
    pgrep -qf "$running" || status=$?
    case "$status" in
      0) sleep 0.1 ;;
      1) return 0 ;;
      *) setup_status_fail "Could not check $executable_path" >&2; return "$status" ;;
    esac
  done
  setup_status_fail "App is still running; keeping the installed bundle: $executable_path" >&2
  return 1
}

# After quit_app and the replacement: open the app, unless it was installed but
# not open, so that a nightly rebuild doesn't bring it up.
reopen_app() { [[ "$app_was_closed" == true ]] || open "$1"; }
