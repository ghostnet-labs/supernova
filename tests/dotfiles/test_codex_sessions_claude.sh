#!/usr/bin/env bash
# setup-test: Agent session Claude Code source
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
if [[ "$(uname -s)" != Darwin ]] || ! command -v swiftc >/dev/null 2>&1; then
  printf 'SKIP: Agent session Claude source checks require macOS and Swift\n'
  exit 0
fi
scratch="$(mktemp -d "${TMPDIR:-/tmp}/codex-claude-tests.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
swiftc -j4 -swift-version 5 -o "$scratch/check-claude" \
  "$repo_root/apps/lib/agents/Models.swift" \
  "$repo_root/apps/lib/TextLine.swift" \
  "$repo_root/apps/lib/GitStatus.swift" \
  "$repo_root/apps/lib/agents/Projects.swift" \
  "$repo_root/apps/lib/agents/Timeline.swift" \
  "$repo_root/apps/lib/agents/MarkdownBlocks.swift" \
  "$repo_root/apps/lib/agents/Data.swift" \
  "$repo_root/apps/lib/agents/ClaudeData.swift" \
  "$repo_root/tests/dotfiles/fixtures/codex_sessions_claude.swift"
"$scratch/check-claude" "$scratch"
