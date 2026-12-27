#!/usr/bin/env zsh
# Machine upkeep: newdev, homebrew_update, pull_repos, and run_spinner.
# .zshrc sources every file in dotfiles/functions/.

# Show the text $1 and a spinner while the command after it runs in this shell. Its
# exit code goes to run_spinner_status and its output to run_spinner_output.
run_spinner() {
  emulate -L zsh
  # Ctrl+C reaches only the processes in the shell's own group.
  setopt no_monitor
  local output_file
  output_file=$(mktemp)
  {
    _say start "$1" "$output_file"
    "${@:2}" &> "$output_file"
    run_spinner_status=$?
    run_spinner_output=$(<"$output_file")
  } always {
    _say clear
    rm -f "$output_file"
  }
}

# Run the parts of an update, such as _newdev_homebrew, and end with one summary.
_newdev_run() {
  emulate -L zsh
  setopt no_monitor
  local -i updated=0 up_to_date=0 skipped=0
  local -a failures failure_outputs
  local part summary kind=pass
  for part in "$@"; do "$part"; done

  local -i index failed=${#failures}
  (( updated || up_to_date || skipped )) && summary="$updated updated, $up_to_date up to date"
  (( skipped )) && summary+=", $skipped skipped"
  (( failed )) && summary+="${summary:+, }$failed failed" kind=fail
  _say summary "${summary:-All updated}" $kind
  for (( index = 1; index <= failed; index++ )); do
    _say detail "${failures[index]}"
    (( ! _newdev_verbose )) || printf '     %s\n' "${(@f)failure_outputs[index]}"
  done
  (( failed == 0 ))
}

# Print that step $1 failed with the output $2, for the summary too.
_newdev_failed() {
  failures+=("$1 — $(_newdev_summary_line "$2")")
  failure_outputs+=("$2")
  _say fail "${failures[-1]}"
}

_newdev_brew() {
  run_spinner "$1" "${@:2}"
  if (( run_spinner_status == 0 )); then
    _say pass "$1"
  else
    _newdev_failed "$1" "$run_spinner_output"
  fi
}

_newdev_homebrew() {
  _say section "Homebrew"
  _newdev_brew "brew update" brew update
  # Keep formula and cask upgrades separate. A bare `brew upgrade` may also
  # select auto-updating casks, which would repeat the explicit cask pass.
  # --no-ask keeps both calls safe to capture behind the status spinner.
  _newdev_brew "brew upgrade" brew upgrade --formula --no-ask
  _newdev_brew "brew upgrade --cask" brew upgrade --cask --no-ask
  _newdev_brew "brew cleanup" brew cleanup
}

# toolbox: maintenance | Update Homebrew packages and clean up old versions.
# toolbox-example: homebrew_update
homebrew_update() {
  _newdev_run _newdev_homebrew
}

_newdev_summary_line() {
  local output="$1"
  local summary
  summary=$(printf '%s\n' "$output" | awk '
    /^Your configuration specifies to merge with the ref / {
      git_ref = $0
      sub(/^Your configuration specifies to merge with the ref /, "", git_ref)
      next
    }
    git_ref != "" && /^from the remote, but no such ref was fetched\.$/ {
      git_tracking_summary = "Tracking " git_ref " was not fetched from the remote."
      next
    }
    /^Error: / { error = $0; sub(/^Error: /, "", error) }
    NF { last = $0 }
    END {
      line = git_tracking_summary != "" ? git_tracking_summary : (error != "" ? error : last)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      print line
    }
  ')
  [[ -n "$summary" ]] || summary="Command failed without diagnostic output."
  print -r -- "$summary"
}

# Print why repository $1 is not pulled, after FAIL or SKIP and a NUL. Like the two
# functions below, it uses the variables of _newdev_repositories.
_pull_repos_check() {
  local repo_path="${repositories[$1]}" repo_status
  if ! repo_status=$(git -C "$repo_path" status --porcelain --untracked-files=no 2>&1); then
    print -rn -- "FAIL"$'\0'"$repo_status"
  elif [[ -n "$repo_status" ]]; then
    print -rn -- "SKIP"$'\0'"tracked local changes"
  elif ! git -C "$repo_path" symbolic-ref -q HEAD >/dev/null 2>&1; then
    print -rn -- "SKIP"$'\0'"detached HEAD"
  elif ! git -C "$repo_path" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1; then
    print -rn -- "SKIP"$'\0'"no upstream branch"
  fi
}

# Pull repository $1 of those to pull. Print the exit code, a NUL and the output.
_pull_repos_pull() {
  local output
  output="$(_git_unattended "${to_pull[$1]}" pull --ff-only 2>&1 </dev/null)"
  print -rn -- "$?"$'\0'"$output"
}

# Print what the next pull printed, and return its exit code.
_pull_repos_result() {
  _next_in_parallel _pull_repos_pull $(( ++pulled )) ${#to_pull}
  print -r -- "${REPLY#*$'\0'}"
  return "${REPLY%%$'\0'*}"
}

_newdev_repositories() {
  _say section "Repositories"
  local repo_root="$HOME/dev" name REPLY
  local -i number pulled=0
  local -a repositories to_pull checks

  repositories=(${(o)${(f)"$(find "$repo_root" -maxdepth 2 -name .git -type d 2>/dev/null)"}%/.git})
  if (( ! ${#repositories} )); then
    _say info "No Git repositories found beneath $repo_root."
    return
  fi

  for (( number = 1; number <= ${#repositories}; number++ )); do
    _next_in_parallel _pull_repos_check $number ${#repositories}
    checks+=("$REPLY")
    [[ -n "$REPLY" ]] || to_pull+=("${repositories[$number]}")
  done

  for (( number = 1; number <= ${#repositories}; number++ )); do
    name="${repositories[$number]:h:t}/${repositories[$number]:t}"
    case "${checks[$number]%%$'\0'*}" in
      FAIL) _newdev_failed "$name" "${checks[$number]#*$'\0'}"; continue ;;
      SKIP)
        _say warning "$name — skipped: ${checks[$number]#*$'\0'}"
        (( ++skipped ))
        continue
        ;;
    esac

    run_spinner "$name" _pull_repos_result
    if (( run_spinner_status )); then
      _newdev_failed "$name" "$run_spinner_output"
    elif [[ "$run_spinner_output" == *"Already up to date"* ]]; then
      _say info "$name — up to date"
      (( ++up_to_date ))
    else
      _say pass "$name — updated"
      (( ++updated ))
    fi
  done
}

# toolbox: maintenance git | Update safe Git repositories.
# toolbox-example: pull_repos
pull_repos() {
  _newdev_run _newdev_repositories
}

_newdev_help() {
  cat <<'EOF'
Usage:
  newdev [--verbose]
  newdev --help

Description:
  Update Homebrew and fast-forward clean, upstream-tracked repositories beneath
  $HOME/dev. Repositories with tracked local changes or unsafe branch state are
  skipped with a reason. Failures receive a concise end-of-run summary.
  Toolbox reads Atuin history directly; no collection or review step is needed.

Options:
  -h, --help       Show this help menu and exit.
  -v, --verbose    Include full captured output for attention items.

Examples:
  newdev
  newdev --verbose
  newdev --help

Environment:
  HOME          Parent directory containing the dev checkout collection.
EOF
}

# toolbox: maintenance git | Update Homebrew and safe Git repositories.
# toolbox-args: [--verbose]
# toolbox-example: newdev
# toolbox-example: newdev --verbose
newdev() {
  local -i _newdev_verbose=0

  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        _newdev_help
        return 0
        ;;
      -v|--verbose)
        _newdev_verbose=1
        shift
        ;;
      *)
        _say usage newdev "unknown option: $1"
        return 2
        ;;
    esac
  done

  _say title "Updating all the things"
  _newdev_run _newdev_homebrew _newdev_repositories
}
