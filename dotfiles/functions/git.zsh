#!/usr/bin/env zsh
# Git: groot, changes, branches, worktrees, repos, and stashes.
# .zshrc sources every file in dotfiles/functions/.

# Set REPLY to what "$1 $2" prints. Call it with $2 counting from 1 to $3: the
# calls run eight at a time, ahead of their turn, but come back in that order.
_next_in_parallel() {
  emulate -L zsh
  # Ctrl+C reaches only the processes in the shell's own group.
  setopt no_monitor
  zmodload zsh/system
  typeset -ga _parallel_fds
  typeset -gi _parallel_started
  local fd part
  if (( $2 == 1 )); then
    # A run that Ctrl+C stopped leaves some open.
    for fd in $_parallel_fds; do exec {fd}<&-; done
    _parallel_fds=() _parallel_started=0
  fi
  while (( _parallel_started < $3 && $#_parallel_fds < 8 )); do
    (( ++_parallel_started ))
    # Zsh starts these with Ctrl+C ignored.
    exec {fd}< <(trap - INT; "$1" $_parallel_started)
    _parallel_fds+=($fd)
  done
  fd=$_parallel_fds[1] REPLY=''
  while sysread -i $fd part; do REPLY+="$part"; done
  exec {fd}<&-
  shift _parallel_fds
}

# Count the commits of $1 that are not on $2. A rebase merge gives them new ids there.
_new_commits() { command git rev-list --count --cherry-pick --right-only "$2...$1" 2>/dev/null | tr -d '\n' }

# Set REPLY to the full name of the default branch: origin's, or else a local one.
_git_default_branch() {
  REPLY="$(command git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)" && return
  for REPLY in refs/{remotes/origin,heads}/{main,master}; do
    command git show-ref --verify --quiet "$REPLY" 2>/dev/null && return
  done
  REPLY=""
  return 1
}

# Run Git in the repository at $1 without ever asking for a password or a key,
# because several run at the same time.
_git_unattended() {
  local ssh="${GIT_SSH_COMMAND:-$(command git -C "$1" config core.sshCommand)}"
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' GIT_SSH_COMMAND="${ssh:-${GIT_SSH:-ssh}} -o BatchMode=yes" \
    command git -C "$@"
}

# Print the state and the counted changes of the worktree at $1, with a NUL after
# each. $2 and $3 say whether Git lists it as prunable and as locked.
_worktree_state() {
  local snapshot entry xy state="clean" changes=""
  local -i modified=0 staged=0 untracked=0 conflicts=0 skip_source=0

  if [[ "$2" == true ]]; then
    state="prunable"
  elif [[ ! -d "$1" ]]; then
    state="missing"
  elif ! snapshot="$(command git -C "$1" status --porcelain=v1 -z --untracked-files=all 2>/dev/null)"; then
    state="unavailable"
  else
    for entry in "${(@0)snapshot}"; do
      if (( skip_source )); then
        skip_source=0
        continue
      fi
      xy="${entry[1,2]}"
      case "$xy" in
        '') continue ;;
        '??') (( ++untracked )); continue ;;
        DD|AU|UD|UA|DU|AA|UU) (( ++conflicts )) ;;
      esac
      (( ++modified ))
      [[ "$xy" == ' '* ]] || (( ++staged ))
      [[ "$xy" != *[RC]* ]] || skip_source=1
    done
    (( ! modified && ! untracked )) || state="dirty"
    (( ! conflicts )) || state="conflict"
    (( modified )) && changes+="M$modified "
    (( staged )) && changes+="S$staged "
    (( untracked )) && changes+="U$untracked "
    (( conflicts )) && changes+="C$conflicts "
  fi
  [[ "$3" != true ]] || state+="+locked"
  print -rn -- "$state"$'\0'"${${changes% }:--}"$'\0'
}

# Print how commit $3 compares with origin's branch $2 in the repository at $1.
_origin_relation() {
  local ref="refs/remotes/origin/$2" behind ahead relation=""
  if read -r behind ahead < <(command git -C "$1" rev-list --left-right --count "$ref...$3" 2>/dev/null); then
    (( ahead )) && relation="ahead:$ahead"
    (( behind )) && relation+="${relation:+/}behind:$behind"
    print -rn -- "${relation:-synced}"
  elif command git -C "$1" show-ref --verify --quiet "$ref"; then
    print -rn -- "unknown"
  else
    print -rn -- "no-branch"
  fi
}

_groot_help() {
  _say help <<'EOF'
Usage:
  groot

Description:
  Go to the top folder of the Git worktree that you are in.

Options:
  -h, --help  Show this help.

Examples:
  groot
EOF
}

# toolbox: git navigation | Jump to the root of the current Git worktree.
# toolbox-example: groot
groot() {
  (( $# == 0 )) || { _help_only groot "$@"; return }

  local root
  root="$(command git rev-parse --show-toplevel 2>/dev/null)" || {
    _say error "groot: not inside a Git worktree"
    return 1
  }
  builtin cd -- "$root"
}

_changes_help() {
  _say help <<'EOF'
Usage:
  changes [--stat]

Description:
  Show a fast, read-only preflight for the current Git worktree. The report
  includes the branch and cached upstream divergence, stash count, change
  counts, and every staged, unstaged, untracked, or conflicted path. No remote
  is fetched and no repository state is changed.

Options:
  --stat      Add staged and unstaged diff statistics.
  -h, --help  Show this help.

Examples:
  changes
  changes --stat
  cd ~/dev/project && changes
EOF
}

# toolbox: git | Show the current worktree's exact change state.
# toolbox-args: [--stat]
# toolbox-example: changes
# toolbox-example: changes --stat
changes() {
  emulate -L zsh

  local show_stat=false
  while (( $# )); do
    case "$1" in
      -h|--help)
        _changes_help
        return 0
        ;;
      --stat)
        show_stat=true
        ;;
      *)
        _say usage changes "unknown option or argument: $1"
        return 2
        ;;
    esac
    shift
  done

  local root
  root="$(command git rev-parse --show-toplevel 2>/dev/null)" || {
    _say error "changes: not inside a Git worktree"
    return 1
  }

  # -z keeps paths unquoted and puts a rename's original path in the next field.
  local status_snapshot
  status_snapshot="$(GIT_OPTIONAL_LOCKS=0 command git -C "$root" status --porcelain=v2 -z --branch --ahead-behind 2>/dev/null)" || {
    _say error "changes: could not inspect the Git worktree"
    return 1
  }

  local branch="(detached)" upstream="" oid="" line payload xy file_path
  local -i ahead=0 behind=0 staged=0 unstaged=0 untracked=0 conflicts=0
  local -i field_index record_index
  local -a statuses paths records
  records=("${(@0)status_snapshot}")

  for (( record_index = 1; record_index <= ${#records}; record_index++ )); do
    line="${records[$record_index]}"
    case "$line" in
      '# branch.oid '*)
        oid="${line#\# branch.oid }"
        ;;
      '# branch.head '*)
        branch="${line#\# branch.head }"
        ;;
      '# branch.upstream '*)
        upstream="${line#\# branch.upstream }"
        ;;
      '# branch.ab '*)
        payload="${line#\# branch.ab +}"
        ahead="${payload%% *}"
        behind="${line##* -}"
        ;;
      '1 '*)
        xy="${line[3,4]}"
        payload="${line#1 }"
        for field_index in {1..7}; do
          payload="${payload#* }"
        done
        file_path="$payload"
        statuses+=("$xy")
        paths+=("$file_path")
        [[ "${xy[1]}" != "." ]] && (( staged++ ))
        [[ "${xy[2]}" != "." ]] && (( unstaged++ ))
        ;;
      '2 '*)
        xy="${line[3,4]}"
        payload="${line#2 }"
        for field_index in {1..8}; do
          payload="${payload#* }"
        done
        (( record_index++ ))
        file_path="${records[$record_index]} -> $payload"
        statuses+=("$xy")
        paths+=("$file_path")
        [[ "${xy[1]}" != "." ]] && (( staged++ ))
        [[ "${xy[2]}" != "." ]] && (( unstaged++ ))
        ;;
      'u '*)
        xy="${line[3,4]}"
        payload="${line#u }"
        for field_index in {1..9}; do
          payload="${payload#* }"
        done
        statuses+=("$xy")
        paths+=("$payload")
        (( conflicts++ ))
        ;;
      '? '*)
        statuses+=("??")
        paths+=("${line#\? }")
        (( untracked++ ))
        ;;
    esac
  done

  if [[ "$branch" == "(detached)" && -n "$oid" && "$oid" != "(initial)" ]]; then
    branch="detached at ${oid[1,12]}"
  fi

  _compact_home_path "$root"
  print -r -- "Repository: $REPLY"
  if [[ -n "$upstream" ]]; then
    print -r -- "Branch: $branch -> $upstream (ahead $ahead, behind $behind)"
  else
    print -r -- "Branch: $branch (no upstream)"
  fi

  local stash_list=""
  local -i stash_count=0
  local -a stash_entries
  stash_list="$(command git -C "$root" stash list --format='%gd' 2>/dev/null)"
  if [[ -n "$stash_list" ]]; then
    stash_entries=("${(@f)stash_list}")
    stash_count=${#stash_entries[@]}
  fi
  print -r -- "Stashes: $stash_count"
  print -r -- "Changes: $staged staged, $unstaged unstaged, $untracked untracked, $conflicts conflicted"

  local -i row_index
  if (( ${#statuses} )); then
    print
    _say head '%-6s  %s\n' "STATUS" "PATH"
    for (( row_index = 1; row_index <= ${#statuses}; row_index++ )); do
      printf '  %-4s  %s\n' "${statuses[$row_index]}" "${paths[$row_index]}"
    done
  else
    _say info "Working tree clean."
  fi

  if [[ "$show_stat" == true ]]; then
    local unstaged_stat staged_stat
    unstaged_stat="$(command git -C "$root" -c core.quotePath=false diff --stat -- 2>/dev/null)"
    staged_stat="$(command git -C "$root" -c core.quotePath=false diff --cached --stat -- 2>/dev/null)"
    if [[ -n "$staged_stat" ]]; then
      _say section "Staged diff"
      print -r -- "$staged_stat"
    fi
    if [[ -n "$unstaged_stat" ]]; then
      _say section "Unstaged diff"
      print -r -- "$unstaged_stat"
    fi
  fi
}

_branches_help() {
  _say help <<'EOF'
Usage:
  branches [--cached]

Description:
  Audit every local branch in the current Git repository. STATE identifies the
  current branch, branches checked out in another worktree, and other local
  branches. MAIN shows whether each branch is merged into the repository's
  main branch. ORIGIN reports exact ahead/behind counts, missing remote
  branches, and deleted configured upstreams.

  In a terminal, rows end at its width; pipe the output to get all of it.

  By default, origin is fetched with pruning so the report reflects its
  current state. Fetching and pruning update only remote-tracking metadata;
  local branches, commits, staged changes, and working files are not changed.

Options:
  --cached    Skip fetching and use locally cached origin refs.
  -h, --help  Show this help.

Examples:
  branches
  branches --cached
  cd ~/dev/project && branches
EOF
}

# For _next_in_parallel in branches.
_branches_new_commits() { _new_commits "${open_branches[$1]}" "$main_ref" }

# toolbox: git | Audit local branches against origin and the main branch.
# toolbox-args: [--cached]
# toolbox-example: branches
# toolbox-example: branches --cached
branches() {
  emulate -L zsh

  local cached=false
  while (( $# )); do
    case "$1" in
      -h|--help)
        _branches_help
        return 0
        ;;
      --cached)
        cached=true
        ;;
      *)
        _say usage branches "unknown option or argument: $1"
        return 2
        ;;
    esac
    shift
  done

  command git rev-parse --git-common-dir >/dev/null 2>&1 || {
    _say error "branches: not inside a Git repository"
    return 1
  }

  local origin_state="current" fetch_output fetch_line
  if ! command git remote get-url origin >/dev/null 2>&1; then
    origin_state="no-origin"
    _say info "Origin: no remote configured."
  elif [[ "$cached" == true ]]; then
    origin_state="cached"
    _say info "Origin refs: local cache; run branches without --cached to refresh."
  else
    _say progress "Refreshing origin metadata..."
    if ! fetch_output="$(command git fetch --quiet --prune origin 2>&1)"; then
      origin_state="fetch-failed"
      _say error "branches: could not fetch origin:"
      if [[ -n "$fetch_output" ]]; then
        while IFS= read -r fetch_line; do
          _say detail "$fetch_line" >&2
        done <<<"$fetch_output"
      else
        _say detail "unknown error" >&2
      fi
    else
      _say pass "Refreshed origin metadata"
    fi
  fi
  print

  local current_branch current_root field worktree_path worktree_branch
  current_branch="$(command git symbolic-ref --quiet --short HEAD 2>/dev/null)"
  current_root="$(command git rev-parse --show-toplevel 2>/dev/null)"
  [[ -n "$current_root" ]] && current_root="${current_root:A}"
  local -A branch_worktrees
  while IFS= read -r -d $'\0' field; do
    case "$field" in
      "worktree "*)
        worktree_path="${field#worktree }"
        ;;
      "branch refs/heads/"*)
        worktree_branch="${field#branch refs/heads/}"
        branch_worktrees[$worktree_branch]="$worktree_path"
        ;;
    esac
  done < <(command git worktree list --porcelain -z 2>/dev/null)

  local main_ref main_name="" REPLY
  _git_default_branch
  main_ref="$REPLY"
  [[ -n "$main_ref" ]] && main_name="${main_ref:t}"

  local merged_branch
  local -A merged_branches
  local -a open_branches
  local -i open_index=0
  if [[ -n "$main_ref" ]]; then
    while IFS= read -r merged_branch; do
      [[ -n "$merged_branch" ]] && merged_branches[$merged_branch]=1
    done < <(command git for-each-ref --merged="$main_ref" --format='%(refname:short)' refs/heads 2>/dev/null)
    open_branches=(${(f)"$(command git for-each-ref --no-merged="$main_ref" --format='%(refname:short)' refs/heads 2>/dev/null)"})
    for merged_branch in $open_branches; do
      _next_in_parallel _branches_new_commits $(( ++open_index )) ${#open_branches}
      [[ "$REPLY" == 0 ]] && merged_branches[$merged_branch]=1
    done
  fi

  local branch head upstream_ref age track state main_relation origin display_worktree
  local -i row_index=0 state_width=5 main_width=4 origin_width=6 age_width=3 branch_width=6
  local -a branch_names ages states main_relations origins worktree_paths

  while IFS=$'\x1f' read -r branch head upstream_ref age track; do
    [[ -n "$branch" ]] || continue
    (( row_index++ ))

    display_worktree="${branch_worktrees[$branch]:--}"
    if [[ "$branch" == "$current_branch" && -n "$current_root" &&
          "${display_worktree:A}" == "$current_root" ]]; then
      state="current"
    elif [[ "$display_worktree" != "-" ]]; then
      state="worktree"
    else
      state="local"
    fi

    if [[ -z "$main_ref" ]]; then
      main_relation="no-ref"
    elif [[ "$branch" == "$main_name" ]]; then
      main_relation="main"
    elif [[ -n "${merged_branches[$branch]:-}" ]]; then
      main_relation="merged"
    else
      main_relation="unique"
    fi

    if [[ "$origin_state" == "no-origin" ]]; then
      origin="no-origin"
    elif [[ "$origin_state" == "fetch-failed" ]]; then
      origin="unavailable"
    else
      if [[ "$upstream_ref" == refs/remotes/origin/* ]]; then
        # Such as "ahead 1, behind 2" or "gone", or nothing.
        origin="${${track/, //}// /:}"
        origin="${origin:-synced}"
      else
        origin="$(_origin_relation . "$branch" "$head")"
      fi
    fi

    branch_names[$row_index]="$branch"
    ages[$row_index]="$age"
    states[$row_index]="$state"
    main_relations[$row_index]="$main_relation"
    origins[$row_index]="$origin"
    if [[ "$display_worktree" != "-" ]]; then
      _compact_home_path "$display_worktree"
      display_worktree="$REPLY"
    fi
    worktree_paths[$row_index]="$display_worktree"
    (( ${#state} > state_width )) && state_width=${#state}
    (( ${#main_relation} > main_width )) && main_width=${#main_relation}
    (( ${#origin} > origin_width )) && origin_width=${#origin}
    (( ${#age} > age_width )) && age_width=${#age}
    (( ${#branch} > branch_width )) && branch_width=${#branch}
  done < <(
    command git for-each-ref --sort=-committerdate --format='%(refname:short)%1f%(objectname)%1f%(upstream)%1f%(committerdate:relative)%1f%(upstream:track,nobracket)' refs/heads
  )

  if (( row_index == 0 )); then
    _say info "No local branches found."
    [[ "$origin_state" != "fetch-failed" ]]
    return
  fi

  local row_format="%-${state_width}s  %-${main_width}s  %-${origin_width}s  %-${age_width}s  %-${branch_width}s  %s\n"
  _say table "$(
    printf "$row_format" "STATE" "MAIN" "ORIGIN" "AGE" "BRANCH" "WORKTREE"
    for (( row_index = 1; row_index <= ${#branch_names}; row_index++ )); do
      printf "$row_format" "${states[$row_index]}" "${main_relations[$row_index]}" "${origins[$row_index]}" "${ages[$row_index]}" "${branch_names[$row_index]}" "${worktree_paths[$row_index]}"
    done
  )"

  [[ "$origin_state" != "fetch-failed" ]]
}

_worktrees_help() {
  _say help <<'EOF'
Usage:
  worktrees [--cached] [--prune]

Description:
  Report the state of every worktree registered to the current Git repository.
  CHANGES uses compact counts: M for changed tracked paths, S for the staged
  subset, U for untracked paths, and C for the conflicted subset. MAIN shows
  whether each worktree is merged into the repository's main branch. Stashes
  are shared by the repository and reported once. By default, origin is fetched
  once so ORIGIN and MAIN reflect its current state. Fetching updates Git
  metadata, but does not change local branches, staged changes, or working
  files. --prune previews and confirms removal of stale registrations, not
  branches or commits.

  In a terminal, rows end at its width; pipe the output to get all of it.

Options:
  --cached    Skip fetching and compare against locally cached origin refs.
  --prune     Preview and confirm pruning missing worktree registrations.
  -h, --help  Show this help.

Examples:
  worktrees
  worktrees --cached
  worktrees --prune
  worktrees --cached --prune
  cd ~/dev/project && worktrees
EOF
}

# Print the fields of row $1 of worktrees, whose variables it uses.
_worktrees_row() {
  local head="${heads[$1]}" branch="${branches[$1]}"
  _worktree_state "${paths[$1]}" "${prunable_flags[$1]}" "${locked_flags[$1]}"

  if [[ -z "$branch" ]]; then
    print -rn -- "detached"
  elif [[ "$origin_state" == "no-origin" ]]; then
    print -rn -- "no-origin"
  elif [[ "$origin_state" == "fetch-failed" ]]; then
    print -rn -- "unavailable"
  else
    _origin_relation . "$branch" "$head"
  fi

  if [[ "$origin_state" == "fetch-failed" ]]; then
    print -rn -- $'\0'"unavailable"
  elif [[ -z "$main_ref" ]]; then
    print -rn -- $'\0'"no-ref"
  elif [[ "$(_new_commits "$head" "$main_ref")" == 0 ]]; then
    print -rn -- $'\0'"merged"
  else
    print -rn -- $'\0'"unique"
  fi
}

# toolbox: git | Inspect registered Git worktrees.
# toolbox-args: [--cached] [--prune]
# toolbox-example: worktrees
# toolbox-example: worktrees --cached
# toolbox-example: worktrees --cached --prune
worktrees() {
  emulate -L zsh

  local cached=false prune_requested=false
  while (( $# )); do
    case "$1" in
      -h|--help)
        _worktrees_help
        return 0
        ;;
      --cached)
        cached=true
        ;;
      --prune)
        prune_requested=true
        ;;
      *)
        _say usage worktrees "unknown option or argument: $1"
        return 2
        ;;
    esac
    shift
  done
  command git rev-parse --git-common-dir >/dev/null 2>&1 || {
    _say error "worktrees: not inside a Git repository"
    return 1
  }

  if [[ "$prune_requested" == true ]]; then
    local prune_preview confirmation
    if ! prune_preview="$(command git worktree prune --dry-run --verbose --expire now 2>&1)"; then
      _say error "worktrees: $prune_preview"
      return 1
    fi
    if [[ -z "$prune_preview" ]]; then
      _say info "No prunable worktree registrations."
      print
    else
      print -r -- "Prunable worktree registrations:"
      print -r -- "$prune_preview"
      _say prompt "Prune these stale registrations? [y/N] " >&2
      read -r confirmation || confirmation=""
      if [[ "${confirmation:l}" != "y" && "${confirmation:l}" != "yes" ]]; then
        print
        _say info "Aborted."
        return 1
      fi
      print
      command git worktree prune --verbose --expire now || return $?
      print
    fi
  fi

  local origin_state="current" fetch_output fetch_summary
  if ! command git remote get-url origin >/dev/null 2>&1; then
    origin_state="no-origin"
    _say info "Origin: no remote configured."
  elif [[ "$cached" == true ]]; then
    origin_state="cached"
    _say info "Origin refs: local cache; run worktrees without --cached to refresh."
  else
    _say progress "Refreshing origin metadata..."
    if ! fetch_output="$(command git fetch --quiet origin 2>&1)"; then
      origin_state="fetch-failed"
      fetch_summary="${fetch_output%%$'\n'*}"
      [[ -n "$fetch_summary" ]] || fetch_summary="unknown error"
      _say error "worktrees: could not fetch origin: $fetch_summary"
    else
      _say pass "Refreshed origin metadata"
    fi
  fi
  print

  local field head branch state changes origin main_relation stash_count main_ref REPLY
  local -i worktree_index=0
  local -i state_width=5 changes_width=7 origin_width=6 main_width=4 branch_width=6
  local -a paths heads branches prunable_flags locked_flags
  local -a states change_sets origins main_relations display_branches display_paths fields

  while IFS= read -r -d $'\0' field; do
    case "$field" in
      "worktree "*)
        (( worktree_index++ ))
        paths[$worktree_index]="${field#worktree }"
        heads[$worktree_index]=""
        branches[$worktree_index]=""
        prunable_flags[$worktree_index]=false
        locked_flags[$worktree_index]=false
        ;;
      "HEAD "*)
        heads[$worktree_index]="${field#HEAD }"
        ;;
      "branch refs/heads/"*)
        branches[$worktree_index]="${field#branch refs/heads/}"
        ;;
      locked*)
        locked_flags[$worktree_index]=true
        ;;
      prunable*)
        prunable_flags[$worktree_index]=true
        ;;
    esac
  done < <(command git worktree list --porcelain -z)

  stash_count="$(command git stash list --format='%gd' | command awk 'END { print NR + 0 }')"
  print -r -- "Stashes: $stash_count (shared by repository)"
  print

  _git_default_branch
  main_ref="$REPLY"
  for (( worktree_index = 1; worktree_index <= ${#paths}; worktree_index++ )); do
    head="${heads[$worktree_index]}"
    branch="${branches[$worktree_index]:-@${head[1,12]}}"
    _next_in_parallel _worktrees_row $worktree_index ${#paths}
    fields=("${(@0)REPLY}")
    state="${fields[1]}" changes="${fields[2]}" origin="${fields[3]}" main_relation="${fields[4]}"

    states[$worktree_index]="$state"
    change_sets[$worktree_index]="$changes"
    origins[$worktree_index]="$origin"
    main_relations[$worktree_index]="$main_relation"
    display_branches[$worktree_index]="$branch"
    _compact_home_path "${paths[$worktree_index]}"
    display_paths[$worktree_index]="$REPLY"
    (( ${#state} > state_width )) && state_width=${#state}
    (( ${#changes} > changes_width )) && changes_width=${#changes}
    (( ${#origin} > origin_width )) && origin_width=${#origin}
    (( ${#main_relation} > main_width )) && main_width=${#main_relation}
    (( ${#branch} > branch_width )) && branch_width=${#branch}
  done

  local row_format="%-${state_width}s  %-${changes_width}s  %-${origin_width}s  %-${main_width}s  %-${branch_width}s  %s\n"
  _say table "$(
    printf "$row_format" "STATE" "CHANGES" "ORIGIN" "MAIN" "BRANCH" "PATH"
    for (( worktree_index = 1; worktree_index <= ${#paths}; worktree_index++ )); do
      printf "$row_format" \
        "${states[$worktree_index]}" "${change_sets[$worktree_index]}" \
        "${origins[$worktree_index]}" "${main_relations[$worktree_index]}" \
        "${display_branches[$worktree_index]}" "${display_paths[$worktree_index]}"
    done
  )"

  [[ "$origin_state" != "fetch-failed" ]]
}

_repos_help() {
  _say help <<'EOF'
Usage:
  repos [--cached] [ROOT]

Description:
  Report the state of Git checkouts at ROOT or within two directory levels and
  every worktree registered to those repositories, including worktrees outside
  ROOT. ROOT defaults to $HOME/dev. CHANGES uses compact counts: M for changed
  tracked paths, S for the staged subset, U for untracked paths, and C for the
  conflicted subset. By default, each repository fetches origin once so ORIGIN
  can report an exact current ahead/behind count. Fetching updates Git
  metadata, but does not change local branches, staged changes, or working
  files. Several repositories fetch at the same time, so none asks for a
  password or a key; one that needs it is reported instead.

  In a terminal, rows end at its width; pipe the output to get all of it.

Options:
  --cached    Skip fetching and compare against locally cached origin refs.
  -h, --help  Show this help.

Examples:
  repos
  repos --cached
  repos ~/dev
  repos /tmp/projects

Environment:
  HOME  Supplies the default repository root, $HOME/dev.
EOF
}

# Print the shared Git directory of seed $1 of repos, and its worktrees. Like the
# two functions below, it uses the variables of repos.
_repos_seed() {
  local seed="${seeds[$1]}" common_dir
  common_dir="$(command git -C "$seed" rev-parse --git-common-dir 2>/dev/null)" || return 0
  [[ "$common_dir" == /* ]] || common_dir="$seed/$common_dir"
  print -rn -- "${common_dir:A}"$'\0'
  command git -C "$seed" worktree list --porcelain -z 2>/dev/null
}

# Refresh origin in repository $1. Print its state, and why that failed.
_repos_origin() {
  local seed="${repository_roots[$1]}" output
  if ! command git -C "$seed" remote get-url origin >/dev/null 2>&1; then
    print -rn -- "no-origin"
  elif [[ "$cached" == true ]]; then
    print -rn -- "cached"
  elif output="$(_git_unattended "$seed" fetch --quiet origin 2>&1)"; then
    print -rn -- "current"
  else
    print -rn -- "fetch-failed"$'\0'"$output"
  fi
}

# Print the fields of row $1.
_repos_row() {
  local seed="${repo_roots[$1]}" head="${heads[$1]}" branch="${branches[$1]}" age
  local origin_state="${origin_states[${common_dirs[$1]}]}"
  _worktree_state "${paths[$1]}" "${prunable_flags[$1]}" "${locked_flags[$1]}"

  if [[ -z "$branch" ]]; then
    print -rn -- "detached"
  elif [[ "$origin_state" == "no-origin" ]]; then
    print -rn -- "no-origin"
  elif [[ "$origin_state" == "fetch-failed" ]]; then
    print -rn -- "unavailable"
  else
    _origin_relation "$seed" "$branch" "$head"
  fi

  age="$(command git -C "$seed" show -s --format='%cr' "$head" 2>/dev/null)"
  print -rn -- $'\0'"${age:-none}"
}

# toolbox: git | Inspect repositories and their linked worktrees.
# toolbox-args: [--cached] [ROOT]
# toolbox-example: repos
# toolbox-example: repos --cached
# toolbox-example: repos --cached ~/dev
repos() {
  emulate -L zsh

  local cached=false root=""
  while (( $# )); do
    case "$1" in
      -h|--help)
        _repos_help
        return 0
        ;;
      --cached)
        cached=true
        ;;
      -*)
        _say usage repos "unknown option: $1"
        return 2
        ;;
      *)
        if [[ -n "$root" ]]; then
          _say usage repos "at most one root path is accepted"
          return 2
        fi
        root="$1"
        ;;
    esac
    shift
  done

  root="${root:-$HOME/dev}"
  root="${~root:A}"
  [[ -d "$root" ]] || {
    _say error "repos: directory not found: $root"
    return 1
  }

  local dotgit seed common_dir field worktree_path head branch
  local state changes origin age fetch_summary
  local -i seed_number seed_index worktree_index row_index=0 repository_index fetch_failure_count=0
  local -i state_width=5 changes_width=7 origin_width=6 age_width=3 branch_width=6
  local -a seeds seed_paths seed_heads seed_branches seed_prunable_flags seed_locked_flags
  local -a repository_roots repository_common_dirs
  local -a paths heads branches prunable_flags locked_flags repo_roots common_dirs
  local -a states change_sets origins ages display_branches display_paths fields
  local -A seen_common_dirs seen_paths origin_states

  while IFS= read -r -d $'\0' dotgit; do
    seeds+=("${dotgit:h}")
  done < <(
    command find "$root" -mindepth 1 -maxdepth 3 -name .git \
      \( -type d -o -type f \) -print0 2>/dev/null
  )
  seeds=("${(@o)seeds}")

  for (( seed_number = 1; seed_number <= ${#seeds}; seed_number++ )); do
    seed="${seeds[$seed_number]}"
    _next_in_parallel _repos_seed $seed_number ${#seeds}
    fields=("${(@0)REPLY}")
    common_dir="${fields[1]}"
    [[ -n "$common_dir" && -z "${seen_common_dirs[$common_dir]:-}" ]] || continue
    seen_common_dirs[$common_dir]=1
    repository_roots+=("$seed")
    repository_common_dirs+=("$common_dir")

    seed_paths=()
    seed_heads=()
    seed_branches=()
    seed_prunable_flags=()
    seed_locked_flags=()
    worktree_index=0
    for field in "${(@)fields[2,-1]}"; do
      case "$field" in
        "worktree "*)
          (( worktree_index++ ))
          seed_paths[$worktree_index]="${field#worktree }"
          seed_heads[$worktree_index]=""
          seed_branches[$worktree_index]=""
          seed_prunable_flags[$worktree_index]=false
          seed_locked_flags[$worktree_index]=false
          ;;
        "HEAD "*)
          seed_heads[$worktree_index]="${field#HEAD }"
          ;;
        "branch refs/heads/"*)
          seed_branches[$worktree_index]="${field#branch refs/heads/}"
          ;;
        locked*)
          seed_locked_flags[$worktree_index]=true
          ;;
        prunable*)
          seed_prunable_flags[$worktree_index]=true
          ;;
      esac
    done

    for (( seed_index = 1; seed_index <= ${#seed_paths}; seed_index++ )); do
      worktree_path="${seed_paths[$seed_index]}"
      [[ -n "${seen_paths[$worktree_path]:-}" ]] && continue
      seen_paths[$worktree_path]=1
      (( row_index++ ))
      paths[$row_index]="$worktree_path"
      heads[$row_index]="${seed_heads[$seed_index]}"
      branches[$row_index]="${seed_branches[$seed_index]}"
      prunable_flags[$row_index]="${seed_prunable_flags[$seed_index]}"
      locked_flags[$row_index]="${seed_locked_flags[$seed_index]}"
      repo_roots[$row_index]="$seed"
      common_dirs[$row_index]="$common_dir"
    done
  done

  if (( row_index == 0 )); then
    _say info "No Git repositories found beneath $root."
    return 0
  fi

  if [[ "$cached" == true ]]; then
    _say info "Origin refs: local cache; run repos without --cached to refresh."
  else
    _say progress "Refreshing origin metadata..."
  fi

  for (( repository_index = 1; repository_index <= ${#repository_roots}; repository_index++ )); do
    seed="${repository_roots[$repository_index]}"
    _next_in_parallel _repos_origin $repository_index ${#repository_roots}
    fields=("${(@0)REPLY}")
    origin_states[${repository_common_dirs[$repository_index]}]="${fields[1]}"
    if [[ "${fields[1]}" == "fetch-failed" ]]; then
      (( fetch_failure_count++ ))
      fetch_summary="${fields[2]%%$'\n'*}"
      [[ -n "$fetch_summary" ]] || fetch_summary="unknown error"
      _say error "repos: could not fetch origin for $seed: $fetch_summary"
    fi
  done
  [[ "$cached" == true ]] || (( fetch_failure_count )) || _say pass "Refreshed origin metadata"
  print

  for (( row_index = 1; row_index <= ${#paths}; row_index++ )); do
    head="${heads[$row_index]}"
    branch="${branches[$row_index]:-@${head[1,12]}}"
    _next_in_parallel _repos_row $row_index ${#paths}
    fields=("${(@0)REPLY}")
    state="${fields[1]}" changes="${fields[2]}" origin="${fields[3]}" age="${fields[4]}"

    states[$row_index]="$state"
    change_sets[$row_index]="$changes"
    origins[$row_index]="$origin"
    ages[$row_index]="$age"
    display_branches[$row_index]="$branch"
    _compact_home_path "${paths[$row_index]}"
    display_paths[$row_index]="$REPLY"
    (( ${#state} > state_width )) && state_width=${#state}
    (( ${#changes} > changes_width )) && changes_width=${#changes}
    (( ${#origin} > origin_width )) && origin_width=${#origin}
    (( ${#age} > age_width )) && age_width=${#age}
    (( ${#branch} > branch_width )) && branch_width=${#branch}
  done

  if [[ -t 1 ]]; then
    # Cut long branches first: the start of a path says which repository it is.
    local -i room=$(( COLUMNS - state_width - changes_width - origin_width - age_width - 40 ))
    (( room >= 16 )) || room=16
    if (( branch_width > room )); then
      branch_width=$room
      for (( row_index = 1; row_index <= ${#paths}; row_index++ )); do
        branch="${display_branches[$row_index]}"
        (( ${#branch} <= room )) || display_branches[$row_index]="${branch[1,room-1]}…"
      done
    fi
  fi

  local row_format="%-${state_width}s  %-${changes_width}s  %-${origin_width}s  %-${age_width}s  %-${branch_width}s  %s\n"
  _say table "$(
    printf "$row_format" "STATE" "CHANGES" "ORIGIN" "AGE" "BRANCH" "PATH"
    for (( row_index = 1; row_index <= ${#paths}; row_index++ )); do
      printf "$row_format" \
        "${states[$row_index]}" "${change_sets[$row_index]}" \
        "${origins[$row_index]}" "${ages[$row_index]}" \
        "${display_branches[$row_index]}" "${display_paths[$row_index]}"
    done
  )"

  (( fetch_failure_count == 0 ))
}

_stashes_help() {
  _say help <<'EOF'
Usage:
  stashes

Description:
  List Git stashes across repositories beneath $HOME/dev. Linked worktrees are
  deduplicated because their stashes are shared with the primary repository.
  Results are sorted newest first and no repository state is changed.

Options:
  -h, --help  Show this help.

Examples:
  stashes

Environment:
  HOME  Supplies the repository root, $HOME/dev.
EOF
}

# Print the shared Git directory, the first worktree, and the stashes of seed $1
# of stashes, or nothing when it has none.
_stashes_seed() {
  local seed="${seeds[$1]}" records common_dir worktree
  records="$(command git -C "$seed" stash list --format='%ct%x1f%cr%x1f%gd%x1f%gs' 2>/dev/null)"
  [[ -n "$records" ]] || return 0
  common_dir="$(command git -C "$seed" rev-parse --git-common-dir 2>/dev/null)" || return 0
  [[ "$common_dir" == /* ]] || common_dir="$seed/$common_dir"
  worktree="$(command git -C "$seed" worktree list --porcelain 2>/dev/null)"
  worktree="${${worktree%%$'\n'*}#worktree }"
  print -rn -- "${common_dir:A}"$'\0'"${worktree:-$seed}"$'\0'"$records"
}

# toolbox: git | Find stashes across Git repositories.
# toolbox-example: stashes
stashes() {
  emulate -L zsh
  setopt pipefail

  case "${1:-}" in
    -h|--help)
      _stashes_help
      return 0
      ;;
  esac
  (( $# == 0 )) || {
    _say usage stashes "this command does not accept arguments"
    return 2
  }

  local root="${HOME}/dev"
  [[ -d "$root" ]] || {
    _compact_home_path "$root"
    _say error "stashes: directory not found: $REPLY"
    return 1
  }

  local dotgit common_dir repository_display
  local timestamp age stash_ref subject details branch message
  local -i seed_number
  local -a seeds fields records
  local -A seen_common_dirs

  while IFS= read -r -d $'\0' dotgit; do
    seeds+=("${dotgit:h}")
  done < <(
    command find "$root" -mindepth 1 -maxdepth 3 -name .git \
      \( -type d -o -type f \) -print0 2>/dev/null
  )
  seeds=("${(@o)seeds}")

  for (( seed_number = 1; seed_number <= ${#seeds}; seed_number++ )); do
    _next_in_parallel _stashes_seed $seed_number ${#seeds}
    fields=("${(@0)REPLY}")
    common_dir="${fields[1]}"
    [[ -n "$common_dir" && -z "${seen_common_dirs[$common_dir]:-}" ]] || continue
    seen_common_dirs[$common_dir]=1
    _compact_home_path "${fields[2]}"
    repository_display="$REPLY"

    while IFS=$'\x1f' read -r timestamp age stash_ref subject; do
      [[ -n "$stash_ref" ]] || continue
      branch="-"
      message="$subject"
      case "$subject" in
        "WIP on "*|"On "*|"index on "*)
          details="${subject#WIP on }"
          details="${details#On }"
          details="${details#index on }"
          if [[ "$details" == *": "* ]]; then
            branch="${details%%: *}"
            message="${details#*: }"
          fi
          ;;
      esac
      [[ -n "$message" ]] || message="-"
      records+=("$timestamp"$'\x1f'"$age"$'\x1f'"$repository_display"$'\x1f'"$stash_ref"$'\x1f'"$branch"$'\x1f'"$message")
    done <<<"${fields[3]}"
  done

  if (( ${#records} == 0 )); then
    _say info "No stashes found beneath ~/dev."
    return 0
  fi

  local sorted_records
  sorted_records="$(printf '%s\n' "${records[@]}" |
    LC_ALL=C command sort -t $'\x1f' -k1,1nr -k3,3 -k4,4)" || {
    _say error "stashes: could not sort stash records"
    return 1
  }

  local -i row_index=0 age_width=3 repository_width=10 stash_width=5 branch_width=6
  local -a ages repositories stash_refs branches messages
  while IFS=$'\x1f' read -r timestamp age repository_display stash_ref branch message; do
    [[ -n "$stash_ref" ]] || continue
    (( row_index++ ))
    ages[$row_index]="$age"
    repositories[$row_index]="$repository_display"
    stash_refs[$row_index]="$stash_ref"
    branches[$row_index]="$branch"
    messages[$row_index]="$message"
    (( ${#age} > age_width )) && age_width=${#age}
    (( ${#repository_display} > repository_width )) && repository_width=${#repository_display}
    (( ${#stash_ref} > stash_width )) && stash_width=${#stash_ref}
    (( ${#branch} > branch_width )) && branch_width=${#branch}
  done <<<"$sorted_records"

  local row_format="%-${age_width}s  %-${repository_width}s  %-${stash_width}s  %-${branch_width}s  %s\n"
  _say head "$row_format" "AGE" "REPOSITORY" "STASH" "BRANCH" "MESSAGE"
  for (( row_index = 1; row_index <= ${#ages}; row_index++ )); do
    printf "$row_format" "${ages[$row_index]}" "${repositories[$row_index]}" \
      "${stash_refs[$row_index]}" "${branches[$row_index]}" "${messages[$row_index]}"
  done
}
