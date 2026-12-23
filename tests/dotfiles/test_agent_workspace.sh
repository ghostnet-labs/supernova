#!/usr/bin/env bash
# setup-test: Agent Workspace
# setup-test-order: first
set -euo pipefail
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$root/tests/lib/assert.sh"
command_path="$root/dotfiles/.bin/agent-workspace"
assert_contains "$("$command_path" --help)" 'AGENT_WORKSPACE_ROOT'
status=0
"$command_path" --invalid >/dev/null 2>&1 || status=$?
assert_equals 2 "$status" 'unknown action'
if [[ "$(uname -s)" != Darwin ]] || ! command -v swiftc >/dev/null 2>&1; then
  printf 'SKIP: Agent Workspace requires macOS and Swift\n'
  exit 0
fi
scratch="$(mktemp -d "${TMPDIR:-/tmp}/agent-workspace-tests.XXXXXX")"
cleanup() {
  if [[ -n "${AGENT_WORKSPACE_TEST_ARTIFACTS:-}" ]]; then
    mkdir -p "$AGENT_WORKSPACE_TEST_ARTIFACTS"
    for artifact in "$scratch/"*.png; do
      [[ ! -f "$artifact" ]] || cp "$artifact" "$AGENT_WORKSPACE_TEST_ARTIFACTS/"
    done
  fi
  rm -rf -- "$scratch"
}
trap cleanup EXIT
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$scratch/module-cache}"
mkdir -p "$scratch/dev/repo/nested" "$scratch/external"
for repo in "$scratch/dev/repo" "$scratch/external"; do
  git -c init.defaultBranch=main init -q "$repo"
  printf 'fixture\n' > "$repo/tracked"
  git -C "$repo" add tracked
  git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -m 'test: fixture repository'
done
git -C "$scratch/dev/repo" worktree add -b feature "$scratch/dev/linked"
# A copied repository keeps the original's worktree entries, so both list dev/linked.
cp -R "$scratch/dev/repo" "$scratch/copy"
ln -s "$scratch/dev/repo" "$scratch/alias"
swiftc -j4 -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  "$root/apps/agent-workspace/Workspace.swift" "$root/apps/agent-workspace/WorkspaceViews.swift" "$root/apps/agent-workspace/CreateWorktree.swift" "$root/apps/agent-workspace/WorkspaceThemes.swift" \
  "$root/apps/agent-workspace/WorkspaceFonts.swift" \
  "$root/apps/lib/GhosttyLaunch.swift" "$root/apps/lib/agents/"*.swift "$root/apps/lib/worktrees/"*.swift \
  "$root/apps/lib/"{BranchRef,GitStatus,SessionPresentation,TextLine}.swift "$root/apps/lib/octicons/Octicons.swift" \
  "$root/tests/dotfiles/fixtures/agent_workspace.swift" -o "$scratch/check-agent-workspace"
# A bare executable's resources are its own directory, so the font loads from there.
# The loader's #filePath fallback is no help here: the shared swiftc cache can hand
# back a binary compiled in another checkout, whose source path may be gone.
mkdir -p "$scratch/Fonts"
cp "$root/apps/agent-workspace/fonts/MonaSansVF.ttf" "$scratch/Fonts/"
args=()
if [[ -n "${AGENT_WORKSPACE_TEST_ARTIFACTS:-}" ]]; then args+=(--render); fi
"$scratch/check-agent-workspace" "$scratch" ${args[@]+"${args[@]}"}
