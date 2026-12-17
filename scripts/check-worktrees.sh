#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

core=Sources/Cala/WorktreeCleanupCore.swift
[[ -f $core ]] || { print -u2 "FAIL $core is missing"; exit 1; }
if /usr/bin/grep -E '^[[:space:]]*import ' "$core" | /usr/bin/grep -qv '^import Foundation$'; then
    print -u2 "FAIL $core must only import Foundation"
    exit 1
fi

# Real `git init` repositories in a temporary folder: no real worktree, no Cala, no network.
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-worktrees" \
    "$core" Sources/Cala/{CalendarText,WorktreeProcessUsage,CleanupBundle,CleanupFS,CleanupSource,CleanupRules,ToolProcess,ProjectDiscovery}.swift \
    Sources/Cala/{ProjectsCore,ProjectsTokenCore,VercelCore,VercelBilling,ProjectIconCore,Formatting}.swift \
    Sources/Cala/CleanupSources/AgentHistorySource.swift \
    Sources/Cala/CleanupSources/XDGCacheSource.swift Sources/Cala/{CleanupEngine,CleanupHistory,DiskEstimate}.swift \
    Checks/Cleanup/ModelTypes.swift Checks/Worktrees/main.swift
"$out/cala-worktrees" "$@"
