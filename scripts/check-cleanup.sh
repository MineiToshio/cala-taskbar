#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

core=Sources/Cala
sources=(
    "$core"/Cleanup{Source,FS,Engine,Rules,Backups,Bundle,History}.swift
    "$core"/{ToolProcess,DiskEstimate,ProjectDiscovery,WorktreeMainProject,WorktreeProcessUsage}.swift
    "$core"/CleanupSources/*.swift
    "$core"/WorktreeCleanupCore.swift
    "$core"/{CalendarText,Formatting}.swift
    "$core"/{ProjectsCore,ProjectsTokenCore,VercelCore,VercelBilling,ProjectIconCore}.swift
    Checks/Cleanup/ModelTypes.swift
    Checks/Cleanup/main.swift
)
for source in "${sources[@]}"; do
    [[ -f $source ]] || { print -u2 "FAIL $source is missing"; exit 1; }
    if /usr/bin/grep -E '^[[:space:]]*(@[[:alnum:]_]+[[:space:]]+)*import([[:space:]]|$)' "$source" |
        /usr/bin/grep -Eqv '^import (Foundation|Darwin(\.membership)?|CryptoKit)[[:space:]]*$'; then
        print -u2 "FAIL $source must only import Foundation, Darwin or CryptoKit"
        exit 1
    fi
done

# WorktreeCleanupCore supplies the worktree model and helpers shared by the cleanup logic.
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-cleanup" "${sources[@]}"
"$out/cala-cleanup" "$@"
