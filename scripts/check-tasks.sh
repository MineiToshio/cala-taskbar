#!/bin/zsh
set -eu
cd "$(dirname "$0")/.."

core=Sources/Cala/TasksCore.swift
if /usr/bin/grep -E '^[[:space:]]*import ' "$core" | /usr/bin/grep -qv '^import Foundation$'; then
    print -u2 "FAIL $core must only import Foundation"
    exit 1
fi

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O -module-cache-path "${CALA_MODULE_CACHE:-$out/modules}" -o "$out/cala-tasks" "$core" Sources/Cala/TasksTransport.swift Checks/Tasks/main.swift
"$out/cala-tasks"
