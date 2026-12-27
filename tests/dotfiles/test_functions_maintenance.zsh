#!/usr/bin/env zsh
# setup-test: newdev
# Covers newdev logging and summaries in dotfiles/functions/maintenance.zsh.
emulate -L zsh
setopt pipefail
exec </dev/null

repo_dir="${0:A:h:h:h}"
source "$repo_dir/tests/lib/assert.sh"
original_path=("${path[@]}")
for functions_file in "$repo_dir"/dotfiles/functions/*.zsh; do source "$functions_file"; done

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/functions-test.XXXXXX")" || exit 1
# Helpers print resolved paths; macOS TMPDIR is a symlink with a trailing slash.
tmp_root="${tmp_root:A}"
cleanup() {
  rm -rf -- "$tmp_root"
}
trap cleanup EXIT INT TERM

# Real pulls, side by side, with every result under its own repository.
(
  HOME="$tmp_root/real"
  export GIT_CONFIG_GLOBAL="$tmp_root/gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME/dev"
  command git config --global user.name "Setup Test"
  command git config --global user.email "setup-test@example.invalid"
  command git init -q --bare -b main "$tmp_root/origin.git"
  command git clone -q "$tmp_root/origin.git" "$HOME/dev/current" 2>/dev/null
  command git -C "$HOME/dev/current" commit -q --allow-empty -m one
  command git -C "$HOME/dev/current" push -q origin main
  for name in behind diverged changed; do command git clone -q "$tmp_root/origin.git" "$HOME/dev/$name"; done
  command git -C "$HOME/dev/diverged" commit -q --allow-empty -m mine
  print -r -- one >"$HOME/dev/changed/file"
  command git -C "$HOME/dev/changed" add file
  command git -C "$HOME/dev/current" commit -q --allow-empty -m two
  command git -C "$HOME/dev/current" push -q origin main
  pull_status=0
  pull_output="$(pull_repos)" || pull_status=$?
  [[ "$pull_status" == 1 ]] || fail_test "a pull that failed returned $pull_status"
  assert_contains "$pull_output" $'[RUNNING] dev/current\n[SKIP] dev/current — Already up to date.'
  assert_contains "$pull_output" $'[RUNNING] dev/behind\n[COMPLETE] dev/behind'
  assert_contains "$pull_output" $'[RUNNING] dev/diverged\n[FAIL] dev/diverged — fatal: Not possible to fast-forward, aborting.'
  assert_contains "$pull_output" "[SKIP] dev/changed — tracked local changes"
  assert_contains "$pull_output" "[INFO] Repositories: 1 updated, 1 up to date, 1 skipped, 1 failed."
  assert_equals "$(command git -C "$HOME/dev/behind" log -1 --format=%s)" two
) || exit 1

mkdir -p "$tmp_root/dev/good/.git" "$tmp_root/dev/dirty/.git"
HOME="$tmp_root"
export XDG_CONFIG_HOME="$tmp_root/config" XDG_DATA_HOME="$tmp_root/data"
unset ATUIN_DB_PATH
WORK_ENV=false JOB=''
test_mode="failure"

git() {
  if [[ "$*" == *"$HOME/dev/dirty"* && "$*" == *"status --porcelain"* ]]; then
    print -r -- " M changed-file"
    return 0
  fi

  case "$*" in
    *"status --porcelain"*|*"symbolic-ref"*|*"rev-parse"*) return 0 ;;
  esac
  return 0
}

run_spinner() {
  local label="$1"

  print -r -- "[RUNNING] $label"
  if [[ "$test_mode" == failure && "$label" == "brew upgrade --cask" ]]; then
    run_spinner_status=1
    run_spinner_output="Error: simulated cask failure"
  elif [[ "$label" == "dev/good" ]]; then
    run_spinner_status=0
    run_spinner_output="Already up to date."
  else
    run_spinner_status=0
    run_spinner_output="Completed successfully."
  fi
}

failure_status=0
failure_output="$(newdev --verbose)" || failure_status=$?
[[ "$failure_status" == 1 ]] || fail_test "failure scenario returned $failure_status"
assert_contains "$failure_output" "[FAIL] brew upgrade --cask — simulated cask failure"
assert_contains "$failure_output" "[SKIP] dev/good — Already up to date."
assert_contains "$failure_output" "[SKIP] dev/dirty — tracked local changes"
assert_contains "$failure_output" $'\n\n[SUMMARY] 1 failure(s)\n'
summary_output="${failure_output#*$'\n\n[SUMMARY]'}"
assert_contains "$summary_output" "[FAIL] Homebrew — brew upgrade --cask"
assert_not_contains "$summary_output" "dev/good"
assert_not_contains "$summary_output" "dev/dirty"

test_mode="success"
skip_status=0
skip_output="$(newdev)" || skip_status=$?
[[ "$skip_status" == 0 ]] || fail_test "skip-only scenario returned $skip_status"
assert_contains "$skip_output" "[SKIP] dev/good — Already up to date."
assert_contains "$skip_output" "[SKIP] dev/dirty — tracked local changes"
assert_not_contains "$skip_output" "[SUMMARY]"
assert_contains "$skip_output" "[COMPLETE] All the things updated"

SETUP_DIR="$tmp_root/setup"
homebrew_update() { print -r -- homebrew >>"$tmp_root/update-order"; }
pull_repos() { print -r -- repos >>"$tmp_root/update-order"; }
# Direct history search must not create a separate review queue on updates.
mkdir -p "$SETUP_DIR/dotfiles/lib"
printf '%s\n' 'raise RuntimeError("newdev must not collect review candidates")' \
  >"$SETUP_DIR/dotfiles/lib/toolbox_catalog.py"
WORK_ENV=true JOB=fixture
typeset +x WORK_ENV JOB SETUP_DIR
: >"$tmp_root/update-order"
update_output="$(newdev)" || fail_test "direct-history update failed newdev"
assert_equals "$(command cat -- "$tmp_root/update-order")" $'homebrew\nrepos'
assert_not_contains "$update_output" "review"

print -r -- "PASS: newdev checks"
