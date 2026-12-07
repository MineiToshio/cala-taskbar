#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

core=(Sources/Cala/ProjectsCore.swift Sources/Cala/ProjectsTokenCore.swift Sources/Cala/VercelCore.swift Sources/Cala/VercelBilling.swift
      Sources/Cala/ProjectIconCore.swift)
for file in "${core[@]}"; do
    if /usr/bin/grep -E '^[[:space:]]*import ' "$file" | /usr/bin/grep -qv '^import Foundation$'; then
        print -u2 "FAIL $file must only import Foundation"
        exit 1
    fi
done

# The icon files read no token and run nothing: Vercel's public avatar route is their only network access.
for file in Sources/Cala/ProjectIconCore.swift Sources/Cala/ProjectIconStore.swift; do
    [[ -f $file ]] || { print -u2 "FAIL $file is missing"; exit 1; }
    if /usr/bin/grep -nE 'ProjectsTokenStore|SecItem|Keychain|Authorization|Process\(|ProjectsFetch|"gh"' "$file"; then
        print -u2 "FAIL $file must not read tokens, the Keychain or run processes"
        exit 1
    fi
done

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-projects" "${core[@]}" Checks/Projects/main.swift
"$out/cala-projects" "$@"

swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-token-panel" "${core[@]}" Checks/Projects/TokenPanel/main.swift
"$out/cala-token-panel"

# The icon store against a temporary folder and a stand-in fetch: no network, no real Caches.
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-project-icons" \
    Sources/Cala/ProjectIconCore.swift Sources/Cala/ProjectIconStore.swift Checks/ProjectIcons/main.swift
"$out/cala-project-icons"
